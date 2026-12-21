//! Small line-oriented regex engine for zigrep.
//!
//! Pipeline: pattern bytes -> AST -> Thompson NFA (`Program`, immutable and
//! shared by every thread) -> lazily built DFA (`Dfa`, one per thread, cached
//! in a threadlocal). A scan is one table lookup per input byte and never
//! backtracks, so the cost is linear in the haystack. Match boundaries use a
//! reverse dynamic-programming pass over the same NFA, also linear in the
//! haystack for a fixed compiled pattern.
//!
//! The engine answers whether a line matches and, when requested, tracks
//! leftmost-longest match boundaries. It does not track captures.
//!
//! Supported syntax (ERE-like, the same dialect as `rg`):
//!   literals   .   [abc] [^a-z] [[:alpha:]]   \d \D \w \W \s \S   \n \t \r
//!   groups     (re)  (?:re)        alternation  a|b
//!   repeats    *  +  ?  {n}  {n,}  {n,m}   (a trailing `?` is accepted and ignored)
//!   anchors    ^  $   (line anchors; every haystack is split on '\n')
//!   escapes    \. \\ \( \) \[ \] \{ \} \* \+ \? \| \^ \$ \/ \- ...
//!   word boundaries  \b  \B   (zero-width, resolved in the NFA closure)
//! Not supported (reported as errors, never silently mis-matched):
//! back-references, lookaround. `.` and classes work on bytes, so a multi-byte
//! UTF-8 character is several bytes. Literal atoms support Unicode simple folding.
const casefold = @import("casefold.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Set = [256]bool;

pub const CompileError = error{ BadRegex, OutOfMemory };

/// Human readable reason for the last `BadRegex` on this thread.
pub threadlocal var last_error: []const u8 = "";

fn fail(msg: []const u8) CompileError {
    last_error = msg;
    return error.BadRegex;
}

// ---------------------------------------------------------------------------
// AST
// ---------------------------------------------------------------------------

pub const inf: u32 = std.math.maxInt(u32);

pub const Node = union(enum) {
    empty,
    set: Set,
    bol,
    eol,
    wb,
    nwb,
    /// `\<` / `\>` (GNU grep, rg): start / end of a word.
    ws,
    we,
    /// `-w` edges (GNU grep): `wl` holds where the byte before is not a word
    /// byte (or at a line start), `wr` where the byte after is not one (or
    /// at a line end). Zero-width, so the separators stay out of the match.
    wl,
    wr,
    cat: []*Node,
    alt: []*Node,
    rep: struct { child: *Node, min: u32, max: u32 },
};

const Parser = struct {
    a: Allocator, // arena
    src: []const u8,
    i: usize = 0,
    icase: bool,
    dot_newline: bool = false,
    /// `-U`: classes keep `\n` (see `parseClass`).
    multiline: bool = false,
    depth: u32 = 0,

    fn peek(self: *Parser) ?u8 {
        return if (self.i < self.src.len) self.src[self.i] else null;
    }

    fn newNode(self: *Parser, n: Node) CompileError!*Node {
        const p = try self.a.create(Node);
        p.* = n;
        return p;
    }

    fn byteSet(self: *Parser, c: u8) Set {
        var s: Set = @splat(false);
        s[c] = true;
        if (self.icase) {
            if (c >= 'a' and c <= 'z') s[c - 32] = true;
            if (c >= 'A' and c <= 'Z') s[c + 32] = true;
        }
        return s;
    }

    fn parseAlt(self: *Parser) CompileError!*Node {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 200) return fail("regex nested too deeply");
        var branches: std.ArrayList(*Node) = .empty;
        try branches.append(self.a, try self.parseCat());
        while (true) {
            if (self.peek() == '|') {
                self.i += 1;
                try branches.append(self.a, try self.parseCat());
            } else {
                break;
            }
        }
        if (branches.items.len == 1) return branches.items[0];
        return self.newNode(.{ .alt = branches.items });
    }

    fn parseCat(self: *Parser) CompileError!*Node {
        var items: std.ArrayList(*Node) = .empty;
        while (self.peek()) |c| {
            if (c == '|' or c == ')') break;
            const n = try self.parseRepeat();
            // Flatten plain groups so literal runs stay contiguous.
            switch (n.*) {
                .cat => |kids| try items.appendSlice(self.a, kids),
                else => try items.append(self.a, n),
            }
        }
        if (items.items.len == 0) return self.newNode(.empty);
        if (items.items.len == 1) return items.items[0];
        return self.newNode(.{ .cat = items.items });
    }

    fn parseNumber(self: *Parser) CompileError!?u32 {
        const st = self.i;
        var v: u64 = 0;
        while (self.peek()) |c| {
            if (c < '0' or c > '9') break;
            const digit: u64 = c - '0';
            // Bound explicit counts by the compiler's node budget. The
            // reserved infinity marker must only come from an open range.
            if (v > (max_nfa_nodes - digit) / 10) {
                return fail("repeat count too large");
            }
            v = v * 10 + digit;
            self.i += 1;
        }
        if (self.i == st) return null;
        return @intCast(v);
    }

    fn parseRepeat(self: *Parser) CompileError!*Node {
        var atom = try self.parseAtom();
        var quantified = false;
        while (self.peek()) |c| {
            var mn: u32 = 0;
            var mx: u32 = inf;
            switch (c) {
                '*' => self.i += 1,
                '+' => {
                    mn = 1;
                    self.i += 1;
                },
                '?' => {
                    mx = 1;
                    self.i += 1;
                },
                '{' => {
                    const save = self.i;
                    self.i += 1;
                    const a = try self.parseNumber();
                    if (a == null) {
                        self.i = save;
                        break; // literal '{' handled by the next parseAtom
                    }
                    mn = a.?;
                    mx = mn;
                    if (self.peek() == ',') {
                        self.i += 1;
                        mx = (try self.parseNumber()) orelse inf;
                    }
                    if (self.peek() != '}') {
                        self.i = save;
                        break;
                    }
                    self.i += 1;
                    if (mx != inf and mx < mn) return fail("bad repeat range {n,m}");
                },
                else => break,
            }
            // A second postfix operator would add another recursive AST
            // layer without crossing the parser's group-depth limit.
            if (quantified) return fail("multiple repeat operators");
            quantified = true;
            // lazy / possessive suffix has no effect on "does the line match"
            if (self.peek() == '?') self.i += 1;
            atom = try self.newNode(.{ .rep = .{ .child = atom, .min = mn, .max = mx } });
        }
        return atom;
    }

    fn classSet(name: []const u8) ?Set {
        var s: Set = @splat(false);
        for (0..256) |ci| {
            const c: u8 = @intCast(ci);
            const ok = if (std.mem.eql(u8, name, "alpha")) std.ascii.isAlphabetic(c) else if (std.mem.eql(u8, name, "digit")) std.ascii.isDigit(c) else if (std.mem.eql(u8, name, "alnum")) std.ascii.isAlphanumeric(c) else if (std.mem.eql(u8, name, "upper")) std.ascii.isUpper(c) else if (std.mem.eql(u8, name, "lower")) std.ascii.isLower(c) else if (std.mem.eql(u8, name, "space")) (std.ascii.isWhitespace(c)) else if (std.mem.eql(u8, name, "punct")) (std.ascii.isPrint(c) and !std.ascii.isAlphanumeric(c) and c != ' ') else if (std.mem.eql(u8, name, "xdigit")) std.ascii.isHex(c) else if (std.mem.eql(u8, name, "word")) (std.ascii.isAlphanumeric(c) or c == '_') else if (std.mem.eql(u8, name, "blank")) (c == ' ' or c == '\t') else if (std.mem.eql(u8, name, "cntrl")) (c < 0x20 or c == 0x7f) else if (std.mem.eql(u8, name, "graph")) (c >= 0x21 and c <= 0x7e) else if (std.mem.eql(u8, name, "print")) (c >= 0x20 and c <= 0x7e) else return null;
            if (ok) {
                s[c] = true;
            }
        }
        return s;
    }

    fn shorthand(c: u8) ?Set {
        var s: Set = @splat(false);
        const neg = std.ascii.isUpper(c);
        const lc = std.ascii.toLower(c);
        for (0..256) |ci| {
            const b: u8 = @intCast(ci);
            const in = switch (lc) {
                'd' => std.ascii.isDigit(b),
                'w' => std.ascii.isAlphanumeric(b) or b == '_',
                's' => b == ' ' or b == '\t' or b == '\r' or b == 0x0b or b == 0x0c or b == '\n',
                else => return null,
            };
            s[b] = if (neg) !in else in;
        }
        return s;
    }

    fn escapeByte(self: *Parser, c: u8) CompileError!u8 {
        _ = self;
        return switch (c) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            '0' => 0,
            else => if (std.ascii.isAlphanumeric(c))
                fail("unsupported escape (use -P for back-references and lookaround; \\b and \\B ARE)")
            else
                c,
        };
    }

    fn parseClass(self: *Parser) CompileError!*Node {
        // self.i is just past '['
        var negate = false;
        var wants_newline = false;
        if (self.peek() == '^') {
            negate = true;
            self.i += 1;
        }
        var set: Set = @splat(false);
        var first = true;
        while (true) {
            const c = self.peek() orelse return fail("unterminated [ class");
            if (c == ']' and !first) {
                self.i += 1;
                break;
            }
            first = false;
            var lo: u8 = undefined;
            if (c == '[' and self.i + 1 < self.src.len and self.src[self.i + 1] == ':') {
                const rest = self.src[self.i + 2 ..];
                const end = std.mem.find(u8, rest, ":]") orelse return fail("unterminated [:class:]");
                const cs = classSet(rest[0..end]) orelse return fail("unknown [:class:] name");
                if (std.mem.eql(u8, rest[0..end], "space")) wants_newline = true;
                for (0..256) |k| if (cs[k]) {
                    set[k] = true;
                };
                self.i += 2 + end + 2;
                continue;
            } else if (c == '\\') {
                self.i += 1;
                const e = self.peek() orelse return fail("trailing backslash");
                self.i += 1;
                if (shorthand(e)) |sh| {
                    if (e == 's' or e == 'S' or e == 'W') wants_newline = true;
                    for (0..256) |k| if (sh[k]) {
                        set[k] = true;
                    };
                    continue;
                }
                if (e == 'n') wants_newline = true;
                lo = try self.escapeByte(e);
            } else {
                lo = c;
                self.i += 1;
            }
            var hi = lo;
            if (self.peek() == '-' and self.i + 1 < self.src.len and self.src[self.i + 1] != ']') {
                self.i += 1;
                var h = self.src[self.i];
                self.i += 1;
                if (h == '\\') {
                    const e = self.peek() orelse return fail("trailing backslash");
                    self.i += 1;
                    h = try self.escapeByte(e);
                }
                hi = h;
                if (hi < lo) return fail("invalid range in [ class");
            }
            var k: usize = lo;
            while (k <= hi) : (k += 1) set[k] = true;
        }
        if (self.icase) {
            for ('a'..'z' + 1) |ch| {
                const l: u8 = @intCast(ch);
                if (set[l] or set[l - 32]) {
                    set[l] = true;
                    set[l - 32] = true;
                }
            }
        }
        if (negate) {
            for (0..256) |k| set[k] = !set[k];
        }
        // A line never contains '\n'... unless the class asked for it: `[\s\S]`
        // is THE way to cross a newline with `-U`, so the pruning must not eat
        // the newline the pattern explicitly included.
        // With `-U` the haystack is the whole buffer and a class means what it
        // says, as in rg: `[^x]` matches `\n` too. Pruning it made `a[^x]b`
        // miss "a\nb" (rg -U finds it). Only `.` stays on its line there.
        if (!self.dot_newline and !self.multiline and !wants_newline) set['\n'] = false;
        return self.newNode(.{ .set = set });
    }

    // Compile a scalar's equivalents as complete UTF-8 alternatives.
    // Byte classes must never mix prefixes and suffixes from different scalars.
    fn literalAtom(self: *Parser, b: u8) CompileError!*Node {
        if (self.icase and casefold.needsWide(b)) {
            var end = self.i - 1;
            const cp = casefold.read(self.src, &end);
            if (cp <= 0x10ffff) {
                self.i = end;
                var buf: [4]u21 = undefined;
                const variants = casefold.equivalents(cp, &buf);
                const nodes = try self.a.alloc(*Node, variants.len);
                for (variants, nodes) |variant, *node| {
                    var bytes: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(variant, &bytes) catch unreachable;
                    node.* = try literalNode(self.a, bytes[0..len], false);
                }
                return altOf(self.a, nodes);
            }
        }
        return self.newNode(.{ .set = self.byteSet(b) });
    }

    fn parseAtom(self: *Parser) CompileError!*Node {
        const c = self.peek().?;
        self.i += 1;
        switch (c) {
            '(' => {
                if (self.i + 1 < self.src.len and self.src[self.i] == '?' and self.src[self.i + 1] == ':') {
                    self.i += 2;
                } else if (self.peek() == '?') {
                    return fail("unsupported group syntax (?...): use -P for lookaround");
                }
                const inner = try self.parseAlt();
                if (self.peek() != ')') return fail("unclosed group (");
                self.i += 1;
                return inner;
            },
            ')' => return fail("unmatched )"),
            '*', '+', '?' => return fail("nothing to repeat"),
            '.' => {
                var s: Set = @splat(true);
                if (!self.dot_newline) s['\n'] = false;
                return self.newNode(.{ .set = s });
            },
            '[' => return self.parseClass(),
            '^' => return self.newNode(.bol),
            '$' => return self.newNode(.eol),
            '\\' => {
                const e = self.peek() orelse return fail("trailing backslash");
                self.i += 1;
                if (e == 'b') return self.newNode(.wb); // word boundary
                if (e == 'B') return self.newNode(.nwb); // NOT a word boundary
                // GNU word start/end. They used to fall through to
                // escapeByte and match a literal '<' / '>' in silence (found
                // by the differential fuzzer's feature probe, 2026-11-12).
                if (e == '<') return self.newNode(.ws);
                if (e == '>') return self.newNode(.we);
                if (shorthand(e)) |sh| return self.newNode(.{ .set = sh });
                // A backslash before a UTF-8 scalar quotes the scalar in GNU
                // ERE. Route it through literalAtom so -i folds the complete
                // code point instead of leaving its bytes as separate atoms.
                if (e >= 0x80) return self.literalAtom(e);
                const b = try self.escapeByte(e);
                return self.newNode(.{ .set = self.byteSet(b) });
            },
            else => return self.literalAtom(c),
        }
    }
};

pub const ParseOptions = struct {
    icase: bool = false,
    word: bool = false,
    /// `--null-data`: a record may contain \n, so `.` and the character
    /// classes must not exclude it (grep -z semantics).
    dot_newline: bool = false,
    /// `-U`: the haystack is the whole buffer, so a character class keeps
    /// `\n` (`[^x]` crosses lines, as in rg -U); `.` still does not.
    multiline: bool = false,
};

/// Parses `pattern` into an AST allocated in `arena`.
pub fn parse(arena: Allocator, pattern: []const u8, o: ParseOptions) CompileError!*Node {
    var p: Parser = .{ .a = arena, .src = pattern, .icase = o.icase, .dot_newline = o.dot_newline, .multiline = o.multiline };
    const n = try p.parseAlt();
    if (p.i != pattern.len) return fail("unmatched )");
    return n;
}

/// AST of a fixed string (every byte literal, optionally case-folded).
pub fn literalNode(arena: Allocator, text: []const u8, icase: bool) CompileError!*Node {
    var p: Parser = .{ .a = arena, .src = text, .icase = icase };
    var items: std.ArrayList(*Node) = .empty;
    while (p.peek()) |c| {
        p.i += 1;
        try items.append(arena, try p.literalAtom(c));
    }
    if (items.items.len == 0) return p.newNode(.empty);
    if (items.items.len == 1) return items.items[0];
    return p.newNode(.{ .cat = items.items });
}

/// Wraps `inner` so it only matches as a whole word (`grep -w`): zero-width
/// edges `wl P wr`. It used to be `(^|\W)P($|\W)`, which put the separator
/// bytes INSIDE the match: `-w -o 'fo+'` on "foo foo,foo" printed "foo " and
/// ",foo", and the wrong spans reached -b, --vimgrep, --json, --color,
/// --count-matches and --replace. As assertions, every start is tried and
/// the separators stay out, so `fo+` on "foofoo foo" finds the last "foo"
/// (GNU grep's retry at later starts).
pub fn wordWrap(arena: Allocator, inner: *Node) CompileError!*Node {
    const mk = struct {
        fn n(a: Allocator, v: Node) CompileError!*Node {
            const p = try a.create(Node);
            p.* = v;
            return p;
        }
    }.n;
    var items: std.ArrayList(*Node) = .empty;
    try items.append(arena, try mk(arena, .wl));
    switch (inner.*) {
        .cat => |kids| try items.appendSlice(arena, kids),
        else => try items.append(arena, inner),
    }
    try items.append(arena, try mk(arena, .wr));
    return mk(arena, .{ .cat = items.items });
}

/// Wraps `inner` so it must match a whole line (`grep -x`).
pub fn lineWrap(arena: Allocator, inner: *Node) CompileError!*Node {
    const mk = struct {
        fn n(a: Allocator, v: Node) CompileError!*Node {
            const p = try a.create(Node);
            p.* = v;
            return p;
        }
    }.n;
    const bol = try mk(arena, .bol);
    const eol = try mk(arena, .eol);
    var items: std.ArrayList(*Node) = .empty;
    try items.append(arena, bol);
    switch (inner.*) {
        .cat => |kids| try items.appendSlice(arena, kids),
        else => try items.append(arena, inner),
    }
    try items.append(arena, eol);
    return mk(arena, .{ .cat = items.items });
}

/// Joins several patterns into one alternation.
pub fn altOf(arena: Allocator, nodes: []*Node) CompileError!*Node {
    if (nodes.len == 1) return nodes[0];
    const p = try arena.create(Node);
    p.* = .{ .alt = nodes };
    return p;
}

/// If the AST is a pure string of single bytes (case-sensitive), returns it.
pub fn asPureLiteral(arena: Allocator, n: *const Node) CompileError!?[]u8 {
    switch (n.*) {
        .empty => return try arena.alloc(u8, 0),
        .set => |s| {
            const b = singleByte(s) orelse return null;
            const out = try arena.alloc(u8, 1);
            out[0] = b;
            return out;
        },
        .cat => |kids| {
            const out = try arena.alloc(u8, kids.len);
            for (kids, 0..) |k, idx| {
                switch (k.*) {
                    .set => |s| out[idx] = singleByte(s) orelse return null,
                    else => return null,
                }
            }
            return out;
        },
        else => return null,
    }
}

fn singleByte(s: Set) ?u8 {
    var found: ?u8 = null;
    for (0..256) |k| {
        if (s[k]) {
            if (found != null) return null;
            found = @intCast(k);
        }
    }
    return found;
}

/// Longest run of required literal bytes at the top level of the AST. With
/// `icase`, a letter pair {a,A} counts and the run is returned lower-cased.
pub fn requiredLiteral(arena: Allocator, n: *const Node, icase: bool) CompileError!?[]u8 {
    const kids: []const *Node = switch (n.*) {
        .cat => |k| k,
        .set => blk: {
            const one = try arena.alloc(*Node, 1);
            one[0] = @constCast(n);
            break :blk one;
        },
        else => return null,
    };
    var best: []u8 = &.{};
    var cur: std.ArrayList(u8) = .empty;
    for (kids) |k| {
        var byte: ?u8 = null;
        switch (k.*) {
            .set => |s| byte = litByte(s, icase),
            else => {},
        }
        if (byte) |b| {
            try cur.append(arena, b);
        } else {
            if (cur.items.len > best.len) best = cur.items;
            cur = .empty;
        }
    }
    if (cur.items.len > best.len) best = cur.items;
    if (best.len == 0) return null;
    return best;
}

fn litByte(s: Set, icase: bool) ?u8 {
    var first: ?u8 = null;
    var second: ?u8 = null;
    for (0..256) |k| {
        if (!s[k]) continue;
        if (first == null) {
            first = @intCast(k);
        } else if (second == null) {
            second = @intCast(k);
        } else return null;
    }
    const f = first orelse return null;
    if (second == null) return if (icase) std.ascii.toLower(f) else f;
    if (!icase) return null;
    const sc = second.?;
    if (std.ascii.isAlphabetic(f) and std.ascii.isAlphabetic(sc) and std.ascii.toLower(f) == std.ascii.toLower(sc)) return std.ascii.toLower(f);
    return null;
}

// ---------------------------------------------------------------------------
// NFA program
// ---------------------------------------------------------------------------

const Kind = enum(u8) { set, split, bol, eol, wb, nwb, ws, we, wl, wr, match };

/// Does a word assertion hold between a byte of class `prev_word` and the
/// next one, `next_word`? (Line edges count as non-word.)
fn wordAssert(kind: Kind, prev_word: bool, next_word: bool) bool {
    return switch (kind) {
        .wb => prev_word != next_word,
        .nwb => prev_word == next_word,
        .ws => !prev_word and next_word,
        .we => prev_word and !next_word,
        .wl => !prev_word,
        .wr => !next_word,
        else => unreachable,
    };
}

fn isWordAssert(kind: Kind) bool {
    return kind == .wb or kind == .nwb or kind == .ws or kind == .we or kind == .wl or kind == .wr;
}

const NNode = struct {
    kind: Kind,
    set: u32 = 0,
    out: u32 = 0,
    out1: u32 = 0,
};

pub const Program = struct {
    id: u64 = 0,
    nodes: []NNode,
    sets: []Set,
    start: u32,
    match_node: u32,
    /// True when some pattern needs bol/eol handling (informational).
    anchored: bool,
    /// True when the pattern contains `\b` or `\B`. Those are zero-width
    /// assertions that depend on the byte BEFORE the position, so the DFA
    /// transition cache (keyed by state+byte only) cannot be used: it would
    /// mix the two contexts. Patterns without them keep the fast path.
    has_wb: bool = false,
};

const max_nfa_nodes = 60_000;

const Builder = struct {
    a: Allocator,
    nodes: std.ArrayList(NNode) = .empty,
    sets: std.ArrayList(Set) = .empty,

    fn add(self: *Builder, n: NNode) CompileError!u32 {
        if (self.nodes.items.len >= max_nfa_nodes) return fail("regex too large");
        try self.nodes.append(self.a, n);
        return @intCast(self.nodes.items.len - 1);
    }

    fn emit(self: *Builder, n: *const Node, next: u32) CompileError!u32 {
        switch (n.*) {
            .empty => return next,
            .set => |s| {
                try self.sets.append(self.a, s);
                return self.add(.{ .kind = .set, .set = @intCast(self.sets.items.len - 1), .out = next });
            },
            .bol => return self.add(.{ .kind = .bol, .out = next }),
            .eol => return self.add(.{ .kind = .eol, .out = next }),
            .wb => return self.add(.{ .kind = .wb, .out = next }),
            .nwb => return self.add(.{ .kind = .nwb, .out = next }),
            .ws => return self.add(.{ .kind = .ws, .out = next }),
            .we => return self.add(.{ .kind = .we, .out = next }),
            .wl => return self.add(.{ .kind = .wl, .out = next }),
            .wr => return self.add(.{ .kind = .wr, .out = next }),
            .cat => |kids| {
                var cur = next;
                var k = kids.len;
                while (k > 0) {
                    k -= 1;
                    cur = try self.emit(kids[k], cur);
                }
                return cur;
            },
            .alt => |kids| {
                var entry = try self.emit(kids[kids.len - 1], next);
                var k = kids.len - 1;
                while (k > 0) {
                    k -= 1;
                    const e = try self.emit(kids[k], next);
                    entry = try self.add(.{ .kind = .split, .out = e, .out1 = entry });
                }
                return entry;
            },
            .rep => |r| {
                var cur = next;
                if (r.max == inf) {
                    const s = try self.add(.{ .kind = .split, .out = 0, .out1 = next });
                    const body = try self.emit(r.child, s);
                    self.nodes.items[s].out = body;
                    cur = s;
                } else {
                    var k: u32 = 0;
                    while (k < r.max - r.min) : (k += 1) {
                        const body = try self.emit(r.child, cur);
                        cur = try self.add(.{ .kind = .split, .out = body, .out1 = next });
                    }
                }
                var m: u32 = 0;
                while (m < r.min) : (m += 1) {
                    const entry = try self.emit(r.child, cur);
                    // Empty subexpressions emit no nodes. Repeating one,
                    // even inside another counted group, cannot change cur.
                    if (entry == cur) break;
                    cur = entry;
                }
                return cur;
            },
        }
    }
};

var next_prog_id: std.atomic.Value(u64) = .init(1);

/// Builds a `Program` that matches if ANY line substring matches `root`.
/// `gpa` owns the result for the life of the process.
pub fn compile(gpa: Allocator, root: *const Node) CompileError!*Program {
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    var b: Builder = .{ .a = arena_inst.allocator() };
    const m = try b.add(.{ .kind = .match });
    const start = try b.emit(root, m);

    var has_wb = false;
    for (b.nodes.items) |n| {
        if (isWordAssert(n.kind)) has_wb = true;
    }
    const prog = try gpa.create(Program);
    prog.* = .{
        .id = next_prog_id.fetchAdd(1, .monotonic),
        .nodes = try gpa.dupe(NNode, b.nodes.items),
        .sets = try gpa.dupe(Set, b.sets.items),
        .start = start,
        .match_node = m,
        .anchored = false,
        .has_wb = has_wb,
    };
    return prog;
}

// ---------------------------------------------------------------------------
// Lazy DFA
// ---------------------------------------------------------------------------

const unknown: u32 = std.math.maxInt(u32);
/// Sentinel used by the span table for a start position with no match.
pub const no_match_end: usize = std.math.maxInt(usize);
/// A match location inside a line: `data[start..end)`.
pub const Span = struct {
    start: usize,
    end: usize,

    pub fn slice(self: Span, data: []const u8) []const u8 {
        return data[self.start..self.end];
    }
};

const match_state: u32 = 0;

/// Word byte for `\b`: ASCII alphanumerics and `_` (the same class the engine
/// uses for -w).
fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}
const max_states = 3000;

const State = struct {
    nodes: []const u32,
    /// -1 unknown, 0 no, 1 yes: does the state accept at end of line?
    accept_end: i8 = -1,
    /// True when the state's NFA set contains the match node.
    accepting: bool = false,
};

pub const Dfa = struct {
    prog: *const Program,
    prog_id: u64 = 0,
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    states: std.ArrayList(State) = .empty,
    trans: std.ArrayList(u32) = .empty,
    /// The transitions the line scanner (`firstMatchingLineImpl`) may take
    /// without looking at the byte or the target: `unknown` unless the
    /// target is known, does not accept, no `\b` ends a match before the
    /// byte, and the byte is none of `\n`, `\r`, NUL (the bytes that loop
    /// treats specially in some mode). Filled lazily by that loop, so its
    /// inner loop is one load and one compare per byte.
    /// Without `\b` a state has 256 entries, one per byte. With `\b` the
    /// answer also depends on whether the previous byte was a word byte
    /// (`step` and `acceptWord` take `prev_word`), so a state has 512:
    /// `[prev_word][byte]`. That is what `trans` cannot cache.
    trans_fast: std.ArrayList(u32) = .empty,
    index: std.StringHashMapUnmanaged(u32) = .empty,
    init_bol: u32 = 0,
    init_mid: u32 = 0,
    /// Incremented whenever the state cache is flushed (state ids die).
    flushes: u32 = 0,
    // scratch
    mark: []u32,
    gen: u32 = 0,
    stack: std.ArrayList(u32) = .empty,
    work: std.ArrayList(u32) = .empty,
    seeds: std.ArrayList(u32) = .empty,
    /// Stack of the zero-width walks (`zeroWidthMatch`, `seedAfterAssert`).
    zw_stack: std.ArrayList(u32) = .empty,
    /// Span extraction computes the longest accepting end for every exact
    /// start in one reverse pass. These are the current and next NFA-boundary
    /// values; `span_in_*` is the reverse adjacency of zero-width edges.
    span_values: []usize,
    span_next_values: []usize,
    span_in_offsets: []usize,
    span_in_nodes: []u32,

    pub fn create(gpa: Allocator, prog: *const Program) Allocator.Error!*Dfa {
        const span_values = try gpa.alloc(usize, prog.nodes.len);
        const span_next_values = try gpa.alloc(usize, prog.nodes.len);
        const span_in_offsets = try gpa.alloc(usize, prog.nodes.len + 1);
        @memset(span_in_offsets, 0);
        for (prog.nodes) |n| {
            switch (n.kind) {
                .split => {
                    span_in_offsets[@as(usize, n.out) + 1] += 1;
                    span_in_offsets[@as(usize, n.out1) + 1] += 1;
                },
                .bol, .eol, .wb, .nwb, .ws, .we, .wl, .wr => {
                    span_in_offsets[@as(usize, n.out) + 1] += 1;
                },
                .set, .match => {},
            }
        }
        for (1..span_in_offsets.len) |i| span_in_offsets[i] += span_in_offsets[i - 1];
        const span_in_nodes = try gpa.alloc(u32, span_in_offsets[prog.nodes.len]);

        // Use span_values as insertion cursors while constructing the compact
        // reverse adjacency; it is reset to the no-match sentinel below.
        @memcpy(span_values, span_in_offsets[0..prog.nodes.len]);
        for (prog.nodes, 0..) |n, parent_idx| {
            switch (n.kind) {
                .split => {
                    const out: usize = n.out;
                    span_in_nodes[span_values[out]] = @intCast(parent_idx);
                    span_values[out] += 1;
                    const out1: usize = n.out1;
                    span_in_nodes[span_values[out1]] = @intCast(parent_idx);
                    span_values[out1] += 1;
                },
                .bol, .eol, .wb, .nwb, .ws, .we, .wl, .wr => {
                    const out: usize = n.out;
                    span_in_nodes[span_values[out]] = @intCast(parent_idx);
                    span_values[out] += 1;
                },
                .set, .match => {},
            }
        }
        @memset(span_values, no_match_end);
        @memset(span_next_values, no_match_end);

        const d = try gpa.create(Dfa);
        d.* = .{
            .prog = prog,
            .prog_id = prog.id,
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .mark = try gpa.alloc(u32, prog.nodes.len),
            .span_values = span_values,
            .span_next_values = span_next_values,
            .span_in_offsets = span_in_offsets,
            .span_in_nodes = span_in_nodes,
        };
        @memset(d.mark, 0);
        try d.reset();
        return d;
    }

    pub fn deinit(self: *Dfa) void {
        self.arena.deinit();
        self.gpa.free(self.mark);
        self.states.deinit(self.gpa);
        self.trans.deinit(self.gpa);
        self.trans_fast.deinit(self.gpa);
        self.index.deinit(self.gpa);
        self.stack.deinit(self.gpa);
        self.work.deinit(self.gpa);
        self.seeds.deinit(self.gpa);
        self.zw_stack.deinit(self.gpa);
        self.gpa.free(self.span_values);
        self.gpa.free(self.span_next_values);
        self.gpa.free(self.span_in_offsets);
        self.gpa.free(self.span_in_nodes);
        self.gpa.destroy(self);
    }

    /// Entries per state in `trans_fast`.
    fn fastWidth(self: *const Dfa) usize {
        return if (self.prog.has_wb) 512 else 256;
    }

    fn reset(self: *Dfa) Allocator.Error!void {
        self.states.clearRetainingCapacity();
        self.trans.clearRetainingCapacity();
        self.trans_fast.clearRetainingCapacity();
        self.index.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.flushes +%= 1;
        // state 0 is the absorbing dead state (kept for id stability).
        try self.states.append(self.gpa, .{ .nodes = &.{}, .accept_end = 0 });
        try self.trans.appendNTimes(self.gpa, 0, 256);
        try self.trans_fast.appendNTimes(self.gpa, unknown, self.fastWidth());
        self.seeds.clearRetainingCapacity();
        try self.seeds.append(self.gpa, self.prog.start);
        self.init_bol = try self.intern(try self.closure(true, false));
        self.seeds.clearRetainingCapacity();
        try self.seeds.append(self.gpa, self.prog.start);
        self.init_mid = try self.intern(try self.closure(false, false));
    }

    /// Epsilon closure of `self.seeds`, collecting the set, eol and match
    /// nodes into a sorted list. The match node stays IN the list (instead of
    /// aborting the closure): that is what lets a state mean "a match just
    /// completed here" and keeps scanning for a longer one.
    /// `prev_word`/`next_word` carry the word-boundary context: whether the
    /// byte before this position and the byte being consumed are word bytes.
    /// That pair is exactly what `\b` and `\B` need.
    fn closure(self: *Dfa, at_bol: bool, at_eol: bool) Allocator.Error![]const u32 {
        self.nextGen();
        self.work.clearRetainingCapacity();
        self.stack.clearRetainingCapacity();
        for (self.seeds.items) |s| try self.stack.append(self.gpa, s);
        const nodes = self.prog.nodes;
        while (self.stack.pop()) |id| {
            if (self.mark[id] == self.gen) continue;
            self.mark[id] = self.gen;
            const n = nodes[id];
            switch (n.kind) {
                .set => try self.work.append(self.gpa, id),
                .split => {
                    try self.stack.append(self.gpa, n.out1);
                    try self.stack.append(self.gpa, n.out);
                },
                .bol => if (at_bol) try self.stack.append(self.gpa, n.out),
                .eol => if (at_eol) {
                    try self.stack.append(self.gpa, n.out);
                } else {
                    try self.work.append(self.gpa, id);
                },
                // A word-boundary node is KEPT in the state, exactly like `eol`: it
                // cannot be resolved while building the state (the byte that
                // settles it has not been consumed yet), so `step` resolves it
                // on the next byte.
                // At a line start the byte before is "non-word" by
                // definition, so the -w left edge already holds: resolving it
                // here lets a `^` right after it (`-w '^foo'`, `-w -x`) still
                // see `at_bol`. Kept unresolved, `seedAfterAssert` drops that
                // `^`, which cannot hold BETWEEN two bytes.
                .wl => if (at_bol) {
                    try self.stack.append(self.gpa, n.out);
                } else {
                    try self.work.append(self.gpa, id);
                },
                .wb, .nwb, .ws, .we, .wr => try self.work.append(self.gpa, id),
                .match => try self.work.append(self.gpa, id),
            }
        }
        std.mem.sort(u32, self.work.items, {}, std.sort.asc(u32));
        return self.work.items;
    }

    /// Does the interned node list mean "a match completed"?
    fn has_match(list: []const u32, match_node: u32) bool {
        for (list) |id| {
            if (id == match_node) return true;
        }
        return false;
    }

    pub fn isAccepting(self: *const Dfa, s: u32) bool {
        return self.states.items[s].accepting;
    }

    fn intern(self: *Dfa, nodes: []const u32) Allocator.Error!u32 {
        const key = std.mem.sliceAsBytes(nodes);
        if (self.index.get(key)) |id| return id;
        if (self.states.items.len >= max_states) {
            // Cache full: flush and start over. Callers must not reuse old ids.
            const copy = try self.gpa.dupe(u32, nodes);
            defer self.gpa.free(copy);
            try self.reset();
            return self.internFresh(copy);
        }
        return self.internFresh(nodes);
    }

    fn internFresh(self: *Dfa, list: []const u32) Allocator.Error!u32 {
        const key = std.mem.sliceAsBytes(list);
        if (self.index.get(key)) |id| return id;
        const owned = try self.arena.allocator().dupe(u32, list);
        const id: u32 = @intCast(self.states.items.len);
        try self.states.append(self.gpa, .{
            .nodes = owned,
            .accepting = has_match(list, self.prog.match_node),
        });
        try self.trans.appendNTimes(self.gpa, unknown, 256);
        try self.trans_fast.appendNTimes(self.gpa, unknown, self.fastWidth());
        try self.index.put(self.gpa, std.mem.sliceAsBytes(owned), id);
        return id;
    }

    /// `prev_word` says whether the last byte consumed was a word byte, which
    /// is what a trailing `\b` needs (the "next" byte is the end of line, so
    /// it is never a word byte).
    fn acceptEnd(self: *Dfa, s: u32, prev_word: bool) Allocator.Error!bool {
        const st = &self.states.items[s];
        // -1 unknown, 1 yes (no  involved), 0 no. With  the answer depends
        // on prev_word, so the cache is only used when the pattern has none.
        if (!self.prog.has_wb and st.accept_end >= 0) return st.accept_end == 1;
        const prog = self.prog;
        var ok = false;
        for (st.nodes) |id| {
            const n = prog.nodes[id];
            // At the end of the line the next "byte" is non-word, and `$`
            // holds. What follows is walked at this same position, so a run
            // of zero-width items (`(\>){2,3}`, `$\b`) resolves fully.
            const holds = n.kind == .eol or (isWordAssert(n.kind) and wordAssert(n.kind, prev_word, false));
            if (holds and try self.zeroWidthMatch(n.out, prev_word, false, true)) {
                ok = true;
                break;
            }
        }
        // `st` may dangle only if states grew; closure() never interns.
        if (!prog.has_wb) self.states.items[s].accept_end = if (ok) 1 else 0;
        return ok;
    }

    /// Does the state accept because a `\b`/`\B` holds right here? `prev_word`
    /// says whether the byte already consumed was a word byte; the byte that
    /// follows is NOT consumed, so the match ends exactly at this position.
    fn acceptWord(self: *Dfa, s: u32, prev_word: bool, next_word: bool) Allocator.Error!bool {
        if (!self.prog.has_wb) return false;
        const st = &self.states.items[s];
        const prog = self.prog;
        for (st.nodes) |id| {
            const n = prog.nodes[id];
            if (isWordAssert(n.kind) and wordAssert(n.kind, prev_word, next_word)) {
                if (try self.zeroWidthMatch(n.out, prev_word, next_word, false)) return true;
            }
        }
        return false;
    }

    /// Scans data[from..to) as whole lines. Returns the start offset of the
    /// first line that matches, or null.
    ///
    /// `crlf` makes `$` also accept just before the `\r` of a CRLF pair: with
    /// the flag, the CR is part of the terminator, not an ordinary byte.
    pub fn firstMatchingLine(self: *Dfa, data: []const u8, from: usize, to: usize, crlf: bool) ?usize {
        var unused: ?usize = null;
        return self.firstMatchingLineImpl(false, data, from, to, crlf, &unused) catch null;
    }

    /// `firstMatchingLine` that also stops at the first NUL byte: `.nul`
    /// with its offset, or `.pos` with the start of the first matching line
    /// (every byte before the accepting one is NUL-free; the rest of that
    /// line is the caller's). The DFA consumes every byte anyway, so the
    /// test is one compare per byte: this is what lets a regex with no
    /// required literal skip the binary rule's second pass.
    pub fn firstMatchingLineOrNul(self: *Dfa, data: []const u8, from: usize, to: usize, crlf: bool) ?LineOrNul {
        var nul_at: ?usize = null;
        const r = self.firstMatchingLineImpl(true, data, from, to, crlf, &nul_at) catch return null;
        if (nul_at) |z| return .{ .pos = z, .nul = true };
        return if (r) |ls| .{ .pos = ls, .nul = false } else null;
    }

    pub const LineOrNul = struct { pos: usize, nul: bool };

    fn firstMatchingLineImpl(
        self: *Dfa,
        comptime stop_nul: bool,
        data: []const u8,
        from: usize,
        to: usize,
        crlf: bool,
        nul_at: *?usize,
    ) Allocator.Error!?usize {
        var s = self.init_bol;
        // A pattern that accepts the empty string (`x*`, `^`, `(a|)`) matches
        // every line, the empty ones included. Acceptance used to be checked
        // only after consuming a byte (or at `$`), so an empty line, which
        // consumes none, never matched them (found by scripts/diff_fuzz.zig;
        // grep and rg select it).
        if (self.isAccepting(s)) return from;
        var prev_word = false; // a line start is a non-word byte
        var ls = from;
        var i = from;
        if (!self.prog.has_wb) {
            // Same loop without word boundaries, in two levels. The inner one
            // follows `trans_fast` (one load, one compare per byte) until an
            // entry it may not take; the outer one handles that byte exactly
            // like the general loop below, then caches the transition when
            // it is an ordinary one. No `acceptWord`/`isWordByte` per byte:
            // the general loop cost ~76 instructions per byte, and this is
            // the hot loop of every regex with no required literal.
            var fast = self.trans_fast.items;
            while (i < to) {
                while (i < to) {
                    const t = fast[@as(usize, s) * 256 + data[i]];
                    if (t == unknown) break;
                    s = t;
                    i += 1;
                }
                if (i >= to) break;
                const b = data[i];
                if (stop_nul and b == 0) {
                    nul_at.* = i;
                    return null;
                }
                if (b == '\n') {
                    if (try self.acceptEnd(s, false)) return ls;
                    s = self.init_bol;
                    i += 1;
                    ls = i;
                    continue;
                }
                if (crlf and b == '\r' and i + 1 < data.len and data[i + 1] == '\n') {
                    if (try self.acceptEnd(s, false)) return ls;
                }
                var t = self.trans.items[@as(usize, s) * 256 + b];
                if (t == unknown) {
                    const gen = self.flushes;
                    t = try self.step(s, b, false);
                    fast = self.trans_fast.items;
                    // A flush killed `s`: nothing to cache under it.
                    if (self.flushes != gen) {
                        if (self.states.items[t].accepting) return ls;
                        s = t;
                        i += 1;
                        continue;
                    }
                }
                if (self.states.items[t].accepting) return ls;
                if (b != 0 and b != '\r') fast[@as(usize, s) * 256 + b] = t;
                s = t;
                i += 1;
            }
            if ((ls < to or from == to) and try self.acceptEnd(s, false)) return ls;
            return null;
        }
        // With `\b`: the same two levels, keyed on (state, previous byte is
        // a word byte, byte). `step` and `acceptWord` are pure in those three
        // while the cache is not flushed; before this table the general loop
        // ran `step` (an NFA walk) on every byte.
        var fast = self.trans_fast.items;
        while (i < to) {
            while (i < to) {
                const c = data[i];
                const t = fast[@as(usize, s) * 512 + @as(usize, @intFromBool(prev_word)) * 256 + c];
                if (t == unknown) break;
                prev_word = isWordByte(c);
                s = t;
                i += 1;
            }
            if (i >= to) break;
            const b = data[i];
            if (stop_nul and b == 0) {
                nul_at.* = i;
                return null;
            }
            if (b == '\n') {
                if (try self.acceptEnd(s, prev_word)) return ls;
                s = self.init_bol;
                prev_word = false;
                i += 1;
                ls = i;
                continue;
            }
            if (crlf and b == '\r' and i + 1 < data.len and data[i + 1] == '\n') {
                if (try self.acceptEnd(s, prev_word)) return ls;
            }
            if (try self.acceptWord(s, prev_word, isWordByte(b))) return ls;
            const gen = self.flushes;
            const t = try self.step(s, b, prev_word);
            fast = self.trans_fast.items;
            if (self.states.items[t].accepting) return ls;
            if (self.flushes == gen and b != 0 and b != '\r')
                fast[@as(usize, s) * 512 + @as(usize, @intFromBool(prev_word)) * 256 + b] = t;
            prev_word = isWordByte(b);
            s = t;
            i += 1;
        }
        // `ls < to`: no phantom line after a trailing newline. `from == to`
        // is different: the caller passed one EMPTY line on its own (the
        // line-by-line path does), and `c*$` must match it like grep does.
        if ((ls < to or from == to) and try self.acceptEnd(s, prev_word)) return ls;
        return null;
    }

    /// The uncached loop the two above replace: `acceptWord` and, with
    /// `\b`, `step` on every byte. Kept as the reference the tests compare
    /// them against.
    fn firstMatchingLineGeneral(
        self: *Dfa,
        comptime stop_nul: bool,
        data: []const u8,
        from: usize,
        to: usize,
        crlf: bool,
        nul_at: *?usize,
    ) Allocator.Error!?usize {
        var s = self.init_bol;
        if (self.isAccepting(s)) return from;
        var prev_word = false;
        var ls = from;
        var i = from;
        while (i < to) {
            const b = data[i];
            if (stop_nul and b == 0) {
                nul_at.* = i;
                return null;
            }
            if (b == '\n') {
                if (try self.acceptEnd(s, prev_word)) return ls;
                s = self.init_bol;
                prev_word = false;
                i += 1;
                ls = i;
                continue;
            }
            // The byte after the CR may sit exactly at `to`: the prefiltered
            // path passes `to` = index of the '\n', so the CRLF pair straddles
            // the boundary and `i + 1 < to` would never fire. Looking one past
            // `to` is safe: `data` is the whole buffer, the slice only bounds
            // the scan.
            if (crlf and b == '\r' and i + 1 < data.len and data[i + 1] == '\n') {
                if (try self.acceptEnd(s, prev_word)) return ls;
            }
            // A `\b`/`\B` holding here ends the match at this byte position,
            // without consuming b.
            if (try self.acceptWord(s, prev_word, isWordByte(b))) return ls;
            var t = self.trans.items[@as(usize, s) * 256 + b];
            if (t == unknown or self.prog.has_wb) t = try self.step(s, b, prev_word);
            prev_word = isWordByte(b);
            if (self.isAccepting(t)) return ls;
            s = t;
            i += 1;
        }
        // `ls < to`: no phantom line after a trailing newline. `from == to`
        // is different: the caller passed one EMPTY line on its own (the
        // line-by-line path does), and `c*$` must match it like grep does.
        if ((ls < to or from == to) and try self.acceptEnd(s, prev_word)) return ls;
        return null;
    }

    /// Computes (and caches) the transition of `s` on byte `b`.
    ///
    /// Re-seeding `prog.start` every step is what "the regex matches somewhere
    /// after here" needs. Exact span boundaries are computed separately by
    /// `spanEnds`, which retains each exact start instead of injecting here.
    fn step(
        self: *Dfa,
        s: u32,
        b: u8,
        prev_word: bool,
    ) Allocator.Error!u32 {
        const gen_before = self.flushes;
        self.seeds.clearRetainingCapacity();
        const prog = self.prog;
        // A ``/`\B` node sitting in the state resolves NOW: we know the byte
        // being consumed (`next_word`) and the caller says whether the previous
        // one was a word byte (`prev_word`).
        const next_word = isWordByte(b);
        for (self.states.items[s].nodes) |id| {
            const n = prog.nodes[id];
            if (isWordAssert(n.kind)) {
                const ok = wordAssert(n.kind, prev_word, next_word);
                if (!ok) continue;
                // What follows the assertion is evaluated HERE, before `b` is
                // consumed: sets consume `b`, splits and further assertions
                // are followed at this same position. Seeding a split (or a
                // second assertion) unresolved used to push it one byte
                // later: `\b(a|b)` lost the "a" at a line start,
                // `\b(ab|c)` matched "bc", `\b(foo|bar)\b` missed "foo"
                // (found while extending scripts/diff_fuzz.zig, 2026-11-12).
                try self.seedAfterAssert(n.out, b, prev_word, next_word);
            } else if (n.kind == .set and prog.sets[n.set][b]) {
                try self.seeds.append(self.gpa, n.out);
            }
        }
        try self.seeds.append(self.gpa, prog.start);
        const r = try self.closure(false, false);
        const target = try self.intern(r);
        // The cache keys on (state, byte) alone; with `\b` the previous byte
        // changes the answer, so only cache when the pattern has none.
        if (self.flushes == gen_before and !prog.has_wb) {
            self.trans.items[@as(usize, s) * 256 + b] = target;
        }
        return target;
    }

    /// Starts a fresh mark generation for a walk over the NFA (shared by
    /// `closure`, `zeroWidthMatch` and `seedAfterAssert`; never nested).
    fn nextGen(self: *Dfa) void {
        self.gen +%= 1;
        if (self.gen == 0) {
            @memset(self.mark, 0);
            self.gen = 1;
        }
    }

    /// Can `match` be reached from `first` without consuming a byte, at a
    /// position between a byte of class `prev_word` and one of `next_word`
    /// (`at_end`: the end of the line, where `$` holds)? Splits and holding
    /// assertions are followed; a set would consume, so it stops the walk.
    /// Chains of zero-width items used to stop after the first one:
    /// `(\>){2,3}` never matched (found by scripts/diff_fuzz.zig).
    /// The walk used fixed 64-entry buffers and silently dropped paths past
    /// them; nested counted repeats (`(((C|\b)+)+){2,3}`) unroll into far more
    /// zero-width nodes than that (found by the 20 M-case diff_fuzz run).
    fn zeroWidthMatch(self: *Dfa, first: u32, prev_word: bool, next_word: bool, at_end: bool) Allocator.Error!bool {
        const prog = self.prog;
        self.nextGen();
        const st = &self.zw_stack;
        st.clearRetainingCapacity();
        try st.append(self.gpa, first);
        while (st.pop()) |id| {
            if (self.mark[id] == self.gen) continue;
            self.mark[id] = self.gen;
            const n = prog.nodes[id];
            switch (n.kind) {
                .match => return true,
                .split => {
                    try st.append(self.gpa, n.out1);
                    try st.append(self.gpa, n.out);
                },
                .wb, .nwb, .ws, .we, .wl, .wr => if (wordAssert(n.kind, prev_word, next_word)) {
                    try st.append(self.gpa, n.out);
                },
                .eol => if (at_end) try st.append(self.gpa, n.out),
                .set, .bol => {},
            }
        }
        return false;
    }

    /// Seeds what follows a word assertion that holds at the current
    /// position, `b` being the byte about to be consumed. A `match` reached
    /// here ends the match at this position, which `acceptWord` already
    /// reports; `bol`/`eol` cannot hold between two bytes of a line.
    /// Past 64 nodes the old fixed buffers seeded the node UNRESOLVED, so an
    /// assertion was judged one byte later: `((( |[^ -]|\b)+)+){2,3}`
    /// matched "C-" in "C-" (grep: "C"). Found by the 20 M-case diff_fuzz run.
    fn seedAfterAssert(self: *Dfa, first: u32, b: u8, prev_word: bool, next_word: bool) Allocator.Error!void {
        const prog = self.prog;
        self.nextGen();
        const st = &self.zw_stack;
        st.clearRetainingCapacity();
        try st.append(self.gpa, first);
        while (st.pop()) |id| {
            if (self.mark[id] == self.gen) continue;
            self.mark[id] = self.gen;
            const n = prog.nodes[id];
            switch (n.kind) {
                .set => if (prog.sets[n.set][b]) try self.seeds.append(self.gpa, n.out),
                .split => {
                    try st.append(self.gpa, n.out1);
                    try st.append(self.gpa, n.out);
                },
                .wb, .nwb, .ws, .we, .wl, .wr => if (wordAssert(n.kind, prev_word, next_word)) {
                    try st.append(self.gpa, n.out);
                },
                .match, .bol, .eol => {},
            }
        }
    }

    /// Leftmost-longest match inside `data[from..to)`, with both ends.
    /// `data` is a single line (no '\n' expected); position 0 is BOL.
    pub fn nextMatch(self: *Dfa, data: []const u8, from: usize, to: usize) ?Span {
        return self.nextMatchImpl(data, from, to) catch null;
    }

    /// Multiline twin of `nextMatch`: the record is the whole buffer, but
    /// `^` and `$` still match per line (rg's rule), so every `\n` both ends
    /// a candidate match and opens the next line.
    pub fn nextMatchMulti(self: *Dfa, data: []const u8, from: usize, to: usize) ?Span {
        return self.nextMatchMultiImpl(data, from, to) catch null;
    }

    fn nextMatchMultiImpl(self: *Dfa, data: []const u8, from: usize, to: usize) Allocator.Error!?Span {
        return self.nextMatchFromEnds(data, from, to, true);
    }

    fn nextMatchImpl(self: *Dfa, data: []const u8, from: usize, to: usize) Allocator.Error!?Span {
        return self.nextMatchFromEnds(data, from, to, false);
    }

    fn nextMatchFromEnds(self: *Dfa, data: []const u8, from: usize, to: usize, multiline: bool) Allocator.Error!?Span {
        if (from > to) return null;
        const ends = try self.spanEnds(self.gpa, data, to, multiline);
        defer self.gpa.free(ends);
        var p = from;
        while (true) {
            if (ends[p] != no_match_end) return .{ .start = p, .end = ends[p] };
            if (p == to) break;
            p += 1;
        }
        return null;
    }

    /// For every exact start in `data[0..to]`, returns the longest accepting
    /// end, or `no_match_end`. The recurrence is evaluated from right to left:
    /// consuming nodes read the already-computed next boundary, while a
    /// worklist propagates each value backwards over zero-width NFA edges.
    ///
    /// There is one outer pass over the record and no walk restarted at each
    /// candidate byte. For a fixed compiled pattern this is linear in record
    /// length, and callers can reuse the table for every non-overlapping span.
    pub fn spanEnds(
        self: *Dfa,
        gpa: Allocator,
        data: []const u8,
        to: usize,
        multiline: bool,
    ) Allocator.Error![]usize {
        std.debug.assert(to <= data.len);
        const ends = try gpa.alloc(usize, to + 1);
        errdefer gpa.free(ends);
        @memset(ends, no_match_end);
        @memset(self.span_values, no_match_end);
        @memset(self.span_next_values, no_match_end);

        const prog = self.prog;
        var p = to + 1;
        while (p > 0) {
            p -= 1;
            @memset(self.span_values, no_match_end);
            self.stack.clearRetainingCapacity();

            // Reaching the match node at this boundary accepts an empty
            // suffix. Consuming nodes take their value from boundary p + 1.
            self.span_values[prog.match_node] = p;
            try self.stack.append(self.gpa, prog.match_node);
            if (p < to) {
                const b = data[p];
                for (prog.nodes, 0..) |n, id| {
                    if (n.kind != .set or !prog.sets[n.set][b]) continue;
                    const end = self.span_next_values[n.out];
                    if (end == no_match_end) continue;
                    self.span_values[id] = end;
                    try self.stack.append(self.gpa, @intCast(id));
                }
            }

            const at_bol = p == 0 or (multiline and data[p - 1] == '\n');
            const at_eol = p == to or (multiline and data[p] == '\n');
            const prev_word = p > 0 and isWordByte(data[p - 1]);
            const next_word = p < to and isWordByte(data[p]);
            while (self.stack.pop()) |child| {
                const end = self.span_values[child];
                const first = self.span_in_offsets[child];
                const last = self.span_in_offsets[@as(usize, child) + 1];
                for (self.span_in_nodes[first..last]) |parent| {
                    const kind = prog.nodes[parent].kind;
                    const holds = switch (kind) {
                        .split => true,
                        .bol => at_bol,
                        .eol => at_eol,
                        .wb, .nwb, .ws, .we, .wl, .wr => wordAssert(kind, prev_word, next_word),
                        .set, .match => false,
                    };
                    if (!holds) continue;
                    const old = self.span_values[parent];
                    if (old != no_match_end and old >= end) continue;
                    self.span_values[parent] = end;
                    try self.stack.append(self.gpa, parent);
                }
            }

            ends[p] = self.span_values[prog.start];
            const previous = self.span_values;
            self.span_values = self.span_next_values;
            self.span_next_values = previous;
        }
        return ends;
    }
};

threadlocal var tl_dfa: ?*Dfa = null;

/// This thread's DFA for `prog`, building it on first use.
pub fn threadDfa(prog: *const Program) Allocator.Error!*Dfa {
    if (tl_dfa) |d| {
        if (d.prog_id == prog.id) return d;
        d.deinit();
        tl_dfa = null;
    }
    const d = try Dfa.create(std.heap.page_allocator, prog);
    tl_dfa = d;
    return d;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testMatch(pattern: []const u8, line: []const u8, o: ParseOptions) !bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var root = try parse(arena.allocator(), pattern, o);
    if (o.word) root = try wordWrap(arena.allocator(), root);
    const prog = try compile(std.heap.page_allocator, root);
    const d = try Dfa.create(std.heap.page_allocator, prog);
    return d.firstMatchingLine(line, 0, line.len, false) != null;
}

const plain: ParseOptions = .{};

test "regex: literals, dot, classes" {
    try std.testing.expect(try testMatch("abc", "xxabcxx", plain));
    try std.testing.expect(!try testMatch("abc", "xxabxcxx", plain));
    try std.testing.expect(try testMatch("a.c", "xxabcxx", plain));
    try std.testing.expect(try testMatch("[a-c]+z", "xxbbz", plain));
    try std.testing.expect(!try testMatch("[^a-c]z", "bz az", plain));
    try std.testing.expect(try testMatch("[[:digit:]]{3}", "ab123", plain));
    try std.testing.expect(!try testMatch("[[:digit:]]{3}", "ab12c3", plain));
    try std.testing.expect(try testMatch("\\d+\\.\\d+", "v 3.14", plain));
    try std.testing.expect(!try testMatch("\\d+\\.\\d+", "v 314", plain));
}

test "regex: POSIX byte classes have the C-locale ASCII membership" {
    for (0..256) |ci| {
        const c: u8 = @intCast(ci);
        const upper = c >= 'A' and c <= 'Z';
        const lower = c >= 'a' and c <= 'z';
        const digit = c >= '0' and c <= '9';
        const alpha = upper or lower;
        const space = c == ' ' or (c >= '\t' and c <= '\r');
        const punct = c >= '!' and c <= '~' and !alpha and !digit;
        const xdigit = digit or (c >= 'A' and c <= 'F') or (c >= 'a' and c <= 'f');
        const cntrl = c < 0x20 or c == 0x7f;
        const classes = [_]struct { name: []const u8, member: bool }{
            .{ .name = "alpha", .member = alpha },
            .{ .name = "digit", .member = digit },
            .{ .name = "alnum", .member = alpha or digit },
            .{ .name = "upper", .member = upper },
            .{ .name = "lower", .member = lower },
            .{ .name = "space", .member = space },
            .{ .name = "punct", .member = punct },
            .{ .name = "xdigit", .member = xdigit },
            .{ .name = "blank", .member = c == ' ' or c == '\t' },
            .{ .name = "cntrl", .member = cntrl },
            .{ .name = "graph", .member = c >= 0x21 and c <= 0x7e },
            .{ .name = "print", .member = c >= 0x20 and c <= 0x7e },
        };
        for (classes) |class| {
            const set = Parser.classSet(class.name).?;
            try std.testing.expectEqual(class.member, set[ci]);
        }
    }
}

test "regex: bracket class edge bytes and escapes" {
    try std.testing.expect(try testMatch("[]a]", "]", plain));
    try std.testing.expect(!try testMatch("[]a]", "b", plain));
    try std.testing.expect(try testMatch("[-a]", "-", plain));
    try std.testing.expect(try testMatch("[a-]", "-", plain));
    try std.testing.expect(try testMatch("[a-c]", "c", plain));
    try std.testing.expect(!try testMatch("[a-c]", "d", plain));
    try std.testing.expect(try testMatch("[^a-c]", "d", plain));
    try std.testing.expect(!try testMatch("[^a-c]", "b", plain));
    // In the rg dialect, the backslash quotes these bytes inside a class.
    try std.testing.expect(try testMatch("[\\]]", "]", plain));
    try std.testing.expect(try testMatch("[a\\-c]", "-", plain));
    try std.testing.expect(!try testMatch("[a\\-c]", "b", plain));
}

test "regex: repeats and alternation" {
    try std.testing.expect(try testMatch("ab*c", "ac", plain));
    try std.testing.expect(try testMatch("ab*c", "abbbc", plain));
    try std.testing.expect(!try testMatch("ab+c", "ac", plain));
    try std.testing.expect(try testMatch("colou?r", "color", plain));
    try std.testing.expect(try testMatch("cat|dog", "hotdog", plain));
    try std.testing.expect(!try testMatch("cat|dog", "bird", plain));
    // ERE, same dialect as rg and `grep -E`: `\|` is a LITERAL pipe.
    try std.testing.expect(!try testMatch("cat\\|dog", "hotdog", plain));
    try std.testing.expect(try testMatch("cat\\|dog", "cat|dog", plain));
    try std.testing.expect(!try testMatch("webgpu\\|wgpu\\|dawn", "this is dawn here", plain));
    try std.testing.expect(try testMatch("webgpu\\|wgpu\\|dawn", "webgpu|wgpu|dawn", plain));
    try std.testing.expect(!try testMatch("webgpu\\|wgpu\\|dawn", "vulkan only", plain));
    try std.testing.expect(try testMatch("(ab){2}", "xababx", plain));
    try std.testing.expect(!try testMatch("(ab){2}", "xabax", plain));
    try std.testing.expect(try testMatch("a{2,3}", "baab", plain));
    try std.testing.expect(!try testMatch("a{2,3}", "bab", plain));
    // A trailing lazy marker remains valid; match preference is irrelevant
    // because this engine only reports whether a line contains a match.
    try std.testing.expect(try testMatch("a+?", "baab", plain));
    try std.testing.expect(try testMatch("fn\\s+\\w+\\(", "pub fn main() {", plain));
}

test "regex: anchors are per line" {
    try std.testing.expect(try testMatch("^abc", "abcdef", plain));
    try std.testing.expect(!try testMatch("^abc", "xabc", plain));
    try std.testing.expect(try testMatch("abc$", "xxabc", plain));
    try std.testing.expect(!try testMatch("abc$", "abcx", plain));
    try std.testing.expect(try testMatch("^$", "a\n\nb", plain));
    try std.testing.expect(try testMatch("^a.*z$", "abcz", plain));
}

test "regex: case-insensitive and whole word" {
    try std.testing.expect(try testMatch("hello", "Say HeLLo", .{ .icase = true }));
    try std.testing.expect(!try testMatch("hello", "Say HeLLo", plain));
    try std.testing.expect(try testMatch("[a-c]x", "BX", .{ .icase = true }));
    try std.testing.expect(try testMatch("cat", "a cat sat", .{ .word = true }));
    try std.testing.expect(!try testMatch("cat", "concatenate", .{ .word = true }));
    try std.testing.expect(try testMatch("cat", "cat", .{ .word = true }));
    try std.testing.expect(try testMatch("cat", "(cat)", .{ .word = true }));
}

test "regex: escaped UTF-8 literals use Unicode folding under -i" {
    try std.testing.expect(try testMatch("\\é|z", "É", .{ .icase = true }));
    try std.testing.expect(try testMatch("\\é|z", "é", .{ .icase = true }));
    try std.testing.expect(!try testMatch("\\é|z", "e", .{ .icase = true }));
}

test "regex: explicit counts are bounded even for empty subexpressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "(){4294967295}", "a{0,4294967295}", "a{60001}" }) |pattern| {
        try std.testing.expectError(error.BadRegex, parse(arena.allocator(), pattern, plain));
    }
    try std.testing.expect(try testMatch("((){60000}){60000}a", "a", plain));
}

test "regex: counted repeats above 1000 remain quantifiers" {
    const line = try std.testing.allocator.alloc(u8, 1001);
    defer std.testing.allocator.free(line);
    @memset(line, 'a');
    try std.testing.expect(try testMatch("a{1001}", line, plain));
    try std.testing.expect(!try testMatch("a{1002}", line, plain));
}

test "regex: multiline buffer returns the first matching line start" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(), "b+c", plain);
    const prog = try compile(std.heap.page_allocator, root);
    const d = try Dfa.create(std.heap.page_allocator, prog);
    const data = "aaa\nxbbc\nzzz\nbc";
    try std.testing.expectEqual(@as(?usize, 4), d.firstMatchingLine(data, 0, data.len, false));
    try std.testing.expectEqual(@as(?usize, 13), d.firstMatchingLine(data, 9, data.len, false));
}

test "regex: firstMatchingLineOrNul stops at the first NUL" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const L = Dfa.LineOrNul;
    const mk = struct {
        fn f(a: Allocator, pat: []const u8) !*Dfa {
            return Dfa.create(std.heap.page_allocator, try compile(std.heap.page_allocator, try parse(a, pat, plain)));
        }
    }.f;
    const fo = try mk(arena.allocator(), "fo+");
    // NUL before the match (other line, same line): the NUL wins.
    var d: []const u8 = "ab\x00x\nfoo\n";
    try std.testing.expectEqual(@as(?L, .{ .pos = 2, .nul = true }), fo.firstMatchingLineOrNul(d, 0, d.len, false));
    d = "zz\nxx\x00foo\n";
    try std.testing.expectEqual(@as(?L, .{ .pos = 5, .nul = true }), fo.firstMatchingLineOrNul(d, 0, d.len, false));
    // NUL after the match (later line, or later in the matching line: that
    // rest is the caller's): the line start, no NUL.
    d = "zz\nfoo\nq\x00\n";
    try std.testing.expectEqual(@as(?L, .{ .pos = 3, .nul = false }), fo.firstMatchingLineOrNul(d, 0, d.len, false));
    d = "foo\x00bar";
    try std.testing.expectEqual(@as(?L, .{ .pos = 0, .nul = false }), fo.firstMatchingLineOrNul(d, 0, d.len, false));
    // A NUL before `from` is not looked at.
    d = "\x00\nfoo";
    try std.testing.expectEqual(@as(?L, .{ .pos = 2, .nul = false }), fo.firstMatchingLineOrNul(d, 2, d.len, false));
    // No NUL: same answer as firstMatchingLine, null included.
    d = "aaa\nxfoo\nzzz";
    try std.testing.expectEqual(@as(?L, .{ .pos = 4, .nul = false }), fo.firstMatchingLineOrNul(d, 0, d.len, false));
    try std.testing.expectEqual(fo.firstMatchingLine(d, 0, d.len, false), fo.firstMatchingLineOrNul(d, 0, d.len, false).?.pos);
    d = "aaa\nxfx\nzzz\n";
    try std.testing.expectEqual(@as(?L, null), fo.firstMatchingLineOrNul(d, 0, d.len, false));
    // Empty lines: `^$` on the empty line before a NUL; the NUL when the
    // only empty line comes after it; an empty range on its own.
    const empty = try mk(arena.allocator(), "^$");
    d = "a\n\nb\x00\n";
    try std.testing.expectEqual(@as(?L, .{ .pos = 2, .nul = false }), empty.firstMatchingLineOrNul(d, 0, d.len, false));
    d = "a\x00\n\nb";
    try std.testing.expectEqual(@as(?L, .{ .pos = 1, .nul = true }), empty.firstMatchingLineOrNul(d, 0, d.len, false));
    try std.testing.expectEqual(@as(?L, .{ .pos = 3, .nul = false }), empty.firstMatchingLineOrNul(d, 3, 3, false));
    // CRLF: `x$` accepts before the CR; a NUL before the CR (or on the next
    // line before any match) is reported.
    const xend = try mk(arena.allocator(), "x$");
    d = "ab\r\nax\r\n\x00";
    try std.testing.expectEqual(@as(?L, .{ .pos = 4, .nul = false }), xend.firstMatchingLineOrNul(d, 0, d.len, true));
    d = "ab\r\nax\x00\r\n";
    try std.testing.expectEqual(@as(?L, .{ .pos = 6, .nul = true }), xend.firstMatchingLineOrNul(d, 0, d.len, true));
    d = "ab\r\n\x00ax\r\n";
    try std.testing.expectEqual(@as(?L, .{ .pos = 4, .nul = true }), xend.firstMatchingLineOrNul(d, 0, d.len, true));
    // Without --crlf the CR is an ordinary byte: no match, then the NUL.
    d = "ax\r\n\x00";
    try std.testing.expectEqual(@as(?L, .{ .pos = 4, .nul = true }), xend.firstMatchingLineOrNul(d, 0, d.len, false));
}

test "regex: cached line scanners agree with the uncached loop" {
    // Random a/b/space/punct text with NUL and CR sprinkled in, patterns
    // with and without `\b`, every mode; one Dfa for the cached scanners
    // (so the tables carry over between calls) and a fresh one per call
    // for the reference.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pats = [_][]const u8{
        "\\bab\\b", "\\Bb",       "a\\b",    "\\<ba",    "ab\\>", "\\b(a|b)+\\b ", "\\bx*$",
        "^\\b",     "[ab]{3}\\B", "b\\b\\.", "(\\b|a)b", "a+",    "b[ .]a$",       "^$",
    };
    const alphabet = "aab b.\r\n\x00x";
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    var buf: std.ArrayList(u8) = .empty;
    for (pats) |pat| {
        const prog = try compile(std.heap.page_allocator, try parse(a, pat, plain));
        const d = try Dfa.create(std.heap.page_allocator, prog);
        for (0..400) |_| {
            buf.clearRetainingCapacity();
            const len = rnd.intRangeAtMost(usize, 0, 80);
            for (0..len) |_| try buf.append(a, alphabet[rnd.uintLessThan(usize, alphabet.len)]);
            const data = buf.items;
            const from = if (data.len == 0) 0 else rnd.uintLessThan(usize, data.len + 1);
            const crlf = rnd.boolean();
            const ref = try Dfa.create(std.heap.page_allocator, prog);
            var n1: ?usize = null;
            var n2: ?usize = null;
            const want = try ref.firstMatchingLineGeneral(false, data, from, data.len, crlf, &n1);
            try std.testing.expectEqual(want, try d.firstMatchingLineImpl(false, data, from, data.len, crlf, &n2));
            n1 = null;
            n2 = null;
            const want_nul = try ref.firstMatchingLineGeneral(true, data, from, data.len, crlf, &n1);
            const got_nul = try d.firstMatchingLineImpl(true, data, from, data.len, crlf, &n2);
            try std.testing.expectEqual(want_nul, got_nul);
            try std.testing.expectEqual(n1, n2);
        }
    }
}

test "regex: cached scanner agrees on absent bytes, anchors and empty matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pats = [_][]const u8{
        "Q[0-9]{4}Z", "^Q[0-9]{4}Z$", "Q[0-9]{4}Z$", "^$", "x*", "^", "$", "a|",
    };
    const inputs = [_][]const u8{
        "xy !?;:_- Q1234X\nxy !?;:_- Q1234Z\n",
        "\nabc\n\n",
        "zxx\r\nx\n",
        "",
        "prefix\x00Q1234Z\nsuffix\n",
    };
    for (pats) |pat| {
        const prog = try compile(std.heap.page_allocator, try parse(a, pat, plain));
        const fast = try Dfa.create(std.heap.page_allocator, prog);
        const ref = try Dfa.create(std.heap.page_allocator, prog);
        for (inputs) |data| {
            for ([_]usize{ 0, data.len }) |from| {
                for ([_]bool{ false, true }) |crlf| {
                    var fast_nul: ?usize = null;
                    var ref_nul: ?usize = null;
                    const want = try ref.firstMatchingLineGeneral(false, data, from, data.len, crlf, &ref_nul);
                    const got = try fast.firstMatchingLineImpl(false, data, from, data.len, crlf, &fast_nul);
                    try std.testing.expectEqual(want, got);

                    fast_nul = null;
                    ref_nul = null;
                    const want_nul = try ref.firstMatchingLineGeneral(true, data, from, data.len, crlf, &ref_nul);
                    const got_nul = try fast.firstMatchingLineImpl(true, data, from, data.len, crlf, &fast_nul);
                    try std.testing.expectEqual(want_nul, got_nul);
                    try std.testing.expectEqual(ref_nul, fast_nul);
                }
            }
        }
    }
}

test "regex: cached scanner agrees for nullable alternatives and optional subexpressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pats = [_][]const u8{
        "^a?$",          "^(a|)$",          "(^|a)b?",         "(a|)b",
        "(a|ab)?b",       "a{0,2}",          "(a?){2}",         "((a?)|b){0,2}",
        "($|a)*",         "((^|a)b?)*",      "(a|b)?(a|b)?",
    };
    const inputs = [_][]const u8{
        "",       "a",         "b",          "aa",         "ab",       "ba",       "bb",
        "aba",    "abba",      "a\n\nb\n",   "b\nab\n\n", "ab\x00\n\na", "a\r\nb",
    };
    for (pats) |pat| {
        const prog = try compile(std.heap.page_allocator, try parse(a, pat, plain));
        const fast = try Dfa.create(std.heap.page_allocator, prog);
        defer fast.deinit();
        const ref = try Dfa.create(std.heap.page_allocator, prog);
        defer ref.deinit();
        for (inputs) |data| {
            for ([_]usize{ 0, data.len }) |from| {
                for ([_]bool{ false, true }) |crlf| {
                    var fast_nul: ?usize = null;
                    var ref_nul: ?usize = null;
                    const want = try ref.firstMatchingLineGeneral(false, data, from, data.len, crlf, &ref_nul);
                    const got = try fast.firstMatchingLineImpl(false, data, from, data.len, crlf, &fast_nul);
                    try std.testing.expectEqual(want, got);

                    fast_nul = null;
                    ref_nul = null;
                    const want_nul = try ref.firstMatchingLineGeneral(true, data, from, data.len, crlf, &ref_nul);
                    const got_nul = try fast.firstMatchingLineImpl(true, data, from, data.len, crlf, &fast_nul);
                    try std.testing.expectEqual(want_nul, got_nul);
                    try std.testing.expectEqual(ref_nul, fast_nul);
                }
            }
        }
    }
}

test "regex: one Dfa serves every mode of the line scanner" {
    // The per-thread Dfa is shared by the plain, NUL-stopping and --crlf
    // scans, so a transition cached by one mode (on NUL or CR) must not
    // skip a byte another mode has to look at.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const L = Dfa.LineOrNul;
    const d = try Dfa.create(std.heap.page_allocator, try compile(std.heap.page_allocator, try parse(a, "fo+|x$", plain)));
    const nul: []const u8 = "zz\x00foo\n";
    try std.testing.expectEqual(@as(?usize, 0), d.firstMatchingLine(nul, 0, nul.len, false));
    try std.testing.expectEqual(@as(?usize, 0), d.firstMatchingLine(nul, 0, nul.len, false));
    try std.testing.expectEqual(@as(?L, .{ .pos = 2, .nul = true }), d.firstMatchingLineOrNul(nul, 0, nul.len, false));
    const cr: []const u8 = "ax\r\nb\n";
    try std.testing.expectEqual(@as(?usize, null), d.firstMatchingLine(cr, 0, cr.len, false));
    try std.testing.expectEqual(@as(?usize, null), d.firstMatchingLine(cr, 0, cr.len, false));
    try std.testing.expectEqual(@as(?usize, 0), d.firstMatchingLine(cr, 0, cr.len, true));
}

test "regex: no-\\b line scanner survives state-cache flushes" {
    // `[ab]*a[ab]{12}` needs ~2^13 DFA states, past `max_states`: the cache
    // flushes mid-line many times, and `trans_fast` must never keep an
    // entry under a dead state id. Reference: a line of a/b matches iff it
    // has an `a` with at least 12 bytes after it.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try Dfa.create(std.heap.page_allocator, try compile(std.heap.page_allocator, try parse(a, "[ab]*a[ab]{12}", plain)));
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    var buf: std.ArrayList(u8) = .empty;
    var round: usize = 0;
    while (round < 3000) : (round += 1) {
        buf.clearRetainingCapacity();
        var expect: ?usize = null;
        const lines = rnd.intRangeAtMost(usize, 1, 8);
        for (0..lines) |_| {
            const ls = buf.items.len;
            const len = rnd.intRangeAtMost(usize, 0, 18);
            var first_a: ?usize = null;
            for (0..len) |k| {
                // Short lines (most shorter than 13 bytes, so most do not match)
                // of random a/b: each walks its own chain of states.
                const c: u8 = if (rnd.boolean()) 'a' else 'b';
                if (c == 'a' and first_a == null) first_a = k;
                try buf.append(a, c);
            }
            if (expect == null) {
                if (first_a) |fa| {
                    if (len - fa > 12) expect = ls;
                }
            }
            try buf.append(a, '\n');
        }
        const got = d.firstMatchingLine(buf.items, 0, buf.items.len, false);
        try std.testing.expectEqual(expect, got);
        const got_nul = d.firstMatchingLineOrNul(buf.items, 0, buf.items.len, false);
        try std.testing.expectEqual(expect, if (got_nul) |r| r.pos else null);
    }
    try std.testing.expect(d.flushes > 1);
}

test "regex: errors" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    try std.testing.expectError(error.BadRegex, parse(arena.allocator(), "a(b", plain));
    try std.testing.expectError(error.BadRegex, parse(arena.allocator(), "*a", plain));
    try std.testing.expectError(error.BadRegex, parse(arena.allocator(), "[abc", plain));
    // \b / \B ARE supported now (word boundaries), so this is a valid pattern.
    _ = try parse(arena.allocator(), "a\\bz", plain);
    try std.testing.expectError(error.BadRegex, parse(arena.allocator(), "(?<=x)a", plain));
    try std.testing.expectError(error.BadRegex, parse(arena.allocator(), "a)", plain));
}

test "regex: stacked repeat operators are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const patterns = [_][]const u8{
        "a**",
        "a+{2}",
        "a{0,1}{0,1}",
        "a{1,2}?+",
    };
    for (patterns) |pattern| {
        try std.testing.expectError(error.BadRegex, parse(arena.allocator(), pattern, plain));
        try std.testing.expectEqualStrings("multiple repeat operators", last_error);
    }
}

test "regex: word boundaries" {
    try std.testing.expect(try testMatch("\\bcat\\b", "a cat sat", plain));
    try std.testing.expect(!try testMatch("\\bcat\\b", "concatenate", plain));
    try std.testing.expect(!try testMatch("\\bcat\\b", "category", plain));
    try std.testing.expect(try testMatch("\\bcat", "concatenate cat", plain));
    try std.testing.expect(try testMatch("cat\\b", "concat cat", plain));
    // "concat" ENDS in "cat", and the end of the word IS a boundary.
    try std.testing.expect(try testMatch("cat\\b", "concat", plain));
    // \B is the complement
    try std.testing.expect(try testMatch("\\Bcat\\B", "aconcatb", plain));
    try std.testing.expect(!try testMatch("\\Bcat\\B", "a cat b", plain));
    // boundaries at the ends of the line
    try std.testing.expect(try testMatch("^\\bcat\\b$", "cat", plain));
    try std.testing.expect(!try testMatch("\\bcat\\b", "cats and dogs", plain));
    // with a class, not just a literal
    try std.testing.expect(try testMatch("\\b[0-9]+\\b", "abc 123 def", plain));
    try std.testing.expect(!try testMatch("\\b[0-9]+\\b", "abc123def", plain));
    // non-word bytes on both sides
    try std.testing.expect(try testMatch("\\bcat\\b", "(cat)", plain));
    try std.testing.expect(try testMatch("\\bcat\\b", "cat-dog", plain));
    // underscore is a word byte
    try std.testing.expect(!try testMatch("\\bcat\\b", "a_cat_b", plain));
    // `_` is a word byte: "cat_b" has no boundary on that side.
    try std.testing.expect(!try testMatch("\\bcat\\b", "a cat_b", plain));
}

test "regex: cache flush keeps results correct" {
    // Many distinct states: (a|b)*a(a|b){10} needs 2^11 DFA states.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(), "a(a|b){11}c", plain);
    const prog = try compile(std.heap.page_allocator, root);
    const d = try Dfa.create(std.heap.page_allocator, prog);
    var prng = std.Random.DefaultPrng.init(42);
    const rnd = prng.random();
    var buf: [20000]u8 = undefined;
    for (&buf) |*c| c.* = if (rnd.boolean()) 'a' else 'b';
    // no 'c' in the haystack -> must not match, even across flushes
    try std.testing.expectEqual(@as(?usize, null), d.firstMatchingLine(&buf, 0, buf.len, false));
    buf[19000] = 'c';
    buf[18988] = 'a';
    try std.testing.expectEqual(@as(?usize, 0), d.firstMatchingLine(&buf, 0, buf.len, false));
}

fn testSpan(pattern: []const u8, line: []const u8) !?Span {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const root = try parse(arena.allocator(), pattern, plain);
    const prog = try compile(std.heap.page_allocator, root);
    const d = try Dfa.create(std.heap.page_allocator, prog);
    defer d.deinit();
    return d.nextMatch(line, 0, line.len);
}

test "regex: nullable alternatives and optional repeats keep GNU ERE span positions" {
    try std.testing.expectEqual(@as(?Span, .{ .start = 1, .end = 3 }), try testSpan("a|aa", "xaaab"));
    try std.testing.expectEqual(@as(?Span, .{ .start = 1, .end = 3 }), try testSpan("(a|)b", "aab"));
    try std.testing.expectEqual(@as(?Span, .{ .start = 0, .end = 1 }), try testSpan("^(a|)$", "a"));
    try std.testing.expectEqual(@as(?Span, .{ .start = 1, .end = 4 }), try testSpan("(a|ab)?b", "aabb"));
    try std.testing.expectEqual(@as(?Span, .{ .start = 0, .end = 3 }), try testSpan("((a?)|b){0,2}c", "abc"));
    try std.testing.expectEqual(@as(?Span, .{ .start = 0, .end = 3 }), try testSpan("(a{0,2})b", "aab"));
}

test "regex: zero-width walks past 64 nodes (nested counted repeats of \\b)" {
    // The walks after a word assertion used fixed 64-entry buffers: past
    // them an assertion was seeded unresolved and judged one byte later, so
    // "-" (which no branch accepts) ended up inside the span. GNU grep: "C".
    const s = (try testSpan("((( |[^ -]|\\b)+)+){2,3}", "C-")).?;
    try std.testing.expectEqual(@as(usize, 0), s.start);
    try std.testing.expectEqual(@as(usize, 1), s.end);
    // Deeper (GNU grep backtracks for minutes here, no verdict): no branch
    // accepts "-", so the longest span from 0 can only be "C".
    const t = (try testSpan("(((( |[^ -]|\\b)+)+){2,3}){2,3}", "C-")).?;
    try std.testing.expectEqual(@as(usize, 1), t.end);
}

/// Every non-overlapping span of `pattern` wrapped for `-w`, as "start-end".
fn testWordSpans(pattern: []const u8, line: []const u8, buf: []u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const root = try wordWrap(arena.allocator(), try parse(arena.allocator(), pattern, plain));
    const prog = try compile(std.heap.page_allocator, root);
    const d = try Dfa.create(std.heap.page_allocator, prog);
    defer d.deinit();
    var w: std.Io.Writer = .fixed(buf);
    var from: usize = 0;
    while (from <= line.len) {
        const m = d.nextMatch(line, from, line.len) orelse break;
        try w.print("{d}-{d} ", .{ m.start, m.end });
        from = if (m.end > m.start) m.end else m.start + 1;
    }
    return w.buffered();
}

test "regex: -w edges are zero-width (the separators stay out of the span)" {
    var buf: [256]u8 = undefined;
    // `(^|\W)P($|\W)` used to give "0-4 7-11" here: "foo " and ",foo".
    try std.testing.expectEqualStrings("0-3 4-7 8-11 ", try testWordSpans("fo+", "foo foo,foo bar", &buf));
    // GNU grep retries later starts: the first "foo" of "foofoo" fails the
    // right edge and the second fails the left one; the last word answers.
    try std.testing.expectEqualStrings("7-10 ", try testWordSpans("fo+", "foofoo foo", &buf));
    // ... and shorter ends at the same start: "abc" fails, "ab" is a word.
    try std.testing.expectEqualStrings("0-2 ", try testWordSpans("abc?", "ab", &buf));
    try std.testing.expectEqualStrings("5-7 ", try testWordSpans("abc?", "abcd ab", &buf));
    // Several alternatives (what several -e / -F patterns compile to).
    try std.testing.expectEqualStrings("0-3 11-14 ", try testWordSpans("foo|bar", "foo foobar bar", &buf));
    // A `^` / `$` right next to the edges still works (`-w '^foo'`, `-w -x`).
    try std.testing.expectEqualStrings("0-3 ", try testWordSpans("^foo", "foo foo", &buf));
    try std.testing.expectEqualStrings("4-7 ", try testWordSpans("foo$", "foo foo", &buf));
    try std.testing.expect(try testMatch("^foo", "foo bar", .{ .word = true }));
    try std.testing.expect(!try testMatch("^foo", "xfoo bar", .{ .word = true }));
    try std.testing.expect(try testMatch("^foo$", "foo", .{ .word = true }));
    try std.testing.expect(try testMatch("fo+", "foofoo foo", .{ .word = true }));
    try std.testing.expect(!try testMatch("fo+", "foofoo xfoo", .{ .word = true }));
}

test "regex: with -U a negated class keeps the newline" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const multi = try parse(arena.allocator(), "a[^x]b", .{ .multiline = true });
    try std.testing.expect(multi.cat[1].set['\n']);
    // A line search still prunes it (a line holds no '\n').
    const line = try parse(arena.allocator(), "a[^x]b", plain);
    try std.testing.expect(!line.cat[1].set['\n']);
    const prog = try compile(std.heap.page_allocator, multi);
    const d = try Dfa.create(std.heap.page_allocator, prog);
    defer d.deinit();
    const m = d.nextMatchMulti("xa\nbx\n", 0, 6).?;
    try std.testing.expectEqual(@as(usize, 1), m.start);
    try std.testing.expectEqual(@as(usize, 4), m.end);
}
