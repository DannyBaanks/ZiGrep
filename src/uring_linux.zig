//! uring_linux.zig — Linux io_uring Batch Dispatch Engine (Linux only).
//!
//! This file is the real implementation and is only ever imported on Linux.
//! `std.os.linux.IoUring` cannot be compiled for non-Linux targets (its
//! errno enum differs from `std.c`), so the portable facade in `uring.zig`
//! gates the import and falls back to a stub everywhere else.
//!
//! Submits batched asynchronous I/O requests directly to the Linux NVMe/filesystem kernel
//! driver via the io_uring submission/completion queue ABI with zero libc dependencies.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const IoUring = linux.IoUring;
const search = @import("search.zig");
const scan = @import("scan.zig");
const vfs = @import("vfs.zig");

const kamikaze = @import("kamikaze.zig");
const uring = @import("uring.zig");

pub const BATCH_SIZE = uring.BATCH_SIZE;
pub const BUFFER_SIZE = uring.BUFFER_SIZE;

pub fn isSupported() bool {
    var p: linux.io_uring_params = std.mem.zeroes(linux.io_uring_params);
    const rc = linux.io_uring_setup(2, &p);
    if (linux.errno(rc) == .SUCCESS) {
        const ring_fd: i32 = @intCast(@as(isize, @bitCast(rc)));
        _ = linux.close(ring_fd);
        return true;
    }
    return false;
}

/// Flags de `io_uring_setup` para el anillo de cada trabajador.
///
/// El anillo es de un solo emisor (lo crea quien lo usa y nadie mas lo toca),
/// que es la precondicion de `SINGLE_ISSUER`. `COOP_TASKRUN` evita que el
/// kernel despierte al hilo solo para publicar CQEs: en el modo sincrono eso
/// se traducia en IPIs entre nucleos que ensuciaban la L1/L2 del worker que
/// estaba corriendo SIMD.
///
/// Si el kernel los rechaza (anteriores a 6.0 / 5.19), se reintenta con 0:
/// funcionar sin las flags es mejor que no funcionar.
const ring_flags: u32 = linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_COOP_TASKRUN;

pub const UringScanner = struct {
    ring: IoUring,
    buffers: [BATCH_SIZE][BUFFER_SIZE]u8 = undefined,
    open_fds: [BATCH_SIZE]i32 = [_]i32{-1} ** BATCH_SIZE,
    path_storage: [BATCH_SIZE][linux.PATH_MAX]u8 = undefined,
    path_slices: [BATCH_SIZE][:0]const u8 = undefined,

    pub fn create(gpa: Allocator, entries: u16) !*UringScanner {
        const self = try gpa.create(UringScanner);
        errdefer gpa.destroy(self);
        self.* = .{
            .ring = IoUring.init(entries, ring_flags) catch try IoUring.init(entries, 0),
            .open_fds = [_]i32{-1} ** BATCH_SIZE,
        };
        return self;
    }

    pub fn destroy(self: *UringScanner, gpa: Allocator) void {
        self.deinit();
        gpa.destroy(self);
    }

    pub fn deinit(self: *UringScanner) void {
        for (&self.open_fds) |*fd| {
            if (fd.* >= 0) {
                _ = linux.close(fd.*);
                fd.* = -1;
            }
        }
        self.ring.deinit();
    }

    /// Asynchronously scans a batch of up to BATCH_SIZE files within a directory.
    pub fn scanAsyncBatch(
        self: *UringScanner,
        io: std.Io,
        gpa: Allocator,
        searcher: *const search.Searcher,
        dir_path: []const u8,
        files: []const vfs.QueuedFile,
        show_path: bool,
        mode: scan.Mode,
        binary: bool,
        config: scan.ScanConfig,
        out: *std.ArrayList(u8),
    ) !uring.UringBatchResult {
        var result = uring.UringBatchResult{};
        const count = @min(files.len, BATCH_SIZE);
        if (count == 0) return result;
        const context_mode = mode == .lines and (config.before_context > 0 or config.after_context > 0);

        // Ensure no lingering open fds on error or exit:
        defer {
            for (&self.open_fds) |*fd| {
                if (fd.* >= 0) {
                    _ = linux.close(fd.*);
                    fd.* = -1;
                }
            }
        }

        var submitted: u32 = 0;

        // 1. Open files and enqueue asynchronous reads into io_uring:
        var i: usize = 0;
        while (i < count) : (i += 1) {
            const file_task = files[i];
            const fname = file_task.name;
            const p_buf = &self.path_storage[i];
            const full_p: [:0]const u8 = kamikaze.formatPathBuf(p_buf, dir_path, fname) orelse {
                result.errs[i] = .NAMETOOLONG;
                continue;
            };
            self.path_slices[i] = full_p;

            const rc = linux.openat(linux.AT.FDCWD, full_p, .{
                .CLOEXEC = true,
                .NOFOLLOW = file_task.policy.expected_identity != null and !file_task.policy.follow_final_symlink,
            }, 0);
            const open_err = linux.errno(rc);
            if (open_err != .SUCCESS) {
                self.open_fds[i] = -1;
                result.errs[i] = open_err;
                continue;
            }
            const fd: i32 = @intCast(@as(isize, @bitCast(rc)));
            if (!vfs.openedIdentityMatches(fd, file_task.policy)) {
                _ = linux.close(fd);
                self.open_fds[i] = -1;
                // Same verdict as the synchronous path (scan.zig).
                result.errs[i] = .ACCES;
                continue;
            }
            self.open_fds[i] = fd;

            _ = self.ring.read(@intCast(i), fd, .{ .buffer = self.buffers[i][0..] }, 0) catch {
                _ = linux.close(fd);
                self.open_fds[i] = -1;
                result.errs[i] = .IO;
                continue;
            };
            submitted += 1;
        }

        if (submitted == 0) return result;

        // 2. Submit all batched reads to the kernel in ONE single syscall:
        _ = try self.ring.submit_and_wait(submitted);

        // 3. Process completions as they arrive:
        var completed_total: u32 = 0;
        while (completed_total < submitted) {
            var cqes: [BATCH_SIZE]linux.io_uring_cqe = undefined;
            const remaining = submitted - completed_total;
            const n_copied = try self.ring.copy_cqes(&cqes, remaining);
            if (n_copied == 0) break;
            completed_total += n_copied;

            var cqe_idx: usize = 0;
            while (cqe_idx < n_copied) : (cqe_idx += 1) {
                const slot_idx: usize = @intCast(cqes[cqe_idx].user_data);
                const fd = self.open_fds[slot_idx];
                if (fd >= 0) {
                    _ = linux.close(fd);
                    self.open_fds[slot_idx] = -1;
                }

                const path = self.path_slices[slot_idx];
                const bytes_read = cqes[cqe_idx].res;
                if (bytes_read < 0) {
                    result.errs[slot_idx] = @enumFromInt(@as(u16, @intCast(-bytes_read)));
                    continue;
                }
                const n: usize = @intCast(bytes_read);
                const before_len = out.items.len;

                result.files_scanned += 1;

                // If file was larger than BUFFER_SIZE, fallback to scanFile for remaining content:
                if (n == BUFFER_SIZE) {
                    // `scanFile` re-lee el fichero entero: sus `bytes` son el
                    // tamaño completo (0 si es binario o ilegible), así que se
                    // cuenta UNA vez. Antes se sumaba el primer trozo del
                    // anillo y se descartaba el resto: --stats mentía a la baja
                    // justo en frío, que es donde se usa el uring.
                    const fs = scan.scanFileVerified(io, gpa, searcher, path, files[slot_idx].policy, show_path, mode, binary, config, out, null, null);
                    result.errs[slot_idx] = fs.err;
                    if (context_mode and !config.json) scan.insertGroupSeparator(out, gpa, before_len);
                    result.bytes_scanned += fs.bytes;
                    const is_hit = if (mode == .files_without_match) !fs.matched else fs.matched;
                    if (is_hit) {
                        result.matched_files += 1;
                        result.matched_lines += fs.lines;
                        result.found = true;
                        if (mode == .quiet) return result;
                    }
                    continue;
                }

                // Normal file <= BUFFER_SIZE: scanned completely in the io_uring buffer!
                var fs = scan.FileScan{};
                if (n > 0) {
                    const data = self.buffers[slot_idx][0..n];
                    // Same rule as the synchronous path (scan.searchBytes);
                    // this copy used to ignore --null-data and --encoding.
                    const ts = scan.searchBytes(gpa, data, searcher, path, show_path, mode, binary, config, out) catch {
                        result.errs[slot_idx] = .NOMEM;
                        continue;
                    };
                    result.bytes_scanned += ts.searched;
                    fs.matched = ts.br.matched;
                    fs.lines = ts.br.lines;
                    fs.matches = ts.br.matches;
                    fs.binary = ts.binary;
                }
                const fdata = self.buffers[slot_idx][0..n];
                if (scan.finishFile(out, gpa, path, show_path, mode, fs, config, before_len, fdata, if (scan.bomFor(fdata, config) != null) .file_utf16 else .file, .path)) |e| {
                    fs.err = e;
                    result.errs[slot_idx] = e;
                }
                if (context_mode and !config.json) scan.insertGroupSeparator(out, gpa, before_len);

                const is_hit = if (mode == .files_without_match) !fs.matched else fs.matched;
                if (is_hit) {
                    result.matched_files += 1;
                    result.matched_lines += fs.lines;
                    result.found = true;
                    if (mode == .quiet) return result;
                }
            }
        }

        return result;
    }
};

test "io_uring isSupported check" {
    const sup = isSupported();
    try std.testing.expect(sup);
}

test "io_uring UringScanner lifecycle and batch read" {
    const gpa = std.testing.allocator;
    var scanner = try UringScanner.create(gpa, 32);
    defer scanner.destroy(gpa);

    const searcher = search.Searcher.init("test", .auto);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const root_meta = vfs.stat(std.testing.io, "src/root.zig", false) orelse return error.SkipZigTest;
    const main_meta = vfs.stat(std.testing.io, "src/main.zig", false) orelse return error.SkipZigTest;
    const files = [_]vfs.QueuedFile{
        .{ .name = "root.zig", .policy = .{ .expected_identity = root_meta.identity, .follow_final_symlink = false } },
        .{ .name = "main.zig", .policy = .{ .expected_identity = main_meta.identity, .follow_final_symlink = false } },
    };
    const res = try scanner.scanAsyncBatch(
        std.testing.io,
        gpa,
        &searcher,
        "src",
        &files,
        true,
        .lines,
        false,
        .{},
        &out,
    );
    try std.testing.expect(res.files_scanned >= 1);
    try std.testing.expect(res.bytes_scanned > 0);
}
