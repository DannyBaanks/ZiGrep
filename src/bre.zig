//! BRE -> ERE translation (zgrep speaks ERE, like rg).
//!
//! GNU grep's default dialect is BRE, which is *not* a subset of ERE: the
//! escapes are inverted. Accepting `-G` and parsing the pattern as ERE (what
//! zgrep used to do) silently changes the meaning of the pattern. This module
//! translates BRE into the ERE zgrep already understands, so `-G` either
//! works or reports a real error.

const std = @import("std");

/// Translates a BRE pattern into ERE, allocating in `arena`.
///
/// The mapping (outside a bracket expression):
///   BRE        ERE          meaning
///   `\(`  ->   `(`          group open
///   `\)`  ->   `)`          group close
///   `\{`  ->   `{`          repeat open
///   `\}`  ->   `}`          repeat close
///   `\|`  ->   `|`          alternation
///   `\+`  ->   `+`          one or more
///   `\?`  ->   `?`          zero or one
///   `(`   ->   `\(`         literal parenthesis
///   `)`   ->   `\)`
///   `{`   ->   `\{`         literal brace
///   `}`   ->   `\}`
///   `|`   ->   `\|`         literal pipe
///   `+`   ->   `\+`         literal plus
///   `?`   ->   `\?`         literal question
///   `*`, `\+` and `\?` are literal at a pattern, branch or group start.
///
/// Inside `[...]` both dialects agree except for `[[:class:]]`, which is POSIX
/// and works in both.
pub fn breToEre(arena: std.mem.Allocator, pattern: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    // Zgrep runs are bounded; a failed allocation just returns the pattern
    // unchanged, which then fails parsing with a clear message.
    breToEreInto(arena, pattern, &out) catch {
        out.deinit(arena);
        return pattern;
    };
    if (out.items.len == 0) return "";
    return out.toOwnedSlice(arena) catch pattern;
}

/// Single-byte ERE equivalent of an unbounded or optional BRE operator.
fn simpleRepeat(pattern: []const u8, i: usize) ?u8 {
    if (i >= pattern.len) return null;
    if (pattern[i] == '*') return '*';
    if (pattern[i] != '\\' or i + 1 >= pattern.len) return null;
    return switch (pattern[i + 1]) {
        '+', '?' => pattern[i + 1],
        else => null,
    };
}

fn breToEreInto(arena: std.mem.Allocator, pattern: []const u8, out: *std.ArrayList(u8)) !void {
    var in_class = false; // inside [...]
    var at_branch_start = true; // start of pattern, or after the BRE operators \( and \|
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        const c = pattern[i];
        if (!in_class) {
            if (simpleRepeat(pattern, i)) |first| {
                if (first != '*') i += 1;
                var op = first;
                if (at_branch_start) {
                    // Without a preceding atom, the first operator is literal.
                    try out.append(arena, '\\');
                } else {
                    // Repeating the same operator is idempotent. Combining
                    // any two distinct ones permits zero or more copies.
                    // In particular, BRE a\+\? must not become lazy ERE a+?.
                    while (simpleRepeat(pattern, i + 1)) |next| {
                        if (next != op) op = '*';
                        i += if (next == '*') @as(usize, 1) else 2;
                    }
                }
                try out.append(arena, op);
                at_branch_start = false;
                continue;
            }
        }
        if (c == '\\' and in_class) {
            // POSIX: inside a bracket expression a backslash is a literal
            // byte (`[\]` is the class {\}). ZiGrep's ERE reads `\` as an
            // escape there (like rg), so it goes out doubled. It used to be
            // copied as an escape pair: `[\]` became "unterminated [ class".
            try out.appendSlice(arena, "\\\\");
            continue;
        }
        if (c == '\\' and i + 1 < pattern.len) {
            const e = pattern[i + 1];
            switch (e) {
                '(', ')', '{', '}', '|' => {
                    // In BRE these are the OPERATORS, so they lose the escape.
                    try out.append(arena, e);
                },
                else => {
                    // In GNU BRE, a backslash before an otherwise ordinary
                    // alphanumeric byte quotes nothing: `\d` means `d`, not
                    // the ERE engine's digit shorthand, and `\t` means `t`,
                    // not a tab. Preserve the extensions understood by both
                    // GNU grep and the native engine, plus backreferences; the
                    // latter still fail with the native engine's documented
                    // unsupported-escape error.
                    if (std.ascii.isAlphanumeric(e) and
                        (e < '1' or e > '9') and
                        e != 'w' and e != 'W' and e != 's' and e != 'S' and
                        e != 'b' and e != 'B')
                    {
                        try out.append(arena, e);
                    } else {
                        try out.append(arena, c);
                        try out.append(arena, e);
                    }
                },
            }
            if (e == '(' or e == '|') {
                at_branch_start = true;
                i += 1;
                continue;
            }
            at_branch_start = false;
            i += 1;
            continue;
        }
        if (in_class) {
            // A POSIX class `[:alpha:]` has its own `]`: that one does NOT
            // close the bracket expression, or `[[:digit:]]+` would translate
            // into `[[:digit:]\]\+` and match nothing.
            if (c == '[' and i + 1 < pattern.len and pattern[i + 1] == ':') {
                const rest = pattern[i + 2 ..];
                if (std.mem.indexOf(u8, rest, ":]")) |k| {
                    try out.appendSlice(arena, pattern[i .. i + 2 + k + 2]);
                    i += 2 + k + 1;
                    continue;
                }
            }
            try out.append(arena, c);
            if (c == ']') in_class = false;
            continue;
        }
        switch (c) {
            '[' => {
                try out.append(arena, c);
                // `]` right after `[` or `[^` is a literal member, not the
                // end: `[]a]`, `[^]a]` (POSIX). It used to close the class.
                if (i + 1 < pattern.len and pattern[i + 1] == '^') {
                    try out.append(arena, '^');
                    i += 1;
                }
                if (i + 1 < pattern.len and pattern[i + 1] == ']') {
                    try out.append(arena, ']');
                    i += 1;
                }
                in_class = true;
                at_branch_start = false;
            },
            ']' => {
                // Outside a class, `]` is a literal in both dialects, but ERE
                // would read it as an unmatched class terminator.
                try out.appendSlice(arena, "\\]");
                at_branch_start = false;
            },
            '^' => {
                // BRE recognizes ^ only at a pattern or branch start. The
                // native ERE parser treats it as an anchor in every position.
                if (at_branch_start) {
                    try out.append(arena, c);
                    // Keep branch-start state: `^*` has a literal leading *.
                } else {
                    try out.appendSlice(arena, "\\^");
                    at_branch_start = false;
                }
            },
            '$' => {
                // BRE recognizes $ only at expression end, before \) or \|.
                if (isBreEndAnchor(pattern, i)) {
                    try out.append(arena, c);
                } else {
                    try out.appendSlice(arena, "\\$");
                }
                at_branch_start = false;
            },
            '(' => {
                try out.appendSlice(arena, "\\(");
                // Unescaped ( is a literal BRE byte, not a group operator.
                at_branch_start = false;
            },
            ')' => {
                try out.appendSlice(arena, "\\)");
                at_branch_start = false;
            },
            '{' => {
                try out.appendSlice(arena, "\\{");
                at_branch_start = false;
            },
            '}' => {
                try out.appendSlice(arena, "\\}");
                at_branch_start = false;
            },
            '|' => {
                try out.appendSlice(arena, "\\|");
                // Unescaped | is a literal BRE byte, not an alternation.
                at_branch_start = false;
            },
            '+' => {
                try out.appendSlice(arena, "\\+");
                at_branch_start = false;
            },
            '?' => {
                try out.appendSlice(arena, "\\?");
                at_branch_start = false;
            },
            else => {
                try out.append(arena, c);
                at_branch_start = false;
            },
        }
    }
}

fn isBreEndAnchor(pattern: []const u8, i: usize) bool {
    if (i + 1 == pattern.len) return true;
    return pattern[i + 1] == '\\' and i + 2 < pattern.len and
        (pattern[i + 2] == ')' or pattern[i + 2] == '|');
}

test "breToEre: the inverted escapes" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "a\\(b\\)c", "a(b)c" },
        .{ "a\\{2\\}", "a{2}" },
        .{ "a\\|b", "a|b" },
        .{ "a\\+", "a+" },
        .{ "a\\?", "a?" },
        .{ "a(b)c", "a\\(b\\)c" },
        .{ "^*a", "^\\*a" },
        .{ "[]a]", "[]a]" },
        .{ "[^]a]", "[^]a]" },
        .{ "[\\]", "[\\\\]" },
        .{ "[][:punct:]b-]", "[][:punct:]b-]" },
        .{ "\\(^*x\\)", "(^\\*x)" },
        .{ "a{2}", "a\\{2\\}" },
        .{ "a|b", "a\\|b" },
        .{ "a+b", "a\\+b" },
        .{ "a?b", "a\\?b" },
        .{ "a*", "a*" },
        .{ "a**", "a*" },
        .{ "a***b", "a*b" },
        .{ "a\\***", "a\\**" },
        .{ "**", "\\**" },
        .{ "a\\+*", "a*" },
        .{ "a\\?\\+", "a*" },
        .{ "a\\+\\?", "a*" },
        .{ "a\\+\\+", "a+" },
        .{ "a\\?\\?", "a?" },
        .{ "^\\+*", "^\\+*" },
        .{ "\\(\\?\\|\\+\\)", "(\\?|\\+)" },
        .{ "a*\\+\\?b", "a*b" },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const got = breToEre(arena.allocator(), c[0]);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

test "breToEre: a leading * stays literal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("\\*ab", breToEre(arena.allocator(), "*ab"));
    try std.testing.expectEqualStrings("a*b", breToEre(arena.allocator(), "a*b"));
    try std.testing.expectEqualStrings("(ab)*c", breToEre(arena.allocator(), "\\(ab\\)*c"));
}

test "breToEre: classes are left alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("[abc]", breToEre(arena.allocator(), "[abc]"));
    // In BRE a `+` after a class is a LITERAL plus, so it must be escaped.
    try std.testing.expectEqualStrings("[[:digit:]]\\+", breToEre(arena.allocator(), "[[:digit:]]+"));
    // A `(` inside a class is a literal in both dialects.
    try std.testing.expectEqualStrings("[(]", breToEre(arena.allocator(), "[(]"));
}

test "breToEre: ordinary alphanumeric escapes are literal" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "\\d", "d" },
        .{ "\\t", "t" },
        .{ "\\n", "n" },
        .{ "\\0", "0" },
        .{ "\\w", "\\w" },
        .{ "\\s", "\\s" },
        .{ "\\b", "\\b" },
        .{ "\\1", "\\1" },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        try std.testing.expectEqualStrings(c[1], breToEre(arena.allocator(), c[0]));
    }
}

test "breToEre: anchors are contextual and literal punctuation does not open a branch" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "a^b", "a\\^b" },
        .{ "a$b", "a\\$b" },
        .{ "^a", "^a" },
        .{ "a$", "a$" },
        .{ "\\(a\\|^b\\)", "(a|^b)" },
        .{ "a$\\|b$", "a$|b$" },
        .{ "\\(a^b$\\)", "(a\\^b$)" },
        .{ "^*a", "^\\*a" },
        .{ "(*a", "\\(*a" },
        .{ "|*a", "\\|*a" },
        .{ "\\|*a", "|\\*a" },
    };
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        try std.testing.expectEqualStrings(c[1], breToEre(arena.allocator(), c[0]));
    }
}
