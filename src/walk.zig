//! Directory walk. The VFS adapter retains the Linux getdents64 fast path and
//! supplies native directory iteration on Windows.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const filter = @import("filter.zig");
const vfs = @import("vfs.zig");
const FilterEngine = filter.FilterEngine;
const nav = @import("nav.zig");
const NavPlan = nav.NavPlan;

pub const walk_max_depth = 512;

pub const Error = error{
    OutOfMemory,
    OpenFailed,
    ReadFailed,
    TooDeep,
};

pub const Item = struct {
    path: [:0]const u8,
    kind: vfs.EntryKind,
    policy: vfs.OpenPolicy,
};

const SiblingOrder = struct {
    name_start: usize,
    reverse: bool,

    fn lessThan(self: @This(), a: Item, b: Item) bool {
        const order = std.mem.order(u8, a.path[self.name_start..], b.path[self.name_start..]);
        return if (self.reverse) order == .gt else order == .lt;
    }
};

fn childNameStart(dir: []const u8) usize {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return 0;
    if (builtin.os.tag == .windows and dir.len == 2 and dir[1] == ':') return dir.len;
    if (dir[dir.len - 1] == '/' or dir[dir.len - 1] == '\\') return dir.len;
    return dir.len + std.fs.path.sep_str.len;
}

/// Appends every regular file reachable from `roots` to `out`.
/// If `filter_engine` is provided, noisy directories (.git, node_modules, etc.)
/// and ignored files are pruned during directory enumeration.
/// If `nav_plan` is provided, Befunge 2D vector instructions (^, v, >, <, ^v, v^)
/// control depth scanning, trampoline skips, and sibling ordering.
pub fn walk(
    io: std.Io,
    gpa: Allocator,
    roots: []const [:0]const u8,
    out: *std.ArrayList([:0]const u8),
    open_policies: ?*std.ArrayList(vfs.OpenPolicy),
    filter_engine: ?*const FilterEngine,
    nav_plan: ?NavPlan,
    max_depth: usize,
    max_filesize: usize,
) Error!void {
    for (roots) |root| {
        const ign = if (filter_engine) |fe| fe.rootNode(root) else null;
        try walkOne(io, gpa, root, root, null, out, open_policies, 0, filter_engine, ign, nav_plan, max_depth, max_filesize);
    }
}

fn appendFile(
    gpa: Allocator,
    out: *std.ArrayList([:0]const u8),
    open_policies: ?*std.ArrayList(vfs.OpenPolicy),
    path: [:0]const u8,
    policy: vfs.OpenPolicy,
) Error!void {
    try out.append(gpa, path);
    if (open_policies) |policies| {
        policies.append(gpa, policy) catch |err| {
            _ = out.pop();
            return err;
        };
    }
}

fn walkOne(
    io: std.Io,
    gpa: Allocator,
    root: []const u8,
    dir: [:0]const u8,
    queued_policy: ?vfs.OpenPolicy,
    out: *std.ArrayList([:0]const u8),
    open_policies: ?*std.ArrayList(vfs.OpenPolicy),
    depth: usize,
    filter_engine: ?*const FilterEngine,
    parent_ign: ?*const filter.IgnoreNode,
    nav_plan: ?NavPlan,
    max_depth: usize,
    max_filesize: usize,
) Error!void {
    if (depth > walk_max_depth) return error.TooDeep;

    const policy = queued_policy orelse blk: {
        const metadata = vfs.stat(io, dir, true) orelse return error.OpenFailed;
        const root_policy: vfs.OpenPolicy = .{
            .expected_identity = metadata.identity,
            .follow_final_symlink = true,
        };
        if (metadata.kind == .file) {
            try appendFile(gpa, out, open_policies, dir, root_policy);
            return;
        }
        if (metadata.kind != .directory) return;
        break :blk root_policy;
    };

    var stream = try vfs.DirStream.openWithPolicy(io, dir, policy);
    defer stream.close();

    // A root's chain already holds its own ignore files.
    const ign = if (depth == 0) parent_ign else if (filter_engine) |fe| fe.enterDir(io, parent_ign, dir) else null;

    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(gpa);
    var present: FilterEngine.IgnoreFiles = .none;

    const scan_files = if (nav_plan) |np| np.shouldScanFiles(depth) else true;
    const recurse_subdirs = if (nav_plan) |np| np.shouldRecurseSubdirs(depth) else true;

    while (true) {
        const maybe_entry = stream.next() catch return error.ReadFailed;
        const entry = maybe_entry orelse break;
        // Capture type, size and identity relative to the directory descriptor
        // that produced this name. Re-resolving `dir/name` here would recreate
        // the parent-path race the queued identity is intended to close.
        const child_meta = stream.statEntry(entry.name, false) orelse continue;
        const kind = child_meta.kind;
        const child_policy: vfs.OpenPolicy = .{
            .expected_identity = child_meta.identity,
            .follow_final_symlink = false,
        };

        if (kind == .directory) {
            if (!recurse_subdirs) continue;
            if (filter_engine) |fe| {
                if (fe.isDirExcludedFrom(ign, dir, entry.name, &.{root})) continue;
            }
        } else if (kind == .file) {
            present.note(entry.name);
            if (!scan_files) continue;
            if (filter_engine) |fe| {
                if (fe.isFileExcludedFrom(ign, dir, entry.name, &.{root})) continue;
            }
            if (max_filesize > 0 and child_meta.size > max_filesize) continue;
        } else {
            continue;
        }

        const child = try vfs.joinPathSentinel(gpa, dir, entry.name);
        try items.append(gpa, .{ .path = child, .kind = kind, .policy = child_policy });
    }

    if (filter_engine) |fe| {
        if (fe.shouldPruneMarkedDir(present, depth)) {
            for (items.items) |it| gpa.free(it.path);
            return;
        }
    }

    // Every child path shares this prefix. Comparing only the basename keeps
    // pdq from rescanning the directory path for each comparison.
    const sibling_order = SiblingOrder{
        .name_start = childNameStart(dir),
        .reverse = nav_plan != null and nav_plan.?.reverse_siblings,
    };
    std.sort.pdq(Item, items.items, sibling_order, SiblingOrder.lessThan);

    for (items.items) |item| {
        if (item.kind == .directory) {
            // rg's --max-depth counts from the root, so depth 0 is the root
            // itself: `--max-depth 1` never descends into a subdirectory.
            if (max_depth != 0 and depth + 1 >= max_depth) {
                gpa.free(item.path);
                continue;
            }
            defer gpa.free(item.path);
            try walkOne(io, gpa, root, item.path, item.policy, out, open_policies, depth + 1, filter_engine, ign, nav_plan, max_depth, max_filesize);
        } else {
            try appendFile(gpa, out, open_policies, item.path, item.policy);
        }
    }
}

test "childPath: no doubled separator and root handled" {
    const gpa = std.testing.allocator;
    {
        const p = try vfs.joinPathSentinel(gpa, "a/b", "c.txt");
        defer gpa.free(p);
        try std.testing.expectEqualStrings(if (@import("builtin").os.tag == .windows) "a/b\\c.txt" else "a/b/c.txt", p);
    }
    {
        const p = try vfs.joinPathSentinel(gpa, "a/b/", "c.txt");
        defer gpa.free(p);
        try std.testing.expectEqualStrings("a/b/c.txt", p);
    }
    {
        const p = try vfs.joinPathSentinel(gpa, "/", "etc");
        defer gpa.free(p);
        try std.testing.expectEqualStrings("/etc", p);
    }
}

test "walk: sibling order compares lexical names and reverses them" {
    const prefix = "/a/long/shared/directory/";
    const a: Item = .{ .path = prefix ++ "a", .kind = .file, .policy = .{} };
    const aa: Item = .{ .path = prefix ++ "aa", .kind = .file, .policy = .{} };
    const order = SiblingOrder{ .name_start = prefix.len, .reverse = false };
    const reverse = SiblingOrder{ .name_start = prefix.len, .reverse = true };
    try std.testing.expect(SiblingOrder.lessThan(order, a, aa));
    try std.testing.expect(!SiblingOrder.lessThan(order, aa, a));
    try std.testing.expect(SiblingOrder.lessThan(reverse, aa, a));
    try std.testing.expect(!SiblingOrder.lessThan(reverse, a, aa));
}

test "walk: child-name offset follows VFS path joins" {
    try std.testing.expectEqual(@as(usize, 0), childNameStart(""));
    try std.testing.expectEqual(@as(usize, 0), childNameStart("."));
    try std.testing.expectEqual("parent/".len, childNameStart("parent/"));
    try std.testing.expectEqual("parent".len + std.fs.path.sep_str.len, childNameStart("parent"));
    const drive_relative_start = if (builtin.os.tag == .windows)
        "C:".len
    else
        "C:".len + std.fs.path.sep_str.len;
    try std.testing.expectEqual(drive_relative_start, childNameStart("C:"));
}

test "walk: sorting is lexical and max depth stops at the requested directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "a", .default_dir);
    try tmp.dir.createDir(io, "a/deep", .default_dir);
    try tmp.dir.createDir(io, "z", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root.txt", .data = "needle\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/child.txt", .data = "needle\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/deep/grandchild.txt", .data = "needle\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "z/child.txt", .data = "needle\n" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrintZ(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    const sep = std.fs.path.sep_str;
    const root_file = sep ++ "root.txt";
    const first = sep ++ "a" ++ sep ++ "child.txt";
    const nested = sep ++ "a" ++ sep ++ "deep" ++ sep ++ "grandchild.txt";
    const last = sep ++ "z" ++ sep ++ "child.txt";
    try expectWalkSuffixes(gpa, root, 1, &.{root_file});
    try expectWalkSuffixes(gpa, root, 2, &.{ first, root_file, last });
    try expectWalkSuffixes(gpa, root, 0, &.{ first, nested, root_file, last });
}

fn expectWalkSuffixes(
    gpa: Allocator,
    root: [:0]const u8,
    max_depth: usize,
    suffixes: []const []const u8,
) !void {
    var found: std.ArrayList([:0]const u8) = .empty;
    defer {
        for (found.items) |path| gpa.free(path);
        found.deinit(gpa);
    }
    try walk(std.testing.io, gpa, &.{root}, &found, null, null, null, max_depth, 0);
    try std.testing.expectEqual(suffixes.len, found.items.len);
    for (suffixes, found.items) |suffix, path| {
        try std.testing.expect(std.mem.startsWith(u8, path, root));
        try std.testing.expectEqualStrings(suffix, path[root.len..]);
    }
}
