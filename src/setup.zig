//! setup.zig — `ziggrep --setup`: teach the AI coding agents on this machine
//! to search file contents with ziggrep.
//!
//!   ziggrep --setup            show what would change, ask [s/N], then apply
//!   ziggrep --setup --dry-run  only show
//!   ziggrep --setup --force    no question (scripts, or a model running it)
//!   ziggrep --setup --undo     remove exactly what --setup added
//!
//! What it writes:
//!   * the rule, once: ~/.config/ziggrep/agents.md (its text is built into the
//!     binary, so it works on any machine);
//!   * in each agent's global instruction file a block between
//!     `<!-- ziggrep:setup begin -->` and `<!-- ziggrep:setup end -->`:
//!     Claude Code gets an import of the rule (it resolves `@path`); Codex,
//!     agy/Gemini, OpenISy and opencode get the rule inline (Codex does NOT
//!     resolve `@path` imports: measured on 2026-11-11).
//! Only agents whose config directory exists are touched. Running it twice
//! changes nothing. Before an existing file is changed for the first time a
//! copy `<file>.bak-ziggrep` is kept (never overwritten, so it is always the
//! original). `--undo` removes the block and deletes a file only when the
//! block was all it contained.
//! Safety: a file that cannot be read (other than "does not exist"), that is
//! larger than `max_file_bytes`, whose markers are duplicated or unbalanced,
//! or that changed between the plan and the apply is left untouched and
//! reported as an error (exit 2). Writes are atomic: a temporary file in the
//! same directory is written, fsynced and renamed over the original, which
//! keeps its mode.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");

pub const Options = struct {
    dry_run: bool = false,
    force: bool = false,
    undo: bool = false,
    /// Command name the rule tells agents to run (`ziggrep`, `zigrep`...).
    cmd: []const u8 = "ziggrep",
    /// Warning to print first (e.g. invoked as gzip's name `zgrep`).
    cmd_note: ?[]const u8 = null,
    /// `--setup=claude,codex,...`: only these agent ids (null = every
    /// installed agent).
    only: ?[]const u8 = null,
};

pub const begin_marker = "<!-- ziggrep:setup begin -->";
pub const end_marker = "<!-- ziggrep:setup end -->";
const rule_rel = ".config/ziggrep/agents.md";

const Mode = enum { import, inline_rule };
const Agent = struct { id: []const u8, name: []const u8, dir: []const u8, file: []const u8, mode: Mode };

/// The agents --setup knows. `dir` (relative to HOME) must exist for the
/// agent to count as installed; `file` is its global instruction file.
const agents = [_]Agent{
    .{ .id = "claude", .name = "Claude Code", .dir = ".claude", .file = ".claude/CLAUDE.md", .mode = .import },
    .{ .id = "codex", .name = "Codex", .dir = ".codex", .file = ".codex/AGENTS.md", .mode = .inline_rule },
    .{ .id = "agy", .name = "agy / Gemini", .dir = ".gemini", .file = ".gemini/GEMINI.md", .mode = .inline_rule },
    .{ .id = "openisy", .name = "OpenISy", .dir = ".openisy/config", .file = ".openisy/config/AGENTS.md", .mode = .inline_rule },
    .{ .id = "opencode", .name = "opencode", .dir = ".config/opencode", .file = ".config/opencode/AGENTS.md", .mode = .inline_rule },
};

/// The rule an agent reads, for command name `cmd`.
pub fn ruleText(gpa: Allocator, cmd: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa,
        \\# Content search: use `{0s}`
        \\
        \\On this machine, search file contents with `{0s}` (ZiGrep, grep/rg-compatible) instead of `grep` or `rg`. This overrides any default advice to use `rg`.
        \\
        \\- **Always pass a path**, `.` for the current directory: `{0s} -n PATTERN .`. Without a path it reads standard input like grep, NOT the current directory like rg, and silently reports no matches.
        \\- Line numbers are off by default: add `-n`.
        \\- Patterns are extended regex like `rg` / `grep -E`: alternation is `a|b`, NOT `a\|b` (there `\|` is a literal pipe and silently matches nothing). Use `-G` for grep's basic syntax, `-F` for literal text.
        \\- Usual flags: `-F` literal, `-i` ignore case, `-w` whole word, `-l` file names only, `-c` count, `-C N` context, `-e P` (repeatable).
        \\- Globs work like `rg -g`: `--include='*.{{ts,tsx}}'`, `--include='src/**/*.zig'`, `--exclude='**/test/**'`.
        \\- `--json` gives structured events (path, line, column, byte offsets); `--max-columns N` windows very long lines.
        \\- Binary files are skipped silently; `--binary-files=binary` says which ones contain the pattern (never their bytes).
        \\- `.gitignore` (nested ones too, git semantics), `.ignore`, `.dataignore` and built-in noise (`.git`, `node_modules`, `target`, `*.min.js`, …) are skipped, like `rg`; add `--no-ignore` to search everything.
        \\- Do not call `zgrep` unless it is this tool: on Linux that name can be gzip's.
        \\- If `{0s}` is missing or fails, fall back to `rg` or `grep` and say so.
        \\
    , .{cmd});
}

/// Text between the markers, or null when there is no complete block.
pub fn blockOf(content: []const u8) ?[]const u8 {
    const b = std.mem.indexOf(u8, content, begin_marker) orelse return null;
    const after = b + begin_marker.len;
    const e = std.mem.indexOfPos(u8, content, after, end_marker) orelse return null;
    return std.mem.trim(u8, content[after..e], "\r\n");
}

/// `existing` with the block set to `body`: replaced in place when present,
/// appended (after a blank line) otherwise.
pub fn withBlock(gpa: Allocator, existing: []const u8, body: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (std.mem.indexOf(u8, existing, begin_marker)) |b| {
        if (std.mem.indexOfPos(u8, existing, b + begin_marker.len, end_marker)) |e| {
            try out.appendSlice(gpa, existing[0..b]);
            try appendBlock(&out, gpa, body);
            try out.appendSlice(gpa, existing[e + end_marker.len ..]);
            return out.toOwnedSlice(gpa);
        }
    }
    try out.appendSlice(gpa, existing);
    if (existing.len > 0) {
        if (existing[existing.len - 1] != '\n') try out.append(gpa, '\n');
        try out.append(gpa, '\n');
    }
    try appendBlock(&out, gpa, body);
    try out.append(gpa, '\n');
    return out.toOwnedSlice(gpa);
}

fn appendBlock(out: *std.ArrayList(u8), gpa: Allocator, body: []const u8) Allocator.Error!void {
    try out.appendSlice(gpa, begin_marker);
    try out.append(gpa, '\n');
    try out.appendSlice(gpa, std.mem.trim(u8, body, "\r\n"));
    try out.append(gpa, '\n');
    try out.appendSlice(gpa, end_marker);
}

/// `existing` without the block (and the blank line --setup put before it),
/// or null when there is no block.
pub fn withoutBlock(gpa: Allocator, existing: []const u8) Allocator.Error!?[]u8 {
    const b = std.mem.indexOf(u8, existing, begin_marker) orelse return null;
    const e = std.mem.indexOfPos(u8, existing, b + begin_marker.len, end_marker) orelse return null;
    var head = existing[0..b];
    var tail = existing[e + end_marker.len ..];
    if (std.mem.startsWith(u8, tail, "\n")) tail = tail[1..];
    if (std.mem.endsWith(u8, head, "\n\n")) head = head[0 .. head.len - 1];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, head);
    try out.appendSlice(gpa, tail);
    return try out.toOwnedSlice(gpa);
}

/// Where the markers stand in a file's content.
pub const Markers = enum { none, one_block };

/// `.none` (no marker at all), `.one_block` (exactly one begin before exactly
/// one end) or `error.UnbalancedMarkers` for anything else: a lone marker, a
/// duplicate, or end before begin. Editing such a file could append a second
/// block or, on undo, delete the user's text between stray markers, so
/// --setup refuses to touch it.
pub fn markersOf(content: []const u8) error{UnbalancedMarkers}!Markers {
    const nb = std.mem.count(u8, content, begin_marker);
    const ne = std.mem.count(u8, content, end_marker);
    if (nb == 0 and ne == 0) return .none;
    if (nb == 1 and ne == 1) {
        const b = std.mem.indexOf(u8, content, begin_marker).?;
        const e = std.mem.indexOf(u8, content, end_marker).?;
        if (b + begin_marker.len <= e) return .one_block;
    }
    return error.UnbalancedMarkers;
}

const Action = enum { create, add, update, already, remove, delete_file, absent, not_installed, skipped, refused };

fn actionText(a: Action) []const u8 {
    return switch (a) {
        .create => "se crea",
        .add => "se añade la regla (respaldo .bak-ziggrep)",
        .update => "se actualiza la regla",
        .already => "ya configurado",
        .remove => "se quita la regla (respaldo .bak-ziggrep)",
        .delete_file => "se borra (solo tenía la regla)",
        .absent => "no tenía la regla",
        .not_installed => "no instalado",
        .skipped => "omitido (no está en la lista)",
        .refused => "NO se toca (error)",
    };
}

const Planned = struct {
    agent: Agent,
    action: Action,
    path: []const u8,
    new_content: ?[]u8 = null,
    /// What the file held when the plan was made (null: it did not exist).
    /// The apply re-reads the file and refuses if it changed meanwhile.
    old: ?[]const u8 = null,
    /// Why the file is left untouched (`action == .refused`).
    reason: ?[]const u8 = null,
};

/// Instruction files larger than this are refused, never truncated.
pub const max_file_bytes: usize = 64 << 20;

pub const ReadError = std.Io.Dir.ReadFileAllocError || error{DanglingSymlink};

/// The whole content of `path`, or null ONLY when it does not exist. Every
/// other failure (permission denied, a directory, larger than
/// `max_file_bytes`, an I/O error...) is returned: taking it for "absent"
/// would plan a `.create` that replaces the user's file with the block alone.
fn readExisting(io: std.Io, arena: Allocator, path: []const u8) ReadError!?[]u8 {
    const cwd = std.Io.Dir.cwd();
    return cwd.readFileAlloc(io, path, arena, .limited(max_file_bytes)) catch |e| switch (e) {
        error.FileNotFound => {
            // A symlink to a missing target: writing would replace the link.
            if (cwd.statFile(io, path, .{ .follow_symlinks = false })) |_| return error.DanglingSymlink else |_| {}
            return null;
        },
        else => return e,
    };
}

fn readErrorText(arena: Allocator, e: ReadError) []const u8 {
    return switch (e) {
        error.StreamTooLong => std.fmt.allocPrint(arena, "no se pudo leer: ocupa más de {d} MiB", .{max_file_bytes >> 20}) catch "no se pudo leer: demasiado grande",
        error.DanglingSymlink => "es un enlace simbólico roto",
        else => std.fmt.allocPrint(arena, "no se pudo leer ({s})", .{@errorName(e)}) catch "no se pudo leer",
    };
}

/// What --setup (or --setup --undo) would do with one installed, selected
/// agent's instruction file. Reads only; never writes.
fn planFile(io: std.Io, arena: Allocator, ag: Agent, path: []const u8, body: []const u8, undo: bool) Allocator.Error!Planned {
    var p: Planned = .{ .agent = ag, .action = .already, .path = path };
    const current = readExisting(io, arena, path) catch |e| {
        p.action = .refused;
        p.reason = readErrorText(arena, e);
        return p;
    };
    p.old = current;
    const c = current orelse {
        if (undo) {
            p.action = .absent;
        } else {
            p.action = .create;
            p.new_content = try withBlock(arena, "", body);
        }
        return p;
    };
    const markers = markersOf(c) catch {
        p.action = .refused;
        p.reason = "marcadores " ++ begin_marker ++ " / " ++ end_marker ++ " duplicados o desparejados; arréglalo a mano";
        return p;
    };
    if (undo) {
        if (markers == .none) {
            p.action = .absent;
            return p;
        }
        const rest = (try withoutBlock(arena, c)).?;
        const empty = std.mem.trim(u8, rest, " \t\r\n").len == 0;
        p.action = if (empty) .delete_file else .remove;
        p.new_content = rest;
        return p;
    }
    if (markers == .one_block) {
        if (std.mem.eql(u8, blockOf(c).?, std.mem.trim(u8, body, "\r\n"))) {
            p.action = .already;
        } else {
            p.action = .update;
            p.new_content = try withBlock(arena, c, body);
        }
    } else {
        p.action = .add;
        p.new_content = try withBlock(arena, c, body);
    }
    return p;
}

fn sameContent(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// `perms` without the file-type bits, for fchmod.
fn modeOnly(perms: std.Io.File.Permissions) std.Io.File.Permissions {
    if (comptime @hasDecl(std.Io.File.Permissions, "toMode")) return .fromMode(perms.toMode() & 0o7777);
    return perms;
}

/// Writes `data` to `path` atomically: a temporary file in the same
/// directory is written and fsynced, then renamed into place, so a crash or
/// a full disk never leaves a truncated file. `replace` false fails with
/// PathAlreadyExists when something is already there (never overwrites).
/// `perms` (the original file's) is applied exactly, umask aside.
fn putFile(io: std.Io, path: []const u8, data: []const u8, replace: bool, perms: ?std.Io.File.Permissions) !void {
    var af = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .make_path = true,
        .replace = replace,
        .permissions = perms orelse .default_file,
    });
    defer af.deinit(io);
    if (perms) |m| try af.file.setPermissions(io, m);
    try af.file.writeStreamingAll(io, data);
    try af.file.sync(io);
    if (replace) try af.replace(io) else try af.link(io);
}

/// Writes `data` over the file at `path` (if `existed`) or creates it,
/// atomically. An existing file keeps its mode; if it is a symlink, its
/// target is what gets replaced (the link stays).
fn writeAtomic(io: std.Io, arena: Allocator, path: []const u8, data: []const u8, existed: bool) !void {
    if (!existed) return putFile(io, path, data, false, null);
    const cwd = std.Io.Dir.cwd();
    const target = try cwd.realPathFileAlloc(io, path, arena);
    const st = try cwd.statFile(io, target, .{});
    try putFile(io, target, data, true, modeOnly(st.permissions));
}

/// Carries out one planned change. The file must still hold what the plan
/// was made from; an existing file is backed up (once, never overwritten)
/// before it is modified or deleted.
fn applyFile(io: std.Io, arena: Allocator, p: Planned) !void {
    const now = try readExisting(io, arena, p.path);
    if (!sameContent(now, p.old)) return error.ChangedSincePlan;
    if (now) |orig| {
        const bak = try std.fmt.allocPrint(arena, "{s}.bak-ziggrep", .{p.path});
        const st = try std.Io.Dir.cwd().statFile(io, p.path, .{});
        putFile(io, bak, orig, false, modeOnly(st.permissions)) catch |e| switch (e) {
            error.PathAlreadyExists => {}, // the first backup is the original: keep it
            else => return e,
        };
    }
    if (p.action == .delete_file) return std.Io.Dir.cwd().deleteFile(io, p.path);
    try writeAtomic(io, arena, p.path, p.new_content.?, now != null);
}

fn applyErrorText(arena: Allocator, e: anyerror) []const u8 {
    return switch (e) {
        error.ChangedSincePlan => "cambió desde que se mostró el plan",
        error.StreamTooLong => readErrorText(arena, error.StreamTooLong),
        error.DanglingSymlink => readErrorText(arena, error.DanglingSymlink),
        else => @errorName(e),
    };
}

fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn say(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = platform.writeStdout(io, text);
}

fn prompt(io: std.Io, question: []const u8) bool {
    _ = platform.writeStdout(io, question);
    var buf: [64]u8 = undefined;
    var n: usize = 0;
    const stdin = std.Io.File.stdin();
    while (n < buf.len) {
        var one: [1]u8 = undefined;
        const got = stdin.readStreaming(io, &.{one[0..]}) catch break;
        if (got == 0 or one[0] == '\n') break;
        buf[n] = one[0];
        n += 1;
    }
    const t = std.mem.trim(u8, buf[0..n], " \r\t");
    return std.ascii.eqlIgnoreCase(t, "s") or std.ascii.eqlIgnoreCase(t, "si") or
        std.ascii.eqlIgnoreCase(t, "sí") or std.ascii.eqlIgnoreCase(t, "y") or std.ascii.eqlIgnoreCase(t, "yes");
}

/// Is agent `id` selected by `--setup=LIST` (comma-separated; "gemini" is
/// accepted for agy)?
pub fn selected(only: ?[]const u8, id: []const u8) bool {
    const list = only orelse return true;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |raw| {
        const want = std.mem.trim(u8, raw, " ");
        if (std.ascii.eqlIgnoreCase(want, id)) return true;
        if (std.mem.eql(u8, id, "agy") and std.ascii.eqlIgnoreCase(want, "gemini")) return true;
        if (std.mem.eql(u8, id, "claude") and std.ascii.eqlIgnoreCase(want, "claude-code")) return true;
    }
    return false;
}

/// The ids `--setup=LIST` accepts, for the usage error.
pub fn unknownId(only: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, only, ',');
    outer: while (it.next()) |raw| {
        const want = std.mem.trim(u8, raw, " ");
        if (want.len == 0) continue;
        for (agents) |ag| if (selected(want, ag.id)) continue :outer;
        return want;
    }
    return null;
}

/// Returns the process exit code: 0 done (or nothing to do), 1 declined, 2 error.
pub fn run(io: std.Io, gpa: Allocator, home: []const u8, opts: Options) u8 {
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    if (opts.cmd_note) |note| say(io, "aviso: {s}\n\n", .{note});

    const rule = ruleText(arena, opts.cmd) catch return 2;
    const rule_path = std.fs.path.join(arena, &.{ home, rule_rel }) catch return 2;
    const rule_now = readExisting(io, arena, rule_path) catch |e| blk: {
        if (opts.undo) break :blk null; // --undo never touches the rule
        say(io, "error: {s}: {s}; no se cambió nada\n", .{ rule_path, readErrorText(arena, e) });
        return 2;
    };
    const import_body = std.fmt.allocPrint(arena, "@~/{s}", .{rule_rel}) catch return 2;

    var plan: std.ArrayList(Planned) = .empty;
    for (agents) |ag| {
        const dir = std.fs.path.join(arena, &.{ home, ag.dir }) catch return 2;
        const path = std.fs.path.join(arena, &.{ home, ag.file }) catch return 2;
        if (!exists(io, dir)) {
            plan.append(arena, .{ .agent = ag, .action = .not_installed, .path = path }) catch return 2;
            continue;
        }
        if (!selected(opts.only, ag.id)) {
            plan.append(arena, .{ .agent = ag, .action = .skipped, .path = path }) catch return 2;
            continue;
        }
        const body: []const u8 = if (ag.mode == .import) import_body else rule;
        const p = planFile(io, arena, ag, path, body, opts.undo) catch return 2;
        plan.append(arena, p) catch return 2;
    }

    const rule_action: Action = if (opts.undo)
        .already
    else if (rule_now == null) .create else if (std.mem.eql(u8, rule_now.?, rule)) .already else .update;

    // --- what will happen ----------------------------------------------------
    say(io, "{s} los agentes de IA de esta máquina (comando: {s})\n\n", .{ if (opts.undo) "Quitar ZiGrep de" else "Configurar ZiGrep en", opts.cmd });
    var changes: usize = 0;
    var refused: usize = 0;
    for (plan.items) |p| {
        const shown = if (std.mem.startsWith(u8, p.path, home)) p.path[home.len..] else p.path;
        say(io, "  {s:<14} ~{s:<30} {s}\n", .{ p.agent.name, shown, actionText(p.action) });
        switch (p.action) {
            .create, .add, .update, .remove, .delete_file => changes += 1,
            .refused => {
                refused += 1;
                say(io, "  {s:<14}   error: {s}\n", .{ "", p.reason orelse "?" });
            },
            else => {},
        }
    }
    if (!opts.undo) {
        say(io, "  {s:<14} ~/{s:<29} {s}\n", .{ "regla", rule_rel, actionText(rule_action) });
        if (rule_action != .already) changes += 1;
    }
    say(io, "\n", .{});
    // A refused file is an error (exit 2) even when nothing else changes.
    const final: u8 = if (refused > 0) 2 else 0;
    if (changes == 0) {
        say(io, "Nada que cambiar.\n", .{});
        return final;
    }
    if (opts.dry_run) {
        say(io, "--dry-run: no se cambió nada.\n", .{});
        return final;
    }
    if (!opts.force and !prompt(io, "¿Aplicar estos cambios? [s/N] ")) {
        say(io, "No se cambió nada.\n", .{});
        return 1;
    }

    // --- apply -----------------------------------------------------------------
    var failed = refused > 0;
    if (!opts.undo and rule_action != .already) {
        writeAtomic(io, arena, rule_path, rule, rule_now != null) catch |e| {
            say(io, "error: {s}: {s}\n", .{ rule_path, @errorName(e) });
            failed = true;
        };
    }
    for (plan.items) |p| {
        switch (p.action) {
            .create, .add, .update, .remove, .delete_file => {},
            else => continue,
        }
        applyFile(io, arena, p) catch |e| {
            say(io, "error: {s}: {s}; no se toca\n", .{ p.path, applyErrorText(arena, e) });
            failed = true;
        };
    }
    if (failed) {
        say(io, "Hubo errores: los archivos señalados no se tocaron.\n", .{});
        return 2;
    }
    say(io, "Listo. {s}\n", .{if (opts.undo) "Para volver a configurarlo: ziggrep --setup" else "Los agentes nuevos ya lo leen; las sesiones abiertas, al reiniciarse. Deshacer: ziggrep --setup --undo"});
    return 0;
}

// ---------------------------------------------------------------------------

test "setup: withBlock appends once and replaces in place" {
    const gpa = std.testing.allocator;
    const a = try withBlock(gpa, "", "RULE v1");
    defer gpa.free(a);
    try std.testing.expectEqualStrings(begin_marker ++ "\nRULE v1\n" ++ end_marker ++ "\n", a);
    try std.testing.expectEqualStrings("RULE v1", blockOf(a).?);

    const b = try withBlock(gpa, "@/x/RTK.md\n", "RULE v1");
    defer gpa.free(b);
    try std.testing.expectEqualStrings("@/x/RTK.md\n\n" ++ begin_marker ++ "\nRULE v1\n" ++ end_marker ++ "\n", b);

    // Replacing keeps everything around the block byte for byte.
    const c = try withBlock(gpa, b, "RULE v2");
    defer gpa.free(c);
    try std.testing.expectEqualStrings("@/x/RTK.md\n\n" ++ begin_marker ++ "\nRULE v2\n" ++ end_marker ++ "\n", c);

    // No trailing newline in the original.
    const d = try withBlock(gpa, "user text", "R");
    defer gpa.free(d);
    try std.testing.expectEqualStrings("user text\n\n" ++ begin_marker ++ "\nR\n" ++ end_marker ++ "\n", d);
}

test "setup: withoutBlock restores the original exactly" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "@/x/RTK.md\n", "user text", "", "a\n\nb\n" }) |orig| {
        const with = try withBlock(gpa, orig, "RULE");
        defer gpa.free(with);
        const back = (try withoutBlock(gpa, with)).?;
        defer gpa.free(back);
        const want = if (orig.len > 0 and orig[orig.len - 1] != '\n') try std.fmt.allocPrint(gpa, "{s}\n", .{orig}) else try gpa.dupe(u8, orig);
        defer gpa.free(want);
        try std.testing.expectEqualStrings(want, back);
    }
    try std.testing.expect((try withoutBlock(gpa, "no block here\n")) == null);
}

test "setup: --setup=LIST selection" {
    try std.testing.expect(selected(null, "codex"));
    try std.testing.expect(selected("claude,codex", "codex"));
    try std.testing.expect(!selected("claude,codex", "opencode"));
    try std.testing.expect(selected("gemini", "agy"));
    try std.testing.expect(selected(" Claude , agy", "claude"));
    try std.testing.expect(unknownId("claude,codex,agy,openisy") == null);
    try std.testing.expectEqualStrings("cursor", unknownId("claude,cursor").?);
}

test "setup: the rule names the command and keeps rg glob braces" {
    const gpa = std.testing.allocator;
    const r = try ruleText(gpa, "zigrep");
    defer gpa.free(r);
    try std.testing.expect(std.mem.indexOf(u8, r, "`zigrep -n PATTERN .`") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "'*.{ts,tsx}'") != null);
    try std.testing.expect(std.mem.indexOf(u8, r, "alternation is `a|b`, NOT `a\\|b`") != null);
}

const test_agent: Agent = .{ .id = "t", .name = "Test", .dir = ".", .file = "AGENTS.md", .mode = .inline_rule };

fn testPath(a: Allocator, tmp: *const std.testing.TmpDir, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], name });
}

test "setup: a file over 1 MiB keeps its content, gets the block and a backup; undo removes only the block" {
    const io = std.testing.io;
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // ~1.3 MB of user text, like the ~/.claude/CLAUDE.md that was lost.
    const big = try a.alloc(u8, 1_300_000);
    for (big, 0..) |*c, i| c.* = if (i % 80 == 79) '\n' else 'a' + @as(u8, @intCast(i % 26));
    big[big.len - 1] = '\n';
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = big });
    const has_mode = comptime @hasDecl(std.Io.File.Permissions, "toMode");
    if (has_mode) try tmp.dir.setFilePermissions(io, "AGENTS.md", .fromMode(0o600), .{});
    const path = try testPath(a, &tmp, "AGENTS.md");

    const p = try planFile(io, a, test_agent, path, "RULE", false);
    try std.testing.expectEqual(Action.add, p.action);
    try applyFile(io, a, p);

    const after = try tmp.dir.readFileAlloc(io, "AGENTS.md", a, .unlimited);
    try std.testing.expect(std.mem.startsWith(u8, after, big));
    try std.testing.expectEqualStrings("RULE", blockOf(after).?);
    const bak = try tmp.dir.readFileAlloc(io, "AGENTS.md.bak-ziggrep", a, .unlimited);
    try std.testing.expectEqualSlices(u8, big, bak);
    if (has_mode) {
        const st = try tmp.dir.statFile(io, "AGENTS.md", .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), st.permissions.toMode() & 0o7777);
    }

    // Running again changes nothing.
    try std.testing.expectEqual(Action.already, (try planFile(io, a, test_agent, path, "RULE", false)).action);

    // Undo gives back the original byte for byte, and keeps the first backup.
    const u = try planFile(io, a, test_agent, path, "RULE", true);
    try std.testing.expectEqual(Action.remove, u.action);
    try applyFile(io, a, u);
    const restored = try tmp.dir.readFileAlloc(io, "AGENTS.md", a, .unlimited);
    try std.testing.expectEqualSlices(u8, big, restored);
    const bak2 = try tmp.dir.readFileAlloc(io, "AGENTS.md.bak-ziggrep", a, .unlimited);
    try std.testing.expectEqualSlices(u8, big, bak2);
}

test "setup: a read error other than FileNotFound never plans .create" {
    const io = std.testing.io;
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A directory where the file should be: opening/reading it fails.
    try tmp.dir.createDir(io, "AGENTS.md", .default_dir);
    const path = try testPath(a, &tmp, "AGENTS.md");
    for ([_]bool{ false, true }) |undo| {
        const p = try planFile(io, a, test_agent, path, "RULE", undo);
        try std.testing.expectEqual(Action.refused, p.action);
        try std.testing.expect(p.new_content == null and p.reason != null);
    }

    // A symlink to a missing target is not "absent" either.
    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, "missing-target", "LINK.md", .{});
        const lp = try testPath(a, &tmp, "LINK.md");
        try std.testing.expectEqual(Action.refused, (try planFile(io, a, test_agent, lp, "RULE", false)).action);
    }

    // Really absent: created, and the apply never clobbers a file that
    // appeared after the plan.
    const np = try testPath(a, &tmp, "NEW.md");
    const c = try planFile(io, a, test_agent, np, "RULE", false);
    try std.testing.expectEqual(Action.create, c.action);
    try tmp.dir.writeFile(io, .{ .sub_path = "NEW.md", .data = "user text\n" });
    try std.testing.expectError(error.ChangedSincePlan, applyFile(io, a, c));
    try std.testing.expectEqualStrings("user text\n", try tmp.dir.readFileAlloc(io, "NEW.md", a, .unlimited));
}

test "setup: duplicated or unbalanced markers are refused, file untouched" {
    const io = std.testing.io;
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "AGENTS.md");

    const bad = [_][]const u8{
        "user\n" ++ begin_marker ++ "\nRULE\n",
        "user\n" ++ end_marker ++ "\nmore user text\n",
        end_marker ++ "\nuser text\n" ++ begin_marker ++ "\nRULE\n",
        begin_marker ++ "\nA\n" ++ end_marker ++ "\nuser\n" ++ begin_marker ++ "\nB\n" ++ end_marker ++ "\n",
        begin_marker ++ "\n" ++ begin_marker ++ "\nRULE\n" ++ end_marker ++ "\n",
    };
    for (bad) |content| {
        try std.testing.expectError(error.UnbalancedMarkers, markersOf(content));
        try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = content });
        for ([_]bool{ false, true }) |undo| {
            const p = try planFile(io, a, test_agent, path, "RULE", undo);
            try std.testing.expectEqual(Action.refused, p.action);
            try std.testing.expect(p.new_content == null);
        }
        try std.testing.expectEqualStrings(content, try tmp.dir.readFileAlloc(io, "AGENTS.md", a, .unlimited));
    }
    try std.testing.expectEqual(Markers.none, try markersOf("plain text\n"));
    try std.testing.expectEqual(Markers.one_block, try markersOf("x\n" ++ begin_marker ++ "\nR\n" ++ end_marker ++ "\n"));
}

test "setup: a file changed after the plan is left untouched" {
    const io = std.testing.io;
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testPath(a, &tmp, "AGENTS.md");

    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "v1\n" });
    const p = try planFile(io, a, test_agent, path, "RULE", false);
    try std.testing.expectEqual(Action.add, p.action);
    try tmp.dir.writeFile(io, .{ .sub_path = "AGENTS.md", .data = "v2, edited meanwhile\n" });
    try std.testing.expectError(error.ChangedSincePlan, applyFile(io, a, p));
    try std.testing.expectEqualStrings("v2, edited meanwhile\n", try tmp.dir.readFileAlloc(io, "AGENTS.md", a, .unlimited));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "AGENTS.md.bak-ziggrep", .{}));
}
