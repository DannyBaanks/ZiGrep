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

// Every two-byte UTF-8 scalar fits in a 1,920-entry table. Deriving it
// from the generated ranges keeps a single source of Unicode mappings.
const two_byte_fold = blk: {
    @setEvalBranchQuota(100_000);
    var table: [0x800 - 0x80]u16 = undefined;
    for (&table, 0x80..) |*value, cp| value.* = @intCast(lookup(&data.fold, @intCast(cp)));
    break :blk table;
};

pub fn fold(cp: u21) u21 {
    if (cp < 128) return std.ascii.toLower(@intCast(cp));
    if (cp < 0x800) return two_byte_fold[cp - 0x80];
    return lookup(&data.fold, cp);
}

test "fold matches the Unicode ranges across both UTF-8 width boundaries" {
    for (0..0x801) |i| {
        const cp: u21 = @intCast(i);
        try std.testing.expectEqual(lookup(&data.fold, cp), fold(cp));
    }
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
            // A non-ASCII first point cannot match any byte in an ASCII run.
            // Skip such runs in vectors while KMP has no partial match.
            if (k == 0 and self.points[0] >= 128 and hay[pos] < 0x80) {
                pos = nextNonAsciiOrNul(hay, pos, stop_nul) orelse return null;
                start = pos;
                if (stop_nul and hay[pos] == 0) return .{ .start = pos, .end = pos };
            }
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

    fn nextNonAsciiOrNul(hay: []const u8, from: usize, stop_nul: bool) ?usize {
        const width = 16;
        const Vector = @Vector(width, u8);
        const high_bits: Vector = @splat(0x80);
        const zeroes: Vector = @splat(0);
        var pos = from;
        while (hay.len - pos >= width) : (pos += width) {
            const block: Vector = hay[pos..][0..width].*;
            var matches = block >= high_bits;
            if (stop_nul) matches |= block == zeroes;
            if (@reduce(.Or, matches)) return pos + std.simd.firstTrue(matches).?;
        }
        while (pos < hay.len) : (pos += 1) {
            if (hay[pos] >= 0x80 or (stop_nul and hay[pos] == 0)) return pos;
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

fn referenceFind(lit: Literal, hay: []const u8, from: usize, word: bool, stop_nul: bool) ?Literal.Span {
    var candidate = from;
    while (candidate < hay.len) : (candidate += 1) {
        if (stop_nul and hay[candidate] == 0) return .{ .start = candidate, .end = candidate };
        var pos = candidate;
        var i: usize = 0;
        while (i < lit.points.len and pos < hay.len) {
            if (stop_nul and hay[pos] == 0) break;
            const cp = fold(read(hay, &pos));
            if (cp != lit.points[i]) break;
            i += 1;
        }
        if (i != lit.points.len) continue;
        if (!word or ((candidate == 0 or !Literal.isWord(hay[candidate - 1])) and
            (pos == hay.len or !Literal.isWord(hay[pos])))) return .{ .start = candidate, .end = pos };
    }
    return null;
}

test "Unicode simple fold table is idempotent and equivalence classes are complete" {
    for (0..0x110000) |value| {
        const cp: u21 = @intCast(value);
        try std.testing.expectEqual(fold(cp), fold(fold(cp)));
    }

    for (data.fold) |range| {
        const first, const last, const stride, const delta = range;
        var cp = first;
        while (cp <= last) : (cp += stride) {
            const target: u21 = @intCast(@as(i32, cp) + delta);
            try std.testing.expectEqual(target, fold(cp));
            var variants: [4]u21 = undefined;
            const class = equivalents(target, &variants);
            var found = false;
            for (class) |variant| {
                try std.testing.expectEqual(target, fold(variant));
                if (variant == cp) found = true;
            }
            try std.testing.expect(found);
        }
    }
}

test "Literal.find agrees with a scalar reference across generated UTF-8 and byte starts" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const patterns = [_][]const u8{ "kΣσ", "ſs", "Kk", "ẞςΣ", "a\u{0345}k", "xσx", "k\x00s" };
    var prng = std.Random.DefaultPrng.init(0x17_0c_a5e);
    const random = prng.random();
    var hay: [64]u8 = undefined;

    for (patterns) |pattern| {
        const literal = (try Literal.init(a, pattern)).?;
        for (0..1500) |_| {
            const len = random.uintLessThan(usize, hay.len + 1);
            for (hay[0..len]) |*b| {
                b.* = switch (random.uintLessThan(u8, 8)) {
                    0 => 0,
                    1 => 0xff,
                    2 => 0x80,
                    3 => 0xc0,
                    4 => 0xe0,
                    5 => 0xf0,
                    else => random.uintAtMost(u8, 0x7f),
                };
            }
            // Add valid folded equivalents and multi-byte scalars often enough
            // to exercise KMP fallback across unequal UTF-8 byte lengths.
            if (len >= 3 and random.boolean()) {
                const bytes = [_][]const u8{ "K", "K", "ſ", "S", "Σ", "ς", "σ", "ẞ", "ß" };
                const token = bytes[random.uintLessThan(usize, bytes.len)];
                const at = random.uintLessThan(usize, len - 2);
                @memcpy(hay[at .. at + token.len], token);
            }

            const subject = hay[0..len];
            const from = random.uintLessThan(usize, len + 1);
            for ([_]bool{ false, true }) |word| for ([_]bool{ false, true }) |stop_nul| {
                const want = referenceFind(literal, subject, from, word, stop_nul);
                const got = literal.find(subject, from, word, stop_nul);
                if (!std.meta.eql(want, got)) {
                    std.debug.print("\nLiteral.find mismatch pat={s} hay={x} from={d} word={} stop_nul={} want={any} got={any}\n", .{ pattern, subject, from, word, stop_nul, want, got });
                    return error.TestExpectedEqual;
                }
            };
        }
    }
}

test "Literal.find preserves overlapping prefixes and byte-based word boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const overlap = (try Literal.init(a, "ſſs")).?;
    try std.testing.expectEqual(Literal.Span{ .start = 1, .end = 5 }, overlap.find("xſSS", 0, false, false).?);
    try std.testing.expectEqual(Literal.Span{ .start = 3, .end = 6 }, overlap.find("ssxsss", 0, false, false).?);
    const equal_bytes = (try Literal.init(a, "k")).?;
    try std.testing.expectEqual(Literal.Span{ .start = 1, .end = 4 }, equal_bytes.find("!K!", 1, true, false).?);
    try std.testing.expectEqual(Literal.Span{ .start = 0, .end = 0 }, equal_bytes.find("\x00k", 0, false, true).?);
    try std.testing.expectEqual(Literal.Span{ .start = 2, .end = 5 }, equal_bytes.find("\xc3\xa9K!", 1, true, false).?);
}

test "Literal.find keeps supplementary folds and offsets after truncated UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const deseret = (try Literal.init(a, "𐐀")).?;
    try std.testing.expectEqual(
        Literal.Span{ .start = 3, .end = 7 },
        deseret.find("\xf0\x90\x80𐐨!", 0, false, false).?,
    );
    try std.testing.expectEqual(@as(?Literal.Span, null), deseret.find("\xf0\x90\x80", 0, false, false));

    const variable_width = (try Literal.init(a, "kΣ")).?;
    try std.testing.expectEqual(
        Literal.Span{ .start = 1, .end = 6 },
        variable_width.find("!Kς?", 0, false, false).?,
    );
}

test "Literal.find skips ASCII runs without changing UTF-8 byte offsets or sentinels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const greek = (try Literal.init(a, "κόσμοσ")).?;
    const prefix = "a long ASCII region before ";
    const subject = prefix ++ "Κόσμος!";
    try std.testing.expectEqual(
        Literal.Span{ .start = prefix.len, .end = prefix.len + "Κόσμος".len },
        greek.find(subject, 0, false, false).?,
    );
    try std.testing.expectEqual(@as(?Literal.Span, null), greek.find("ascii only", 0, false, false));
    try std.testing.expectEqual(
        Literal.Span{ .start = 5, .end = 5 },
        greek.find("ascii\x00Κόσμος", 0, false, true).?,
    );
    try std.testing.expectEqual(
        Literal.Span{ .start = 6, .end = 18 },
        greek.find("ascii\x00Κόσμος", 0, false, false).?,
    );

    const sigma = (try Literal.init(a, "σ")).?;
    try std.testing.expectEqual(Literal.Span{ .start = 1, .end = 3 }, sigma.find("xς!", 0, false, false).?);
    const e_acute = (try Literal.init(a, "é")).?;
    try std.testing.expectEqual(Literal.Span{ .start = 1, .end = 3 }, e_acute.find("\xffé", 0, false, false).?);
}
