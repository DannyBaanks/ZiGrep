//! Small platform adapters for clocks, waits, and stdout. Linux retains direct
//! syscalls; other targets use Zig's native Io implementation.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

/// Maximum path length used by the zero-allocation stack path buffers.
/// Windows accepts longer paths; the callers fall back to the heap when
/// the stack buffer does not fit.
pub const path_max: usize = 4096;

pub fn nowNs(io: std.Io) u64 {
    if (builtin.os.tag == .linux) {
        var ts: linux.timespec = undefined;
        if (linux.clock_gettime(.MONOTONIC, &ts) != 0 or ts.sec < 0 or ts.nsec < 0) return 0;
        return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
    }

    const ns = std.Io.Clock.now(.awake, io).nanoseconds;
    return if (ns <= 0) 0 else @intCast(ns);
}

pub fn sleepBrief(io: std.Io) void {
    if (builtin.os.tag == .linux) {
        const ts = linux.timespec{ .sec = 0, .nsec = 50_000 };
        _ = linux.nanosleep(&ts, null);
    } else {
        std.Io.sleep(io, .fromNanoseconds(50_000), .awake) catch return;
    }
}

/// Optional interposer for everything zgrep writes to stdout. `null` (the
/// default) is the plain write below. The batch / budget layer (M3,
/// `batch.zig`) installs one to tag, count and truncate JSONL events; it
/// writes through `writeStdoutRaw`.
pub const StdoutSink = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, bytes: []const u8) bool,
};
pub var stdout_sink: ?StdoutSink = null;

/// A prefix written once, right before the FIRST bytes that reach stdout, and
/// never if nothing does (zgrep/1c's stream header: an empty search must stay
/// an empty stdout, like every grep). Writers are already serialized (the
/// swarm under its out mutex, the ordered path on one thread), so the swap
/// is enough to keep the prefix first.
pub var stdout_prefix: []const u8 = "";
pub var stdout_prefix_pending: std.atomic.Value(bool) = .init(false);

const hex = "0123456789ABCDEF";

fn appendHexEscape(out: *std.ArrayList(u8), gpa: std.mem.Allocator, byte: u8) std.mem.Allocator.Error!void {
    try out.appendSlice(gpa, &.{ '\\', 'x', hex[byte >> 4], hex[byte & 0x0f] });
}

/// Appends an untrusted text field without allowing it to issue terminal
/// commands or forge another output record. Printable bytes and valid UTF-8
/// are preserved. C0, DEL, C1, and UTF-8-encoded C1 controls become visible
/// `\xNN` byte escapes. Trusted separators and colour sequences are appended
/// by callers, outside this boundary.
pub fn appendTerminalSafe(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    bytes: []const u8,
    raw_output: bool,
) std.mem.Allocator.Error!void {
    if (raw_output) {
        try out.appendSlice(gpa, bytes);
        return;
    }

    var run_start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const byte = bytes[i];

        // Skip complete, valid UTF-8 sequences so continuation bytes in
        // ordinary Unicode text are not mistaken for raw C1 bytes. U+0080
        // through U+009F are the one valid-UTF-8 exception: terminals may
        // still interpret them as controls, so expose both source bytes.
        if (byte >= 0x80) {
            const len: usize = if (byte >= 0xc2 and byte <= 0xdf)
                2
            else if (byte >= 0xe0 and byte <= 0xef)
                3
            else if (byte >= 0xf0 and byte <= 0xf4)
                4
            else
                0;
            if (len > 0 and i + len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + len])) {
                if (byte == 0xc2 and bytes[i + 1] >= 0x80 and bytes[i + 1] <= 0x9f) {
                    try out.appendSlice(gpa, bytes[run_start..i]);
                    try appendHexEscape(out, gpa, byte);
                    try appendHexEscape(out, gpa, bytes[i + 1]);
                    i += 2;
                    run_start = i;
                } else {
                    i += len;
                }
                continue;
            }
        }

        if (byte <= 0x1f or (byte >= 0x7f and byte <= 0x9f)) {
            try out.appendSlice(gpa, bytes[run_start..i]);
            try appendHexEscape(out, gpa, byte);
            i += 1;
            run_start = i;
            continue;
        }
        i += 1;
    }
    try out.appendSlice(gpa, bytes[run_start..]);
}

/// Writes one diagnostic atomically while applying the same terminal boundary
/// to its untrusted field as normal text output. Allocation failure reports a
/// trusted fallback instead of either suppressing the error or using raw data.
pub fn writeStderrField(
    gpa: std.mem.Allocator,
    prefix: []const u8,
    field: []const u8,
    suffix: []const u8,
    raw_output: bool,
) void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    line.appendSlice(gpa, prefix) catch {
        writeStderrLine("zgrep: diagnostic unavailable: out of memory\n");
        return;
    };
    appendTerminalSafe(&line, gpa, field, raw_output) catch {
        writeStderrLine("zgrep: diagnostic unavailable: out of memory\n");
        return;
    };
    line.appendSlice(gpa, suffix) catch {
        writeStderrLine("zgrep: diagnostic unavailable: out of memory\n");
        return;
    };
    writeStderrLine(line.items);
}

test "terminal-safe fields escape controls and preserve Unicode" {
    const gpa = std.testing.allocator;
    const input = "plain\x00\x09\x1b]52;c;secret\x07\x0d\x08\x7f\x9b\xc2\x9b\xc4\x80";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    try appendTerminalSafe(&out, gpa, input, false);
    try std.testing.expectEqualStrings(
        "plain\\x00\\x09\\x1B]52;c;secret\\x07\\x0D\\x08\\x7F\\x9B\\xC2\\x9B\xc4\x80",
        out.items,
    );

    out.clearRetainingCapacity();
    try appendTerminalSafe(&out, gpa, input, true);
    try std.testing.expectEqualStrings(input, out.items);
}

pub fn writeStdout(io: std.Io, bytes: []const u8) bool {
    if (bytes.len > 0 and stdout_prefix_pending.swap(false, .acq_rel)) {
        if (!writeStdoutInner(io, stdout_prefix)) return false;
    }
    return writeStdoutInner(io, bytes);
}

fn writeStdoutInner(io: std.Io, bytes: []const u8) bool {
    if (stdout_sink) |sk| return sk.write(sk.ctx, bytes);
    return writeStdoutRaw(io, bytes);
}

/// One whole diagnostic line to stderr in ONE write: up to PIPE_BUF bytes a
/// write is atomic, so lines from several scan threads never interleave, and
/// there is no global lock (`std.debug.print` takes one and writes each
/// format piece separately; measured 2026-11-12 with 299 `--binary-files=note`
/// lines: 16.5 ms with it, 15.2 ms with this, 15.3 ms without notices).
pub fn writeStderrLine(bytes: []const u8) void {
    if (builtin.os.tag == .linux) {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const result = linux.write(linux.STDERR_FILENO, bytes.ptr + offset, bytes.len - offset);
            const err = linux.errno(result);
            if (err == .INTR) continue;
            if (err != .SUCCESS or result == 0) return;
            offset += result;
        }
        return;
    }
    std.debug.print("{s}", .{bytes});
}

pub fn writeStdoutRaw(io: std.Io, bytes: []const u8) bool {
    if (builtin.os.tag == .linux) {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const result = linux.write(linux.STDOUT_FILENO, bytes.ptr + offset, bytes.len - offset);
            const err = linux.errno(result);
            if (err == .INTR) continue;
            if (err != .SUCCESS or result == 0) return false;
            offset += result;
        }
        return true;
    }

    std.Io.File.stdout().writeStreamingAll(io, bytes) catch return false;
    return true;
}
