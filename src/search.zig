//! Literal (fixed-string) search kernels for zgrep.
//!
//! Three strategies are exposed so the experiment can compare them as an
//! independent variable:
//!
//!   * `bmh`    Boyer-Moore-Horspool. The 256-entry skip table is built
//!              **once per pattern** by `Searcher.init`, not per call, which
//!              is what `std.mem.findPos` does internally and why it is not
//!              usable hot here.
//!   * `memchr` vectorised first-byte anchor (`std.mem.findScalarPos`) plus a
//!              full compare of the candidate.
//!   * `auto`   `memchr` for needles of 1..=3 bytes, `bmh` otherwise.
//!
//! The engine is `Searcher`, a value that owns the precomputed table and is
//! passed by pointer into the hot loop.
const std = @import("std");
const regex = @import("regex.zig");
const casefold = @import("casefold.zig");
const bre = @import("bre.zig");
const Allocator = std.mem.Allocator;

pub const Algo = enum { auto, bmh, memchr };

pub const byte_rank: [256]u8 = blk: {
    var r = [_]u8{10} ** 256;
    // Control characters & whitespace
    r['\n'] = 250;
    r['\r'] = 150;
    r['\t'] = 220;
    r[' '] = 255;

    // Digits
    for ('0'..'9' + 1) |c| r[c] = 130;

    // Common symbols in code
    r['_'] = 190;
    r[';'] = 180;
    r['('] = 175;
    r[')'] = 175;
    r['{'] = 160;
    r['}'] = 160;
    r['['] = 140;
    r[']'] = 140;
    r['"'] = 165;
    r['\''] = 120;
    r[':'] = 160;
    r[','] = 170;
    r['.'] = 180;
    r['='] = 170;
    r['/'] = 140;
    r['-'] = 150;
    r['+'] = 120;
    r['*'] = 130;
    r['<'] = 130;
    r['>'] = 130;

    // Uppercase letters (moderately rare compared to lowercase in typical code)
    for ('A'..'Z' + 1) |c| r[c] = 80;

    // Lowercase letters (standard frequency order: rare -> common)
    r['z'] = 30;
    r['q'] = 35;
    r['x'] = 45;
    r['j'] = 50;
    r['k'] = 60;
    r['v'] = 75;
    r['b'] = 90;
    r['p'] = 105;
    r['y'] = 110;
    r['g'] = 115;
    r['f'] = 120;
    r['w'] = 125;
    r['m'] = 135;
    r['u'] = 145;
    r['c'] = 155;
    r['d'] = 165;
    r['l'] = 175;
    r['h'] = 180;
    r['r'] = 195;
    r['s'] = 205;
    r['n'] = 210;
    r['i'] = 215;
    r['o'] = 220;
    r['a'] = 225;
    r['t'] = 235;
    r['e'] = 245;

    break :blk r;
};

/// Foldable lowercase bytes in ASCII ('a'..'z') and Latin-1 supplement in UTF-8
/// (0xA0..0xB6 for à..ö, 0xB8..0xBE for ø..þ, where the second byte has bit 0x20 set).
pub fn isCaseFoldable(b: u8) bool {
    return (b >= 'a' and b <= 'z') or ((b >= 0xA0 and b <= 0xB6) or (b >= 0xB8 and b <= 0xBE));
}

pub fn toLowerByte(b: u8) u8 {
    if (b >= 'A' and b <= 'Z') return b + 0x20;
    if ((b >= 0x80 and b <= 0x96) or (b >= 0x98 and b <= 0x9E)) return b | 0x20;
    return b;
}

/// Lower-case byte `b` given the byte before it: the 0x80-0x9E -> +0x20 rule
/// is the Latin-1 upper/lower pair ONLY as the second byte of a `C3 xx`
/// sequence (À = C3 80, à = C3 A0). Applied to any byte it also folded
/// `Ā` (C4 80) into `Ġ` (C4 A0), `Ł` (C5 81) into `š` (C5 A1) and a raw
/// 0x80 into 0xA0 (found by scripts/diff_fuzz.zig, 2026-11-12).
pub fn toLowerByteAfter(prev: u8, b: u8) u8 {
    return if (prev == 0xC3) toLowerByte(b) else std.ascii.toLower(b);
}

/// The needle of a `-i` literal search, folded with `toLowerByteAfter`.
pub fn foldNeedle(text: []u8) void {
    var prev: u8 = 0;
    for (text) |*c| {
        const raw = c.*;
        c.* = toLowerByteAfter(prev, raw);
        prev = raw;
    }
}

pub const Kind = enum { literal, regex, external, never };

/// Record-oriented backends receive the complete subject for lookbehind
/// and anchors, even when iterating after a previous match.
const RecordMatcher = struct {
    context: *anyopaque,
    match: *const fn (*anyopaque, []const u8, usize, bool) ?Match,
};

/// A match location inside a line: `hay[start..end)`.
pub const Match = struct {
    start: usize,
    end: usize,

    pub fn slice(self: Match, hay: []const u8) []const u8 {
        return hay[self.start..self.end];
    }
};

/// Non-overlapping leftmost-longest matches over one record. Regex boundary
/// ends are prepared once and then consumed in start order, so occurrence,
/// replacement, color and match-count modes never restart the regex per match.
pub const SpanIterator = struct {
    searcher: *const Searcher,
    hay: []const u8,
    next_from: usize,
    gpa: Allocator,
    regex_ends: ?[]usize = null,
    done: bool = false,
    retry_empty: bool = false,

    pub fn deinit(self: *SpanIterator) void {
        if (self.regex_ends) |ends| self.gpa.free(ends);
        self.regex_ends = null;
        self.done = true;
    }

    pub fn next(self: *SpanIterator) ?Match {
        if (self.done) return null;
        if (self.searcher.external) |engine| {
            // After an empty match, try a non-empty alternative at that
            // offset before advancing by one complete UTF-8 scalar.
            if (self.retry_empty) {
                self.retry_empty = false;
                if (engine.match(engine.context, self.hay, self.next_from, true)) |m| {
                    self.advance(m.start, m.end);
                    return m;
                }
                if (self.next_from >= self.hay.len) {
                    self.done = true;
                    return null;
                }
                _ = casefold.read(self.hay, &self.next_from);
            }
            const m = engine.match(engine.context, self.hay, self.next_from, false) orelse {
                self.done = true;
                return null;
            };
            self.next_from = m.end;
            self.retry_empty = m.start == m.end;
            return m;
        }
        if (self.regex_ends) |ends| {
            var p = self.next_from;
            while (p < ends.len) : (p += 1) {
                const end = ends[p];
                if (end == regex.no_match_end) continue;
                self.advance(p, end);
                return .{ .start = p, .end = end };
            }
            self.done = true;
            return null;
        }
        if (self.searcher.kind == .never) {
            self.done = true;
            return null;
        }
        if (self.searcher.wide) |wide| {
            const m = wide.find(self.hay, self.next_from, self.searcher.word, false) orelse {
                self.done = true;
                return null;
            };
            self.advance(m.start, m.end);
            return .{ .start = m.start, .end = m.end };
        }
        const start = self.searcher.find(self.hay, self.next_from) orelse {
            self.done = true;
            return null;
        };
        const end = start + self.searcher.needle.len;
        self.advance(start, end);
        return .{ .start = start, .end = end };
    }

    fn advance(self: *SpanIterator, start: usize, end: usize) void {
        if (end > start) {
            self.next_from = end;
        } else if (start < self.hay.len) {
            self.next_from = start + 1;
        } else {
            self.done = true;
        }
    }
};

pub const Searcher = struct {
    const triple_anchor_min_len: usize = 16;

    needle: []const u8,
    algo: Algo,
    /// `.literal` (default, the original fast path) or `.regex` (lazy DFA).
    kind: Kind = .literal,
    external: ?RecordMatcher = null,
    wide: ?casefold.Literal = null,
    /// Literal kinds only: `needle` is stored lower-cased and matched ASCII
    /// case-insensitively.
    icase: bool = false,
    /// Literal kinds only: a match must be delimited by non-word bytes (-w).
    word: bool = false,
    /// `--crlf`: `$` also accepts before the CR of a CRLF pair.
    crlf: bool = false,
    /// `-U`: matches may span newlines.
    multiline: bool = false,
    /// `--null-data`: NUL separates records, so a record may contain `\n`.
    null_data: bool = false,
    prog: ?*const regex.Program = null,
    /// Regex only: a required literal; lines are only handed to the DFA when
    /// the literal occurs in them (the common case for code searches).
    prefilter: ?*const Searcher = null,
    /// Regex only, alternations (`a|b|c`, several `-e`): every branch has a
    /// required literal; a line is only handed to the DFA when one of them
    /// occurs in it. Without it an alternation ran the DFA over every byte.
    multi: ?*const MultiLit = null,
    /// `multi` and every branch IS its literal (`foo|bar`, `-F -e a -e b`, no
    /// -w/-x): a hit of `multi` is already a match, so the line skips the
    /// DFA. Without it every matching line was verified a second time (0.55 s
    /// vs rg 0.27 s on 4 M lines, 2.8 M of them matching; 2026-11-12).
    multi_exact: bool = false,
    /// `skip[c]` = distance to advance the window when the byte at the last
    /// position of the window is `c`. Default is the pattern length.
    skip: [256]u32 = undefined,
    rarest_offset: u32 = 0,
    rarest_byte: u8 = 0,
    /// Second rarest byte, at a different offset (packed-pair filter). Only
    /// meaningful when `has_pair` (needles of 2+ bytes).
    rare2_offset: u32 = 0,
    rare2_byte: u8 = 0,
    has_pair: bool = false,
    /// Third rarest byte, used to shrink dense candidate masks before full
    /// verification. Only meaningful when `has_triple` (needles of 16+ bytes).
    rare3_offset: u32 = 0,
    rare3_byte: u8 = 0,
    has_triple: bool = false,

    /// Builds the BMH skip table and identifies rare bytes for SIMD scanning.
    /// Must be called exactly once per pattern.
    pub fn init(needle: []const u8, algo: Algo) Searcher {
        var self: Searcher = .{ .needle = needle, .algo = algo };
        if (needle.len > std.math.maxInt(u32)) unreachable; // absurd pattern size
        const n: u32 = @intCast(needle.len);
        @memset(&self.skip, n);
        // Positions 0..n-2 only: the last byte never participates in a shift
        // that would be 0 (which would loop forever).
        var i: usize = 0;
        while (i + 1 < needle.len) : (i += 1) {
            self.skip[needle[i]] = @intCast(needle.len - 1 - i);
        }

        var rarest_idx: u32 = 0;
        var min_rank: u8 = 255;
        for (needle, 0..) |b, idx| {
            const r = byte_rank[b];
            if (r < min_rank) {
                min_rank = r;
                rarest_idx = @intCast(idx);
            }
        }
        self.rarest_offset = rarest_idx;
        self.rarest_byte = if (needle.len > 0) needle[rarest_idx] else 0;

        // Packed pair: the rarest byte at any OTHER offset. Two bytes that must
        // both match at fixed distance discard most of the candidates a single
        // anchor lets through when the needle is made of common letters.
        if (needle.len >= 2) {
            var second_idx: u32 = if (rarest_idx == 0) 1 else 0;
            var second_rank: u8 = 255;
            for (needle, 0..) |b, idx| {
                if (idx == rarest_idx) continue;
                const r = byte_rank[b];
                if (r < second_rank) {
                    second_rank = r;
                    second_idx = @intCast(idx);
                }
            }
            self.rare2_offset = second_idx;
            self.rare2_byte = needle[second_idx];
            self.has_pair = true;
        }

        if (needle.len >= triple_anchor_min_len) {
            var third_idx: u32 = 0;
            var third_rank: u8 = 255;
            for (needle, 0..) |b, idx| {
                if (idx == rarest_idx or idx == self.rare2_offset) continue;
                const r = byte_rank[b];
                if (r < third_rank) {
                    third_rank = r;
                    third_idx = @intCast(idx);
                }
            }
            self.rare3_offset = third_idx;
            self.rare3_byte = needle[third_idx];
            self.has_triple = true;
        }

        return self;
    }

    /// Buffers at least this large get their SIMD anchors re-chosen from the
    /// buffer's own byte histogram (`retunedFor`).
    pub const retune_min_bytes: usize = 1 << 20;
    const retune_sample: usize = 16 * 1024;

    /// A copy of a literal searcher whose anchors are chosen by how often
    /// each needle byte REALLY occurs in `data` (4 samples of 16 KiB spread
    /// over it), instead of by the static `byte_rank` table (which stays the
    /// tie-break). null when nothing would change or it does not apply.
    ///
    /// Why: the table is tuned for source code, where `z` and `k` are rare.
    /// In a 254 MB file where "kamikaze" fills 1.8 M lines, `HIT kamikaze`
    /// anchored on `z`+`k` and verified every "kamikaze" (64 ms vs rg's
    /// 25 ms); the sample says `H`/`I`/`T` never occur (2026-11-12).
    ///
    /// `-i` literals (`findCi`) anchor on ONE byte, matched in both cases
    /// (`scanCi`): it is chosen by the summed count of both cases.
    /// A regex is retuned through its literal `prefilter` (`retunedRegex`).
    pub fn retunedFor(self: *const Searcher, data: []const u8) ?Searcher {
        if (self.kind != .literal or data.len < retune_min_bytes) return null;
        const nd = self.needle;
        if (self.icase) {
            if (nd.len < 2) return null;
        } else {
            if (!self.has_pair or self.effectiveAlgo() != .memchr) return null;
        }
        var count = [_]u32{0} ** 256;
        const step = (data.len - retune_sample) / 3;
        for (0..4) |k| {
            for (data[k * step ..][0..retune_sample]) |b| count[b] += 1;
        }
        if (self.icase) {
            // The needle is lower-cased; `scanCi` also accepts `b ^ 0x20`
            // for a foldable byte, so both cases count.
            var folded = count;
            for (0..256) |b| {
                const lb: u8 = @intCast(b);
                if (isCaseFoldable(lb)) folded[b] += count[b ^ 0x20];
            }
            count = folded;
        }
        // Lower is rarer: the sampled count first, the static rank second.
        const score = struct {
            fn f(c: *const [256]u32, b: u8) u64 {
                return (@as(u64, c[b]) << 8) | byte_rank[b];
            }
        }.f;
        var o1: u32 = 0;
        for (nd, 0..) |b, idx| {
            if (score(&count, b) < score(&count, nd[o1])) o1 = @intCast(idx);
        }
        var o2: u32 = if (o1 == 0) 1 else 0;
        for (nd, 0..) |b, idx| {
            if (idx == o1) continue;
            if (score(&count, b) < score(&count, nd[o2])) o2 = @intCast(idx);
        }
        var o3: u32 = 0;
        if (self.has_triple) {
            var score3: u64 = std.math.maxInt(u64);
            for (nd, 0..) |b, idx| {
                const at: u32 = @intCast(idx);
                if (at == o1 or at == o2) continue;
                const candidate_score = score(&count, b);
                if (candidate_score < score3) {
                    score3 = candidate_score;
                    o3 = at;
                }
            }
        }
        const same_pair = (o1 == self.rarest_offset and o2 == self.rare2_offset) or
            (o1 == self.rare2_offset and o2 == self.rarest_offset);
        const same = same_pair and (!self.has_triple or o3 == self.rare3_offset);
        if (same) return null;
        var t = self.*;
        t.rarest_offset = o1;
        t.rarest_byte = nd[o1];
        t.rare2_offset = o2;
        t.rare2_byte = nd[o2];
        if (self.has_triple) {
            t.rare3_offset = o3;
            t.rare3_byte = nd[o3];
        }
        return t;
    }

    /// A regex whose literal `prefilter` is retuned for `data` (see
    /// `retunedFor`): the copy points at `pf_storage`, which must outlive it.
    pub fn retunedRegex(self: *const Searcher, data: []const u8, pf_storage: *Searcher) ?Searcher {
        if (self.kind != .regex) return null;
        const pf = self.prefilter orelse return null;
        pf_storage.* = pf.retunedFor(data) orelse return null;
        var c = self.*;
        c.prefilter = pf_storage;
        return c;
    }

    /// Resolves `auto` against the actual needle length.
    pub fn effectiveAlgo(self: *const Searcher) Algo {
        return switch (self.algo) {
            .auto => .memchr,
            else => self.algo,
        };
    }

    /// First match at or after `start`, or null.
    ///
    /// Literal kinds return the exact offset of the occurrence. Regex returns
    /// the start of the first matching *line* (`start` must be a line start);
    /// callers only use the result to locate the line, so both are equivalent.
    /// An empty needle matches at `start` (grep semantics: matches every line).
    pub fn find(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        if (self.kind == .never) return null;
        if (self.external) |engine| {
            if (self.multiline or self.null_data or hay.len == 0)
                return (engine.match(engine.context, hay, start, false) orelse return null).start;
            var pos = start;
            while (pos < hay.len) {
                const end = std.mem.findScalarPos(u8, hay, pos, '\n') orelse hay.len;
                const visible = end - @as(usize, @intFromBool(self.crlf and end > pos and hay[end - 1] == '\r'));
                if (engine.match(engine.context, hay[pos..visible], 0, false) != null) return pos;
                pos = end + 1;
            }
            return null;
        }
        if (self.kind == .regex) return self.findRegex(hay, start);
        if (self.wide) |wide| return (wide.find(hay, start, self.word, false) orelse return null).start;
        if (self.word) return self.findWord(hay, start);
        return self.findRaw(hay, start);
    }

    /// Leftmost-longest match at or after `from` in `hay` (a single line).
    ///
    /// The span-aware twin of `find`: `find` answers "does this line match"
    /// and collapses the instant it does (so it cannot say where the match
    /// started); this one reads both ends from the NFA boundary table.
    /// Zero-width matches are returned too (start == end); callers that model
    /// `grep -o` drop them.
    /// `-U`: the first match over the whole buffer (may span newlines).
    pub fn findSpan(self: *const Searcher, hay: []const u8, from: usize) ?Match {
        return self.matchSpan(hay, from);
    }

    /// Can a match contain '\n'? With `-U` only such a pattern makes the
    /// whole buffer one record (rg's rule); any other is searched by lines.
    pub fn canMatchNewline(self: *const Searcher) bool {
        return switch (self.kind) {
            .never => false,
            .external => true,
            .literal => std.mem.findScalar(u8, self.needle, '\n') != null,
            .regex => for (self.prog.?.sets) |set| {
                if (set['\n']) break true;
            } else false,
        };
    }

    pub fn spanIterator(self: *const Searcher, gpa: Allocator, hay: []const u8, from: usize) Allocator.Error!SpanIterator {
        var it: SpanIterator = .{
            .searcher = self,
            .hay = hay,
            .next_from = from,
            .gpa = gpa,
            .done = from > hay.len,
        };
        if (!it.done and self.kind == .regex) {
            const dfa = try regex.threadDfa(self.prog.?);
            it.regex_ends = try dfa.spanEnds(gpa, hay, hay.len, self.multiline);
        }
        return it;
    }

    pub fn matchSpan(self: *const Searcher, hay: []const u8, from: usize) ?Match {
        var it = self.spanIterator(std.heap.page_allocator, hay, from) catch return null;
        defer it.deinit();
        return it.next();
    }

    fn findRaw(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        const n = self.needle.len;
        if (n == 0) return if (start <= hay.len) start else null;
        if (start >= hay.len or hay.len - start < n) return null;
        if (self.icase) return self.findCi(hay, start);
        return switch (self.effectiveAlgo()) {
            .bmh => self.findBmh(hay, start),
            .memchr => self.findMemchr(hay, start),
            .auto => unreachable,
        };
    }

    fn isWordByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    fn findWord(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        var pos = start;
        while (pos <= hay.len) {
            const m = self.findRaw(hay, pos) orelse return null;
            // An empty needle "matches" at hay.len too; after a trailing
            // newline that is no line at all. `-w ''` used to select every
            // line through it (grep/rg select only lines with an empty match
            // between non-word bytes; found by scripts/diff_fuzz.zig).
            if (m == hay.len and m > 0 and hay[m - 1] == '\n') return null;
            const end = m + self.needle.len;
            const left_ok = m == 0 or !isWordByte(hay[m - 1]);
            const right_ok = end >= hay.len or !isWordByte(hay[end]);
            if (left_ok and right_ok) return m;
            pos = m + 1;
        }
        return null;
    }

    /// Vectorised scan for `lower` in either case (supporting both ASCII and Latin-1 Unicode).
    fn scanCi(hay: []const u8, from: usize, lower: u8) ?usize {
        var i = from;
        const is_foldable = isCaseFoldable(lower);
        const V = @Vector(32, u8);
        const want: V = @splat(lower);
        const bit: V = @splat(0x20);
        while (i + 32 <= hay.len) : (i += 32) {
            const v: V = hay[i..][0..32].*;
            const m = if (is_foldable) ((v | bit) == want) else (v == want);
            const bits: u32 = @bitCast(m);
            if (bits != 0) return i + @ctz(bits);
        }
        while (i < hay.len) : (i += 1) {
            const c = hay[i];
            if ((if (is_foldable) (c | 0x20) else c) == lower) return i;
        }
        return null;
    }

    fn findCi(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        if (self.has_pair) return self.findCiPair(hay, start);
        return self.findCiAnchor(hay, start);
    }

    /// `-i` single anchor: `scanCi` on the rarest byte, then `verifyCi`.
    fn findCiAnchor(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        const n = self.needle.len;
        const roff = self.rarest_offset;
        var p_idx = start + roff;
        while (p_idx < hay.len) {
            const p = scanCi(hay, p_idx, self.rarest_byte) orelse return null;
            const cand = p - roff;
            if (cand + n > hay.len) return null;
            if (self.verifyCi(hay, cand)) return cand;
            p_idx = p + 1;
        }
        return null;
    }

    /// `-i` packed pair: both anchor bytes are compared case-folded over
    /// 32-byte blocks (`(v | 0x20) == lower` for a foldable byte, exactly what
    /// `scanCi` accepts), then `verifyCi`. A single anchor lets through every
    /// occurrence of a letter that is common once folded: `hit kamikaze` -i
    /// verified every `t` and `h` of a 254 MB file (59 ms vs rg's 39;
    /// 2026-11-12). Leftmost: bits low to high, blocks left to right.
    fn findCiPair(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        const n = self.needle.len;
        const V = @Vector(32, u8);
        const o1 = self.rarest_offset;
        const o2 = self.rare2_offset;
        const w1: V = @splat(self.rarest_byte);
        const w2: V = @splat(self.rare2_byte);
        const bit: V = @splat(0x20);
        const f1 = isCaseFoldable(self.rarest_byte);
        const f2 = isCaseFoldable(self.rare2_byte);
        var i = start;
        while (i + n + 31 <= hay.len) : (i += 32) {
            const v1: V = hay[i + o1 ..][0..32].*;
            const v2: V = hay[i + o2 ..][0..32].*;
            const m1 = if (f1) ((v1 | bit) == w1) else (v1 == w1);
            const m2 = if (f2) ((v2 | bit) == w2) else (v2 == w2);
            var mask: u32 = @bitCast(m1 & m2);
            while (mask != 0) : (mask &= mask - 1) {
                const cand = i + @ctz(mask);
                if (self.has_triple) {
                    const c3 = hay[cand + self.rare3_offset];
                    if ((if (isCaseFoldable(self.rare3_byte)) (c3 | 0x20) else c3) != self.rare3_byte) continue;
                }
                if (self.verifyCi(hay, cand)) return cand;
            }
        }
        // Tail (fewer than 32 + n - 1 bytes): the single anchor.
        return self.findCiAnchor(hay, i);
    }

    /// Does the case-folded needle occur at `cand`? The needle was folded
    /// with its own previous byte; the hay byte is folded with ITS previous
    /// byte, which equals the needle's whenever the previous position matched
    /// (C3 folds to itself).
    fn verifyCi(self: *const Searcher, hay: []const u8, cand: usize) bool {
        const nd = self.needle; // lower-cased
        if (cand + nd.len > hay.len) return false;
        var prev: u8 = if (cand > 0) hay[cand - 1] else 0;
        for (nd, hay[cand .. cand + nd.len], 0..) |a, b, k| {
            // At k == 0 the needle had no previous byte: fold ASCII only.
            const hb = if (k == 0) std.ascii.toLower(b) else toLowerByteAfter(prev, b);
            if (a != hb) return false;
            prev = b;
        }
        return true;
    }

    fn findRegex(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        const dfa = regex.threadDfa(self.prog.?) catch return null;
        if (self.multi) |ml| {
            // Same line loop as the single prefilter: `find` returns the
            // LEFTMOST occurrence of any literal, so no line with a match is
            // ever skipped.
            var pos = start;
            while (pos < hay.len) {
                const m = ml.find(hay, pos) orelse return null;
                const ls = if (std.mem.findScalarLast(u8, hay[pos..m], '\n')) |k| pos + k + 1 else pos;
                if (self.multi_exact) return ls;
                const le = std.mem.findScalarPos(u8, hay, m, '\n') orelse hay.len;
                if (dfa.firstMatchingLine(hay, ls, le, self.crlf) != null) return ls;
                if (le >= hay.len) return null;
                pos = le + 1;
            }
            return null;
        }
        if (self.prefilter) |pf| {
            var pos = start;
            while (pos < hay.len) {
                const m = pf.find(hay, pos) orelse return null;
                const ls = if (std.mem.findScalarLast(u8, hay[pos..m], '\n')) |k| pos + k + 1 else pos;
                const le = std.mem.findScalarPos(u8, hay, m, '\n') orelse hay.len;
                if (dfa.firstMatchingLine(hay, ls, le, self.crlf) != null) return ls;
                if (le >= hay.len) return null;
                pos = le + 1;
            }
            return null;
        }
        if (self.null_data) {
            const m = dfa.nextMatch(hay, start, hay.len) orelse return null;
            return m.start;
        }
        if (self.multiline) {
            const m = dfa.nextMatchMulti(hay, start, hay.len) orelse return null;
            return m.start;
        }
        return dfa.firstMatchingLine(hay, start, hay.len, self.crlf);
    }

    fn findBmh(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        const nd = self.needle;
        const n = nd.len;
        const last = n - 1;
        const last_byte = nd[last];
        var i = start;
        while (i + n <= hay.len) {
            const window_last = hay[i + last];
            if (window_last == last_byte and
                std.mem.eql(u8, hay[i .. i + last], nd[0..last]))
            {
                return i;
            }
            i += self.skip[window_last];
        }
        return null;
    }

    fn findMemchr(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        if (!self.has_pair) return self.findAnchor(hay, start);
        const nd = self.needle;
        const n = nd.len;
        const V = @Vector(32, u8);
        const o1 = self.rarest_offset;
        const o2 = self.rare2_offset;
        const w1: V = @splat(self.rarest_byte);
        const w2: V = @splat(self.rare2_byte);
        var i = start;
        // All loads read hay[i + o .. i + o + 32) with o <= n - 1, and every
        // candidate i + bit (bit < 32) is verified over n bytes: one bound,
        // i + n + 31 <= hay.len, covers all anchor loads and every candidate.
        // Bits are visited low to high and
        // blocks left to right, so the first verified candidate is leftmost.
        while (i + n + 31 <= hay.len) : (i += 32) {
            const v1: V = hay[i + o1 ..][0..32].*;
            const v2: V = hay[i + o2 ..][0..32].*;
            var mask: u32 = @bitCast((v1 == w1) & (v2 == w2));
            while (mask != 0) : (mask &= mask - 1) {
                const cand = i + @ctz(mask);
                if (self.has_triple and hay[cand + self.rare3_offset] != self.rare3_byte) continue;
                if (std.mem.eql(u8, hay[cand .. cand + n], nd)) return cand;
            }
        }
        // Tail (fewer than 32 + n - 1 bytes left): the single-anchor scan.
        return self.findAnchor(hay, i);
    }

    /// `findOrNul` result: the first occurrence (`nul == false`) or the
    /// first NUL byte (`nul == true`), whichever comes first.
    pub const Hit = struct { pos: usize, nul: bool };

    /// Can `findOrNul` serve this searcher? Literals on a packed-pair kernel
    /// (with or without -i and -w); regexes whose lines are found through
    /// such a literal (`multi` or `prefilter`), and regexes with no literal
    /// at all (the DFA tests each byte it consumes). Not: -U, -z, a
    /// prefilter on another kernel (`--algo=bmh`, a 1-byte needle).
    pub fn supportsFindOrNul(self: *const Searcher) bool {
        return switch (self.kind) {
            .literal => self.needle.len > 0 and self.has_pair and
                (self.icase or self.effectiveAlgo() == .memchr),
            // No literal at all: the DFA walks every byte (`firstMatchingLineOrNul`).
            .regex => !self.multiline and !self.null_data and
                (self.multi != null or (if (self.prefilter) |pf| pf.supportsFindOrNul() else true)),
            else => false,
        };
    }

    /// `find` that also stops at the first NUL byte at or after `start`:
    /// returns whichever comes first. Every byte in [start, result) is
    /// guaranteed NUL-free. The NUL test reuses the kernels' 32-byte loads
    /// (one compare per block), which is what makes the binary rule's
    /// late-NUL check free (`scan.scanBuffer`). Like `find`, a regex returns
    /// the START of the matching line.
    pub fn findOrNul(self: *const Searcher, hay: []const u8, start: usize) ?Hit {
        std.debug.assert(self.supportsFindOrNul());
        if (self.kind == .regex) return self.regexOrNul(hay, start);
        if (self.wide) |wide| {
            const m = wide.find(hay, start, self.word, true) orelse return null;
            return .{ .pos = m.start, .nul = m.start == m.end };
        }
        if (!self.word) return self.rawOrNul(hay, start);
        // -w: the next raw hit, until one is delimited by non-word bytes.
        var pos = start;
        while (true) {
            const h = self.rawOrNul(hay, pos) orelse return null;
            if (h.nul) return h;
            const m = h.pos;
            const end = m + self.needle.len;
            const left_ok = m == 0 or !isWordByte(hay[m - 1]);
            const right_ok = end >= hay.len or !isWordByte(hay[end]);
            if (left_ok and right_ok) return h;
            // [pos, m] is NUL-free (m starts an occurrence of the needle).
            pos = m + 1;
        }
    }

    fn rawOrNul(self: *const Searcher, hay: []const u8, start: usize) ?Hit {
        if (self.icase) return self.ciOrNul(hay, start);
        return self.pairOrNul(hay, start);
    }

    /// Regex: the candidate lines come from the literal (`multi` /
    /// `prefilter`), which vouches for the bytes before each candidate; the
    /// rest of the candidate line is walked once for its end or a NUL.
    fn regexOrNul(self: *const Searcher, hay: []const u8, start: usize) ?Hit {
        const dfa = regex.threadDfa(self.prog.?) catch return null;
        if (self.multi == null and self.prefilter == null) {
            const r = dfa.firstMatchingLineOrNul(hay, start, hay.len, self.crlf) orelse return null;
            return .{ .pos = r.pos, .nul = r.nul };
        }
        var pos = start;
        while (pos < hay.len) {
            const h = (if (self.multi) |ml| ml.findOrNul(hay, pos) else self.prefilter.?.findOrNul(hay, pos)) orelse return null;
            if (h.nul) return h;
            const m = h.pos;
            const ls = if (std.mem.findScalarLast(u8, hay[pos..m], '\n')) |k| pos + k + 1 else pos;
            if (self.multi_exact) return .{ .pos = ls, .nul = false };
            const le = lineEndOrNul(hay, m);
            if (le < hay.len and hay[le] == 0) {
                // A complete regex match before the NUL wins, just as it does
                // in the DFA-only path. The prefilter only found a required
                // literal; it cannot decide whether the whole expression
                // matched before the binary boundary.
                if (dfa.firstMatchingLine(hay, ls, le, self.crlf) != null)
                    return .{ .pos = ls, .nul = false };
                return .{ .pos = le, .nul = true };
            }
            if (dfa.firstMatchingLine(hay, ls, le, self.crlf) != null) return .{ .pos = ls, .nul = false };
            if (le >= hay.len) return null;
            pos = le + 1;
        }
        return null;
    }

    /// `-i` literal (packed pair, `findCiPair`) with the NUL test.
    fn ciOrNul(self: *const Searcher, hay: []const u8, start: usize) ?Hit {
        const n = self.needle.len;
        const V = @Vector(32, u8);
        const o1 = self.rarest_offset;
        const o2 = self.rare2_offset;
        const w1: V = @splat(self.rarest_byte);
        const w2: V = @splat(self.rare2_byte);
        const bit: V = @splat(0x20);
        const zero: V = @splat(0);
        const f1 = isCaseFoldable(self.rarest_byte);
        const f2 = isCaseFoldable(self.rare2_byte);
        if (start >= hay.len) return null;
        for (start..@min(start + o1, hay.len)) |k| {
            if (hay[k] == 0) return self.ciBeforeNul(hay, start, k);
        }
        var i = start;
        while (i + n + 31 <= hay.len) : (i += 32) {
            const v1: V = hay[i + o1 ..][0..32].*;
            const v2: V = hay[i + o2 ..][0..32].*;
            const zmask: u32 = @bitCast(v1 == zero);
            if (zmask != 0) return self.ciBeforeNul(hay, i, i + o1 + @ctz(zmask));
            const m1 = if (f1) ((v1 | bit) == w1) else (v1 == w1);
            const m2 = if (f2) ((v2 | bit) == w2) else (v2 == w2);
            var mask: u32 = @bitCast(m1 & m2);
            while (mask != 0) : (mask &= mask - 1) {
                const cand = i + @ctz(mask);
                if (self.has_triple) {
                    const c3 = hay[cand + self.rare3_offset];
                    if ((if (isCaseFoldable(self.rare3_byte)) (c3 | 0x20) else c3) != self.rare3_byte) continue;
                }
                if (self.verifyCi(hay, cand)) return .{ .pos = cand, .nul = false };
            }
        }
        if (std.mem.findScalarPos(u8, hay, @min(i + o1, hay.len), 0)) |z| return self.ciBeforeNul(hay, i, z);
        const m = self.findCiAnchor(hay, i) orelse return null;
        return .{ .pos = m, .nul = false };
    }

    fn ciBeforeNul(self: *const Searcher, hay: []const u8, from: usize, z: usize) Hit {
        if (from < z) {
            if (self.findCiPair(hay[0..z], from)) |m| return .{ .pos = m, .nul = false };
        }
        return .{ .pos = z, .nul = true };
    }

    /// Literal packed pair (`findMemchr`) with the NUL test.
    fn pairOrNul(self: *const Searcher, hay: []const u8, start: usize) ?Hit {
        const nd = self.needle;
        const n = nd.len;
        const V = @Vector(32, u8);
        const o1 = self.rarest_offset;
        const o2 = self.rare2_offset;
        const w1: V = @splat(self.rarest_byte);
        const w2: V = @splat(self.rare2_byte);
        const zero: V = @splat(0);
        if (start >= hay.len) return null;
        // The loads at `i + o1` cover [start + o1, ...): the head (fewer than
        // `n` bytes) is checked byte by byte.
        for (start..@min(start + o1, hay.len)) |k| {
            if (hay[k] == 0) return self.beforeNul(hay, start, k);
        }
        var i = start;
        while (i + n + 31 <= hay.len) : (i += 32) {
            const v1: V = hay[i + o1 ..][0..32].*;
            const v2: V = hay[i + o2 ..][0..32].*;
            var mask: u32 = @bitCast((v1 == w1) & (v2 == w2));
            const zmask: u32 = @bitCast(v1 == zero);
            if (zmask != 0) return self.beforeNul(hay, i, i + o1 + @ctz(zmask));
            while (mask != 0) : (mask &= mask - 1) {
                const cand = i + @ctz(mask);
                if (self.has_triple and hay[cand + self.rare3_offset] != self.rare3_byte) continue;
                if (std.mem.eql(u8, hay[cand .. cand + n], nd)) return .{ .pos = cand, .nul = false };
            }
        }
        // Tail: [i + o1, len) was not covered by the loads.
        if (std.mem.findScalarPos(u8, hay, @min(i + o1, hay.len), 0)) |z| return self.beforeNul(hay, i, z);
        const m = self.findAnchor(hay, i) orelse return null;
        return .{ .pos = m, .nul = false };
    }

    /// A NUL sits at `z`; [from, z) is NUL-free. An occurrence that starts
    /// in [from, z) and ends before z comes first, else the NUL.
    fn beforeNul(self: *const Searcher, hay: []const u8, from: usize, z: usize) Hit {
        if (from < z) {
            if (self.findMemchr(hay[0..z], from)) |m| return .{ .pos = m, .nul = false };
        }
        return .{ .pos = z, .nul = true };
    }

    /// Single rarest-byte anchor (`findScalarPos`) plus a full compare.
    fn findAnchor(self: *const Searcher, hay: []const u8, start: usize) ?usize {
        const nd = self.needle;
        const n = nd.len;
        const roff = self.rarest_offset;
        const rbyte = self.rarest_byte;
        var p_idx = start + roff;
        while (p_idx < hay.len) {
            const p = std.mem.findScalarPos(u8, hay, p_idx, rbyte) orelse return null;
            const cand = p - roff;
            if (cand + n > hay.len) return null;
            if (std.mem.eql(u8, hay[cand .. cand + n], nd)) return cand;
            p_idx = p + 1;
        }
        return null;
    }
};

/// Index of the first '\n' or NUL at or after `from`, or `data.len`.
pub fn lineEndOrNul(data: []const u8, from: usize) usize {
    const V = @Vector(32, u8);
    const nl: V = @splat('\n');
    const zero: V = @splat(0);
    var i = from;
    while (i + 32 <= data.len) : (i += 32) {
        const v: V = data[i..][0..32].*;
        const mask: u32 = @bitCast((v == nl) | (v == zero));
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < data.len) : (i += 1) {
        if (data[i] == '\n' or data[i] == 0) return i;
    }
    return data.len;
}

/// Up to `max_lits` literals of 2+ bytes; `find` returns the leftmost start of
/// an occurrence of ANY of them. SIMD filter on the first two bytes of every
/// literal over 32-byte blocks, then a full compare. Anchoring on the FIRST
/// byte is what makes the first verified candidate the leftmost one.
pub const MultiLit = struct {
    pub const max_lits = 16;
    const V = @Vector(32, u8);
    lits: [max_lits][]const u8 = undefined,
    first: [max_lits]V = undefined,
    second: [max_lits]V = undefined,
    /// `-i`: the upper-case twins of `first`/`second` (ASCII, the same folding
    /// the regex engine does); literals are stored lower-case.
    first_up: [max_lits]V = undefined,
    second_up: [max_lits]V = undefined,
    icase: bool = false,
    count: usize = 0,
    min_len: usize = 0,

    /// null when the set does not qualify (empty, too many, or a literal of
    /// fewer than 2 bytes). Duplicates are dropped.
    pub fn init(lits: []const []const u8, icase: bool) ?MultiLit {
        var self: MultiLit = .{ .icase = icase };
        var min: usize = std.math.maxInt(usize);
        outer: for (lits) |lit| {
            if (lit.len < 2) return null;
            for (self.lits[0..self.count]) |seen| if (std.mem.eql(u8, seen, lit)) continue :outer;
            if (self.count == max_lits) return null;
            self.lits[self.count] = lit;
            const a = if (icase) std.ascii.toLower(lit[0]) else lit[0];
            const b = if (icase) std.ascii.toLower(lit[1]) else lit[1];
            self.first[self.count] = @splat(a);
            self.second[self.count] = @splat(b);
            self.first_up[self.count] = @splat(std.ascii.toUpper(a));
            self.second_up[self.count] = @splat(std.ascii.toUpper(b));
            self.count += 1;
            min = @min(min, lit.len);
        }
        if (self.count == 0) return null;
        self.min_len = min;
        return self;
    }

    pub fn find(self: *const MultiLit, hay: []const u8, start: usize) ?usize {
        var i = start;
        // Loads at i and i + 1 read 32 bytes each: i + 33 <= hay.len.
        while (i + 33 <= hay.len) : (i += 32) {
            const v0: V = hay[i..][0..32].*;
            const v1: V = hay[i + 1 ..][0..32].*;
            var mask: u32 = 0;
            if (self.icase) {
                for (0..self.count) |k| {
                    const m0 = (v0 == self.first[k]) | (v0 == self.first_up[k]);
                    const m1 = (v1 == self.second[k]) | (v1 == self.second_up[k]);
                    mask |= @as(u32, @bitCast(m0 & m1));
                }
            } else {
                for (0..self.count) |k| {
                    mask |= @as(u32, @bitCast((v0 == self.first[k]) & (v1 == self.second[k])));
                }
            }
            while (mask != 0) : (mask &= mask - 1) {
                const p = i + @ctz(mask);
                if (self.matchAt(hay, p)) return p;
            }
        }
        var p = i;
        while (p + self.min_len <= hay.len) : (p += 1) {
            if (self.matchAt(hay, p)) return p;
        }
        return null;
    }

    /// `find` that also stops at the first NUL (see `Searcher.findOrNul`):
    /// the `v0` loads cover every byte from `start` on.
    pub fn findOrNul(self: *const MultiLit, hay: []const u8, start: usize) ?Searcher.Hit {
        const zero: V = @splat(0);
        var i = start;
        while (i + 33 <= hay.len) : (i += 32) {
            const v0: V = hay[i..][0..32].*;
            const v1: V = hay[i + 1 ..][0..32].*;
            var mask: u32 = 0;
            if (self.icase) {
                for (0..self.count) |k| {
                    const m0 = (v0 == self.first[k]) | (v0 == self.first_up[k]);
                    const m1 = (v1 == self.second[k]) | (v1 == self.second_up[k]);
                    mask |= @as(u32, @bitCast(m0 & m1));
                }
            } else {
                for (0..self.count) |k| {
                    mask |= @as(u32, @bitCast((v0 == self.first[k]) & (v1 == self.second[k])));
                }
            }
            // One branch for the common empty block; the NUL test only
            // splits off when something is there (2.8 M calls on one file:
            // the separate early branch cost ~2 %).
            const zm: u32 = @bitCast(v0 == zero);
            if ((mask | zm) == 0) continue;
            if (zm != 0) return self.beforeNul(hay, i, i + @ctz(zm));
            while (mask != 0) : (mask &= mask - 1) {
                const p = i + @ctz(mask);
                if (self.matchAt(hay, p)) return .{ .pos = p, .nul = false };
            }
        }
        if (std.mem.findScalarPos(u8, hay, i, 0)) |z| return self.beforeNul(hay, i, z);
        const m = self.find(hay, i) orelse return null;
        return .{ .pos = m, .nul = false };
    }

    fn beforeNul(self: *const MultiLit, hay: []const u8, from: usize, z: usize) Searcher.Hit {
        if (from < z) {
            if (self.find(hay[0..z], from)) |m| return .{ .pos = m, .nul = false };
        }
        return .{ .pos = z, .nul = true };
    }

    fn matchAt(self: *const MultiLit, hay: []const u8, p: usize) bool {
        for (self.lits[0..self.count]) |lit| {
            if (p + lit.len > hay.len) continue;
            if (self.icase) {
                if (std.ascii.eqlIgnoreCase(hay[p .. p + lit.len], lit)) return true;
            } else if (std.mem.eql(u8, hay[p .. p + lit.len], lit)) return true;
        }
        return false;
    }
};

/// Is the branch `n` exactly its required literal `lit` (every node a
/// literal byte, or an ASCII case pair under `-i`)? Then matching the
/// literal IS matching the branch, with the same folding `MultiLit` uses:
/// ASCII only, like the regex `-i`.
fn isWholeLiteral(n: *const regex.Node, lit: []const u8, icase: bool) bool {
    return switch (n.*) {
        .cat => |kids| kids.len == lit.len and std.mem.indexOfScalar(u8, lit, '\n') == null and
            for (kids) |k| {
                if (k.* != .set) break false;
            } else true,
        .set => lit.len == 1 and !icase,
        else => false,
    };
}

/// Every branch of `n` (flattening nested alternations) into `out`.
fn collectBranches(arena: Allocator, n: *regex.Node, out: *std.ArrayList(*regex.Node)) Allocator.Error!void {
    switch (n.*) {
        .alt => |kids| for (kids) |k| try collectBranches(arena, k, out),
        else => try out.append(arena, n),
    }
}

pub const BuildOptions = struct {
    algo: Algo = .auto,
    /// Treat every pattern as a fixed string (-F).
    fixed: bool = false,
    icase: bool = false,
    word: bool = false,
    /// The pattern must match a whole line (-x).
    line: bool = false,
    /// `--crlf`: `$` also accepts before the CR of a CRLF pair.
    crlf: bool = false,
    /// `--null-data`: NUL separates records, so a record may contain `\n`.
    null_data: bool = false,
    /// `-G`: BRE patterns, translated to ERE before compiling.
    basic: bool = false,
    /// `-U`: a match may span newlines (rg's --multiline).
    multiline: bool = false,
    /// `--multiline-dotall`: `.` crosses a newline even in multiline mode.
    dotall: bool = false,
};

pub const BuildError = error{ BadRegex, OutOfMemory };

/// Builds the right matcher for one or more patterns.
///
/// A single pattern that is a plain string (always true with -F, and for any
/// regex without metacharacters) takes the original literal kernels, so the
/// default cost of searching "const" is unchanged. Anything else compiles to a
/// regex DFA. Allocations live for the life of the process.
pub fn build(gpa: Allocator, patterns: []const []const u8, o: BuildOptions) BuildError!Searcher {
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    // GNU grep -f with an empty pattern file selects nothing. A dedicated
    // kind keeps that distinct from "empty pattern", which matches every line.
    if (patterns.len == 0) {
        var s = Searcher.init("", o.algo);
        s.kind = .never;
        return s;
    }

    if (patterns.len == 1 and !o.line) {
        const pure: ?[]const u8 = if (o.fixed)
            patterns[0]
        else blk: {
            const src = if (o.basic) bre.breToEre(arena, patterns[0]) else patterns[0];
            const n = try regex.parse(arena, src, .{});
            break :blk try regex.asPureLiteral(arena, n);
        };
        if (pure) |lit| {
            const text = try gpa.dupe(u8, lit);
            if (!o.icase and !o.word) return Searcher.init(if (o.fixed) patterns[0] else text, o.algo);
            if (o.icase) foldNeedle(text);
            var s = Searcher.init(text, o.algo);
            if (o.icase) s.wide = try casefold.Literal.init(gpa, lit);
            s.icase = o.icase;
            s.word = o.word;
            return s;
        }
    }

    const nodes = try arena.alloc(*regex.Node, patterns.len);
    // The patterns BEFORE -x / -w wrapping: their required literals are
    // still required once wrapped (wrapping only adds conditions).
    const raw_nodes = try arena.alloc(*regex.Node, patterns.len);
    for (patterns, 0..) |p, idx| {
        const src = if (o.basic) bre.breToEre(arena, p) else p;
        var n = if (o.fixed)
            try regex.literalNode(arena, src, o.icase)
        else
            try regex.parse(arena, src, .{ .icase = o.icase, .dot_newline = o.null_data or o.dotall, .multiline = o.multiline });
        raw_nodes[idx] = n;
        if (o.line) n = try regex.lineWrap(arena, n);
        if (o.word) n = try regex.wordWrap(arena, n);
        nodes[idx] = n;
    }
    const root = try regex.altOf(arena, nodes);
    const prog = try regex.compile(gpa, root);

    var s = Searcher.init("", o.algo);
    s.kind = .regex;
    s.prog = prog;
    s.icase = o.icase;
    s.crlf = o.crlf;
    s.multiline = o.multiline;
    s.null_data = o.null_data;
    // Alternations: one required literal per branch -> MultiLit prefilter.
    // Line search only (no -U, -z). With -i the literals come lower-case
    // (requiredLiteral folds ASCII pairs, as the DFA does) and MultiLit
    // compares both cases of the first two bytes.
    if (!o.multiline and !o.null_data) multi: {
        var branches: std.ArrayList(*regex.Node) = .empty;
        for (raw_nodes) |rn| try collectBranches(arena, rn, &branches);
        if (branches.items.len < 2 or branches.items.len > MultiLit.max_lits) break :multi;
        var lits: [MultiLit.max_lits][]const u8 = undefined;
        var exact = !o.word and !o.line;
        for (branches.items, 0..) |b, k| {
            const lit = (try regex.requiredLiteral(arena, b, o.icase)) orelse break :multi;
            lits[k] = try gpa.dupe(u8, lit);
            if (exact and !isWholeLiteral(b, lit, o.icase)) exact = false;
        }
        const ml = MultiLit.init(lits[0..branches.items.len], o.icase) orelse break :multi;
        const mp = try gpa.create(MultiLit);
        mp.* = ml;
        s.multi = mp;
        s.multi_exact = exact;
    }
    // Same restriction as MultiLit: the prefilter's line loop splits the
    // haystack on '\n', which is not a record boundary with -z or -U. With
    // -z, `foo.bar` never matched the record "foo\nbar" (the literal "foo"
    // sent only its LINE to the DFA) and `^bar` matched it mid-record.
    if (patterns.len == 1 and s.multi == null and !o.multiline and !o.null_data) {
        if (try regex.requiredLiteral(arena, root, o.icase)) |lit| {
            if (lit.len >= 3) {
                const text = try gpa.dupe(u8, lit);
                // findCi compares against toLowerByte(hay), which also folds
                // the UTF-8 Latin-1 continuation bytes (0x80-0x9E -> +0x20);
                // requiredLiteral lower-cases with std.ascii only. Without the
                // same folding here a literal holding such a byte (`xa\x80.`
                // with -i) never matched its own text: the prefilter dropped
                // every true match (found by scripts/diff_fuzz.zig).
                if (o.icase) foldNeedle(text);
                const pf = try gpa.create(Searcher);
                pf.* = Searcher.init(text, o.algo);
                pf.icase = o.icase;
                s.prefilter = pf;
            }
        }
    }
    return s;
}

fn naiveFind(hay: []const u8, needle: []const u8, start: usize) ?usize {
    if (needle.len == 0) return if (start <= hay.len) start else null;
    if (start > hay.len or hay.len - start < needle.len) return null;
    var i = start;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.mem.eql(u8, hay[i .. i + needle.len], needle)) return i;
    }
    return null;
}

fn naiveAsciiCiFind(hay: []const u8, needle: []const u8, start: usize) ?usize {
    if (needle.len == 0) return if (start <= hay.len) start else null;
    if (start > hay.len or hay.len - start < needle.len) return null;
    var i = start;
    while (i + needle.len <= hay.len) : (i += 1) {
        for (needle, hay[i .. i + needle.len]) |a, b| {
            if (a != std.ascii.toLower(b)) break;
        } else return i;
    }
    return null;
}

fn naiveLiteralSpan(hay: []const u8, lits: []const []const u8, word: bool) ?Match {
    var start: usize = 0;
    while (start <= hay.len) : (start += 1) {
        var longest: ?Match = null;
        for (lits) |lit| {
            if (lit.len > hay.len - start or !std.mem.eql(u8, hay[start .. start + lit.len], lit)) continue;
            if (word) {
                const left_ok = start == 0 or !std.ascii.isAlphanumeric(hay[start - 1]) and hay[start - 1] != '_';
                const end = start + lit.len;
                const right_ok = end == hay.len or !std.ascii.isAlphanumeric(hay[end]) and hay[end] != '_';
                if (!left_ok or !right_ok) continue;
            }
            const candidate = Match{ .start = start, .end = start + lit.len };
            if (longest == null or candidate.end > longest.?.end) longest = candidate;
        }
        if (longest) |m| return m;
    }
    return null;
}

fn naiveFoldedLiteralSpan(hay: []const u8, lits: []const []const u8, from: usize, word: bool) ?Match {
    var start = from;
    while (start <= hay.len) : (start += 1) {
        var longest: ?Match = null;
        for (lits) |lit| {
            var hpos = start;
            var ppos: usize = 0;
            var equal = true;
            while (ppos < lit.len) {
                if (hpos == hay.len or casefold.fold(casefold.read(lit, &ppos)) != casefold.fold(casefold.read(hay, &hpos))) {
                    equal = false;
                    break;
                }
            }
            if (!equal) continue;
            if (word) {
                const left_ok = start == 0 or !std.ascii.isAlphanumeric(hay[start - 1]) and hay[start - 1] != '_';
                const right_ok = hpos == hay.len or !std.ascii.isAlphanumeric(hay[hpos]) and hay[hpos] != '_';
                if (!left_ok or !right_ok) continue;
            }
            const candidate = Match{ .start = start, .end = hpos };
            if (longest == null or candidate.end > longest.?.end) longest = candidate;
        }
        if (longest) |m| return m;
    }
    return null;
}

test "fixed -o/-w spans: differential leftmost-longest at SIMD edges and EOF" {
    const pa = std.heap.page_allocator;
    const lits = [_][]const u8{ "ab", "ababa", "abab", "bab" };
    const positions = [_]usize{ 31, 32, 33 };

    for ([_]bool{ false, true }) |word| {
        const s = try build(pa, &lits, .{ .fixed = true, .word = word });
        try std.testing.expect(s.multi != null);
        try std.testing.expectEqual(!word, s.multi_exact);

        for (positions) |pos| {
            var storage: [37]u8 = undefined;
            @memset(storage[0..pos], if (word) ' ' else 'x');
            @memcpy(storage[pos .. pos + 4], "abab");
            const hay = storage[0 .. pos + 4]; // Deliberately no trailing LF.
            const want = naiveLiteralSpan(hay, &lits, word);
            const got = s.matchSpan(hay, 0);
            try std.testing.expectEqual(Match{ .start = pos, .end = pos + 4 }, want.?);
            try std.testing.expectEqual(want, got);
        }
    }
}

test "fixed multi-pattern -i spans: Unicode widths, overlap, and byte -w edges" {
    const pa = std.heap.page_allocator;
    const Cases = struct {
        patterns: []const []const u8,
        hay: []const u8,
        word: bool,
    };
    const cases = [_]Cases{
        // `kk` is the longest match at both leftmost starts; Kelvin sign has
        // three UTF-8 bytes while ASCII K has one.
        .{ .patterns = &.{ "k", "kk" }, .hay = "KK!kK", .word = false },
        // The pattern-side spelling is wider than its ASCII equivalents.
        .{ .patterns = &.{ "K", "ſ", "s" }, .hay = "k!S!K!ſ", .word = false },
        // `-e` alternatives with `-F -i -o`: preserve byte spans for the
        // Kelvin sign, long s, and all sigma forms; dotted/dotless I remain
        // distinct under default Unicode simple folding.
        .{ .patterns = &.{ "k", "s", "σ", "i" }, .hay = "xKy 2ſ3 Σςσ 4I5i İı", .word = false },
        // Native -w boundaries are intentionally byte-based. The continuation
        // bytes beside these folded letters therefore delimit a word.
        .{ .patterns = &.{ "k", "s" }, .hay = "xK! !KK! !kKs! !aK! !Ka!", .word = true },
    };

    for (cases) |c| {
        const s = try build(pa, c.patterns, .{ .fixed = true, .icase = true, .word = c.word });
        var matches = try s.spanIterator(std.testing.allocator, c.hay, 0);
        defer matches.deinit();
        var from: usize = 0;
        while (true) {
            const want = naiveFoldedLiteralSpan(c.hay, c.patterns, from, c.word);
            const got = matches.next();
            try std.testing.expectEqual(want, got);
            if (want) |m| {
                from = m.end;
            } else break;
        }
    }
}

test "skip table: pattern length and per-byte shift" {
    // Horspool: every byte except the last gets n-1-i; the last byte keeps
    // the default n (a zero shift would spin forever).
    const s = Searcher.init("abcd", .bmh);
    try std.testing.expectEqual(@as(u32, 3), s.skip['a']);
    try std.testing.expectEqual(@as(u32, 2), s.skip['b']);
    try std.testing.expectEqual(@as(u32, 1), s.skip['c']);
    try std.testing.expectEqual(@as(u32, 4), s.skip['d']);
    try std.testing.expectEqual(@as(u32, 4), s.skip['z']);
}

test "find: known positions" {
    const hay = "the quick brown fox jumps over the lazy dog";
    {
        const s = Searcher.init("the", .bmh);
        try std.testing.expectEqual(@as(?usize, 0), s.find(hay, 0));
        try std.testing.expectEqual(@as(?usize, 31), s.find(hay, 1));
    }
    {
        const s = Searcher.init("the", .memchr);
        try std.testing.expectEqual(@as(?usize, 0), s.find(hay, 0));
        try std.testing.expectEqual(@as(?usize, 31), s.find(hay, 1));
        try std.testing.expectEqual(@as(?usize, null), s.find(hay, 32));
    }
    {
        const s = Searcher.init("zzz", .auto);
        try std.testing.expectEqual(@as(?usize, null), s.find(hay, 0));
    }
    {
        const s = Searcher.init("fox", .auto);
        try std.testing.expectEqual(@as(?usize, 16), s.find(hay, 0));
    }
}

test "find: needle longer than haystack" {
    const s = Searcher.init("abcdef", .bmh);
    try std.testing.expectEqual(@as(?usize, null), s.find("abc", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("", 0));
}

test "find: single byte needle degenerates to a scalar scan" {
    const s = Searcher.init("x", .bmh);
    try std.testing.expectEqual(@as(?usize, 2), s.find("abxcx", 0));
    try std.testing.expectEqual(@as(?usize, 4), s.find("abxcx", 3));
    try std.testing.expectEqual(@as(?usize, null), s.find("abxcx", 5));
}

test "find: repeated pattern does not loop forever" {
    // "aa" is the classic BMH zero-shift trap.
    const s = Searcher.init("aa", .bmh);
    try std.testing.expectEqual(@as(?usize, 0), s.find("aaa", 0));
    try std.testing.expectEqual(@as(?usize, 1), s.find("aaa", 1));
    try std.testing.expectEqual(@as(?usize, null), s.find("aaa", 3));
    try std.testing.expectEqual(@as(?usize, 1), s.find("baa", 0));
}

test "find: empty needle matches at every position" {
    const s = Searcher.init("", .auto);
    try std.testing.expectEqual(@as(?usize, 0), s.find("abc", 0));
    try std.testing.expectEqual(@as(?usize, 3), s.find("abc", 3));
    try std.testing.expectEqual(@as(?usize, null), s.find("abc", 4));
}

test "regex span iterator reuses persistent-alternative boundaries" {
    // Every `a` is a complete match, while `a.*z` stays live to the end. A
    // per-match suffix replay is quadratic here; one boundary table yields
    // the same four non-overlapping leftmost-longest spans.
    const s = try build(std.heap.page_allocator, &.{"a.*z|a"}, .{});
    var matches = try s.spanIterator(std.testing.allocator, "aaaa", 0);
    defer matches.deinit();
    for (0..4) |start| {
        const m = matches.next().?;
        try std.testing.expectEqual(start, m.start);
        try std.testing.expectEqual(start + 1, m.end);
    }
    try std.testing.expectEqual(@as(?Match, null), matches.next());
}

test "regex span iterator keeps multiline anchors" {
    const s = try build(std.heap.page_allocator, &.{"^a+$"}, .{ .multiline = true });
    var matches = try s.spanIterator(std.testing.allocator, "x\naaa\nx", 0);
    defer matches.deinit();
    const m = matches.next().?;
    try std.testing.expectEqual(@as(usize, 2), m.start);
    try std.testing.expectEqual(@as(usize, 5), m.end);
    try std.testing.expectEqual(@as(?Match, null), matches.next());
}

test "regex span iterator keeps leftmost-longest alternatives" {
    const s = try build(std.heap.page_allocator, &.{"a|aa"}, .{});
    var matches = try s.spanIterator(std.testing.allocator, "aaa", 0);
    defer matches.deinit();
    try std.testing.expectEqual(Match{ .start = 0, .end = 2 }, matches.next().?);
    try std.testing.expectEqual(Match{ .start = 2, .end = 3 }, matches.next().?);
    try std.testing.expectEqual(@as(?Match, null), matches.next());
}

test "alternation prefilter keeps shorter matches when longer branches fail" {
    const pa = std.heap.page_allocator;

    // The required-literal prefilter sees the longer branch first, but the
    // DFA must still choose the shorter valid branch at the same or an
    // overlapping start when that branch fails to match through its end.
    const same_start = try build(pa, &.{ "abc.*z", "abc" }, .{});
    try std.testing.expect(same_start.multi != null);
    try std.testing.expect(!same_start.multi_exact);
    var same_matches = try same_start.spanIterator(std.testing.allocator, "abc!", 0);
    defer same_matches.deinit();
    try std.testing.expectEqual(Match{ .start = 0, .end = 3 }, same_matches.next().?);
    try std.testing.expectEqual(@as(?Match, null), same_matches.next());

    const overlap = try build(pa, &.{ "abc.*z", "bc" }, .{});
    try std.testing.expect(overlap.multi != null);
    var overlap_matches = try overlap.spanIterator(std.testing.allocator, "abc!", 0);
    defer overlap_matches.deinit();
    try std.testing.expectEqual(Match{ .start = 1, .end = 3 }, overlap_matches.next().?);
    try std.testing.expectEqual(@as(?Match, null), overlap_matches.next());

    // With -w, reject the earlier embedded `abc` and keep later valid `b`
    // branches. `_` remains an ASCII word byte, while punctuation delimits.
    const words = try build(pa, &.{ "abc", "b" }, .{ .fixed = true, .word = true });
    var word_matches = try words.spanIterator(std.testing.allocator, "xabc b! _b. (b)", 0);
    defer word_matches.deinit();
    try std.testing.expectEqual(Match{ .start = 5, .end = 6 }, word_matches.next().?);
    try std.testing.expectEqual(Match{ .start = 13, .end = 14 }, word_matches.next().?);
    try std.testing.expectEqual(@as(?Match, null), word_matches.next());
}

test "find: differential against naive for random haystacks" {
    var prng = std.Random.DefaultPrng.init(0x5eed_1234_5678_9abc);
    const rnd = prng.random();

    const alphabets = [_][]const u8{ "ab", "abc", "abcdefgh", "abcabcabc" };
    var iter: usize = 0;
    while (iter < 400) : (iter += 1) {
        const alphabet = alphabets[rnd.uintLessThan(usize, alphabets.len)];
        var hay_buf: [96]u8 = undefined;
        const hay_len = rnd.uintLessThan(usize, hay_buf.len + 1);
        for (hay_buf[0..hay_len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];

        var nd_buf: [8]u8 = undefined;
        const nd_len = rnd.uintLessThan(usize, nd_buf.len + 1);
        for (nd_buf[0..nd_len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];

        const hay = hay_buf[0..hay_len];
        const needle = nd_buf[0..nd_len];
        const searcher = Searcher.init(needle, .auto);

        var start: usize = 0;
        while (start <= hay_len) : (start += 1) {
            const want = naiveFind(hay, needle, start);
            const got_bm = Searcher.init(needle, .bmh).find(hay, start);
            const got_mc = Searcher.init(needle, .memchr).find(hay, start);
            const got_auto = searcher.find(hay, start);
            if (want != got_bm or want != got_mc or want != got_auto) {
                std.debug.print(
                    "\nMISMATCH hay={s} needle={s} start={d} want={?d} bmh={?d} memchr={?d} auto={?d}\n",
                    .{ hay, needle, start, want, got_bm, got_mc, got_auto },
                );
                return error.TestExpectedEqual;
            }
        }
    }
}

test "find: packed pair against naive, long haystacks and block edges" {
    var prng = std.Random.DefaultPrng.init(0x9a1c_ed00_2026_1112);
    const rnd = prng.random();
    const alphabets = [_][]const u8{ "ab", "etaoin", "const return self", "abcdefghijklmnopqrstuvwxyz_ \n" };
    var iter: usize = 0;
    while (iter < 3000) : (iter += 1) {
        const alphabet = alphabets[rnd.uintLessThan(usize, alphabets.len)];
        var hay_buf: [320]u8 = undefined;
        const hay_len = rnd.uintLessThan(usize, hay_buf.len + 1);
        for (hay_buf[0..hay_len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        var nd_buf: [40]u8 = undefined;
        const nd_len = 1 + rnd.uintLessThan(usize, nd_buf.len);
        for (nd_buf[0..nd_len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        const needle = nd_buf[0..nd_len];
        // Plant the needle where block edges fall (31, 32, 63, 64...) half
        // of the time, so candidates straddle the 32-byte blocks.
        if (rnd.boolean() and hay_len >= nd_len) {
            const edges = [_]usize{ 0, 1, 31, 32, 33, 63, 64, 95, 96, 127, 128 };
            const at = edges[rnd.uintLessThan(usize, edges.len)];
            if (at + nd_len <= hay_len) @memcpy(hay_buf[at .. at + nd_len], needle);
        }
        const hay = hay_buf[0..hay_len];
        const mc = Searcher.init(needle, .memchr);
        var start: usize = 0;
        while (start <= hay_len) : (start += 1 + rnd.uintLessThan(usize, 7)) {
            const want = naiveFind(hay, needle, start);
            const got = mc.find(hay, start);
            if (want != got) {
                std.debug.print("\nMISMATCH len={d} needle={s} start={d} want={?d} got={?d}\n", .{ hay_len, needle, start, want, got });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "find: triple anchor agrees with scalar across lengths and alignments" {
    const needle = "abcdefghijklmnopzqx";
    const s = Searcher.init(needle, .memchr);
    try std.testing.expect(s.has_triple);
    try std.testing.expectEqual(@as(u8, 'x'), s.rare3_byte);
    const lengths = [_]usize{ 0, 1, 15, 16, 31, 32, 33, 63, 64, 65 };
    const almost = "abcdefghijklmnopzqY";
    var storage: [32 + 65]u8 = undefined;
    var upper: [needle.len]u8 = undefined;
    for (needle, 0..) |b, i| upper[i] = std.ascii.toUpper(b);
    for (lengths) |len| {
        for (0..32) |misalignment| {
            const hay = storage[misalignment..][0..len];
            for (hay, 0..) |*b, i| b.* = almost[i % almost.len];
            if (len >= needle.len) @memcpy(hay[len - needle.len ..][0..needle.len], needle);

            var start: usize = 0;
            while (start <= hay.len) : (start += 1) {
                try std.testing.expectEqual(naiveFind(hay, needle, start), s.find(hay, start));
            }

            if (len > 0) {
                const z = len / 2;
                hay[z] = 0;
                const limit = std.mem.findScalarPos(u8, hay, 0, 0).?;
                const match = naiveFind(hay[0..limit], needle, 0);
                const want: ?Searcher.Hit = if (match) |m|
                    .{ .pos = m, .nul = false }
                else
                    .{ .pos = limit, .nul = true };
                try std.testing.expectEqual(want, s.findOrNul(hay, 0));
            }

            var ci = s;
            ci.icase = true;
            for (hay, 0..) |*b, i| b.* = almost[i % almost.len];
            if (len >= needle.len) @memcpy(hay[len - needle.len ..][0..needle.len], &upper);
            start = 0;
            while (start <= hay.len) : (start += 1) {
                try std.testing.expectEqual(naiveAsciiCiFind(hay, needle, start), ci.find(hay, start));
            }
            if (len > 0) {
                const z = len / 2;
                hay[z] = 0;
                const limit = std.mem.findScalarPos(u8, hay, 0, 0).?;
                const match = naiveAsciiCiFind(hay[0..limit], needle, 0);
                const want: ?Searcher.Hit = if (match) |m|
                    .{ .pos = m, .nul = false }
                else
                    .{ .pos = limit, .nul = true };
                try std.testing.expectEqual(want, ci.findOrNul(hay, 0));
            }
        }
    }
}

test "build: plain string keeps the literal fast path, flags select kernels" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    _ = a;
    // build() allocations are process-lifetime; use page_allocator here.
    const pa = std.heap.page_allocator;
    const lit = try build(pa, &.{"const"}, .{});
    try std.testing.expectEqual(Kind.literal, lit.kind);
    const dotted = try build(pa, &.{"a\\.b"}, .{});
    try std.testing.expectEqual(Kind.literal, dotted.kind);
    try std.testing.expectEqualStrings("a.b", dotted.needle);
    const ci = try build(pa, &.{"HeLLo"}, .{ .icase = true });
    try std.testing.expectEqual(@as(?usize, 4), ci.find("say hello", 0));
    try std.testing.expectEqual(@as(?usize, null), lit.find("say CONST", 0));
    const wd = try build(pa, &.{"cat"}, .{ .word = true });
    try std.testing.expectEqual(@as(?usize, null), wd.find("concatenate", 0));
    try std.testing.expectEqual(@as(?usize, 2), wd.find("a cat", 0));
    const re = try build(pa, &.{"fo+bar"}, .{});
    try std.testing.expectEqual(Kind.regex, re.kind);
    try std.testing.expectEqual(@as(?usize, 4), re.find("xxx\nfoobar\n", 0));
    const multi = try build(pa, &.{ "zzz", "bar" }, .{ .fixed = true });
    try std.testing.expectEqual(Kind.regex, multi.kind);
    try std.testing.expectEqual(@as(?usize, 4), multi.find("foo\nbar\n", 0));
    try std.testing.expectError(error.BadRegex, build(pa, &.{"a(b"}, .{}));

    // Unicode Latin-1 case-folding test (ñ, á, é, í, ó, ú)
    const latin_ci = try build(pa, &.{"ñandú"}, .{ .icase = true, .fixed = true });
    try std.testing.expectEqual(@as(?usize, 3), latin_ci.find("El ÑANDÚ veloz", 0));
    const latin_upper = try build(pa, &.{"ÁRBOL"}, .{ .icase = true, .fixed = true });
    try std.testing.expectEqual(@as(?usize, 3), latin_upper.find("un árbol verde", 0));
}

// ---------------------------------------------------------------------------
// Tests: -x whole-line matching and the empty-pattern-list (-f with an empty
// file) case.
// ---------------------------------------------------------------------------

test "build: -x matches whole lines only" {
    const pa = std.heap.page_allocator;
    const s = try build(pa, &.{"cat"}, .{ .line = true });
    try std.testing.expectEqual(Kind.regex, s.kind); // never the literal fast path
    try std.testing.expectEqual(@as(?usize, 0), s.find("cat", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("concatenate", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("cat ", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("a cat", 0));
    // works over a whole buffer: only the exact line answers
    try std.testing.expectEqual(@as(?usize, 0), s.find("cat\ndog\n", 0));
}

test "build: -x with -i folds the whole line" {
    const pa = std.heap.page_allocator;
    const s = try build(pa, &.{"CAT"}, .{ .line = true, .icase = true });
    try std.testing.expectEqual(@as(?usize, 0), s.find("cat", 0));
    try std.testing.expectEqual(@as(?usize, 0), s.find("CaT", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("scat", 0));
}

test "build: -x with -F is a real whole line" {
    const pa = std.heap.page_allocator;
    const s = try build(pa, &.{"a.b"}, .{ .line = true, .fixed = true });
    try std.testing.expectEqual(@as(?usize, 0), s.find("a.b", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("aXb", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("a.b and more", 0));
}

test "build: -x with several patterns ORs the anchors" {
    const pa = std.heap.page_allocator;
    const s = try build(pa, &.{ "cat", "dog" }, .{ .line = true });
    try std.testing.expectEqual(@as(?usize, 0), s.find("dog", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("hotdog", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("dog food", 0));
}

test "MultiLit: leftmost occurrence of any literal, against naive" {
    var prng = std.Random.DefaultPrng.init(0xa17e_0000_2026_1112);
    const rnd = prng.random();
    const alphabet = "abcde fgh";
    var iter: usize = 0;
    while (iter < 2000) : (iter += 1) {
        var lit_store: [6][6]u8 = undefined;
        var lits: [6][]const u8 = undefined;
        const nl = 2 + rnd.uintLessThan(usize, 5);
        for (0..nl) |k| {
            const len = 2 + rnd.uintLessThan(usize, 5);
            for (lit_store[k][0..len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
            lits[k] = lit_store[k][0..len];
        }
        const ml = MultiLit.init(lits[0..nl], false).?;
        var hay_buf: [300]u8 = undefined;
        const hay_len = rnd.uintLessThan(usize, hay_buf.len + 1);
        for (hay_buf[0..hay_len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        const hay = hay_buf[0..hay_len];
        var start: usize = 0;
        while (start <= hay_len) : (start += 1 + rnd.uintLessThan(usize, 9)) {
            var want: ?usize = null;
            for (lits[0..nl]) |lit| {
                if (naiveFind(hay, lit, start)) |w| {
                    if (want == null or w < want.?) want = w;
                }
            }
            const got = ml.find(hay, start);
            if (want != got) {
                std.debug.print("\nMISMATCH hay={s} start={d} want={?d} got={?d}\n", .{ hay, start, want, got });
                return error.TestExpectedEqual;
            }
        }
    }
    // Qualification rules.
    try std.testing.expect(MultiLit.init(&.{ "ab", "a" }, false) == null);
    try std.testing.expect(MultiLit.init(&.{}, false) == null);
    try std.testing.expectEqual(@as(usize, 1), MultiLit.init(&.{ "ab", "ab" }, false).?.count);
}

test "MultiLit -i: leftmost case-insensitive occurrence, against naive" {
    var prng = std.Random.DefaultPrng.init(0xa17e_2222_2026_1112);
    const rnd = prng.random();
    const alphabet = "aAbBcC dD_9";
    var iter: usize = 0;
    while (iter < 2000) : (iter += 1) {
        var lit_store: [5][5]u8 = undefined;
        var lits: [5][]const u8 = undefined;
        const nl = 2 + rnd.uintLessThan(usize, 4);
        for (0..nl) |k| {
            const len = 2 + rnd.uintLessThan(usize, 4);
            // Literals arrive lower-case from requiredLiteral(icase).
            for (lit_store[k][0..len]) |*c| c.* = std.ascii.toLower(alphabet[rnd.uintLessThan(usize, alphabet.len)]);
            lits[k] = lit_store[k][0..len];
        }
        const ml = MultiLit.init(lits[0..nl], true).?;
        var hay_buf: [260]u8 = undefined;
        const hay_len = rnd.uintLessThan(usize, hay_buf.len + 1);
        for (hay_buf[0..hay_len]) |*c| c.* = alphabet[rnd.uintLessThan(usize, alphabet.len)];
        const hay = hay_buf[0..hay_len];
        var start: usize = 0;
        while (start <= hay_len) : (start += 1 + rnd.uintLessThan(usize, 9)) {
            var want: ?usize = null;
            var q = start;
            outer: while (q < hay_len) : (q += 1) {
                for (lits[0..nl]) |lit| {
                    if (q + lit.len <= hay_len and std.ascii.eqlIgnoreCase(hay[q .. q + lit.len], lit)) {
                        want = q;
                        break :outer;
                    }
                }
            }
            const got = ml.find(hay, start);
            if (want != got) {
                std.debug.print("\nMISMATCH -i hay={s} start={d} want={?d} got={?d}\n", .{ hay, start, want, got });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "build: alternation prefilter gives the same lines as the plain DFA" {
    const pa = std.heap.page_allocator;
    var prng = std.Random.DefaultPrng.init(0xa17e_1111_2026_1112);
    const rnd = prng.random();
    const words = [_][]const u8{ "webgpu", "wgpu", "dawn", "foo", "bar", "baz", "qux", "ab", "abc" };
    const pats = [_][]const []const u8{
        &.{"webgpu|wgpu|dawn"}, &.{ "foo", "bar" }, &.{"fo+|ba[rz]"},     &.{ "ab", "abc", "qux" },
        &.{"(foo|bar)baz"},     &.{"^foo|bar$"},    &.{ "wgpu", "da.n" }, &.{"foo\\b|\\bbar"},
    };
    const flag_sets = [_]BuildOptions{ .{}, .{ .word = true }, .{ .line = true }, .{ .icase = true }, .{ .icase = true, .word = true }, .{ .fixed = true }, .{ .fixed = true, .icase = true } };
    for (pats) |pat| for (flag_sets) |fl| {
        const with = try build(pa, pat, fl);
        var without = with;
        without.multi = null;
        var hay_buf: [2048]u8 = undefined;
        var iter: usize = 0;
        while (iter < 60) : (iter += 1) {
            var len: usize = 0;
            while (len < 1500) {
                const w = if (rnd.uintLessThan(u8, 3) == 0) words[rnd.uintLessThan(usize, words.len)] else "xyz";
                if (len + w.len + 1 > hay_buf.len) break;
                @memcpy(hay_buf[len .. len + w.len], w);
                // Mixed case, so the -i flag sets exercise the folding.
                for (hay_buf[len .. len + w.len]) |*c| {
                    if (rnd.uintLessThan(u8, 3) == 0) c.* = std.ascii.toUpper(c.*);
                }
                len += w.len;
                hay_buf[len] = if (rnd.uintLessThan(u8, 6) == 0) '\n' else ' ';
                len += 1;
            }
            const hay = hay_buf[0..len];
            var pos: usize = 0;
            while (pos < hay.len) {
                const a = with.find(hay, pos);
                const b = without.find(hay, pos);
                if (a != b) {
                    std.debug.print("\nMISMATCH pat={s} pos={d} multi={?d} dfa={?d}\n", .{ pat[0], pos, a, b });
                    return error.TestExpectedEqual;
                }
                const nxt = a orelse break;
                pos = (std.mem.findScalarPos(u8, hay, nxt, '\n') orelse hay.len) + 1;
            }
        }
    };
    // The prefilter is installed for alternations and not for -i.
    try std.testing.expect((try build(pa, &.{"webgpu|wgpu|dawn"}, .{})).multi != null);
    try std.testing.expect((try build(pa, &.{ "foo", "bar" }, .{})).multi != null);
    try std.testing.expect((try build(pa, &.{"webgpu|wgpu"}, .{ .icase = true })).multi != null);
    try std.testing.expect((try build(pa, &.{"a|bc"}, .{})).multi == null); // 1-byte literal
    // Exact branches skip the DFA; anything else (a class, -w, -x) keeps it.
    try std.testing.expect((try build(pa, &.{"webgpu|wgpu|dawn"}, .{})).multi_exact);
    try std.testing.expect((try build(pa, &.{ "foo", "bar" }, .{ .fixed = true })).multi_exact);
    try std.testing.expect((try build(pa, &.{"webgpu|wgpu"}, .{ .icase = true })).multi_exact);
    try std.testing.expect(!(try build(pa, &.{"fo+|bar"}, .{})).multi_exact);
    try std.testing.expect(!(try build(pa, &.{"(foo|bar)baz"}, .{})).multi_exact);
    try std.testing.expect(!(try build(pa, &.{ "foo", "bar" }, .{ .word = true })).multi_exact);
    try std.testing.expect(!(try build(pa, &.{ "foo", "bar" }, .{ .line = true })).multi_exact);
}

test "build: no patterns selects nothing (-f with an empty file)" {
    const pa = std.heap.page_allocator;
    const s = try build(pa, &.{}, .{});
    try std.testing.expectEqual(Kind.never, s.kind);
    try std.testing.expectEqual(@as(?usize, null), s.find("anything", 0));
    try std.testing.expectEqual(@as(?usize, null), s.find("", 0));
    // and it is NOT the same as an empty pattern, which matches every line
    const empty = try build(pa, &.{""}, .{});
    try std.testing.expectEqual(Kind.literal, empty.kind);
    try std.testing.expectEqual(@as(?usize, 0), empty.find("", 0));
}

test "-i literal: Latin-1 folds only inside C3 xx (no Ā=Ġ, Ł=š, raw 0x80=0xA0)" {
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    const T = struct {
        fn hit(al: Allocator, pat: []const u8, hay: []const u8) !bool {
            const s = try build(al, &.{pat}, .{ .icase = true, .fixed = true });
            return s.find(hay, 0) != null;
        }
    };
    try std.testing.expect(try T.hit(a, "À", "xàx"));
    try std.testing.expect(try T.hit(a, "ñandú", "ÑANDÚ"));
    try std.testing.expect(!try T.hit(a, "Ā", "Ġ"));
    try std.testing.expect(!try T.hit(a, "ā", "ġ"));
    try std.testing.expect(!try T.hit(a, "Ł", "š"));
    try std.testing.expect(!try T.hit(a, "x\x80y", "x\xa0y"));
    try std.testing.expect(try T.hit(a, "x\x80y", "X\x80Y"));
    // A raw continuation byte still matches itself after a C3 in the text.
    try std.testing.expect(try T.hit(a, "\x80", "\xc3\x80"));
}

test "retunedFor: the anchor pair follows the buffer's real byte frequencies" {
    const pa = std.heap.page_allocator;
    // 2 MiB of "kamikaze" lines with a rare "HIT kamikaze": the static table
    // anchors on z+k (rare in code, everywhere here); the sample must not.
    const n = 2 << 20;
    const buf = try pa.alloc(u8, n);
    defer pa.free(buf);
    const line = "the kamikaze swarm kamikaze\n";
    var i: usize = 0;
    while (i + line.len <= n) : (i += line.len) @memcpy(buf[i..][0..line.len], line);
    @memset(buf[i..], '\n');
    const hits = [_]usize{ 7, 40_001, 1_000_003, n - 100 };
    for (hits) |h| @memcpy(buf[h..][0..12], "HIT kamikaze");

    const s = Searcher.init("HIT kamikaze", .auto);
    try std.testing.expect(s.rarest_byte == 'z' or s.rare2_byte == 'z');
    const t = s.retunedFor(buf).?;
    for ([_]u8{ t.rarest_byte, t.rare2_byte }) |b| try std.testing.expect(b == 'H' or b == 'I' or b == 'T');
    // Same answers as the static pair, from every start.
    var pos: usize = 0;
    var found: usize = 0;
    while (s.find(buf, pos)) |m| {
        try std.testing.expectEqual(@as(?usize, m), t.find(buf, pos));
        found += 1;
        pos = m + 1;
    }
    try std.testing.expectEqual(t.find(buf, pos), null);
    try std.testing.expectEqual(hits.len, found);
    // Small buffers: untouched.
    try std.testing.expect(s.retunedFor(buf[0 .. Searcher.retune_min_bytes - 1]) == null);

    // -i: one anchor, chosen by both cases together ("kamikaze" has none of
    // h/i/t... except the i: so h or t).
    const ci = try build(pa, &.{"HIT KAMIKAZE"}, .{ .fixed = true, .icase = true });
    try std.testing.expectEqual(Kind.literal, ci.kind);
    const cit = ci.retunedFor(buf).?;
    try std.testing.expect(cit.rarest_byte == 'h' or cit.rarest_byte == 't');
    // Regex: through its literal prefilter.
    const rx = try build(pa, &.{"HIT kamikaze[0-9]*"}, .{});
    try std.testing.expect(rx.prefilter != null);
    var pf_store: Searcher = undefined;
    const rxt = rx.retunedRegex(buf, &pf_store).?;
    try std.testing.expect(rxt.prefilter.? == &pf_store);
    for ([_]u8{ pf_store.rarest_byte, pf_store.rare2_byte }) |b| try std.testing.expect(b == 'H' or b == 'I' or b == 'T');
    // Every variant finds exactly the same lines as its untuned twin.
    const pairs = [_][2]*const Searcher{ .{ &ci, &cit }, .{ &rx, &rxt } };
    for (pairs) |pr| {
        var p2: usize = 0;
        var hits_found: usize = 0;
        while (pr[0].find(buf, p2)) |m| {
            try std.testing.expectEqual(@as(?usize, m), pr[1].find(buf, p2));
            hits_found += 1;
            p2 = (std.mem.findScalarPos(u8, buf, m, '\n') orelse buf.len) + 1;
        }
        try std.testing.expectEqual(@as(?usize, null), pr[1].find(buf, p2));
        try std.testing.expectEqual(hits.len, hits_found);
    }
}

test "retunedFor: long literals retain a distinct third verification anchor" {
    const pa = std.heap.page_allocator;
    const needle = "abcdefghijklmnopzqx";
    const almost = "abcdefghijklmnopzqY\n";
    const buf = try pa.alloc(u8, Searcher.retune_min_bytes);
    defer pa.free(buf);
    var i: usize = 0;
    while (i + almost.len <= buf.len) : (i += almost.len) @memcpy(buf[i..][0..almost.len], almost);
    @memset(buf[i..], '\n');
    const hits = [_]usize{ 101, 100_003, 500_007, 900_011 };
    for (hits) |h| @memcpy(buf[h..][0..needle.len], needle);

    const s = Searcher.init(needle, .memchr);
    try std.testing.expect(s.has_triple);
    const tuned = s.retunedFor(buf).?;
    try std.testing.expect(tuned.has_triple);
    try std.testing.expect(tuned.rarest_offset != tuned.rare2_offset);
    try std.testing.expect(tuned.rarest_offset != tuned.rare3_offset);
    try std.testing.expect(tuned.rare2_offset != tuned.rare3_offset);

    var pos: usize = 0;
    var found: usize = 0;
    while (s.find(buf, pos)) |m| {
        try std.testing.expectEqual(@as(?usize, m), tuned.find(buf, pos));
        found += 1;
        pos = m + 1;
    }
    try std.testing.expectEqual(@as(?usize, null), tuned.find(buf, pos));
    try std.testing.expectEqual(hits.len, found);
}

test "findOrNul: the first occurrence or the first NUL, against a naive scan" {
    var prng = std.Random.DefaultPrng.init(0x0b17_2026_1112);
    const rnd = prng.random();
    var buf: [600]u8 = undefined;
    const needles = [_][]const u8{ "ab", "abc", "HIT kamikaze", "zz", "a\x01b" };
    var iter: usize = 0;
    while (iter < 4000) : (iter += 1) {
        const len = rnd.uintLessThan(usize, buf.len);
        for (buf[0..len]) |*c| c.* = "abcHIT kmzez\n\x01"[rnd.uintLessThan(usize, 14)];
        const nnul = rnd.uintLessThan(usize, 3);
        for (0..nnul) |_| {
            if (len > 0) buf[rnd.uintLessThan(usize, len)] = 0;
        }
        const hay = buf[0..len];
        for (needles) |nd| {
            const s = Searcher.init(nd, .memchr);
            try std.testing.expect(s.supportsFindOrNul());
            const start = if (len == 0) 0 else rnd.uintLessThan(usize, len + 1);
            // Naive: the first NUL at or after start; the first occurrence
            // that ends before it.
            const z = std.mem.findScalarPos(u8, hay, start, 0);
            const lim = z orelse hay.len;
            const m = if (start <= lim) std.mem.find(u8, hay[start..lim], nd) else null;
            const want: ?Searcher.Hit = if (m) |k| .{ .pos = start + k, .nul = false } else if (z) |zz| .{ .pos = zz, .nul = true } else null;
            const got = s.findOrNul(hay, start);
            if (!std.meta.eql(want, got)) {
                std.debug.print("\nfindOrNul nd={s} start={d} want={any} got={any}\n", .{ nd, start, want, got });
                return error.TestExpectedEqual;
            }
        }
    }
}

test "findOrNul: -i and -w literals, against find on the NUL-free prefix" {
    const pa = std.heap.page_allocator;
    var prng = std.Random.DefaultPrng.init(0x0b17_2026_1113);
    const rnd = prng.random();
    var buf: [700]u8 = undefined;
    const opts = [_]BuildOptions{ .{ .fixed = true, .icase = true }, .{ .fixed = true, .word = true }, .{ .fixed = true, .icase = true, .word = true } };
    const needles = [_][]const u8{ "ab", "hIt", "Hit kami", "zz" };
    for (opts) |o| for (needles) |nd| {
        const s = try build(pa, &.{nd}, o);
        try std.testing.expect(s.supportsFindOrNul());
        var iter: usize = 0;
        while (iter < 800) : (iter += 1) {
            const len = rnd.uintLessThan(usize, buf.len);
            for (buf[0..len]) |*c| c.* = "abHhIiTt kmz_\n"[rnd.uintLessThan(usize, 14)];
            for (0..rnd.uintLessThan(usize, 3)) |_| {
                if (len > 0) buf[rnd.uintLessThan(usize, len)] = 0;
            }
            const hay = buf[0..len];
            const start = rnd.uintLessThan(usize, len + 1);
            const z = std.mem.findScalarPos(u8, hay, start, 0);
            const m = s.find(hay[0 .. z orelse len], start);
            const want: ?Searcher.Hit = if (m) |k| .{ .pos = k, .nul = false } else if (z) |zz| .{ .pos = zz, .nul = true } else null;
            const got = s.findOrNul(hay, start);
            if (!std.meta.eql(want, got)) {
                std.debug.print("\nfindOrNul -i/-w nd={s} icase={} word={} start={d} want={any} got={any}\n", .{ nd, o.icase, o.word, start, want, got });
                return error.TestExpectedEqual;
            }
        }
    };
}

test "findOrNul: regex without required literal, against find on NUL-free lines" {
    const pa = std.heap.page_allocator;
    var prng = std.Random.DefaultPrng.init(0x0b17_2026_1114);
    const rnd = prng.random();
    var buf: [700]u8 = undefined;
    const pats = [_][]const u8{
        "a+b",
        "foo|b.r",
        "^x*y",
        "a.*b$",
        "\\b[a-z]+\\b",
        "a*",
    };
    const opts = [_]BuildOptions{
        .{ .fixed = false },
        .{ .fixed = false, .icase = true },
        .{ .fixed = false, .crlf = true },
    };
    for (opts) |o| for (pats) |pat| {
        const s = try build(pa, &.{pat}, o);
        try std.testing.expect(s.supportsFindOrNul());
        try std.testing.expect(s.multi == null and s.prefilter == null);
        var iter: usize = 0;
        while (iter < 400) : (iter += 1) {
            const len = rnd.uintLessThan(usize, buf.len);
            for (buf[0..len]) |*c| c.* = "abfoxyr \r\n"[rnd.uintLessThan(usize, 10)];
            for (0..rnd.uintLessThan(usize, 3)) |_| {
                if (len > 0) buf[rnd.uintLessThan(usize, len)] = 0;
            }
            const hay = buf[0..len];
            const start = if (len == 0) 0 else rnd.uintLessThan(usize, len + 1);
            const z = std.mem.findScalarPos(u8, hay, start, 0);
            const nul_ls = if (z) |zz|
                (if (std.mem.findScalarLast(u8, hay[start..zz], '\n')) |k| start + k + 1 else start)
            else
                len;
            const want_before_nul_line = if (z != null and start >= nul_ls) null else s.find(hay[0..nul_ls], start);
            const got = s.findOrNul(hay, start);
            if (want_before_nul_line) |m| {
                // Any match on a NUL-free line before the NUL line must match identically.
                try std.testing.expectEqual(@as(?Searcher.Hit, .{ .pos = m, .nul = false }), got);
            } else if (z) |zz| {
                // Either NUL was reported at zz, or a match started on the NUL line itself
                // (at nul_ls) before hitting zz — scan.zig's lineEndOrNul drops that line.
                const g = got orelse return error.TestExpectedEqual;
                if (g.nul) {
                    try std.testing.expectEqual(zz, g.pos);
                } else {
                    try std.testing.expectEqual(nul_ls, g.pos);
                }
            } else {
                try std.testing.expectEqual(@as(?Searcher.Hit, null), got);
            }
        }
    };
}

test "findOrNul: prefiltered -i -e regexes keep a match before same-line NUL" {
    const pa = std.heap.page_allocator;
    const filtered = try build(pa, &.{ "Alpha.*Omega", "Kappa.*Sigma" }, .{ .icase = true });
    try std.testing.expect(filtered.multi != null);
    try std.testing.expect(!filtered.multi_exact);
    try std.testing.expect(filtered.supportsFindOrNul());

    // The candidate and the NUL straddle SIMD edges in both directions.
    // The equivalent DFA-only search is the reference path.
    var plain = filtered;
    plain.multi = null;
    plain.multi_exact = false;
    plain.prefilter = null;
    try std.testing.expect(plain.supportsFindOrNul());
    const text = "aLpHa-middle-oMeGa";
    for ([_]usize{ 0, 1, 29, 30, 31, 32, 33, 61, 62, 63, 64, 65, 93, 94, 95, 96, 97, 125, 126, 127, 128 }) |at| {
        var hay_buf: [192]u8 = undefined;
        @memset(&hay_buf, 'x');
        @memcpy(hay_buf[at .. at + text.len], text);
        const nul_at = at + text.len;
        hay_buf[nul_at] = 0;
        const hay = hay_buf[0 .. nul_at + 16];
        const want = plain.findOrNul(hay, 0);
        const got = filtered.findOrNul(hay, 0);
        try std.testing.expectEqual(@as(?Searcher.Hit, .{ .pos = 0, .nul = false }), want);
        try std.testing.expectEqual(want, got);
    }
}

test "build: -z and -U take no line-splitting literal prefilter" {
    const pa = std.heap.page_allocator;
    // Without -z/-U the long literal still gets its prefilter.
    try std.testing.expect((try build(pa, &.{"foo.bar"}, .{})).prefilter != null);
    const z = try build(pa, &.{"foo.bar"}, .{ .null_data = true });
    try std.testing.expect(z.prefilter == null);
    try std.testing.expectEqual(@as(?usize, 0), z.find("foo\nbar", 0));
    const zb = try build(pa, &.{"^bar"}, .{ .null_data = true });
    try std.testing.expectEqual(@as(?usize, null), zb.find("foo\nbar", 0));
    try std.testing.expect((try build(pa, &.{"foo.bar"}, .{ .multiline = true })).prefilter == null);
}

test "canMatchNewline: what makes -U search the whole buffer as one record" {
    const pa = std.heap.page_allocator;
    try std.testing.expect((try build(pa, &.{"fo+\\nbar"}, .{ .multiline = true })).canMatchNewline());
    try std.testing.expect((try build(pa, &.{"a[^x]b"}, .{ .multiline = true })).canMatchNewline());
    try std.testing.expect(!(try build(pa, &.{"fo+"}, .{ .multiline = true })).canMatchNewline());
    try std.testing.expect(!(try build(pa, &.{"a[^x]b"}, .{})).canMatchNewline());
    try std.testing.expect((try build(pa, &.{"foo\\nbar"}, .{ .multiline = true })).canMatchNewline());
    try std.testing.expect(!(try build(pa, &.{"foo"}, .{ .multiline = true })).canMatchNewline());
}

test "Unicode simple folding: exact spans, KMP overlap, invalid bytes and smart case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pats = [_][]const u8{ "κόσμος", "Привет", "𐐀", "ß", "ſ", "k", "K", "σΣς" };
    const texts = [_][]const u8{ "ΚΌΣΜΟΣ", "ПРИВЕТ", "𐐨", "ẞ", "S", "K", "K", "Σςσ" };
    for (pats, texts) |pat, hay| {
        const lit = try build(a, &.{pat}, .{ .icase = true });
        const full = try build(a, &.{pat}, .{ .icase = true, .line = true, .fixed = true });
        try std.testing.expectEqual(Match{ .start = 0, .end = hay.len }, lit.matchSpan(hay, 0).?);
        try std.testing.expectEqual(Match{ .start = 0, .end = hay.len }, full.matchSpan(hay, 0).?);
    }
    const s = try build(a, &.{"kkσ"}, .{ .icase = true, .fixed = true });
    try std.testing.expectEqual(Match{ .start = 4, .end = 10 }, s.matchSpan("\xffKkKς", 0).?);
    const re = try build(a, &.{ "^κόσμοσ+$", "^привет$" }, .{ .icase = true });
    try std.testing.expect(re.find("ΚΌΣΜΟΣΣ", 0) != null);
    try std.testing.expect(re.find("ПРИВЕТ", 0) != null);
    try std.testing.expect(casefold.hasUpper("яΣ"));
    try std.testing.expect(!casefold.hasUpper("κόσμοςя"));
    try std.testing.expect((try build(a, &.{"ß"}, .{ .icase = true })).find("ss", 0) == null);
}

test "Unicode spanIterator keeps byte offsets across variable-width case folds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try build(arena.allocator(), &.{"kKk"}, .{ .icase = true, .fixed = true });
    var matches = try s.spanIterator(std.testing.allocator, "KKk KkK", 0);
    defer matches.deinit();
    try std.testing.expectEqual(Match{ .start = 0, .end = 5 }, matches.next().?);
    try std.testing.expectEqual(Match{ .start = 6, .end = 13 }, matches.next().?);
    try std.testing.expectEqual(@as(?Match, null), matches.next());
}
