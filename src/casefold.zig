//! Unicode default simple case folding. Keep byte offsets into the original
//! subject, even when two equivalent scalars have different UTF-8 lengths.
const std = @import("std");
const data = @import("unicode_data.zig");

fn lookup(ranges: []const data.Range, cp: u21) u21 {
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const first, const last, const stride, const delta = ranges[mid];
        if (cp < first) {
            hi = mid;
        } else if (cp > last) {
            lo = mid + 1;
        } else {
            if ((cp - first) % stride != 0) break;
            return @intCast(@as(i32, cp) + delta);
        }
    }
    return cp;
}

pub fn fold(cp: u21) u21 {
    if (cp < 128) return std.ascii.toLower(@intCast(cp));
    return lookup(&data.fold, cp);
}

/// Invalid bytes are independent sentinels outside the Unicode range.
pub fn read(bytes: []const u8, pos: *usize) u21 {
    const start = pos.*;
    const b = bytes[start];
    pos.* += 1;
    if (b < 128) return b;
    const invalid = 0x110000 + @as(u21, b);
    const n = std.unicode.utf8ByteSequenceLength(b) catch return invalid;
    if (n > bytes.len - start) return invalid;
    const cp = std.unicode.utf8Decode(bytes[start..][0..n]) catch return invalid;
    pos.* = start + n;
    return cp;
}

pub fn hasUpper(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const cp = read(text, &i);
        if (if (cp < 128) std.ascii.isUpper(@intCast(cp)) else lookup(&data.upper, cp) != cp) return true;
    }
    return false;
}

/// Return all scalars in this equivalence class, at pattern compile time.
pub fn equivalents(cp: u21, buf: *[4]u21) []const u21 {
    const target = fold(cp);
    buf[0] = target;
    var len: usize = 1;
    for (data.fold) |range| {
        const first, const last, const stride, const delta = range;
        const src = @as(i32, target) - delta;
        if (src >= first and src <= last and @mod(src - first, stride) == 0) {
            buf[len] = @intCast(src);
            len += 1;
        }
    }
    return buf[0..len];
}

pub fn needsWide(b: u8) bool {
    // The only ASCII classes with non-ASCII members are K (K) and S (ſ).
    return b >= 128 or std.ascii.toLower(b) == 'k' or std.ascii.toLower(b) == 's';
}

/// Knuth-Morris-Pratt over folded scalars. No allocation per subject.
pub const Literal = struct {
    points: []const u21,
    prefix: []const usize,
    ascii: bool,

    pub fn init(gpa: std.mem.Allocator, text: []const u8) !?Literal {
        for (text) |b| {
            if (needsWide(b)) break;
        } else return null;
        const count = std.unicode.utf8CountCodepoints(text) catch return null;
        const points = try gpa.alloc(u21, count);
        const prefix = try gpa.alloc(usize, count);
        var pos: usize = 0;
        var k: usize = 0;
        for (points, 0..) |*p, i| {
            p.* = fold(read(text, &pos));
            while (k > 0 and p.* != points[k]) k = prefix[k - 1];
            if (i > 0 and p.* == points[k]) k += 1;
            prefix[i] = k;
        }
        return .{ .points = points, .prefix = prefix, .ascii = count == text.len };
    }

    pub const Span = struct { start: usize, end: usize };

    pub fn find(self: Literal, hay: []const u8, from: usize, word: bool, stop_nul: bool) ?Span {
        var pos = from;
        var start = from;
        var k: usize = 0;
        while (pos < hay.len) {
            if (stop_nul and hay[pos] == 0) return .{ .start = pos, .end = pos };
            const before = pos;
            const cp = fold(read(hay, &pos));
            while (k > 0 and cp != self.points[k]) self.fallback(hay, &start, &k);
            if (k == 0) start = before;
            if (cp == self.points[k]) k += 1;
            if (k == self.points.len) {
                if (!word or ((start == 0 or !isWord(hay[start - 1])) and
                    (pos == hay.len or !isWord(hay[pos])))) return .{ .start = start, .end = pos };
                self.fallback(hay, &start, &k);
            }
        }
        return null;
    }

    // Slide the start cursor by the discarded prefix. Both cursors only
    // move forward, even for long, overlapping matches rejected by -w.
    fn fallback(self: Literal, hay: []const u8, start: *usize, k: *usize) void {
        const keep = self.prefix[k.* - 1];
        for (0..k.* - keep) |_| _ = read(hay, start);
        k.* = keep;
    }

    fn isWord(b: u8) bool {
        return std.ascii.isAlphanumeric(b) or b == '_';
    }
};
