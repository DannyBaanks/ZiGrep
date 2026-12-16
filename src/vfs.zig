//! Platform filesystem adapter. Linux keeps the raw getdents64 fast path;
//! other hosts use Zig's native Io directory and metadata APIs.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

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

/// Stable Linux identity captured relative to an already-open directory.
/// Device plus inode is required: inode numbers alone can repeat across
/// mounts. Other platforms leave identities unavailable and keep using their
/// native filesystem APIs.
pub const FileIdentity = struct {
    device_major: u32,
    device_minor: u32,
    inode: u64,

    pub fn eql(a: FileIdentity, b: FileIdentity) bool {
        return a.device_major == b.device_major and
            a.device_minor == b.device_minor and
            a.inode == b.inode;
    }
};

/// How a queued pathname must resolve when it is eventually reopened.
/// Explicit operands may keep following their final symlink, but descendants
/// discovered during traversal never do. Both forms validate the opened
/// descriptor against the identity captured before the pathname was queued.
pub const OpenPolicy = struct {
    expected_identity: ?FileIdentity = null,
    follow_final_symlink: bool = true,
};

pub const QueuedFile = struct {
    name: [:0]const u8,
    policy: OpenPolicy,
    size: u64 = 0,
};

pub const Metadata = struct {
    kind: EntryKind,
    size: u64,
    identity: ?FileIdentity = null,
};

pub const Error = error{
    OpenFailed,
    ReadFailed,
};

fn mapOpenError(err: anyerror) std.os.linux.E {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => .ACCES,
        error.FileNotFound => .NOENT,
        error.NotDir => .NOTDIR,
        error.SystemResources => .NOMEM,
        else => .IO,
    };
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
        return openWithPolicy(io, path, .{});
    }

    pub fn openWithPolicy(io: std.Io, path: [:0]const u8, policy: OpenPolicy) Error!DirStream {
        var why: std.os.linux.E = .SUCCESS;
        return openWithPolicyWhy(io, path, policy, &why);
    }

    /// `openWithPolicy` that also says WHY the open failed (`why`, an errno),
    /// so the walkers can report `zgrep: DIR: ACCES` like the files do
    /// instead of skipping an unreadable directory without a word.
    pub fn openWithPolicyWhy(io: std.Io, path: [:0]const u8, policy: OpenPolicy, why: *std.os.linux.E) Error!DirStream {
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const rc = linux.openat(linux.AT.FDCWD, path, .{
                .DIRECTORY = true,
                .CLOEXEC = true,
                .NOFOLLOW = policy.expected_identity != null and !policy.follow_final_symlink,
            }, 0);
            const e = linux.errno(rc);
            if (e != .SUCCESS) {
                why.* = e;
                return error.OpenFailed;
            }
            const fd: i32 = @intCast(@as(isize, @bitCast(rc)));
            if (!openedIdentityMatches(fd, policy)) {
                _ = linux.close(fd);
                // Same verdict as a file whose identity changed (scan.zig).
                why.* = .ACCES;
                return error.OpenFailed;
            }
            return .{ .io = io, .state = .{ .linux = .{ .fd = fd } } };
        }

        // Identities are currently produced only by the Linux statx path, so
        // a non-null value here cannot be verified safely on another host.
        if (policy.expected_identity != null) {
            why.* = .ACCES;
            return error.OpenFailed;
        }

        var root_buffer: [5:0]u8 = undefined;
        const open_path = normalizedDriveRoot(path, &root_buffer) orelse path;
        const dir = std.Io.Dir.cwd().openDir(io, open_path, .{ .iterate = true }) catch |err| {
            why.* = mapOpenError(err);
            return error.OpenFailed;
        };
        return .{
            .io = io,
            .state = .{ .portable = .{
                .dir = dir,
                .iterator = std.Io.Dir.iterateAssumeFirstIteration(dir),
            } },
        };
    }

    /// Metadata for an entry resolved relative to this already-open
    /// directory. On Linux this avoids re-resolving the mutable parent path
    /// between enumeration and identity capture.
    pub fn statEntry(self: *DirStream, name: []const u8, follow_symlinks: bool) ?Metadata {
        switch (self.state) {
            .linux => |state| return statAtLinux(state.fd, name, follow_symlinks),
            .portable => |state| {
                const info = state.dir.statFile(self.io, name, .{ .follow_symlinks = follow_symlinks }) catch return null;
                return .{
                    .kind = switch (info.kind) {
                        .file => .file,
                        .directory => .directory,
                        .sym_link => .symlink,
                        else => .other,
                    },
                    .size = info.size,
                };
            },
        }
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

/// A retained directory handle used to keep traversal descriptor-relative.
/// Targets and descendants are opened through `openChild`, which refuses to
/// follow their final path component.
pub const AnchoredDir = struct {
    io: std.Io,
    dir: std.Io.Dir,
    closed: bool = false,

    /// Opens a user-selected traversal root. Descendants still use
    /// `openChild`, so they cannot escape this resolved directory handle.
    pub fn openFollow(io: std.Io, path: []const u8) Error!AnchoredDir {
        var root_buffer: [5:0]u8 = undefined;
        const open_path = normalizedDriveRoot(path, &root_buffer) orelse path;
        const dir = std.Io.Dir.cwd().openDir(io, open_path, .{
            .iterate = true,
        }) catch return error.OpenFailed;
        return .{ .io = io, .dir = dir };
    }

    pub fn close(self: *AnchoredDir) void {
        if (self.closed) return;
        self.dir.close(self.io);
        self.closed = true;
    }

    pub fn iterator(self: *const AnchoredDir) std.Io.Dir.Iterator {
        return std.Io.Dir.iterateAssumeFirstIteration(self.dir);
    }

    pub fn openChild(self: *const AnchoredDir, name: []const u8) Error!AnchoredDir {
        const dir = self.dir.openDir(self.io, name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch return error.OpenFailed;
        return .{ .io = self.io, .dir = dir };
    }

    pub fn deleteFile(self: *const AnchoredDir, name: []const u8) !void {
        try self.dir.deleteFile(self.io, name);
    }

    pub fn deleteDir(self: *const AnchoredDir, name: []const u8) !void {
        try self.dir.deleteDir(self.io, name);
    }

    pub fn statFile(self: *const AnchoredDir, name: []const u8) !std.Io.File.Stat {
        return self.dir.statFile(self.io, name, .{ .follow_symlinks = false });
    }
};

fn identityFromStatx(stx: *const std.os.linux.Statx) FileIdentity {
    return .{
        .device_major = stx.dev_major,
        .device_minor = stx.dev_minor,
        .inode = stx.ino,
    };
}

fn statAtLinux(dir_fd: i32, path: []const u8, follow_symlinks: bool) ?Metadata {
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
    if (linux.errno(linux.statx(dir_fd, path_z, flags, .{
        .TYPE = true,
        .SIZE = true,
        .INO = true,
    }, &stx)) != .SUCCESS) return null;
    const mode = stx.mode & linux.S.IFMT;
    return .{
        .kind = if (mode == linux.S.IFDIR) .directory else if (mode == linux.S.IFREG) .file else if (mode == linux.S.IFLNK) .symlink else .other,
        .size = stx.size,
        .identity = identityFromStatx(&stx),
    };
}

/// Verifies the object behind an opened Linux descriptor. `AT_EMPTY_PATH`
/// makes statx operate on the descriptor itself, leaving no pathname lookup
/// for an attacker to race after open.
pub fn openedIdentityMatches(fd: i32, policy: OpenPolicy) bool {
    const expected = policy.expected_identity orelse return true;
    if (builtin.os.tag != .linux) return false;

    const linux = std.os.linux;
    var stx: linux.Statx = undefined;
    const at_empty_path: u32 = 0x1000;
    if (linux.errno(linux.statx(fd, "", at_empty_path, .{ .INO = true }, &stx)) != .SUCCESS) return false;
    return expected.eql(identityFromStatx(&stx));
}

pub fn stat(io: std.Io, path: []const u8, follow_symlinks: bool) ?Metadata {
    if (builtin.os.tag == .linux) {
        return statAtLinux(std.os.linux.AT.FDCWD, path, follow_symlinks);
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

test "vfs: queued directory identity is enforced" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const metadata = stat(std.testing.io, "src", false) orelse return error.SkipZigTest;
    const identity = metadata.identity orelse return error.SkipZigTest;
    var verified = try DirStream.openWithPolicy(std.testing.io, "src", .{
        .expected_identity = identity,
        .follow_final_symlink = false,
    });
    verified.close();

    var wrong_identity = identity;
    wrong_identity.inode +%= 1;
    try std.testing.expectError(error.OpenFailed, DirStream.openWithPolicy(std.testing.io, "src", .{
        .expected_identity = wrong_identity,
        .follow_final_symlink = false,
    }));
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

test "vfs: Windows drive root is stattable and iterable" {
    if (builtin.os.tag != .windows) return;
    const metadata = stat(std.testing.io, "C:\\", true);
    try std.testing.expect(metadata != null);
    try std.testing.expectEqual(EntryKind.directory, metadata.?.kind);

    var stream = try DirStream.open(std.testing.io, "C:\\");
    defer stream.close();
}
