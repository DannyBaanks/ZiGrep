//! Platform filesystem adapter. Linux keeps the raw getdents64 fast path;
//! other hosts use Zig's native Io directory and metadata APIs.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const EntryKind = enum {
    file,
    directory,
    symlink,
    unknown,
    other,
};

pub const Entry = struct {
    name: []const u8,
    kind: EntryKind,
};

pub const Metadata = struct {
    kind: EntryKind,
    size: u64,
};

pub const Error = error{
    OpenFailed,
    ReadFailed,
};

/// Directory operands held open for the lifetime of a recursive scan.
///
/// Linux workers reopen queued path strings long after enumeration.  Keeping
/// the operand directory open turns it into the authority for those later
/// opens: every descendant is resolved from this fd, one component at a time,
/// and no component may be a symlink.  Opening the operand itself still
/// follows a symlink, preserving the established behaviour for an explicitly
/// requested symlink to a directory.
pub const RootSet = struct {
    const Root = struct {
        path: []const u8,
        fd: i32,
    };

    pub const OpenResult = union(enum) {
        fd: i32,
        err: linux.E,
    };

    gpa: Allocator,
    roots: std.ArrayList(Root) = .empty,

    pub const InitError = Allocator.Error || error{OpenFailed};

    pub fn init(io: std.Io, gpa: Allocator, paths: []const [:0]const u8) InitError!RootSet {
        var self = RootSet{ .gpa = gpa };
        errdefer self.deinit();

        if (builtin.os.tag != .linux) return self;
        for (paths) |path| {
            const metadata = stat(io, path, true) orelse continue;
            if (metadata.kind != .directory) continue;

            const rc = linux.openat(linux.AT.FDCWD, path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
            if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
            const fd: i32 = @intCast(@as(isize, @bitCast(rc)));
            self.roots.append(gpa, .{ .path = path, .fd = fd }) catch |err| {
                _ = linux.close(fd);
                return err;
            };
        }
        return self;
    }

    pub fn deinit(self: *RootSet) void {
        if (builtin.os.tag == .linux) {
            for (self.roots.items) |root| _ = linux.close(root.fd);
        }
        self.roots.deinit(self.gpa);
    }

    /// Returns null only when `path` is not below a recursive directory
    /// operand.  A matched path always returns fd/error, so a failed secure
    /// open can never fall back to following the original pathname.
    pub fn openFile(self: *const RootSet, path: [:0]const u8) ?OpenResult {
        if (builtin.os.tag != .linux) return null;
        const match = self.match(path) orelse return null;
        return openBeneath(match.fd, match.relative, false);
    }

    pub fn containsDirectory(self: *const RootSet, path: []const u8) bool {
        if (builtin.os.tag != .linux) return true;
        for (self.roots.items) |root| {
            if (std.mem.eql(u8, normalizedRoot(root.path), normalizedRoot(path))) return true;
        }
        return false;
    }

    const Match = struct {
        fd: i32,
        relative: []const u8,
        root_len: usize,
    };

    fn match(self: *const RootSet, path: []const u8) ?Match {
        var best: ?Match = null;
        for (self.roots.items) |root| {
            const relative = relativeToRoot(root.path, path) orelse continue;
            const root_len = normalizedRoot(root.path).len;
            if (best == null or root_len > best.?.root_len) {
                best = .{ .fd = root.fd, .relative = relative, .root_len = root_len };
            }
        }
        return best;
    }
};

fn normalizedRoot(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') end -= 1;
    return path[0..end];
}

fn relativeToRoot(root_path: []const u8, path: []const u8) ?[]const u8 {
    const root = normalizedRoot(root_path);
    if (std.mem.eql(u8, root, ".")) {
        if ((path.len > 0 and path[0] == '/') or std.mem.eql(u8, path, "..") or std.mem.startsWith(u8, path, "../")) return null;
        return path;
    }
    if (std.mem.eql(u8, root, "/")) {
        if (path.len == 0 or path[0] != '/') return null;
        return if (path.len == 1) "." else path[1..];
    }
    if (std.mem.eql(u8, root, path)) return ".";
    if (path.len <= root.len or !std.mem.startsWith(u8, path, root) or path[root.len] != '/') return null;
    return path[root.len + 1 ..];
}

fn nextComponent(path: []const u8, cursor: *usize) ?[]const u8 {
    while (cursor.* < path.len) {
        while (cursor.* < path.len and path[cursor.*] == '/') cursor.* += 1;
        if (cursor.* == path.len) return null;
        const start = cursor.*;
        while (cursor.* < path.len and path[cursor.*] != '/') cursor.* += 1;
        const component = path[start..cursor.*];
        if (std.mem.eql(u8, component, ".")) continue;
        return component;
    }
    return null;
}

fn openBeneath(root_fd: i32, relative: []const u8, final_directory: bool) RootSet.OpenResult {
    var cursor: usize = 0;
    var current_fd = root_fd;
    var current_owned = false;
    var saw_component = false;

    while (nextComponent(relative, &cursor)) |component| {
        saw_component = true;
        if (std.mem.eql(u8, component, "..")) {
            if (current_owned) _ = linux.close(current_fd);
            return .{ .err = .ACCES };
        }

        var lookahead = cursor;
        const is_last = nextComponent(relative, &lookahead) == null;
        if (component.len >= linux.PATH_MAX) {
            if (current_owned) _ = linux.close(current_fd);
            return .{ .err = .NAMETOOLONG };
        }
        var component_buf: [linux.PATH_MAX]u8 = undefined;
        @memcpy(component_buf[0..component.len], component);
        component_buf[component.len] = 0;
        const component_z = component_buf[0..component.len :0];
        const must_be_dir = !is_last or final_directory;
        const rc = if (must_be_dir)
            linux.openat(current_fd, component_z, .{ .DIRECTORY = true, .CLOEXEC = true, .NOFOLLOW = true }, 0)
        else
            linux.openat(current_fd, component_z, .{ .CLOEXEC = true, .NOFOLLOW = true }, 0);
        const open_err = linux.errno(rc);
        if (open_err != .SUCCESS) {
            if (current_owned) _ = linux.close(current_fd);
            return .{ .err = open_err };
        }
        const next_fd: i32 = @intCast(@as(isize, @bitCast(rc)));
        if (current_owned) _ = linux.close(current_fd);
        current_fd = next_fd;
        current_owned = true;
    }

    if (!saw_component) {
        const rc = linux.openat(root_fd, ".", .{ .DIRECTORY = final_directory, .CLOEXEC = true, .NOFOLLOW = true }, 0);
        const open_err = linux.errno(rc);
        if (open_err != .SUCCESS) return .{ .err = open_err };
        return .{ .fd = @intCast(@as(isize, @bitCast(rc))) };
    }
    return .{ .fd = current_fd };
}

fn normalizedDriveRoot(path: []const u8, buffer: *[5:0]u8) ?[:0]const u8 {
    if (builtin.os.tag != .windows or path.len != 3 or path[1] != ':' or (path[2] != '\\' and path[2] != '/')) {
        return null;
    }
    @memcpy(buffer[0..3], path[0..3]);
    buffer[3] = '.';
    buffer[4] = 0;
    return buffer[0..4 :0];
}

pub fn statFile(
    io: std.Io,
    path: []const u8,
    options: std.Io.Dir.StatFileOptions,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    var root_buffer: [5:0]u8 = undefined;
    if (normalizedDriveRoot(path, &root_buffer)) |normalized| {
        return std.Io.Dir.cwd().statFile(io, normalized, options);
    }
    return std.Io.Dir.cwd().statFile(io, path, options);
}

const LinuxState = struct {
    fd: i32,
    buffer: [32 * 1024]u8 = undefined,
    bytes_read: usize = 0,
    offset: usize = 0,
};

const PortableState = struct {
    dir: std.Io.Dir,
    iterator: std.Io.Dir.Iterator,
};

pub const DirStream = struct {
    io: std.Io,
    state: union(enum) {
        linux: LinuxState,
        portable: PortableState,
    },

    pub fn open(io: std.Io, path: [:0]const u8) Error!DirStream {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const rc = linux.openat(linux.AT.FDCWD, path, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
            if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
            const fd: i32 = @intCast(@as(isize, @bitCast(rc)));
            return .{ .io = io, .state = .{ .linux = .{ .fd = fd } } };
        }

        var root_buffer: [5:0]u8 = undefined;
        const open_path = normalizedDriveRoot(path, &root_buffer) orelse path;
        const dir = std.Io.Dir.cwd().openDir(io, open_path, .{ .iterate = true }) catch return error.OpenFailed;
        return .{
            .io = io,
            .state = .{ .portable = .{
                .dir = dir,
                .iterator = std.Io.Dir.iterateAssumeFirstIteration(dir),
            } },
        };
    }

    pub fn close(self: *DirStream) void {
        switch (self.state) {
            .linux => |state| _ = std.os.linux.close(state.fd),
            .portable => |state| state.dir.close(self.io),
        }
    }

    pub fn next(self: *DirStream) Error!?Entry {
        switch (self.state) {
            .linux => |*state| {
                const linux = std.os.linux;
                while (true) {
                    if (state.offset >= state.bytes_read) {
                        const n = linux.getdents64(state.fd, &state.buffer, state.buffer.len);
                        const err = linux.errno(n);
                        if (err == .INTR) continue;
                        if (err != .SUCCESS) return error.ReadFailed;
                        if (n == 0) return null;
                        state.bytes_read = @intCast(n);
                        state.offset = 0;
                    }

                    const ent: *align(1) const linux.dirent64 = @ptrCast(&state.buffer[state.offset]);
                    const reclen: usize = ent.reclen;
                    if (reclen == 0 or state.offset + reclen > state.bytes_read) return error.ReadFailed;
                    const name: [*:0]const u8 = @ptrCast(&state.buffer[state.offset + @offsetOf(linux.dirent64, "name")]);
                    state.offset += reclen;
                    const slice = std.mem.sliceTo(name, 0);
                    if (slice.len == 0 or std.mem.eql(u8, slice, ".") or std.mem.eql(u8, slice, "..")) continue;
                    return .{ .name = slice, .kind = switch (ent.type) {
                        linux.DT.REG => .file,
                        linux.DT.DIR => .directory,
                        linux.DT.LNK => .symlink,
                        linux.DT.UNKNOWN => .unknown,
                        else => .other,
                    } };
                }
            },
            .portable => |*state| {
                const maybe_entry = state.iterator.next(self.io) catch return error.ReadFailed;
                const entry = maybe_entry orelse return null;
                return .{ .name = entry.name, .kind = switch (entry.kind) {
                    .file => .file,
                    .directory => .directory,
                    .sym_link => .symlink,
                    else => .other,
                } };
            },
        }
    }
};

pub fn stat(io: std.Io, path: []const u8, follow_symlinks: bool) ?Metadata {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        // NUL-terminate on the stack: page_allocator.dupeZ cost an mmap and a
        // munmap per call. Paths too long for the buffer fall back to it.
        var buf: [linux.PATH_MAX]u8 = undefined;
        var heap_z: ?[:0]u8 = null;
        defer if (heap_z) |h| std.heap.page_allocator.free(h);
        const path_z: [:0]const u8 = if (path.len < buf.len) blk: {
            @memcpy(buf[0..path.len], path);
            buf[path.len] = 0;
            break :blk buf[0..path.len :0];
        } else blk: {
            heap_z = std.heap.page_allocator.dupeZ(u8, path) catch return null;
            break :blk heap_z.?;
        };
        var stx: linux.Statx = undefined;
        const flags: u32 = if (follow_symlinks) 0 else @intCast(linux.AT.SYMLINK_NOFOLLOW);
        // SIZE is requested because `.size` below reads it: with TYPE alone
        // the kernel is not obliged to fill it (it happens to, on Linux).
        if (linux.errno(linux.statx(linux.AT.FDCWD, path_z, flags, .{ .TYPE = true, .SIZE = true }, &stx)) != .SUCCESS) return null;
        const mode = stx.mode & linux.S.IFMT;
        return .{
            .kind = if (mode == linux.S.IFDIR) .directory else if (mode == linux.S.IFREG) .file else if (mode == linux.S.IFLNK) .symlink else .other,
            .size = stx.size,
        };
    }

    const info = statFile(io, path, .{ .follow_symlinks = follow_symlinks }) catch return null;
    return .{
        .kind = switch (info.kind) {
            .file => .file,
            .directory => .directory,
            .sym_link => .symlink,
            else => .other,
        },
        .size = info.size,
    };
}

pub fn joinPathSentinel(gpa: Allocator, dir: []const u8, name: []const u8) Allocator.Error![:0]const u8 {
    if (dir.len == 0 or std.mem.eql(u8, dir, ".")) return gpa.dupeZ(u8, name);

    const drive_relative = builtin.os.tag == .windows and dir.len == 2 and dir[1] == ':';
    const separator: []const u8 = if (drive_relative or dir[dir.len - 1] == '/' or dir[dir.len - 1] == '\\')
        ""
    else
        std.fs.path.sep_str;
    return std.fmt.allocPrintSentinel(gpa, "{s}{s}{s}", .{ dir, separator, name }, 0);
}

test "vfs: open and read current directory" {
    var stream = try DirStream.open(std.testing.io, ".");
    defer stream.close();

    var found_src = false;
    var count: usize = 0;
    while (try stream.next()) |entry| {
        count += 1;
        if (std.mem.eql(u8, entry.name, "src")) {
            found_src = true;
            try std.testing.expectEqual(EntryKind.directory, entry.kind);
        }
    }
    try std.testing.expect(found_src);
    try std.testing.expect(count > 0);
}

test "vfs: native path joining" {
    const joined = try joinPathSentinel(std.testing.allocator, "a", "file.txt");
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings(if (builtin.os.tag == .windows) "a\\file.txt" else "a/file.txt", joined);
    if (builtin.os.tag == .windows) {
        const drive_relative = try joinPathSentinel(std.testing.allocator, "C:", "file.txt");
        defer std.testing.allocator.free(drive_relative);
        try std.testing.expectEqualStrings("C:file.txt", drive_relative);
    }
}

test "vfs: anchored path matching stays below root" {
    try std.testing.expectEqualStrings("child/file.txt", relativeToRoot("/tmp/root", "/tmp/root/child/file.txt").?);
    try std.testing.expect(relativeToRoot("/tmp/root", "/tmp/root-sibling/file.txt") == null);
    try std.testing.expect(relativeToRoot(".", "../outside.txt") == null);
}

test "vfs: anchored open accepts regular descendants and rejects parent traversal" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "inside.txt", .data = "inside" });

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrintZ(&root_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    var roots = try RootSet.init(std.testing.io, std.testing.allocator, &.{root});
    defer roots.deinit();

    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const file = try std.fmt.bufPrintZ(&file_buf, "{s}/inside.txt", .{root});
    const opened = roots.openFile(file).?;
    switch (opened) {
        .fd => |fd| _ = linux.close(fd),
        .err => try std.testing.expect(false),
    }

    const escaped = openBeneath(roots.roots.items[0].fd, "../outside.txt", false);
    switch (escaped) {
        .fd => |fd| {
            _ = linux.close(fd);
            try std.testing.expect(false);
        },
        .err => |err| try std.testing.expectEqual(linux.E.ACCES, err),
    }
}

test "vfs: Windows drive root is stattable and iterable" {
    if (builtin.os.tag != .windows) return;
    const metadata = stat(std.testing.io, "C:\\", true);
    try std.testing.expect(metadata != null);
    try std.testing.expectEqual(EntryKind.directory, metadata.?.kind);

    var stream = try DirStream.open(std.testing.io, "C:\\");
    defer stream.close();
}
