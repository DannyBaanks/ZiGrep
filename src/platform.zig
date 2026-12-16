//! Small platform adapters for clocks, waits, and stdout. Linux retains direct
//! syscalls; other targets use Zig's native Io implementation.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

/// Maximum path length used by the zero-allocation stack path buffers.
/// Windows accepts longer paths; the callers fall back to the heap when
/// the stack buffer does not fit.
pub const path_max: usize = 4096;

const hex = "0123456789abcdef";

fn appendByteEscape(out: *std.ArrayList(u8), gpa: Allocator, byte: u8) Allocator.Error!void {
    try out.appendSlice(gpa, &.{ '\\', 'x', hex[byte >> 4], hex[byte & 0x0f] });
}

fn appendUnicodeControlEscape(out: *std.ArrayList(u8), gpa: Allocator, codepoint: u8) Allocator.Error!void {
    try out.appendSlice(gpa, &.{ '\\', 'u', '0', '0', hex[codepoint >> 4], hex[codepoint & 0x0f] });
}

fn validUtf8SequenceLen(bytes: []const u8) usize {
    const len: usize = if (bytes[0] >= 0xc2 and bytes[0] <= 0xdf)
        2
    else if (bytes[0] >= 0xe0 and bytes[0] <= 0xef)
        3
    else if (bytes[0] >= 0xf0 and bytes[0] <= 0xf4)
        4
    else
        return 0;
    if (bytes.len < len or !std.unicode.utf8ValidateSlice(bytes[0..len])) return 0;
    return len;
}

/// Appends lower-trust terminal text without allowing it to issue terminal
/// commands or forge records. Printable ASCII and valid non-control UTF-8 stay
/// byte-for-byte intact. C0, DEL, C1, and malformed raw C1 bytes become visible
/// ASCII escapes. `raw_output` is the explicit byte-preserving opt-in.
pub fn appendTerminalText(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    bytes: []const u8,
    raw_output: bool,
) Allocator.Error!void {
    if (raw_output) {
        try out.appendSlice(gpa, bytes);
        return;
    }

    var i: usize = 0;
    var copy_from: usize = 0;
    while (i < bytes.len) {
        const byte = bytes[i];
        if (byte >= 0x80) {
            const len = validUtf8SequenceLen(bytes[i..]);
            if (len > 0) {
                // U+0080..U+009F are the C1 controls in valid UTF-8. Preserve
                // every other valid sequence, including continuation bytes
                // in this numeric range, as one indivisible codepoint.
                if (len == 2 and byte == 0xc2 and bytes[i + 1] <= 0x9f) {
                    if (i > copy_from) try out.appendSlice(gpa, bytes[copy_from..i]);
                    try appendUnicodeControlEscape(out, gpa, bytes[i + 1]);
                    i += len;
                    copy_from = i;
                    continue;
                }
                i += len;
                continue;
            }
            if (byte <= 0x9f) {
                if (i > copy_from) try out.appendSlice(gpa, bytes[copy_from..i]);
                try appendByteEscape(out, gpa, byte);
                i += 1;
                copy_from = i;
                continue;
            }
            i += 1;
            continue;
        }

        if ((byte < 0x20 and byte != '\t') or byte == 0x7f) {
            if (i > copy_from) try out.appendSlice(gpa, bytes[copy_from..i]);
            try appendByteEscape(out, gpa, byte);
            i += 1;
            copy_from = i;
            continue;
        }
        i += 1;
    }
    if (copy_from < bytes.len) try out.appendSlice(gpa, bytes[copy_from..]);
}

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

/// Why the last failed stdout write failed (an errno, `.SUCCESS` while no
/// write has failed). The swarm reads it right after a `false` from
/// `writeStdout` to tell a closed pipe (`| head`: stop quietly) from a real
/// error (`> /dev/full`: report it, exit 2).
pub var stdout_errno: std.atomic.Value(u16) = .init(0);

/// The errno of the last failed stdout write (`.IO` when the failure had no
/// errno, e.g. an interposed sink that ran out of memory).
pub fn lastStdoutError() linux.E {
    const raw = stdout_errno.load(.acquire);
    return if (raw == 0) .IO else @enumFromInt(raw);
}

fn noteStdoutError(e: linux.E) void {
    stdout_errno.store(@intFromEnum(e), .release);
}

pub fn writeStdoutRaw(io: std.Io, bytes: []const u8) bool {
    if (builtin.os.tag == .linux) {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const result = linux.write(linux.STDOUT_FILENO, bytes.ptr + offset, bytes.len - offset);
            const err = linux.errno(result);
            if (err == .INTR) continue;
            if (err != .SUCCESS or result == 0) {
                noteStdoutError(if (err != .SUCCESS) err else .IO);
                return false;
            }
            offset += result;
        }
        return true;
    }

    std.Io.File.stdout().writeStreamingAll(io, bytes) catch |err| {
        const any_err: anyerror = err;
        noteStdoutError(if (any_err == error.BrokenPipe) .PIPE else .IO);
        return false;
    };
    return true;
}

pub fn stdoutIsTty(io: std.Io) bool {
    return std.Io.File.stdout().isTty(io) catch false;
}

pub fn stderrIsTty(io: std.Io) bool {
    return std.Io.File.stderr().isTty(io) catch false;
}

test "terminal text escapes controls and preserves printable UTF-8 and tabs" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    try appendTerminalText(&out, std.testing.allocator, "ok\t\x1b]52;payload\x07\r\x08 ñ€\x80\xc2\x85", false);
    try std.testing.expectEqualStrings("ok\t\\x1b]52;payload\\x07\\x0d\\x08 ñ€\\x80\\u0085", out.items);
}

test "raw terminal text preserves every byte" {
    const input = "line\x1b\r\x80\xc2\x85";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    try appendTerminalText(&out, std.testing.allocator, input, true);
    try std.testing.expectEqualStrings(input, out.items);
}
