//! kamikaze.zig — Concurrent Kamikaze Swarm & Streaming Dataflow Engine for zgrep.
//!
//! Architecture ("Abuelo -> Padres -> Hijos -> Nietos"):
//!   1. Work-Stealing Unified Swarm:
//!      Workers are hybrid: they simultaneously act as Directory Scouts ("Abuelo/Padres")
//!      and File Scanners ("Hijos/Nietos"). Any free worker pops pending directories
//!      from `WorkPool.dir_queue` and walks them through the VFS adapter.
//!      Discovered subdirectories are pushed back to the pool, while regular files
//!      are batched into `WorkPool.batch_queue`.
//!
//!   2. Zero-Spawn Fast Path for Micro-Trees:
//!      When searching a single micro-tree (regular files adding up to less
//!      than 2 MB), the main thread scans every file directly with 0 thread
//!      spawns and without the upward `.dataignore`/`.gitignore` walk,
//!      beating single-threaded C grep. `--force-swarm` disables it and
//!      restores the swarm-only behaviour.
//!
//!   3. Zero-Latency Early Exit:
//!      In `-q` (quiet) or `-l` (files with match) mode, the first hit flips an
//!      atomic flag and aborts the entire swarm immediately.
const std = @import("std");
const platform = @import("platform.zig");
const io_engine = @import("io_engine.zig");
const vfs = @import("vfs.zig");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const search = @import("search.zig");
const scan = @import("scan.zig");
pub const filter = @import("filter.zig");
pub const FilterEngine = filter.FilterEngine;
pub const nav = @import("nav.zig");
pub const NavPlan = nav.NavPlan;
pub const uring = @import("uring.zig");

pub const Mode = scan.Mode;
pub const Searcher = search.Searcher;

/// Upper bound for the worker pool.
///
/// Every worker is an OS thread with its own stack, so the count has to stay
/// bounded. An unbounded value (`-j 18446744073709551615`) used to turn the
/// spawn loop below into an endless create-and-exit cycle: the machine was
/// pinned at 100% CPU and the process could not even be killed promptly.
/// The CLI rejects such values up front; this clamp is the second line of
/// defence for every other caller.
pub const max_threads: usize = 1024;

/// Both pipelines keep the caller busy. Reserve slots for the other
/// workers before spawning any, so an allocation failure can never leave
/// an untracked thread using the scan context after the caller returns.
pub const Helpers = struct {
    handles: std.ArrayList(std.Thread) = .empty,

    pub fn start(gpa: Allocator, total: usize, comptime run: anytype, ctx: anytype) Helpers {
        std.debug.assert(total >= 1);
        if (total == 1) return .{};
        var handles = std.ArrayList(std.Thread).initCapacity(gpa, total - 1) catch return .{};
        for (1..total) |_| {
            const thread = std.Thread.spawn(.{}, run, .{ctx}) catch break;
            handles.appendAssumeCapacity(thread);
        }
        return .{ .handles = handles };
    }

    pub fn workers(self: *const Helpers) usize {
        return self.handles.items.len + 1;
    }

    pub fn join(self: *Helpers, gpa: Allocator) void {
        for (self.handles.items) |thread| thread.join();
        self.handles.deinit(gpa);
    }
};

test "worker limit includes caller and allocation failure leaves it alone" {
    const Counter = std.atomic.Value(usize);
    const Task = struct {
        fn count(runs: *Counter) void {
            _ = runs.fetchAdd(1, .monotonic);
        }

        fn check(gpa: Allocator, limit: usize) !usize {
            var runs = Counter.init(0);
            var helpers = Helpers.start(gpa, limit, count, &runs);
            const actual = helpers.workers();
            count(&runs);
            helpers.join(gpa);
            try std.testing.expect(actual <= limit);
            try std.testing.expectEqual(actual, runs.load(.monotonic));
            return actual;
        }
    };
    try std.testing.expectEqual(1, try Task.check(std.testing.allocator, 1));
    _ = try Task.check(std.testing.allocator, 4);
    try std.testing.expectEqual(1, try Task.check(std.testing.failing_allocator, 4));
}

/// A cluster of regular files within a single directory.
pub const DirectoryBatch = struct {
    dir_path: [:0]const u8,
    files: []const vfs.QueuedFile,
    batch_idx: usize,
};

/// Errors of one run, shared by every worker.
///
/// A file or directory that cannot be read is an ERROR, never a silent
/// "no match": GNU grep prints `grep: PATH: Permission denied` and exits 2.
/// The streaming paths used to drop `FileScan.err` (and every directory open
/// failure) on the floor, so `zgrep pat unreadable` answered rc=1 with no
/// word; only the ordered `--sort` path reported them.
pub const RunDiag = struct {
    /// `-s` / `--no-messages`: the per-path diagnostics are not printed (the
    /// exit status still says 2, as in GNU grep).
    no_messages: bool = false,
    /// Same switch as main's `raw_stderr`: escape control bytes in paths
    /// written to an interactive terminal.
    raw_stderr: bool = true,
    /// Any per-file / per-directory error or a stdout write error: exit 2
    /// (unless `-q` found a match, which wins as in GNU grep).
    had_error: std.atomic.Value(bool) = .init(false),
    /// stdout is gone (EPIPE from `| head`) or failing (`> /dev/full`): the
    /// whole run stops instead of scanning on for nobody.
    stdout_failed: std.atomic.Value(bool) = .init(false),

    pub fn failed(self: *const RunDiag) bool {
        return self.had_error.load(.acquire);
    }
};

/// `zgrep: PATH: ERRNO` on stderr in one write, the format of main's ordered
/// path (`writePathError`). Honours `-s`; always records the error.
fn reportPathError(diag: *RunDiag, gpa: Allocator, path: []const u8, e: linux.E) void {
    diag.had_error.store(true, .release);
    if (diag.no_messages) return;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    line.appendSlice(gpa, "zgrep: ") catch return omitted();
    platform.appendTerminalText(&line, gpa, path, diag.raw_stderr) catch return omitted();
    line.appendSlice(gpa, ": ") catch return omitted();
    line.appendSlice(gpa, @tagName(e)) catch return omitted();
    line.append(gpa, '\n') catch return omitted();
    platform.writeStderrLine(line.items);
}

fn omitted() void {
    platform.writeStderrLine("zgrep: path diagnostic omitted (out of memory)\n");
}

/// Writes to stdout; on failure stops the run. A closed pipe (`| head -1`)
/// ends it quietly, like a grep killed by SIGPIPE would; any other failure
/// (`> /dev/full`) is reported once and makes the exit status 2.
fn writeOut(io: std.Io, diag: *RunDiag, pool: ?*WorkPool, bytes: []const u8) void {
    if (diag.stdout_failed.load(.acquire)) return;
    if (platform.writeStdout(io, bytes)) return;
    if (pool) |p| p.abort();
    if (diag.stdout_failed.swap(true, .acq_rel)) return;
    const e = platform.lastStdoutError();
    if (e == .PIPE) return;
    diag.had_error.store(true, .release);
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "zgrep: write: {s}\n", .{@tagName(e)}) catch "zgrep: write error\n";
    platform.writeStderrLine(line);
}

/// Alias to FilterEngine for configuration.
pub const ScoutConfig = FilterEngine;

/// Result of a Kamikaze scan run.
pub const KamikazeStats = struct {
    /// Workers the swarm really ran (0: it never started; the micro path and
    /// the quiet probe run on the calling thread).
    workers: usize = 0,
    dirs_scouted: usize = 0,
    files_scanned: usize = 0,
    bytes_scanned: usize = 0,
    matched_files: usize = 0,
    matched_lines: usize = 0,
    early_aborted: bool = false,
    /// True when the run was served by the zero-thread micro-tree fast path.
    micro_path: bool = false,
    /// Resolved engine for the swarm: `uring` only when the auto probe found
    /// the tree cold, or when the user forced it.
    io_engine_uring: bool = false,
    probe_hits: usize = 0,
    probe_misses: usize = 0,
};

pub const SpinLock = struct {
    state: std.atomic.Value(bool) = .init(false),

    pub fn lock(self: *SpinLock) void {
        var spin: usize = 0;
        while (self.state.swap(true, .acquire)) {
            while (self.state.load(.monotonic)) {
                if (spin < 64) {
                    std.atomic.spinLoopHint();
                    spin += 1;
                } else {
                    std.Thread.yield() catch {};
                    spin = 0;
                }
            }
        }
    }

    pub fn unlock(self: *SpinLock) void {
        self.state.store(false, .release);
    }
};

/// A directory scheduled for exploration by a Scout worker.
pub const DirTask = struct {
    /// Byte length of the original operand in path. A "." root disappears
    /// when joining a child, so zero denotes a path already relative to it.
    root_len: usize = 0,
    path: [:0]const u8,
    policy: vfs.OpenPolicy = .{},
    depth: usize = 0,
    /// Ignore rules in force at this directory's parent (immutable chain,
    /// shared between threads). The scout adds the directory's own files.
    ign: ?*const filter.IgnoreNode = null,
};

/// Concurrent WorkPool coordinating both Directory Scouting and File Scanning.
pub const WorkPool = struct {
    dir_queue: std.ArrayList(DirTask) = .empty,
    batch_queue: std.ArrayList(DirectoryBatch) = .empty,
    dirs_in_flight: usize = 0,
    batches_in_flight: usize = 0,
    lock: SpinLock = .{},
    aborted: std.atomic.Value(bool) = .init(false),
    gpa: Allocator,

    pub fn init(gpa: Allocator) WorkPool {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *WorkPool) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.dir_queue.items) |d| self.gpa.free(d.path);
        self.dir_queue.deinit(self.gpa);
        for (self.batch_queue.items) |b| {
            self.gpa.free(b.dir_path);
            for (b.files) |f| self.gpa.free(f.name);
            self.gpa.free(b.files);
        }
        self.batch_queue.deinit(self.gpa);
    }

    pub fn abort(self: *WorkPool) void {
        self.aborted.store(true, .release);
    }

    pub fn pushRoot(self: *WorkPool, root: [:0]const u8, policy: vfs.OpenPolicy, ign: ?*const filter.IgnoreNode) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();
        const copy = try self.gpa.dupeZ(u8, root);
        try self.dir_queue.append(self.gpa, .{
            .path = copy,
            .root_len = if (std.mem.eql(u8, root, ".")) 0 else root.len,
            .policy = policy,
            .ign = ign,
        });
        self.dirs_in_flight += 1;
    }

    pub fn pushSingleFile(self: *WorkPool, file_path: [:0]const u8, policy: vfs.OpenPolicy) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();
        const single_files = try self.gpa.alloc(vfs.QueuedFile, 1);
        single_files[0] = .{ .name = try self.gpa.dupeZ(u8, file_path), .policy = policy };
        const b = DirectoryBatch{
            .dir_path = try self.gpa.dupeZ(u8, "."),
            .files = single_files,
            .batch_idx = 0,
        };
        try self.batch_queue.append(self.gpa, b);
        self.batches_in_flight += 1;
    }

    pub fn popBatch(self: *WorkPool) ?DirectoryBatch {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.aborted.load(.acquire)) return null;
        if (self.batch_queue.items.len > 0) {
            return self.batch_queue.pop();
        }
        return null;
    }

    pub fn finishBatch(self: *WorkPool) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.batches_in_flight > 0) {
            self.batches_in_flight -= 1;
        }
    }

    pub fn popDir(self: *WorkPool) ?DirTask {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.aborted.load(.acquire)) return null;
        if (self.dir_queue.items.len > 0) {
            return self.dir_queue.pop();
        }
        return null;
    }

    pub fn finishDir(self: *WorkPool) void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.dirs_in_flight > 0) {
            self.dirs_in_flight -= 1;
        }
    }

    pub fn pushScoutResults(
        self: *WorkPool,
        batch: ?DirectoryBatch,
        subdirs: []const DirTask,
    ) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.aborted.load(.acquire)) {
            if (batch) |b| {
                self.gpa.free(b.dir_path);
                for (b.files) |f| self.gpa.free(f.name);
                self.gpa.free(b.files);
            }
            for (subdirs) |sd| self.gpa.free(sd.path);
            return;
        }

        if (batch) |b| {
            try self.batch_queue.append(self.gpa, b);
            self.batches_in_flight += 1;
        }

        for (subdirs) |sd| {
            try self.dir_queue.append(self.gpa, sd);
            self.dirs_in_flight += 1;
        }
    }

    pub fn isDone(self: *WorkPool) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.dir_queue.items.len == 0 and
            self.batch_queue.items.len == 0 and
            self.dirs_in_flight == 0 and
            self.batches_in_flight == 0;
    }
};

pub fn formatPathBuf(buf: []u8, dir: []const u8, name: []const u8) ?[:0]const u8 {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) {
        if (name.len + 1 > buf.len) return null;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        return buf[0..name.len :0];
    }
    // Native separator, so the emitted paths match the ones built by the VFS
    // adapter (`\` on Windows, `/` on POSIX).
    const has_sep = dir[dir.len - 1] == '/' or dir[dir.len - 1] == '\\';
    const sep_len: usize = if (has_sep) 0 else 1;
    const total_len = dir.len + sep_len + name.len;
    if (total_len + 1 > buf.len) return null;

    @memcpy(buf[0..dir.len], dir);
    var cursor = dir.len;
    if (!has_sep) {
        buf[cursor] = std.fs.path.sep;
        cursor += 1;
    }
    @memcpy(buf[cursor .. cursor + name.len], name);
    cursor += name.len;
    buf[cursor] = 0;
    return buf[0..cursor :0];
}

pub fn joinPathSentinel(gpa: Allocator, dir: []const u8, name: []const u8) Allocator.Error![:0]const u8 {
    return vfs.joinPathSentinel(gpa, dir, name);
}

pub const KamikazeContext = struct {
    io: std.Io,
    gpa: Allocator,
    pool: *WorkPool,
    searcher: *const Searcher,
    filter: *const FilterEngine,
    nav_plan: nav.NavPlan = .{},
    mode: Mode,
    binary: bool,
    show_path: bool,
    scan_config: scan.ScanConfig = .{},
    found: *std.atomic.Value(bool),
    stats: *KamikazeStats,
    diag: *RunDiag,
    out_mutex: SpinLock = .{},
    stats_mutex: SpinLock = .{},
    use_uring: bool = false,
    io_engine_mode: io_engine.Mode = .sync,
    engine: ?*io_engine.State = null,
    /// `-A/-B/-C` in `.lines` mode: context groups from different files are
    /// separated by a `--` line, exactly like GNU grep.
    context_mode: bool = false,
    /// Whether any worker already flushed a group; guards the cross-file
    /// separator and is always touched under `out_mutex`.
    context_emitted: bool = false,
    /// `--max-depth` (rg) and `--max-filesize` (rg), enforced while scouting.
    max_depth: usize = 0,
    max_filesize: usize = 0,
};

/// Callers hold `out_mutex`.
fn flushToStdout(ctx: *KamikazeContext, bytes: []const u8) void {
    writeOut(ctx.io, ctx.diag, ctx.pool, bytes);
}

/// A per-file / per-directory error from a worker. Taken under `out_mutex`
/// so a diagnostic never lands in the middle of a flush.
fn reportError(ctx: *KamikazeContext, path: []const u8, e: linux.E) void {
    ctx.out_mutex.lock();
    defer ctx.out_mutex.unlock();
    reportPathError(ctx.diag, ctx.gpa, path, e);
}

/// Same, for a file of a batch whose path still has to be built.
fn reportBatchFileError(ctx: *KamikazeContext, dir_path: []const u8, name: []const u8, e: linux.E) void {
    var buf: [platform.path_max]u8 = undefined;
    if (formatPathBuf(&buf, dir_path, name)) |p| return reportError(ctx, p, e);
    const heap = joinPathSentinel(ctx.gpa, dir_path, name) catch return reportError(ctx, name, e);
    defer ctx.gpa.free(heap);
    reportError(ctx, heap, e);
}

fn scoutDirConcurrent(
    ctx: *KamikazeContext,
    root_len: usize,
    dir: [:0]const u8,
    open_policy: vfs.OpenPolicy,
    depth: usize,
    parent_ign: ?*const filter.IgnoreNode,
) Allocator.Error!void {
    if (ctx.mode == .quiet and ctx.found.load(.acquire)) return;
    if (ctx.pool.aborted.load(.acquire)) return;

    {
        ctx.stats_mutex.lock();
        ctx.stats.dirs_scouted += 1;
        ctx.stats_mutex.unlock();
    }

    var open_why: linux.E = .SUCCESS;
    var stream = vfs.DirStream.openWithPolicyWhy(ctx.io, dir, open_policy, &open_why) catch {
        reportError(ctx, dir, open_why);
        return;
    };
    defer stream.close();

    // Each job owns its path. Keep the glob base even if a parent job
    // finishes on another thread, without retaining a pointer to that job.
    const root = if (root_len == 0) "." else dir[0..root_len];

    // Pass 1 applies every filter except the ignore files and notes which
    // ignore files the directory holds; pass 2 (below) applies the rules,
    // so a directory without ignore files costs no extra `openat`.
    var present: FilterEngine.IgnoreFiles = .none;
    var cand_dirs: std.ArrayList(vfs.QueuedFile) = .empty;
    defer {
        for (cand_dirs.items) |d| ctx.gpa.free(d.name);
        cand_dirs.deinit(ctx.gpa);
    }

    var subdirs: std.ArrayList(DirTask) = .empty;
    errdefer {
        for (subdirs.items) |sd| ctx.gpa.free(sd.path);
        subdirs.deinit(ctx.gpa);
    }

    var files: std.ArrayList(vfs.QueuedFile) = .empty;
    errdefer {
        for (files.items) |f| ctx.gpa.free(f.name);
        files.deinit(ctx.gpa);
    }

    const scan_files = ctx.nav_plan.shouldScanFiles(depth);
    const recurse_subdirs = ctx.nav_plan.shouldRecurseSubdirs(depth);
    while (true) {
        if (ctx.mode == .quiet and ctx.found.load(.acquire)) break;
        if (ctx.pool.aborted.load(.acquire)) break;

        const maybe_entry = stream.next() catch {
            reportError(ctx, dir, .IO);
            break;
        };
        const entry = maybe_entry orelse break;
        const metadata = stream.statEntry(entry.name, false) orelse continue;
        const kind = metadata.kind;
        const policy: vfs.OpenPolicy = .{
            .expected_identity = metadata.identity,
            .follow_final_symlink = false,
        };

        if (kind == .directory) {
            if (!recurse_subdirs) continue;
            if (ctx.filter.isDirExcludedFrom(null, dir, entry.name, &.{root})) continue;
            // rg's --max-depth counts from the root, so depth 0 IS the root:
            // `--max-depth 1` never descends.
            if (ctx.max_depth != 0 and depth + 1 >= ctx.max_depth) continue;
            try cand_dirs.append(ctx.gpa, .{
                .name = try ctx.gpa.dupeZ(u8, entry.name),
                .policy = policy,
            });
        } else if (kind == .file) {
            present.note(entry.name);
            if (!scan_files) continue;
            if (ctx.filter.isFileExcludedFrom(null, dir, entry.name, &.{root})) continue;
            try files.append(ctx.gpa, .{
                .name = try ctx.gpa.dupeZ(u8, entry.name),
                .policy = policy,
                .size = metadata.size,
            });
        }
    }

    // Pass 2. A root's chain already holds its own ignore files.
    if (ctx.filter.shouldPruneMarkedDir(present, depth)) {
        for (files.items) |f| ctx.gpa.free(f.name);
        files.deinit(ctx.gpa);
        try ctx.pool.pushScoutResults(null, &.{});
        subdirs.deinit(ctx.gpa);
        return;
    }
    const ign = if (depth == 0) parent_ign else ctx.filter.enterDirWith(ctx.io, parent_ign, dir, present);
    for (cand_dirs.items) |candidate| {
        if (FilterEngine.ignoredByRules(ign, dir, candidate.name, true)) continue;
        try subdirs.append(ctx.gpa, .{
            .path = try joinPathSentinel(ctx.gpa, dir, candidate.name),
            .root_len = root_len,
            .policy = candidate.policy,
            .depth = depth + 1,
            .ign = ign,
        });
    }
    {
        var kept: usize = 0;
        for (files.items) |file| {
            var keep = !FilterEngine.ignoredByRules(ign, dir, file.name, false);
            if (keep and ctx.max_filesize > 0) keep = file.size <= ctx.max_filesize;
            if (keep) {
                files.items[kept] = file;
                kept += 1;
            } else {
                ctx.gpa.free(file.name);
            }
        }
        files.shrinkRetainingCapacity(kept);
    }

    if (ctx.nav_plan.reverse_siblings and files.items.len > 1) {
        std.mem.reverse(vfs.QueuedFile, files.items);
    }

    var batch: ?DirectoryBatch = null;
    if (files.items.len > 0) {
        batch = DirectoryBatch{
            .dir_path = try ctx.gpa.dupeZ(u8, dir),
            .files = try files.toOwnedSlice(ctx.gpa),
            .batch_idx = 0,
        };
    }

    try ctx.pool.pushScoutResults(batch, subdirs.items);
    subdirs.deinit(ctx.gpa);
}

fn scanBatch(
    ctx: *KamikazeContext,
    batch: DirectoryBatch,
    scratch: ?[]u8,
    local_out: *std.ArrayList(u8),
    uring_scanner: ?*uring.UringScanner,
) void {
    defer {
        ctx.gpa.free(batch.dir_path);
        for (batch.files) |f| ctx.gpa.free(f.name);
        ctx.gpa.free(batch.files);
    }

    var local_matched_files: usize = 0;
    var local_matched_lines: usize = 0;
    var local_bytes: usize = 0;
    var local_files: usize = 0;

    var start_idx: usize = 0;
    if (uring_scanner) |u_scan| {
        // Only FULL batches go through the ring; the 1-15 left over use the
        // synchronous loop below. Measured 2026-11-12 (cold cache): sending
        // the partial batches through the ring too made synthetic 1.08-1.09x
        // slower in both run orders (evidence/perf-cheap-fixes, fix 3).
        while (start_idx + uring.BATCH_SIZE <= batch.files.len) {
            if (ctx.mode == .quiet and ctx.found.load(.acquire)) return;
            const slice = batch.files[start_idx .. start_idx + uring.BATCH_SIZE];
            if (u_scan.scanAsyncBatch(
                ctx.io,
                ctx.gpa,
                ctx.searcher,
                batch.dir_path,
                slice,
                ctx.show_path,
                ctx.mode,
                ctx.binary,
                ctx.scan_config,
                local_out,
            )) |res| {
                local_files += res.files_scanned;
                local_bytes += res.bytes_scanned;
                local_matched_files += res.matched_files;
                local_matched_lines += res.matched_lines;
                for (res.errs, 0..) |maybe_e, k| {
                    if (maybe_e) |e| reportBatchFileError(ctx, batch.dir_path, slice[k].name, e);
                }
                if (res.found) {
                    ctx.found.store(true, .release);
                    if (ctx.mode == .quiet) {
                        ctx.pool.abort();
                        return;
                    }
                }
                start_idx += uring.BATCH_SIZE;
            } else |_| {
                break;
            }
        }
    }

    var path_buf: [platform.path_max]u8 = undefined;
    for (batch.files[start_idx..]) |file_task| {
        if (ctx.mode == .quiet and ctx.found.load(.acquire)) break;
        // stdout failed (or -q hit): nobody wants the rest of the batch.
        if (ctx.pool.aborted.load(.acquire)) break;

        const stack_path = formatPathBuf(&path_buf, batch.dir_path, file_task.name);
        var heap_path: ?[:0]const u8 = null;
        const full_path: [:0]const u8 = stack_path orelse blk: {
            heap_path = joinPathSentinel(ctx.gpa, batch.dir_path, file_task.name) catch {
                reportError(ctx, file_task.name, .NOMEM);
                continue;
            };
            break :blk heap_path.?;
        };
        defer if (heap_path) |hp| ctx.gpa.free(hp);

        const before_len = local_out.items.len;
        const res = scan.scanFileVerified(
            ctx.io,
            ctx.gpa,
            ctx.searcher,
            full_path,
            file_task.policy,
            ctx.show_path,
            ctx.mode,
            ctx.binary,
            ctx.scan_config,
            local_out,
            scratch,
            // Rebanada 2: en `auto` la primera lectura es la sonda. El estado
            // solo se pasa en ese modo; `sync`/`uring` no cambian ni un syscall.
            if (ctx.io_engine_mode == .auto) ctx.engine else null,
        );
        // El separador "--" es decoracion de TEXTO: en modo JSON no puede
        // salir, porque romperia el stream JSONL (cazado por el diferencial
        // texto<->json de M1: linea "--" en medio de los eventos).
        if (ctx.context_mode and !ctx.scan_config.json) scan.insertGroupSeparator(local_out, ctx.gpa, before_len);
        if (res.err) |e| reportError(ctx, full_path, e);
        local_files += 1;
        local_bytes += res.bytes;
        const is_hit = if (ctx.mode == .files_without_match) !res.matched else res.matched;
        if (is_hit) {
            local_matched_files += 1;
            local_matched_lines += res.lines;
            ctx.found.store(true, .release);
            if (ctx.mode == .quiet) {
                ctx.pool.abort();
                break;
            }
        }
    }

    if (local_out.items.len > 0 and ctx.mode != .quiet) {
        ctx.out_mutex.lock();
        defer ctx.out_mutex.unlock();
        // `--` separates context groups in TEXT only: in --json it is a
        // non-event line in the JSONL stream (bug of M1 caught in M5; the
        // micro path and the ordered path already guarded it).
        if (ctx.context_mode and ctx.context_emitted and !ctx.scan_config.json) flushToStdout(ctx, "--\n");
        if (local_out.items.len > 0) ctx.context_emitted = true;
        flushToStdout(ctx, local_out.items);
        local_out.clearRetainingCapacity();
    }

    {
        ctx.stats_mutex.lock();
        defer ctx.stats_mutex.unlock();
        ctx.stats.files_scanned += local_files;
        ctx.stats.bytes_scanned += local_bytes;
        ctx.stats.matched_files += local_matched_files;
        ctx.stats.matched_lines += local_matched_lines;
    }
}

/// Sonda acotada de page cache: **ya no vive aquí**.
///
/// La sonda se fusionó con la primera lectura del fichero
/// (`scan.scanFile` → `scanFileLinux`), así que en caliente sus bytes se
/// escanean en vez de descartarse. Este módulo solo decide *cuándo* hay
/// muestra (`ctx.engine`) y *cuándo* promocionar el anillo (`ensureUring`);
/// el kernel se toca únicamente dentro de `scan.zig`.

/// Promocion perezosa: el trabajador crea su anillo io_uring la primera vez que
/// ve que la muestra se cerro en `uring`. Un anillo por trabajador es la
/// precondicion de IORING_SETUP_SINGLE_ISSUER.
fn ensureUring(ctx: *KamikazeContext, current: ?*uring.UringScanner) ?*uring.UringScanner {
    if (current) |u| return u;
    if (ctx.io_engine_mode != .auto) return null;
    const st = ctx.engine orelse return null;
    if (!st.settled() or st.decision() != .uring) return null;
    return uring.UringScanner.create(ctx.gpa, 32) catch null;
}

pub fn kamikazeWorker(ctx: *KamikazeContext) void {
    const scratch = ctx.gpa.alloc(u8, 256 * 1024) catch null;
    defer if (scratch) |s| ctx.gpa.free(s);

    var local_out: std.ArrayList(u8) = .empty;
    defer local_out.deinit(ctx.gpa);

    var uring_scanner: ?*uring.UringScanner = null;
    if (ctx.use_uring and uring.isSupported()) {
        uring_scanner = uring.UringScanner.create(ctx.gpa, 32) catch null;
    }
    defer if (uring_scanner) |u_scan| {
        u_scan.destroy(ctx.gpa);
    };

    var idle_count: usize = 0;
    while (true) {
        if (ctx.mode == .quiet and ctx.found.load(.acquire)) return;
        if (ctx.pool.aborted.load(.acquire)) return;

        // 0. Promocion perezosa: si la muestra se cerro en uring y este
        //    trabajador todavia no tiene anillo, lo crea ahora.
        uring_scanner = ensureUring(ctx, uring_scanner);

        // 1. Try to pop a file batch (Prioritize scanning files to free memory)
        if (ctx.pool.popBatch()) |batch| {
            idle_count = 0;
            scanBatch(ctx, batch, scratch, &local_out, uring_scanner);
            ctx.pool.finishBatch();
            continue;
        }

        // 2. Try to pop a directory (Scout next directory)
        if (ctx.pool.popDir()) |task| {
            idle_count = 0;
            scoutDirConcurrent(ctx, task.root_len, task.path, task.policy, task.depth, task.ign) catch {};
            ctx.pool.finishDir();
            ctx.gpa.free(task.path);
            continue;
        }

        // 3. If both queues are empty, check if everything in flight is done:
        if (ctx.pool.isDone()) {
            break;
        }

        // 4. Other workers are still busy:
        // Use silicon hardware pause instructions first (zero kernel trap overhead),
        // then briefly sleep to prevent kernel trap storms.
        idle_count += 1;
        if (idle_count < 64) {
            std.atomic.spinLoopHint();
        } else {
            platform.sleepBrief(ctx.io); // 50 us sleep, native on every OS
            idle_count = 0;
        }
    }
}

/// Zero-Spawn Fast Path for micro-trees.
///
/// A micro-tree is a directory whose regular files add up to `max_bytes`
/// (2 MB by default) and that stays inside the file/dir/depth budgets. It is
/// scanned on the calling thread: no worker pool, no mutexes, no io_uring.
/// It applies the same `.gitignore` / `.dataignore` rules as the swarm: the
/// caller loads them first. Measured 2026-11-12 (evidence/micro-gitignore):
/// loading them costs ~0-0.6 ms, and without them the fast path returned a
/// different file set than the swarm in many real repos.
///
/// The traversal goes through the portable `vfs` layer, so the same fast path
/// runs natively on Linux and on Windows.
///
/// Returns `null` when the tree is not a micro-tree; the caller then hands
/// the run over to the full concurrent swarm.
fn tryQuickTreeScan(
    io: std.Io,
    gpa: Allocator,
    searcher: *const Searcher,
    root: [:0]const u8,
    root_policy: vfs.OpenPolicy,
    filter_engine: *const FilterEngine,
    mode: Mode,
    binary: bool,
    show_path: bool,
    scan_config: scan.ScanConfig,
    max_bytes: usize,
    stats: *KamikazeStats,
    max_depth: usize,
    max_filesize: usize,
    diag: *RunDiag,
) ?bool {
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // Budgets: a micro-tree is small by construction. Anything bigger belongs
    // to the swarm, which parallelises the I/O. The size budget is the real
    // gate; the file/dir/depth caps only bound the work spent discovering
    // that the tree is too big.
    const max_files: usize = 2048;
    const max_dirs: usize = 512;
    const micro_max_depth: usize = 32;

    var dir_queue: std.ArrayList(DirTask) = .empty;
    dir_queue.append(arena, .{ .path = root, .policy = root_policy, .depth = 0, .ign = filter_engine.rootNode(root) }) catch return null;

    var dirs_visited: usize = 0;
    var total_bytes: u64 = 0;
    const PathFile = struct {
        path: [:0]const u8,
        policy: vfs.OpenPolicy,
    };
    var files: std.ArrayList(PathFile) = .empty;
    // Directories that could not be opened. Reported only once the fast path
    // commits: if the tree turns out too big, the swarm walks it again and
    // reports them itself, so they must not be printed twice.
    const DirError = struct {
        path: [:0]const u8,
        err: linux.E,
    };
    var dir_errors: std.ArrayList(DirError) = .empty;

    // --- Phase 1: collect the candidate files ------------------------------
    // Every candidate is measured *before* a single byte is read: the budget
    // is measured in bytes, so a tree that is too big goes to the swarm
    // without any wasted I/O.
    while (dir_queue.items.len > 0) {
        const task = dir_queue.pop().?;
        var open_why: linux.E = .SUCCESS;
        var stream = vfs.DirStream.openWithPolicyWhy(io, task.path, task.policy, &open_why) catch {
            dir_errors.append(arena, .{ .path = task.path, .err = open_why }) catch return null;
            continue;
        };
        defer stream.close();

        dirs_visited += 1;
        if (dirs_visited > max_dirs) return null;

        // The directory's entries are listed first and the rules applied
        // after, so a directory without ignore files costs no extra `openat`.
        const Entry = struct {
            name: [:0]const u8,
            kind: vfs.EntryKind,
            size: u64,
            policy: vfs.OpenPolicy,
        };
        var entries: std.ArrayList(Entry) = .empty;
        var present: FilterEngine.IgnoreFiles = .none;
        while (true) {
            const maybe_entry = stream.next() catch return null;
            const entry = maybe_entry orelse break;

            // Resolve every candidate relative to the open directory. d_type
            // alone has no stable identity and can be stale after a rename.
            const info = stream.statEntry(entry.name, false) orelse continue;
            const kind = info.kind;
            const size = info.size;
            if (kind == .file) present.note(entry.name);
            if (kind != .file and kind != .directory) {
                // Symlinks, sockets, fifos and device nodes are skipped,
                // exactly like the concurrent scout does.
                continue;
            }
            const name = arena.dupeZ(u8, entry.name) catch return null;
            entries.append(arena, .{
                .name = name,
                .kind = kind,
                .size = size,
                .policy = .{
                    .expected_identity = info.identity,
                    .follow_final_symlink = false,
                },
            }) catch return null;
        }

        if (filter_engine.shouldPruneMarkedDir(present, task.depth)) {
            continue;
        }
        const ign = if (task.depth == 0) task.ign else filter_engine.enterDirWith(io, task.ign, task.path, present);
        for (entries.items) |e| {
            switch (e.kind) {
                .directory => {
                    if (filter_engine.isDirExcludedAt(ign, task.path, e.name)) continue;
                    if (task.depth >= micro_max_depth) return null;
                    // rg's --max-depth counts from the root, so depth 0 IS the
                    // root: `--max-depth 1` never descends.
                    if (max_depth != 0 and task.depth + 1 >= max_depth) continue;
                    const child_dir = joinPathSentinel(arena, task.path, e.name) catch return null;
                    dir_queue.append(arena, .{ .path = child_dir, .policy = e.policy, .depth = task.depth + 1, .ign = ign }) catch return null;
                },
                .file => {
                    if (filter_engine.isFileExcludedAt(ign, task.path, e.name)) continue;
                    if (max_filesize > 0 and e.size > max_filesize) continue;
                    if (files.items.len >= max_files) return null;
                    total_bytes += e.size;
                    if (total_bytes > @as(u64, max_bytes)) return null;
                    const full_path = joinPathSentinel(arena, task.path, e.name) catch return null;
                    files.append(arena, .{ .path = full_path, .policy = e.policy }) catch return null;
                },
                else => unreachable,
            }
        }
    }

    // --- Phase 2: scan on the calling thread -------------------------------
    // Micro-tree verified: scan sequentially on the calling thread!
    for (dir_errors.items) |de| reportPathError(diag, gpa, de.path, de.err);

    const scratch = gpa.alloc(u8, 256 * 1024) catch null;
    defer if (scratch) |s| gpa.free(s);

    var local_out: std.ArrayList(u8) = .empty;
    defer local_out.deinit(gpa);

    var matched_any = false;
    stats.dirs_scouted += dirs_visited;
    const context_mode = mode == .lines and (scan_config.before_context > 0 or scan_config.after_context > 0);

    for (files.items) |file_task| {
        const before_len = local_out.items.len;
        const res = scan.scanFileVerified(
            io,
            gpa,
            searcher,
            file_task.path,
            file_task.policy,
            show_path,
            mode,
            binary,
            scan_config,
            &local_out,
            scratch,
            null, // el camino ordenado (`--sort`) no tiene muestra de motor
        );
        if (context_mode and !scan_config.json) scan.insertGroupSeparator(&local_out, gpa, before_len);
        if (res.err) |e| reportPathError(diag, gpa, file_task.path, e);

        stats.files_scanned += 1;
        stats.bytes_scanned += res.bytes;
        const is_hit = if (mode == .files_without_match) !res.matched else res.matched;
        if (is_hit) {
            stats.matched_files += 1;
            stats.matched_lines += res.lines;
            matched_any = true;
            if (mode == .quiet) return true;
        }
    }

    if (local_out.items.len > 0 and mode != .quiet) {
        writeOut(io, diag, null, local_out.items);
    }

    return matched_any;
}

/// Zero-Latency Probe for Quiet Mode (-q):
/// Scans up to 4 regular files in root on the main thread prior to thread pool creation.
/// If a match is found instantly, returns true in < 0.3 ms with 0 thread spawns.
fn tryQuickQuietProbe(
    io: std.Io,
    gpa: Allocator,
    searcher: *const Searcher,
    root: [:0]const u8,
    filter_engine: *const FilterEngine,
    binary: bool,
    scan_config: scan.ScanConfig,
) bool {
    const root_meta = vfs.stat(io, root, true) orelse return false;
    if (root_meta.kind != .directory) return false;
    var stream = vfs.DirStream.openWithPolicy(io, root, .{
        .expected_identity = root_meta.identity,
        .follow_final_symlink = true,
    }) catch return false;
    defer stream.close();

    var probed: usize = 0;
    var scratch: [64 * 1024]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    var path_buf: [platform.path_max]u8 = undefined;
    while (probed < 4) {
        const maybe_entry = stream.next() catch return false;
        const entry = maybe_entry orelse break;
        const metadata = stream.statEntry(entry.name, false) orelse continue;
        if (metadata.kind != .file) continue;
        if (filter_engine.isFileExcludedAt(filter_engine.rootNode(root), root, entry.name)) continue;

        const stack_path = formatPathBuf(&path_buf, root, entry.name);
        var heap_path: ?[:0]const u8 = null;
        const full_path: [:0]const u8 = stack_path orelse blk: {
            heap_path = joinPathSentinel(gpa, root, entry.name) catch continue;
            break :blk heap_path.?;
        };
        defer if (heap_path) |hp| gpa.free(hp);

        const res = scan.scanFileVerified(
            io,
            gpa,
            searcher,
            full_path,
            .{
                .expected_identity = metadata.identity,
                .follow_final_symlink = false,
            },
            false,
            .quiet,
            binary,
            scan_config,
            &out,
            &scratch,
            null, // sonda temprana de -q: no decide el motor de la corrida
        );
        if (res.matched) return true;
        probed += 1;
    }
    return false;
}

/// Zero-Latency Probe for Quiet Mode (-q), run over every root.
fn quietProbeHit(
    io: std.Io,
    gpa: Allocator,
    searcher: *const Searcher,
    roots: []const [:0]const u8,
    filter_engine: *const FilterEngine,
    binary: bool,
    scan_config: scan.ScanConfig,
    stats: *KamikazeStats,
) bool {
    for (roots) |root| {
        if (tryQuickQuietProbe(io, gpa, searcher, root, filter_engine, binary, scan_config)) {
            stats.early_aborted = true;
            return true;
        }
    }
    return false;
}

/// Executes the full Concurrent Kamikaze Swarm pipeline ("Abuelo -> Padres -> Hijos").
///
/// `force_swarm` disables the zero-thread micro-tree fast path and restores
/// the old swarm-only behaviour (including the upward ignore-file walk and
/// the quiet probe running before any traversal).
/// `micro_max_bytes` is the size budget under which a tree qualifies as a
/// micro-tree and is scanned on the calling thread.
pub fn runKamikazePipeline(
    io: std.Io,
    gpa: Allocator,
    searcher: *const Searcher,
    roots: []const [:0]const u8,
    filter_engine: *FilterEngine,
    nav_plan: nav.NavPlan,
    mode: Mode,
    binary: bool,
    show_path: bool,
    scan_config: scan.ScanConfig,
    threads_count: usize,
    stats: *KamikazeStats,
    use_uring: bool,
    force_swarm: bool,
    micro_max_bytes: usize,
    io_engine_mode: io_engine.Mode,
    engine_state: ?*io_engine.State,
    max_depth: usize,
    max_filesize: usize,
    diag: *RunDiag,
) !bool {
    const probe_early = mode == .quiet and !scan_config.invert and nav_plan.len == 0;

    if (force_swarm) {
        // 0. Old flow, exactly: the ignore files are loaded up front and the
        //    quiet probe answers before any traversal happens.
        filter_engine.loadIgnoreFiles(io, roots);
        if (probe_early and quietProbeHit(io, gpa, searcher, roots, filter_engine, binary, scan_config, stats)) {
            return true;
        }
    } else {
        // 1. Zero-Spawn Fast Path for micro-trees (no threads; same ignore
        //    rules as the swarm, so the tree size never changes the result).
        //    The tree size decides the path, so this runs before the quiet
        //    probe: a micro-tree and the swarm do not see the same file set.
        if (roots.len == 1 and nav_plan.len == 0) {
            const root = roots[0];
            filter_engine.loadIgnoreFiles(io, roots);
            if (vfs.stat(io, root, true)) |info| {
                if (info.kind == .directory) {
                    const root_policy: vfs.OpenPolicy = .{
                        .expected_identity = info.identity,
                        .follow_final_symlink = true,
                    };
                    if (tryQuickTreeScan(io, gpa, searcher, root, root_policy, filter_engine, mode, binary, show_path, scan_config, micro_max_bytes, stats, max_depth, max_filesize, diag)) |matched| {
                        stats.micro_path = true;
                        return matched;
                    }
                }
            }
        }
        // 2. The tree is too big for the fast path: the upward
        //    `.dataignore` / `.gitignore` walk happens here, and the quiet
        //    probe now sees the same file set as the swarm.
        filter_engine.loadIgnoreFiles(io, roots);
        if (probe_early and quietProbeHit(io, gpa, searcher, roots, filter_engine, binary, scan_config, stats)) {
            return true;
        }
    }

    // 3. Full Parallel Kamikaze Swarm.

    var pool = WorkPool.init(gpa);
    defer pool.deinit();

    var found = std.atomic.Value(bool).init(false);

    var ctx = KamikazeContext{
        .io = io,
        .gpa = gpa,
        .pool = &pool,
        .searcher = searcher,
        .filter = filter_engine,
        .nav_plan = nav_plan,
        .mode = mode,
        .binary = binary,
        .show_path = show_path,
        .scan_config = scan_config,
        .found = &found,
        .stats = stats,
        .diag = diag,
        .use_uring = use_uring,
        .io_engine_mode = io_engine_mode,
        .engine = engine_state,
        .context_mode = mode == .lines and (scan_config.before_context > 0 or scan_config.after_context > 0),
        .max_depth = max_depth,
        .max_filesize = max_filesize,
    };

    // Seed root directories / files into the pool
    var seeded_dirs: usize = 0;
    var seeded_files: usize = 0;
    for (roots) |root| {
        if (vfs.stat(io, root, true)) |info| {
            const root_policy: vfs.OpenPolicy = .{
                .expected_identity = info.identity,
                .follow_final_symlink = true,
            };
            if (info.kind == .directory) {
                try pool.pushRoot(root, root_policy, filter_engine.rootNode(root));
                seeded_dirs += 1;
            } else if (info.kind == .file) {
                try pool.pushSingleFile(root, root_policy);
                seeded_files += 1;
            }
        }
    }

    // Spawn concurrent hybrid worker swarm. Only files and no directory: the
    // work never grows, so more workers than files would only spin. One
    // 254 MB file woke 12 of them: same wall time, 2.5x the CPU of -j1
    // (55 vs 22 ms user; 2026-11-12).
    const wanted = if (seeded_dirs == 0 and seeded_files > 0) @min(threads_count, seeded_files) else threads_count;
    const actual_workers = @min(@max(1, wanted), max_threads);
    var helpers = Helpers.start(gpa, actual_workers, kamikazeWorker, &ctx);
    kamikazeWorker(&ctx);
    stats.workers = helpers.workers();
    helpers.join(gpa);

    if (use_uring) {
        // Modo forzado: el usuario pidio uring, no hay decisión que tomar.
        stats.io_engine_uring = true;
    } else if (engine_state) |st| {
        stats.probe_hits = st.hits.load(.acquire);
        stats.probe_misses = st.misses.load(.acquire);
        stats.io_engine_uring = st.decision() == .uring;
    }

    return found.load(.acquire);
}

test "FilterEngine integration in Kamikaze" {
    const gpa = std.testing.allocator;
    var f = FilterEngine.init(gpa);
    defer f.deinit();

    try std.testing.expect(f.isDirExcluded(".git"));
    try std.testing.expect(f.isDirExcluded(".zig-cache"));
    try std.testing.expect(f.isDirExcluded("node_modules"));
    try std.testing.expect(f.isFileExcluded("test.pyc"));
    try std.testing.expect(f.isFileExcluded("error.log"));
    try std.testing.expect(!f.isDirExcluded("src"));
    try std.testing.expect(!f.isFileExcluded("main.zig"));
}

test "WorkPool lifecycle and termination" {
    const gpa = std.testing.allocator;
    var pool = WorkPool.init(gpa);
    defer pool.deinit();

    try pool.pushRoot("root_dir", .{}, null);
    try std.testing.expect(!pool.isDone());

    const r = pool.popDir();
    try std.testing.expect(r != null);
    try std.testing.expectEqualStrings("root_dir", r.?.path);
    // The root is claimed but still in flight, so empty queues are not drained.
    try std.testing.expect(pool.popBatch() == null);
    try std.testing.expect(pool.popDir() == null);
    try std.testing.expect(!pool.isDone());

    const sub1 = try gpa.dupeZ(u8, "root_dir/sub1");
    const sub2 = try gpa.dupeZ(u8, "root_dir/sub2");
    const subdirs = [_]DirTask{
        .{ .path = sub1 },
        .{ .path = sub2 },
    };

    const batch_files = try gpa.alloc(vfs.QueuedFile, 1);
    batch_files[0] = .{ .name = try gpa.dupeZ(u8, "file1.txt"), .policy = .{} };
    const batch = DirectoryBatch{
        .dir_path = try gpa.dupeZ(u8, r.?.path),
        .files = batch_files,
        .batch_idx = 0,
    };

    try pool.pushScoutResults(batch, &subdirs);
    pool.finishDir();
    gpa.free(r.?.path);

    try std.testing.expect(!pool.isDone());

    // Pop and finish batch
    const b = pool.popBatch();
    try std.testing.expect(b != null);
    gpa.free(b.?.dir_path);
    for (b.?.files) |f| gpa.free(f.name);
    gpa.free(b.?.files);
    pool.finishBatch();

    try std.testing.expect(!pool.isDone());

    // Pop and finish subdirs
    const d1 = pool.popDir();
    try std.testing.expect(d1 != null);
    gpa.free(d1.?.path);
    pool.finishDir();

    try std.testing.expect(!pool.isDone());

    const d2 = pool.popDir();
    try std.testing.expect(d2 != null);
    gpa.free(d2.?.path);
    pool.finishDir();

    // Now all queues are empty and everything in flight is finished
    try std.testing.expect(pool.isDone());
}

test "micro and swarm agree on glob pruning and nested ignore rules" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "nested", .default_dir);
    try tmp.dir.createDir(io, "nested/deep", .default_dir);
    try tmp.dir.createDir(io, "glob-skip", .default_dir);
    try tmp.dir.createDir(io, "parent-ignored", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "root-ignored.txt\nparent-ignored/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/.gitignore", .data = "nested-ignored.txt\ndeep/\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bulk-a.txt", .data = "a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bulk-b.txt", .data = "bb\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bulk-c.txt", .data = "ccc\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "keep.txt", .data = "dddd\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/keep.txt", .data = "eeeee\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root-ignored.txt", .data = "ignored root\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/nested-ignored.txt", .data = "ignored nested\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nested/deep/hidden.txt", .data = "ignored deep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "glob-skip/hidden.txt", .data = "ignored glob\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "parent-ignored/hidden.txt", .data = "ignored parent\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "external.txt", .data = "excluded pattern\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrintZ(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const roots = [_][:0]const u8{root};
    const searcher = Searcher.init("never-present", .auto);

    const Run = struct {
        fn once(force_swarm: bool, threads: usize, rs: []const [:0]const u8, s: *const Searcher) !void {
            var fe = FilterEngine.init(gpa);
            defer fe.deinit();
            fe.use_defaults = false;
            fe.roots = rs;
            try fe.addGlob("*.txt");
            try fe.addGlob("!glob-skip/");
            try fe.addExcludedPattern("external.txt");

            var stats: KamikazeStats = .{};
            var diag: RunDiag = .{ .no_messages = true };
            const matched = try runKamikazePipeline(
                std.testing.io,
                gpa,
                s,
                rs,
                &fe,
                .{},
                .lines,
                false,
                true,
                .{},
                threads,
                &stats,
                false,
                force_swarm,
                2 * 1024 * 1024,
                .sync,
                null,
                0,
                0,
                &diag,
            );
            try std.testing.expect(!matched);
            try std.testing.expect(!diag.failed());
            try std.testing.expectEqual(@as(usize, 5), stats.files_scanned);
            try std.testing.expectEqual(@as(usize, 20), stats.bytes_scanned);
            try std.testing.expectEqual(!force_swarm, stats.micro_path);
        }
    };

    try Run.once(false, 1, &roots, &searcher);
    for ([_]usize{ 1, 2, 4 }) |threads| try Run.once(true, threads, &roots, &searcher);
}

test "an unreadable file or directory is an error (exit 2), never a silent no-match" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    // root reads everything: the permission bits cannot fail an open there.
    if (linux.geteuid() == 0) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ok.txt", .data = "hay\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "locked.txt", .data = "hay\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrintZ(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const locked_file = try std.fmt.bufPrintZ(&file_buf, "{s}/locked.txt", .{root});
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const locked_dir = try std.fmt.bufPrintZ(&dir_buf, "{s}/locked_dir", .{root});

    const searcher = Searcher.init("needle", .auto);
    const roots = [_][:0]const u8{root};

    const Run = struct {
        fn once(force_swarm: bool, threads: usize, rs: []const [:0]const u8, s: *const Searcher) !bool {
            var fe = FilterEngine.init(std.testing.allocator);
            defer fe.deinit();
            fe.no_ignore = true;
            fe.use_defaults = false;
            var stats: KamikazeStats = .{};
            var diag: RunDiag = .{ .no_messages = true };
            // "needle" is in no file: nothing reaches stdout (the test
            // runner's protocol channel).
            const matched = try runKamikazePipeline(std.testing.io, std.testing.allocator, s, rs, &fe, .{}, .lines, false, true, .{}, threads, &stats, false, force_swarm, 2 * 1024 * 1024, .sync, null, 0, 0, &diag);
            try std.testing.expect(!matched);
            return diag.failed();
        }
    };

    // Everything readable: no error on any path.
    for ([_]bool{ false, true }) |fs| try std.testing.expect(!try Run.once(fs, 2, &roots, &searcher));

    // An unreadable file: the micro path, the swarm and a lone worker all
    // report it (it used to be dropped: rc 1, no message).
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(linux.AT.FDCWD, locked_file, 0)));
    defer _ = linux.fchmodat(linux.AT.FDCWD, locked_file, 0o644);
    try std.testing.expect(try Run.once(false, 2, &roots, &searcher));
    try std.testing.expect(try Run.once(true, 2, &roots, &searcher));
    try std.testing.expect(try Run.once(true, 1, &roots, &searcher));
    _ = linux.fchmodat(linux.AT.FDCWD, locked_file, 0o644);

    // An unreadable directory: same.
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, locked_dir, 0)));
    defer _ = linux.fchmodat(linux.AT.FDCWD, locked_dir, 0o755);
    try std.testing.expect(try Run.once(false, 2, &roots, &searcher));
    try std.testing.expect(try Run.once(true, 2, &roots, &searcher));
}

test "stdout errno: a closed pipe is told apart from a real write error" {
    const saved = platform.stdout_errno.load(.acquire);
    defer platform.stdout_errno.store(saved, .release);
    platform.stdout_errno.store(0, .release);
    try std.testing.expectEqual(linux.E.IO, platform.lastStdoutError());
    platform.stdout_errno.store(@intFromEnum(linux.E.PIPE), .release);
    try std.testing.expectEqual(linux.E.PIPE, platform.lastStdoutError());
    platform.stdout_errno.store(@intFromEnum(linux.E.NOSPC), .release);
    try std.testing.expectEqual(linux.E.NOSPC, platform.lastStdoutError());
}
