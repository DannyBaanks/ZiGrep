//! filter.zig — Universal Filter & Ignore Engine for zigrep.
//!
//! Features:
//!   1. Default noisy directories & file extensions (caches, virtualenvs, binaries).
//!   2. .gitignore / .ignore / .dataignore with git's semantics (gitignore.zig):
//!      nested files, negation, anchoring, dir-only rules, `**`.
//!   3. CLI chaining:
//!      --exclude-dir=DIR1,DIR2
//!      --exclude-ext=EXT1,EXT2
//!      --include-ext=EXT1,EXT2
//!      --exclude=GLOB
//!      --include=GLOB
//!   4. Zero-cost fast filtering in raw dirent buffers before statx/openat.
const std = @import("std");
const Allocator = std.mem.Allocator;
const vfs = @import("vfs.zig");
const gitignore = @import("gitignore.zig");
pub const IgnoreNode = gitignore.Node;

pub const default_excluded_dirs = [_][]const u8{
    ".git",
    ".zig-cache",
    "__pycache__",
    "node_modules",
    ".venv",
    "venv",
    "target",
    ".cache",
    ".idea",
    ".vscode",
};

pub const default_excluded_exts = [_][]const u8{
    ".pyc",
    ".pyo",
    ".o",
    ".a",
    ".so",
    ".dylib",
    ".dll",
    ".class",
    ".jar",
    ".log",
    ".min.js",
    ".min.css",
    ".map",
    ".lock",
    ".swp",
    ".DS_Store",
};

/// Glob dialect for `--include` / `--exclude` / `--exclude-dir` / `--pre-glob`,
/// aligned with ripgrep's `-g` (globset):
///   `*`      any run of characters except '/'
///   `?`      one character except '/'
///   `**`     any number of path segments (`a/**/b`, `**/x`, `a/**`)
///   `[abc]`  a class; `[!a-z]` / `[^a-z]` negated; ranges; `]` first is literal
///   `{a,b}`  alternatives, nestable (`*.{ts,tsx}`)
///   `\x`     a literal x
/// A trailing '/' (directory marker) is ignored. Case-sensitive, like rg.
/// A pattern WITH a '/' is matched against the path relative to the search
/// root (a leading '/' anchors it there); one without '/' against the name.
/// That split is the caller's (FilterEngine); this function matches one text.
pub fn globMatch(text: []const u8, pattern: []const u8) bool {
    return globMatchOpts(text, pattern, true);
}

/// `.gitignore` / `.dataignore` lines: the same matcher without braces (in
/// gitignore `{a,b}` is literal text).
pub fn matchPattern(name: []const u8, pattern: []const u8) bool {
    return globMatchOpts(name, pattern, false);
}

fn globMatchOpts(text: []const u8, pattern: []const u8, braces: bool) bool {
    var p = pattern;
    if (p.len > 1 and p[p.len - 1] == '/') p = p[0 .. p.len - 1];
    if (braces and std.mem.indexOfScalar(u8, p, '{') != null) {
        var buf: [max_glob_len]u8 = undefined;
        var budget: usize = max_brace_alternatives;
        return braceMatch(text, p, &buf, 0, &budget);
    }
    return globCore(text, p);
}

const max_glob_len = 1024;
/// Caps the brace expansion (a pathological `{a,b}{a,b}...` cannot explode).
const max_brace_alternatives = 256;

fn classEnd(pat: []const u8, start: usize) ?usize {
    if (start >= pat.len or pat[start] != '[') return null;
    const class = classMatch(pat[start..], 0) orelse return null;
    return start + class.len;
}

/// Expands the FIRST top-level `{...}` of `rest` into its alternatives, each
/// appended to `prefix_buf[0..plen]`, and recurses on the remainder.
fn braceMatch(text: []const u8, rest: []const u8, prefix_buf: *[max_glob_len]u8, plen: usize, budget: *usize) bool {
    // Find the first unescaped '{' with its matching '}'.
    var i: usize = 0;
    var open: ?usize = null;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '\\') {
            i += 1;
            continue;
        }
        if (rest[i] == '[') {
            // A class may contain brace syntax literally: skip it whole.
            if (classEnd(rest, i)) |end| i = end - 1;
            continue;
        }
        if (rest[i] == '{') {
            open = i;
            break;
        }
    }
    const o = open orelse {
        if (plen + rest.len > max_glob_len) return false;
        @memcpy(prefix_buf[plen .. plen + rest.len], rest);
        if (budget.* == 0) return false;
        budget.* -= 1;
        return globCore(text, prefix_buf[0 .. plen + rest.len]);
    };
    // Matching '}' and the top-level commas between.
    var depth: usize = 0;
    var close: ?usize = null;
    var k = o;
    while (k < rest.len) : (k += 1) {
        const c = rest[k];
        if (c == '\\') {
            k += 1;
            continue;
        }
        if (c == '[') {
            if (classEnd(rest, k)) |end| k = end - 1;
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}') {
            depth -= 1;
            if (depth == 0) {
                close = k;
                break;
            }
        }
    }
    const cl = close orelse {
        // Unbalanced: the '{' is literal.
        if (plen + rest.len > max_glob_len) return false;
        @memcpy(prefix_buf[plen .. plen + rest.len], rest);
        return globCore(text, prefix_buf[0 .. plen + rest.len]);
    };
    const head = rest[0..o];
    const body = rest[o + 1 .. cl];
    const tail = rest[cl + 1 ..];
    if (plen + head.len > max_glob_len) return false;
    @memcpy(prefix_buf[plen .. plen + head.len], head);
    const base = plen + head.len;
    var start: usize = 0;
    depth = 0;
    var m: usize = 0;
    while (m <= body.len) : (m += 1) {
        const at_end = m == body.len;
        if (!at_end) {
            const c = body[m];
            if (c == '\\') {
                m += 1;
                continue;
            }
            if (c == '[') {
                if (classEnd(body, m)) |end| m = end - 1;
                continue;
            }
            if (c == '{') depth += 1;
            if (c == '}') depth -= 1;
        }
        if (at_end or (body[m] == ',' and depth == 0)) {
            const alt = body[start..m];
            // alt + tail is a new `rest` (alt may hold nested braces).
            var tmp: [max_glob_len]u8 = undefined;
            if (alt.len + tail.len > max_glob_len) return false;
            @memcpy(tmp[0..alt.len], alt);
            @memcpy(tmp[alt.len .. alt.len + tail.len], tail);
            var pb: [max_glob_len]u8 = undefined;
            @memcpy(pb[0..base], prefix_buf[0..base]);
            if (braceMatch(text, tmp[0 .. alt.len + tail.len], &pb, base, budget)) return true;
            if (budget.* == 0) return false;
            start = m + 1;
        }
    }
    return false;
}

/// `*`, `?`, `**`, `[...]` and `\x` over one text, no braces.
///
/// A pattern with at most one star token is matched by the backtracking
/// `globBacktrack` (with a single star its loop is O(pattern x text)). With
/// two or more, plain backtracking is exponential (`*a*a*a*a*a*a*b` against a
/// 60-char name took seconds, so a cloned repo's `.gitignore` could hang a
/// search), so those go through `globNfa`, which simulates every possible
/// position at once in O(pattern x text) time with the same semantics.
fn globCore(text: []const u8, pat: []const u8) bool {
    if (starTokens(pat) >= 2) return globNfa(text, pat);
    return globBacktrack(text, pat);
}

/// How many star tokens (`*`, `**`, `**/`, ...) `pat` holds, capped at 2.
fn starTokens(pat: []const u8) usize {
    var n: usize = 0;
    var p: usize = 0;
    while (p < pat.len) {
        const tok = tokAt(pat, p);
        if (tok.kind != .one) {
            n += 1;
            if (n >= 2) return n;
        }
        p = tok.next;
    }
    return n;
}

const TokKind = enum {
    /// One character: a literal, `?`, `[...]` or `\x`.
    one,
    /// `*`: any run without '/'.
    star,
    /// `**` not followed by '/' (incl. a trailing one): any run, '/' too.
    dstar,
    /// `**/`: nothing, or any run ending in '/' (zero or more segments).
    dstar_slash,
};
const Tok = struct { kind: TokKind, next: usize };

/// The token that starts at `pat[p]` (p < pat.len) and where the next one
/// starts. The split depends on the pattern alone, never on the text, and
/// mirrors `globBacktrack`'s left-to-right reading exactly.
fn tokAt(pat: []const u8, p: usize) Tok {
    switch (pat[p]) {
        '*' => {
            if (p + 1 < pat.len and pat[p + 1] == '*') {
                var q = p + 2;
                while (q < pat.len and pat[q] == '*') q += 1;
                if (q < pat.len and pat[q] == '/') return .{ .kind = .dstar_slash, .next = q + 1 };
                return .{ .kind = .dstar, .next = q };
            }
            return .{ .kind = .star, .next = p + 1 };
        },
        '[' => {
            // A class's length does not depend on the character tested.
            if (classMatch(pat[p..], 0)) |r| return .{ .kind = .one, .next = p + r.len };
            return .{ .kind = .one, .next = p + 1 };
        },
        '\\' => return .{ .kind = .one, .next = if (p + 1 >= pat.len) p + 1 else p + 2 },
        else => return .{ .kind = .one, .next = p + 1 },
    }
}

/// Whether the one-character token at `pat[p]` matches `ch` (same rules as
/// the single-character cases of `globBacktrack`).
fn oneMatches(pat: []const u8, p: usize, ch: u8) bool {
    switch (pat[p]) {
        '?' => return ch != '/',
        '[' => {
            const r = classMatch(pat[p..], ch) orelse return ch == '[';
            return r.matched and ch != '/';
        },
        '\\' => {
            if (p + 1 >= pat.len) return ch == '\\';
            return ch == pat[p + 1];
        },
        else => |c| return ch == c,
    }
}

/// Bitset words kept on the stack (patterns up to 2047 bytes); longer
/// patterns borrow them from the page allocator.
const nfa_stack_words = 32;

inline fn bitGet(set: []const u64, i: usize) bool {
    return ((set[i >> 6] >> @intCast(i & 63)) & 1) != 0;
}
inline fn bitSet(set: []u64, i: usize) void {
    set[i >> 6] |= @as(u64, 1) << @intCast(i & 63);
}

/// Adds the empty-match moves: every star token may match nothing. Moves
/// only go forward, so one increasing pass reaches the full closure.
fn nfaClosure(pat: []const u8, set: []u64) void {
    var p: usize = 0;
    while (p < pat.len) {
        if (set[p >> 6] == 0) {
            p = (p | 63) + 1;
            continue;
        }
        if (bitGet(set, p)) {
            const tok = tokAt(pat, p);
            if (tok.kind != .one) bitSet(set, tok.next);
        }
        p += 1;
    }
}

/// `globBacktrack`'s language, matched as a set of live pattern offsets
/// (Thompson-style): `cur` holds the token starts reached so far; `cur_in`
/// marks `**/` tokens (by their start) that are inside their run, waiting
/// for a '/' that ends it. O(pattern x text) time, no recursion.
fn globNfa(text: []const u8, pat: []const u8) bool {
    const words = pat.len / 64 + 1;
    var stack: [4 * nfa_stack_words]u64 = undefined;
    var heap: ?[]u64 = null;
    defer if (heap) |h| std.heap.page_allocator.free(h);
    const mem: []u64 = if (words <= nfa_stack_words) stack[0 .. 4 * words] else blk: {
        const h = std.heap.page_allocator.alloc(u64, 4 * words) catch return globBacktrack(text, pat);
        heap = h;
        break :blk h;
    };
    var cur = mem[0..words];
    var cur_in = mem[words .. 2 * words];
    var nxt = mem[2 * words .. 3 * words];
    var nxt_in = mem[3 * words .. 4 * words];
    @memset(cur, 0);
    @memset(cur_in, 0);
    bitSet(cur, 0);
    nfaClosure(pat, cur);

    for (text) |ch| {
        @memset(nxt, 0);
        @memset(nxt_in, 0);
        var p: usize = 0;
        while (p < pat.len) {
            const wi = p >> 6;
            if (cur[wi] == 0 and cur_in[wi] == 0) {
                p = (p | 63) + 1;
                continue;
            }
            const live = bitGet(cur, p);
            const inside = bitGet(cur_in, p);
            if (live or inside) {
                const tok = tokAt(pat, p);
                if (inside or tok.kind == .dstar_slash) {
                    // `**/`: stay inside the run; a '/' may also end it.
                    bitSet(nxt_in, p);
                    if (ch == '/') bitSet(nxt, tok.next);
                }
                if (live) switch (tok.kind) {
                    .one => if (oneMatches(pat, p, ch)) bitSet(nxt, tok.next),
                    .star => if (ch != '/') bitSet(nxt, p),
                    .dstar => bitSet(nxt, p),
                    .dstar_slash => {},
                };
            }
            p += 1;
        }
        nfaClosure(pat, nxt);
        var alive = false;
        for (nxt, nxt_in) |a, b| {
            if ((a | b) != 0) {
                alive = true;
                break;
            }
        }
        if (!alive) return false;
        std.mem.swap([]u64, &cur, &nxt);
        std.mem.swap([]u64, &cur_in, &nxt_in);
    }
    return bitGet(cur, pat.len);
}

/// The reference matcher: plain left-to-right backtracking. Exponential in
/// the number of star tokens, so `globCore` only uses it for patterns with at
/// most one (and the tests use it as the oracle for `globNfa`).
fn globBacktrack(text: []const u8, pat: []const u8) bool {
    var t: usize = 0;
    var p: usize = 0;
    while (p < pat.len) {
        const c = pat[p];
        if (c == '*') {
            if (p + 1 < pat.len and pat[p + 1] == '*') {
                // `**`: any number of segments. `**/x` may match zero
                // segments; a trailing `**` matches everything below.
                var q = p + 2;
                while (q < pat.len and pat[q] == '*') q += 1;
                if (q == pat.len) return true;
                if (pat[q] == '/') {
                    const rest = pat[q + 1 ..];
                    // zero segments, then after every '/'
                    if (globBacktrack(text[t..], rest)) return true;
                    var k = t;
                    while (k < text.len) : (k += 1) {
                        if (text[k] == '/' and globBacktrack(text[k + 1 ..], rest)) return true;
                    }
                    return false;
                }
                // `**x` (not followed by '/') behaves like `*` across '/'.
                const rest = pat[q..];
                var k = t;
                while (k <= text.len) : (k += 1) {
                    if (globBacktrack(text[k..], rest)) return true;
                }
                return false;
            }
            // `*`: any run without '/'.
            const rest = pat[p + 1 ..];
            var k = t;
            while (true) {
                if (globBacktrack(text[k..], rest)) return true;
                if (k >= text.len or text[k] == '/') return false;
                k += 1;
            }
        }
        if (t >= text.len) return false;
        switch (c) {
            '?' => {
                if (text[t] == '/') return false;
                t += 1;
                p += 1;
            },
            '[' => {
                const r = classMatch(pat[p..], text[t]) orelse {
                    // No closing ']': a literal '['.
                    if (text[t] != '[') return false;
                    t += 1;
                    p += 1;
                    continue;
                };
                if (!r.matched or text[t] == '/') return false;
                t += 1;
                p += r.len;
            },
            '\\' => {
                if (p + 1 >= pat.len) {
                    if (text[t] != '\\') return false;
                    t += 1;
                    p += 1;
                    continue;
                }
                if (text[t] != pat[p + 1]) return false;
                t += 1;
                p += 2;
            },
            else => {
                if (text[t] != c) return false;
                t += 1;
                p += 1;
            },
        }
    }
    return t == text.len;
}

const ClassResult = struct { matched: bool, len: usize };

/// `[...]` at the start of `pat`; null when there is no closing ']'.
fn classMatch(pat: []const u8, ch: u8) ?ClassResult {
    var i: usize = 1;
    var negate = false;
    if (i < pat.len and (pat[i] == '!' or pat[i] == '^')) {
        negate = true;
        i += 1;
    }
    var matched = false;
    var first = true;
    while (i < pat.len) {
        if (pat[i] == ']' and !first) return .{ .matched = matched != negate, .len = i + 1 };
        first = false;
        var lo = pat[i];
        if (lo == '\\' and i + 1 < pat.len) {
            i += 1;
            lo = pat[i];
        }
        if (i + 2 < pat.len and pat[i + 1] == '-' and pat[i + 2] != ']') {
            var hi = pat[i + 2];
            var adv: usize = 3;
            if (hi == '\\' and i + 3 < pat.len) {
                hi = pat[i + 3];
                adv = 4;
            }
            if (ch >= lo and ch <= hi) matched = true;
            i += adv;
        } else {
            if (ch == lo) matched = true;
            i += 1;
        }
    }
    return null;
}

pub fn matchesExt(name: []const u8, ext: []const u8) bool {
    if (ext.len == 0) return false;
    if (ext[0] == '.') {
        return std.mem.endsWith(u8, name, ext);
    }
    if (name.len > ext.len + 1 and name[name.len - ext.len - 1] == '.') {
        return std.mem.endsWith(u8, name, ext);
    }
    return false;
}

/// A glob with a '/' (other than a trailing one) names a PATH, not a name.
pub fn isPathGlob(pattern: []const u8) bool {
    const p = if (pattern.len > 1 and pattern[pattern.len - 1] == '/') pattern[0 .. pattern.len - 1] else pattern;
    return std.mem.indexOfScalar(u8, p, '/') != null;
}

/// CLI globs are registered once and checked for every visited file. Keep the
/// path classification and the common literal-suffix form with the rule so
/// `*.ext` and `**/*.ext` do not reparse a glob for each file.
const CliGlob = struct {
    include: bool,
    scope: enum { files, both, dirs } = .files,
    pattern: []const u8,
    path: bool,
    suffix: ?[]const u8,
};

fn compileCliGlob(pattern: []const u8, include: bool) CliGlob {
    const path = isPathGlob(pattern);
    const prefix: []const u8 = if (std.mem.startsWith(u8, pattern, "**/*")) "**/*" else if (!path and std.mem.startsWith(u8, pattern, "*")) "*" else "";
    var suffix: ?[]const u8 = null;
    if (prefix.len > 0) {
        const tail = pattern[prefix.len..];
        var plain = true;
        for (tail) |c| {
            if (c == '*' or c == '?' or c == '[' or c == '\\' or c == '{' or c == '/') {
                plain = false;
                break;
            }
        }
        if (plain) suffix = tail;
    }
    return .{ .include = include, .pattern = pattern, .path = path, .suffix = suffix };
}

fn matchesCliGlob(rule: CliGlob, name: []const u8, rel: ?[]const u8) bool {
    const text = if (rule.path) rel orelse return false else name;
    if (rule.suffix) |suffix| return std.mem.endsWith(u8, text, suffix);
    if (rule.path) {
        const anchored = if (rule.pattern.len > 0 and rule.pattern[0] == '/') rule.pattern[1..] else rule.pattern;
        return globMatch(text, anchored);
    }
    return globMatch(name, rule.pattern);
}

pub const FilterEngine = struct {
    gpa: Allocator,
    use_defaults: bool = true,
    skip_hidden: bool = false,
    no_ignore: bool = false,
    /// Set once `loadIgnoreFiles` has run. The upward `.dataignore` /
    /// `.gitignore` walk is deferred until a run actually needs it, so a
    /// micro-tree never pays for it.
    ignore_files_loaded: bool = false,

    excluded_dirs: std.ArrayList([]const u8),
    excluded_exts: std.ArrayList([]const u8),
    included_exts: std.ArrayList([]const u8),
    patterns: std.ArrayList(CliGlob) = .empty,
    has_include_pattern: bool = false,
    has_dir_globs: bool = false,
    /// Exact file names from the type registry (`Dockerfile`, `Makefile`):
    /// they are not extensions, so `matchesExt` (which needs a '.' before the
    /// extension) never matched them and `-t docker` missed `Dockerfile`.
    /// An include name counts as one more alternative of the include-ext set.
    excluded_names: std.ArrayList([]const u8),
    included_names: std.ArrayList([]const u8),
    /// `.gitignore` / `.dataignore` rules (git semantics, gitignore.zig).
    /// Created by `loadIgnoreFiles`; null when ignore files are off.
    ign_store: ?*gitignore.Store = null,
    /// The rule chain that applies at each directory search root.
    root_nodes: std.ArrayList(RootNode) = .empty,
    /// Search roots (the operands), used to turn `dir/name` into the path
    /// relative to its root for `--include`/`--exclude` globs that contain
    /// a '/' (rg matches those against the relative path). Borrowed.
    roots: []const []const u8 = &.{},
    /// True when some include/exclude glob contains a '/': only then do the
    /// callers' `...In(dir, name)` checks build the relative path.
    has_path_patterns: bool = false,

    pub fn init(gpa: Allocator) FilterEngine {
        return .{
            .gpa = gpa,
            .excluded_dirs = .empty,
            .excluded_exts = .empty,
            .included_exts = .empty,
            .excluded_names = .empty,
            .included_names = .empty,
        };
    }

    pub fn deinit(self: *FilterEngine) void {
        for (self.excluded_dirs.items) |item| self.gpa.free(item);
        self.excluded_dirs.deinit(self.gpa);
        for (self.excluded_exts.items) |item| self.gpa.free(item);
        self.excluded_exts.deinit(self.gpa);
        for (self.included_exts.items) |item| self.gpa.free(item);
        self.included_exts.deinit(self.gpa);
        for (self.patterns.items) |item| self.gpa.free(item.pattern);
        self.patterns.deinit(self.gpa);
        for (self.excluded_names.items) |item| self.gpa.free(item);
        self.excluded_names.deinit(self.gpa);
        for (self.included_names.items) |item| self.gpa.free(item);
        self.included_names.deinit(self.gpa);
        if (self.ign_store) |st| {
            st.deinit();
            self.gpa.destroy(st);
            self.ign_store = null;
        }
        for (self.root_nodes.items) |rn| self.gpa.free(rn.root);
        self.root_nodes.deinit(self.gpa);
    }

    pub fn addExcludedDirs(self: *FilterEngine, comma_separated: []const u8) !void {
        var it = std.mem.splitScalar(u8, comma_separated, ',');
        while (it.next()) |raw| {
            const trimmed = std.mem.trim(u8, raw, " ");
            if (trimmed.len > 0) {
                const dup = try self.gpa.dupe(u8, trimmed);
                try self.excluded_dirs.append(self.gpa, dup);
            }
        }
    }

    pub fn addExcludedExts(self: *FilterEngine, comma_separated: []const u8) !void {
        var it = std.mem.splitScalar(u8, comma_separated, ',');
        while (it.next()) |raw| {
            const trimmed = std.mem.trim(u8, raw, " ");
            if (trimmed.len > 0) {
                const dup = try self.gpa.dupe(u8, trimmed);
                try self.excluded_exts.append(self.gpa, dup);
            }
        }
    }

    pub fn addIncludedExts(self: *FilterEngine, comma_separated: []const u8) !void {
        var it = std.mem.splitScalar(u8, comma_separated, ',');
        while (it.next()) |raw| {
            const trimmed = std.mem.trim(u8, raw, " ");
            if (trimmed.len > 0) {
                const dup = try self.gpa.dupe(u8, trimmed);
                try self.included_exts.append(self.gpa, dup);
            }
        }
    }

    pub fn addExcludedName(self: *FilterEngine, name: []const u8) !void {
        const dup = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(dup);
        try self.excluded_names.append(self.gpa, dup);
    }

    pub fn addIncludedName(self: *FilterEngine, name: []const u8) !void {
        const dup = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(dup);
        try self.included_names.append(self.gpa, dup);
    }

    fn addPattern(self: *FilterEngine, pattern: []const u8, include: bool, dirs: bool) !void {
        const dup = try self.gpa.dupe(u8, pattern);
        errdefer self.gpa.free(dup);
        var rule = compileCliGlob(dup, include);
        if (dirs) rule.scope = if (std.mem.endsWith(u8, dup, "/")) .dirs else .both;
        try self.patterns.append(self.gpa, rule);
        if (rule.path) self.has_path_patterns = true;
        if (include) self.has_include_pattern = true;
        if (dirs and !include) self.has_dir_globs = true;
    }

    /// Only -g/--glob interpret a leading ! and participate in directory pruning.
    pub fn addGlob(self: *FilterEngine, pattern: []const u8) !void {
        if (pattern.len == 0) return;
        const negative = pattern.len > 1 and pattern[0] == '!';
        try self.addPattern(if (negative) pattern[1..] else pattern, !negative, true);
    }

    pub fn addExcludedPattern(self: *FilterEngine, pattern: []const u8) !void {
        try self.addPattern(pattern, false, false);
    }

    pub fn addIncludedPattern(self: *FilterEngine, pattern: []const u8) !void {
        try self.addPattern(pattern, true, false);
    }

    // The last matching CLI glob wins. An include still restricts unmatched
    // names, and a positive match cannot bypass ignore rules or type filters.
    fn excludedByGlob(self: *const FilterEngine, name: []const u8, rel: ?[]const u8, is_dir: bool) bool {
        var i = self.patterns.items.len;
        while (i > 0) {
            i -= 1;
            const rule = self.patterns.items[i];
            if (if (is_dir) rule.scope == .files else rule.scope == .dirs) continue;
            if (matchesCliGlob(rule, name, rel)) return !rule.include;
        }
        // Unmatched directories may still contain matching files.
        return !is_dir and self.has_include_pattern;
    }

    /// Which ignore files a directory holds. A walker that has already listed
    /// the directory passes what it saw, so a directory without ignore files
    /// costs no `openat` at all; `.all` means "not known, try each one".
    pub const IgnoreFiles = packed struct {
        dataignore: bool = false,
        gitignore: bool = false,
        ignore: bool = false,
        /// Directory holds a PEP 405 Python virtualenv (`pyvenv.cfg`) or
        /// freedesktop cache tag (`CACHEDIR.TAG`); skipped below root depth
        /// unless `--no-ignore` / `--no-default-ignore` disables defaults.
        venv_or_cache: bool = false,

        pub const all: IgnoreFiles = .{ .dataignore = true, .gitignore = true, .ignore = true };
        pub const none: IgnoreFiles = .{};

        pub fn any(self: IgnoreFiles) bool {
            return self.dataignore or self.gitignore or self.ignore;
        }

        /// Marks `name` if it is one of the ignore files or a venv/cache tag.
        pub fn note(self: *IgnoreFiles, name: []const u8) void {
            if (name.len == 10 and std.mem.eql(u8, name, "pyvenv.cfg")) {
                self.venv_or_cache = true;
                return;
            }
            if (name.len == 12 and std.mem.eql(u8, name, "CACHEDIR.TAG")) {
                self.venv_or_cache = true;
                return;
            }
            if (name.len < 7 or name[0] != '.') return;
            if (std.mem.eql(u8, name, ".gitignore")) self.gitignore = true else if (std.mem.eql(u8, name, ".ignore")) self.ignore = true else if (std.mem.eql(u8, name, ".dataignore")) self.dataignore = true;
        }
    };

    pub fn shouldPruneMarkedDir(self: *const FilterEngine, present: IgnoreFiles, depth: usize) bool {
        return self.use_defaults and depth > 0 and present.venv_or_cache;
    }

    pub const RootNode = struct { root: []const u8, node: ?*const IgnoreNode };

    /// Largest ignore file read; a bigger one is read up to this size.
    const max_ignore_file_bytes = 1 << 20;

    /// Appends the rules of `dir_path/file_name` (if it exists) to `rules`.
    fn readIgnoreFile(self: *const FilterEngine, io: std.Io, dir_path: []const u8, file_name: []const u8, rules: *std.ArrayList(gitignore.Rule)) void {
        var path_buf: [4096]u8 = undefined;
        const full_path = std.fmt.bufPrint(&path_buf, "{s}{s}{s}", .{
            dir_path,
            if (dir_path.len > 0 and (dir_path[dir_path.len - 1] == '/' or dir_path[dir_path.len - 1] == '\\')) "" else "/",
            file_name,
        }) catch return;
        const file = std.Io.Dir.cwd().openFile(io, full_path, .{}) catch return;
        defer file.close(io);
        const size = std.math.cast(usize, (file.stat(io) catch return).size) orelse return;
        if (size == 0) return;
        const bytes = self.gpa.alloc(u8, @min(size, max_ignore_file_bytes)) catch return;
        defer self.gpa.free(bytes);
        const n = file.readPositionalAll(io, bytes, 0) catch return;
        const parsed = gitignore.parse(self.gpa, bytes[0..n]) catch return;
        defer self.gpa.free(parsed);
        rules.appendSlice(self.gpa, parsed) catch {
            for (parsed) |r| self.gpa.free(r.glob);
        };
    }

    /// The ignore files of one directory, lowest precedence first:
    /// `.git/info/exclude` (repo root only), `.dataignore`, `.gitignore`,
    /// `.ignore` (the file rg, ag and fd share; rg ranks it above
    /// `.gitignore`). rg's own `.rgignore` is not read.
    fn dirRules(self: *const FilterEngine, io: std.Io, dir: []const u8, with_info_exclude: bool, present: IgnoreFiles) []gitignore.Rule {
        var rules: std.ArrayList(gitignore.Rule) = .empty;
        if (with_info_exclude) self.readIgnoreFile(io, dir, ".git/info/exclude", &rules);
        if (present.dataignore) self.readIgnoreFile(io, dir, ".dataignore", &rules);
        if (present.gitignore) self.readIgnoreFile(io, dir, ".gitignore", &rules);
        if (present.ignore) self.readIgnoreFile(io, dir, ".ignore", &rules);
        return rules.toOwnedSlice(self.gpa) catch blk: {
            for (rules.items) |r| self.gpa.free(r.glob);
            rules.deinit(self.gpa);
            break :blk &.{};
        };
    }

    fn isGitRoot(io: std.Io, gpa: Allocator, dir: []const u8) bool {
        const git_path = std.fs.path.join(gpa, &.{ dir, ".git" }) catch return false;
        defer gpa.free(git_path);
        return vfs.stat(io, git_path, false) != null;
    }

    /// Builds the rule chain of one directory root: the ignore files of the
    /// root and of every ancestor up to the repository root (the first
    /// directory with a `.git`), outermost first, so deeper files win.
    fn loadRootChain(self: *FilterEngine, io: std.Io, store: *gitignore.Store, root: []const u8) ?*const IgnoreNode {
        const abs = std.Io.Dir.cwd().realPathFileAlloc(io, root, self.gpa) catch return null;
        defer self.gpa.free(abs);

        var ancestors: std.ArrayList([]const u8) = .empty;
        defer ancestors.deinit(self.gpa);
        var git_root: ?[]const u8 = null;
        var cur: []const u8 = abs;
        while (true) {
            ancestors.append(self.gpa, cur) catch return null;
            if (isGitRoot(io, self.gpa, cur)) {
                git_root = cur;
                break;
            }
            const parent = std.fs.path.dirname(cur) orelse break;
            if (parent.len == 0 or std.mem.eql(u8, parent, cur)) break;
            cur = parent;
        }

        var node: ?*const IgnoreNode = null;
        var i = ancestors.items.len;
        while (i > 0) {
            i -= 1;
            const dir = ancestors.items[i];
            const is_git_root = git_root != null and dir.ptr == git_root.?.ptr and dir.len == git_root.?.len;
            const rules = self.dirRules(io, dir, is_git_root, .all);
            // Path from `dir` down to the root: the tail of `abs`.
            const prefix = if (dir.len >= abs.len) "" else std.mem.trimStart(u8, abs[dir.len..], "/\\");
            node = store.push(node, root, prefix, rules) orelse node;
        }
        return node;
    }

    /// Loads the ignore rules of every directory search root.
    ///
    /// Idempotent: every path (micro tree, swarm, `--sort` walk) calls it
    /// before walking, and the rules are read once.
    pub fn loadIgnoreFiles(self: *FilterEngine, io: std.Io, roots: []const [:0]const u8) void {
        if (self.ignore_files_loaded) return;
        self.ignore_files_loaded = true;
        if (self.no_ignore) return;

        const store = self.gpa.create(gitignore.Store) catch return;
        store.* = .{ .gpa = self.gpa };
        self.ign_store = store;
        for (roots) |root| {
            const info = vfs.stat(io, root, true) orelse continue;
            if (info.kind != .directory) continue;
            const node = self.loadRootChain(io, store, root);
            const root_dup = self.gpa.dupe(u8, root) catch continue;
            self.root_nodes.append(self.gpa, .{ .root = root_dup, .node = node }) catch self.gpa.free(root_dup);
        }
    }

    /// The rule chain to start a walk of `root` with.
    pub fn rootNode(self: *const FilterEngine, root: []const u8) ?*const IgnoreNode {
        for (self.root_nodes.items) |rn| {
            if (std.mem.eql(u8, rn.root, root)) return rn.node;
        }
        return null;
    }

    /// Called by the walkers for every directory below a root, before its
    /// entries are filtered: adds that directory's own ignore files to the
    /// chain. Thread-safe. Returns `parent` when the directory has none.
    pub fn enterDir(self: *const FilterEngine, io: std.Io, parent: ?*const IgnoreNode, dir: []const u8) ?*const IgnoreNode {
        return self.enterDirWith(io, parent, dir, .all);
    }

    /// `enterDir` when the caller already knows which ignore files `dir` has.
    pub fn enterDirWith(self: *const FilterEngine, io: std.Io, parent: ?*const IgnoreNode, dir: []const u8, present: IgnoreFiles) ?*const IgnoreNode {
        const store = self.ign_store orelse return parent;
        if (!present.any()) return parent;
        const rules = self.dirRules(io, dir, false, present);
        return store.push(parent, dir, "", rules) orelse parent;
    }

    /// Only the ignore-file verdict, for walkers that applied the other
    /// filters (`...At(null, ...)`) before they knew the directory's chain.
    pub fn ignoredByRules(node: ?*const IgnoreNode, dir: []const u8, name: []const u8, is_dir: bool) bool {
        return gitignore.decide(node, dir, name, is_dir, matchPattern) orelse false;
    }

    /// `--no-ignore` turns off what comes from ignore FILES and the built-in
    /// default lists: the loaders skip `.gitignore`/`.dataignore` and the
    /// caller clears `use_defaults`, so no ignore rules are loaded. It must
    /// NOT cancel what the user asked for explicitly (`--no-hidden`,
    /// `--exclude-dir`, `--exclude`, `--include`, `--include-ext`,
    /// `--exclude-ext`), as in ripgrep, where `--no-ignore` keeps `-g` globs.
    /// An early `return false` on `no_ignore` used to cancel all of them.
    pub fn isDirExcluded(self: *const FilterEngine, dir_name: []const u8) bool {
        return self.isDirExcludedAt(null, "", dir_name);
    }

    /// `isDirExcluded` plus the ignore rules of `node` for `dir/dir_name`.
    pub fn isDirExcludedAt(self: *const FilterEngine, node: ?*const IgnoreNode, dir: []const u8, dir_name: []const u8) bool {
        return self.isDirExcludedFrom(node, dir, dir_name, self.roots);
    }

    pub fn isDirExcludedFrom(self: *const FilterEngine, node: ?*const IgnoreNode, dir: []const u8, dir_name: []const u8, roots: []const []const u8) bool {
        if (self.skip_hidden and dir_name.len > 0 and dir_name[0] == '.') {
            return true;
        }

        if (self.use_defaults) {
            for (default_excluded_dirs) |d| {
                if (std.mem.eql(u8, dir_name, d)) return true;
            }
        }

        for (self.excluded_dirs.items) |ex| {
            if (globMatch(dir_name, ex)) return true;
        }

        if (self.has_dir_globs) {
            var buf: [4096]u8 = undefined;
            const rel = if (self.has_path_patterns) relPathFor(roots, &buf, dir, dir_name) else null;
            if (self.excludedByGlob(dir_name, rel, true)) return true;
        }
        return ignoredByRules(node, dir, dir_name, true);
    }

    pub fn isFileExcluded(self: *const FilterEngine, file_name: []const u8) bool {
        return self.fileExcluded(null, "", file_name, null);
    }

    /// The same decision for a file found in directory `dir` (as the walker
    /// built it, i.e. starting with one of `roots`). Globs that contain a '/'
    /// are matched against the path relative to that root, like rg's `-g`.
    /// Without such globs this costs nothing more than `isFileExcluded`.
    pub fn isFileExcludedIn(self: *const FilterEngine, dir: []const u8, file_name: []const u8) bool {
        return self.isFileExcludedAt(null, dir, file_name);
    }

    /// `isFileExcludedIn` plus the ignore rules of `node`.
    pub fn isFileExcludedAt(self: *const FilterEngine, node: ?*const IgnoreNode, dir: []const u8, file_name: []const u8) bool {
        return self.isFileExcludedFrom(node, dir, file_name, self.roots);
    }

    pub fn isFileExcludedFrom(self: *const FilterEngine, node: ?*const IgnoreNode, dir: []const u8, file_name: []const u8, roots: []const []const u8) bool {
        if (!self.has_path_patterns) return self.fileExcluded(node, dir, file_name, null);
        var buf: [4096]u8 = undefined;
        return self.fileExcluded(node, dir, file_name, relPathFor(roots, &buf, dir, file_name));
    }

    /// `dir/name` relative to the longest root that prefixes `dir`, with '/'
    /// separators. null if it does not fit the buffer.
    pub fn relPath(self: *const FilterEngine, buf: []u8, dir: []const u8, name: []const u8) ?[]const u8 {
        return relPathFor(self.roots, buf, dir, name);
    }

    // Walkers pass only their own operand. The other operands may be
    // nested inside it and must not change the meaning of a path glob.
    fn relPathFor(roots: []const []const u8, buf: []u8, dir: []const u8, name: []const u8) ?[]const u8 {
        var sub: []const u8 = dir;
        var best: usize = 0;
        var found = false;
        for (roots) |root0| {
            var root = root0;
            while (root.len > 1 and (root[root.len - 1] == '/' or root[root.len - 1] == '\\')) root = root[0 .. root.len - 1];
            if (std.mem.eql(u8, dir, root)) {
                if (!found or root.len >= best) {
                    sub = "";
                    best = root.len;
                    found = true;
                }
            } else if (dir.len > root.len and std.mem.startsWith(u8, dir, root) and (dir[root.len] == '/' or dir[root.len] == '\\')) {
                if (!found or root.len >= best) {
                    sub = dir[root.len + 1 ..];
                    best = root.len;
                    found = true;
                }
            }
        }
        if (!found) {
            // No known root: use the path as given, minus a leading "./".
            sub = dir;
            while (sub.len >= 2 and sub[0] == '.' and (sub[1] == '/' or sub[1] == '\\')) sub = sub[2..];
            if (std.mem.eql(u8, sub, ".")) sub = "";
        }
        const need = sub.len + @intFromBool(sub.len > 0) + name.len;
        if (need > buf.len) return null;
        @memcpy(buf[0..sub.len], sub);
        var at = sub.len;
        if (sub.len > 0) {
            buf[at] = '/';
            at += 1;
        }
        @memcpy(buf[at .. at + name.len], name);
        const out = buf[0..need];
        for (out) |*c| {
            if (c.* == '\\') c.* = '/';
        }
        return out;
    }

    fn fileExcluded(self: *const FilterEngine, node: ?*const IgnoreNode, dir: []const u8, file_name: []const u8, rel: ?[]const u8) bool {
        if (self.skip_hidden and file_name.len > 0 and file_name[0] == '.') {
            return true;
        }

        if (self.use_defaults) {
            for (default_excluded_exts) |ext| {
                if (matchesExt(file_name, ext)) return true;
            }
        }

        for (self.excluded_exts.items) |ext| {
            if (matchesExt(file_name, ext)) return true;
        }

        for (self.excluded_names.items) |n| {
            if (std.mem.eql(u8, file_name, n)) return true;
        }

        if (self.excludedByGlob(file_name, rel, false)) return true;
        if (ignoredByRules(node, dir, file_name, false)) return true;

        // Explicit file types and extensions form a separate allowlist.
        if (self.included_exts.items.len > 0 or self.included_names.items.len > 0) {
            var matched = false;
            for (self.included_exts.items) |ext| {
                if (matchesExt(file_name, ext)) {
                    matched = true;
                    break;
                }
            }
            for (self.included_names.items) |n| {
                if (std.mem.eql(u8, file_name, n)) matched = true;
            }
            if (!matched) return true;
        }

        return false;
    }
};

test "matchPattern wildcards" {
    try std.testing.expect(matchPattern("foo.zig", "*.zig"));
    try std.testing.expect(matchPattern("test_foo.zig", "test_*.zig"));
    try std.testing.expect(matchPattern("target", "target/"));
    try std.testing.expect(matchPattern("file1.log", "file?.log"));
    try std.testing.expect(!matchPattern("file10.log", "file?.log"));
    try std.testing.expect(!matchPattern("foo.rs", "*.zig"));
}

test "matchesExt" {
    try std.testing.expect(matchesExt("main.zig", "zig"));
    try std.testing.expect(matchesExt("main.zig", ".zig"));
    try std.testing.expect(matchesExt("bundle.min.js", "min.js"));
    try std.testing.expect(!matchesExt("zig.txt", "zig"));
}

test "FilterEngine default exclusions" {
    const gpa = std.testing.allocator;
    var engine = FilterEngine.init(gpa);
    defer engine.deinit();

    try std.testing.expect(engine.isDirExcluded(".git"));
    try std.testing.expect(engine.isDirExcluded(".zig-cache"));
    try std.testing.expect(engine.isDirExcluded("node_modules"));
    try std.testing.expect(engine.isDirExcluded("target"));
    try std.testing.expect(!engine.isDirExcluded("src"));

    try std.testing.expect(engine.isFileExcluded("app.pyc"));
    try std.testing.expect(engine.isFileExcluded("debug.log"));
    try std.testing.expect(engine.isFileExcluded("bundle.min.js"));
    try std.testing.expect(!engine.isFileExcluded("main.zig"));
}

test "FilterEngine custom CLI exclusions and inclusions" {
    const gpa = std.testing.allocator;
    var engine = FilterEngine.init(gpa);
    defer engine.deinit();

    try engine.addExcludedExts("csv,tsv");
    try std.testing.expect(engine.isFileExcluded("data.csv"));
    try std.testing.expect(engine.isFileExcluded("data.tsv"));

    try engine.addIncludedExts("zig");
    try std.testing.expect(!engine.isFileExcluded("main.zig"));
    try std.testing.expect(engine.isFileExcluded("script.py")); // Excluded because not .zig!
}

test "--no-ignore keeps the explicit filters and drops ignore files and defaults" {
    var engine = FilterEngine.init(std.testing.allocator);
    defer engine.deinit();
    // What main.zig does for --no-ignore: no ignore files, no default lists.
    engine.no_ignore = true;
    engine.use_defaults = false;
    // Explicit user filters.
    engine.skip_hidden = true;
    try engine.addExcludedDirs("skipme");
    try engine.addExcludedExts("log");

    // Explicit filters still apply (each one was cancelled before the fix).
    try std.testing.expect(engine.isDirExcluded(".hidden"));
    try std.testing.expect(engine.isFileExcluded(".hfile"));
    try std.testing.expect(engine.isDirExcluded("skipme"));
    try std.testing.expect(engine.isFileExcluded("k.log"));
    // Default lists stay off: node_modules and *.min.js are searched.
    try std.testing.expect(!engine.isDirExcluded("node_modules"));
    try std.testing.expect(!engine.isFileExcluded("bundle.min.js"));
    try std.testing.expect(!engine.isFileExcluded("main.zig"));
}

test "exact names from the type registry (Dockerfile, Makefile)" {
    var engine = FilterEngine.init(std.testing.allocator);
    defer engine.deinit();
    engine.use_defaults = false;
    // What applyTypes does for -t docker.
    try engine.addIncludedName("Dockerfile");
    try engine.addIncludedExts(".dockerfile");
    try std.testing.expect(!engine.isFileExcluded("Dockerfile"));
    try std.testing.expect(!engine.isFileExcluded("app.dockerfile"));
    try std.testing.expect(engine.isFileExcluded("main.zig"));
    // An exact name is not a suffix: "MyDockerfile" is not Dockerfile.
    try std.testing.expect(engine.isFileExcluded("MyDockerfile"));

    var ex = FilterEngine.init(std.testing.allocator);
    defer ex.deinit();
    ex.use_defaults = false;
    // What applyTypes does for --type-not make.
    try ex.addExcludedName("Makefile");
    try ex.addExcludedExts(".mk");
    try std.testing.expect(ex.isFileExcluded("Makefile"));
    try std.testing.expect(ex.isFileExcluded("rules.mk"));
    try std.testing.expect(!ex.isFileExcluded("main.zig"));
}

test "globMatch: rg-style globs (braces, **, classes, escapes)" {
    const T = std.testing;
    // braces
    try T.expect(globMatch("a.ts", "*.{ts,tsx}"));
    try T.expect(globMatch("a.tsx", "*.{ts,tsx}"));
    try T.expect(!globMatch("a.js", "*.{ts,tsx}"));
    try T.expect(globMatch("x.zig", "*.{zig,py}"));
    try T.expect(globMatch("lib.d.ts", "*.{d.ts,{js,mjs}}"));
    try T.expect(globMatch("a.mjs", "*.{d.ts,{js,mjs}}"));
    try T.expect(globMatch("comma.a", "*.{[a,b],txt}"));
    try T.expect(globMatch("comma.b", "*.{[a,b],txt}"));
    try T.expect(globMatch("comma.txt", "*.{[a,b],txt}"));
    try T.expect(!globMatch("comma.c", "*.{[a,b],txt}"));
    try T.expect(globMatch("}", "{[}],x}"));
    try T.expect(globMatch("x", "{[}],x}"));
    // * does not cross '/', ** does
    try T.expect(!globMatch("src/a.ts", "*.ts"));
    try T.expect(globMatch("src/a.ts", "**/*.ts"));
    try T.expect(globMatch("a.ts", "**/*.ts"));
    try T.expect(globMatch("packages/core/src/x/y.ts", "packages/core/**/*.ts"));
    try T.expect(globMatch("packages/core/y.ts", "packages/core/**/*.ts"));
    try T.expect(!globMatch("packages/cli/y.ts", "packages/core/**/*.ts"));
    try T.expect(globMatch("vendor/a/b/c", "vendor/**"));
    // classes
    try T.expect(globMatch("a1", "a[0-9]"));
    try T.expect(!globMatch("ax", "a[0-9]"));
    try T.expect(globMatch("ax", "a[!0-9]"));
    try T.expect(globMatch("a]", "a[]]"));
    try T.expect(!globMatch("a/", "a[/]"));
    // escapes and literals
    try T.expect(globMatch("a*b", "a\\*b"));
    try T.expect(!globMatch("axb", "a\\*b"));
    try T.expect(globMatch("{x}", "\\{x\\}"));
    try T.expect(globMatch("a{b", "a{b")); // unbalanced brace is literal
    // trailing '/' (dir marker) and ?
    try T.expect(globMatch("target", "target/"));
    try T.expect(globMatch("file1.log", "file?.log"));
    try T.expect(!globMatch("file10.log", "file?.log"));
    // gitignore flavour: braces are literal there
    try T.expect(!matchPattern("a.ts", "*.{ts,tsx}"));
    try T.expect(matchPattern("a.ts", "*.ts"));
}

test "globMatch: escaped wildcard characters stay literal in relative paths" {
    const T = std.testing;

    // `rg -g 'src/f?lter.zig'` selects src/filter.zig, while the escaped
    // question mark names a literal '?' and must not select it.
    try T.expect(globMatch("src/filter.zig", "src/f?lter.zig"));
    try T.expect(!globMatch("src/filter.zig", "src/f\\?lter.zig"));
    try T.expect(globMatch("src/pkg/filter?.zig", "src/**/filter\\?.zig"));
    try T.expect(!globMatch("src/pkg/filter1.zig", "src/**/filter\\?.zig"));

    // Escaped '*' remains literal after a globstar route prefix too.
    try T.expect(globMatch("src/pkg/filter*.zig", "src/**/filter\\*.zig"));
    try T.expect(!globMatch("src/pkg/filterx.zig", "src/**/filter\\*.zig"));
}

test "glob: pathological multi-star patterns stay polynomial" {
    const T = std.testing;
    // `*a*a*a*a*a*a*b` against a 60-char name took ~3.6 s per name with the
    // plain backtracker (about 100x per extra star).
    const a60 = "a" ** 60;
    try T.expect(!matchPattern(a60, "*a*a*a*a*a*a*b"));
    try T.expect(!globMatch(a60, "*a*a*a*a*a*a*b"));
    try T.expect(matchPattern(a60 ++ "b", "*a*a*a*a*a*a*b"));
    try T.expect(globMatch("x/" ++ a60 ++ "b", "**/*a*a*a*a*a*a*b"));
    try T.expect(!globMatch("x/" ++ a60, "**/*a*a*a*a*a*a*b"));

    // Structural guarantee: these cannot finish at all under exponential
    // backtracking (200 stars against 2000 chars), so completing proves the
    // matcher is polynomial.
    var pat_buf: [2 * 1100 + 2]u8 = undefined;
    var text_buf: [2001]u8 = undefined;
    @memset(text_buf[0..2000], 'a');
    const text = text_buf[0..2000];
    text_buf[2000] = 'b';
    const text_b = text_buf[0..2001];
    var n: usize = 0;
    for (0..200) |_| {
        pat_buf[n] = '*';
        pat_buf[n + 1] = 'a';
        n += 2;
    }
    pat_buf[n] = '*';
    pat_buf[n + 1] = 'b';
    const p200 = pat_buf[0 .. n + 2];
    try T.expect(!matchPattern(text, p200));
    try T.expect(matchPattern(text_b, p200));
    try T.expect(!globMatch(text, p200));

    // `**x` runs (cross '/') and `**/` runs (whole segments).
    n = 0;
    for (0..100) |_| {
        @memcpy(pat_buf[n .. n + 3], "**a");
        n += 3;
    }
    pat_buf[n] = 'b';
    try T.expect(!matchPattern(text, pat_buf[0 .. n + 1]));
    try T.expect(matchPattern(text_b, pat_buf[0 .. n + 1]));

    var seg_buf: [2001]u8 = undefined;
    for (0..1000) |i| {
        seg_buf[2 * i] = 'a';
        seg_buf[2 * i + 1] = '/';
    }
    seg_buf[2000] = 'c';
    n = 0;
    for (0..50) |_| {
        @memcpy(pat_buf[n .. n + 5], "**/a/");
        n += 5;
    }
    pat_buf[n] = 'b';
    try T.expect(!matchPattern(&seg_buf, pat_buf[0 .. n + 1]));
    seg_buf[2000] = 'b';
    try T.expect(matchPattern(&seg_buf, pat_buf[0 .. n + 1]));

    // A pattern longer than the NFA's stack bitsets (heap path).
    n = 0;
    for (0..1100) |_| {
        pat_buf[n] = '*';
        pat_buf[n + 1] = 'a';
        n += 2;
    }
    pat_buf[n] = '*';
    pat_buf[n + 1] = 'b';
    const p1100 = pat_buf[0 .. n + 2];
    try T.expect(p1100.len > nfa_stack_words * 64);
    try T.expect(matchPattern(text_b, p1100));
    try T.expect(!matchPattern(text, p1100));
    try T.expect(!matchPattern(text_b[1000..], p1100)); // too few a's
}

test "glob: the NFA matches exactly what the backtracker matches" {
    const T = std.testing;
    // Representative globs, each checked both ways on a few texts.
    const pats = [_][]const u8{
        "*.zig",                 "test_*.zig", "file?.log", "**/*.ts",
        "packages/core/**/*.ts", "vendor/**",  "a/**/b",    "**/x",
        "a**/b",                 "**",         "***",       "**a",
        "*a*b*",                 "a[0-9]*",    "*[!0-9]",   "*[]]*",
        "a\\*b*",                "*\\",        "[*",        "*a/*b",
        "*/**/*",                "**/**/x",    "a/**",      "*?*?",
        "x/**/",                 "[/]*",       "*[^a-]*",   "**/a*/**/b*",
    };
    const texts = [_][]const u8{
        "",         "a",     "foo.zig",                  "test_foo.zig", "file1.log",
        "src/a.ts", "a.ts",  "packages/core/src/x/y.ts", "vendor/a/b/c", "a/b",
        "a/x/y/b",  "ab",    "x",                        "q/x",          "a1",
        "ax",       "a]",    "a*b",                      "a*bc",         "x\\",
        "[q",       "za/zb", "a/b/c",                    "aa",           "x/",
        "/",        "b",     "-",                        "a/a/b",        "y/ab/c/bd",
    };
    for (pats) |p| {
        for (texts) |t| {
            const want = globBacktrack(t, p);
            try T.expectEqual(want, globNfa(t, p));
            try T.expectEqual(want, globCore(t, p));
        }
    }

    // Random small patterns and texts over the glob metacharacters.
    var prng = std.Random.DefaultPrng.init(0x5eed_9106);
    const r = prng.random();
    const pat_alpha = "ab/*?[]!^-\\";
    const text_alpha = "ab/[]*\\-";
    var pb: [9]u8 = undefined;
    var tb: [10]u8 = undefined;
    for (0..30000) |_| {
        const pl = r.uintLessThan(usize, pb.len + 1);
        for (pb[0..pl]) |*c| c.* = pat_alpha[r.uintLessThan(usize, pat_alpha.len)];
        const tl = r.uintLessThan(usize, tb.len + 1);
        for (tb[0..tl]) |*c| c.* = text_alpha[r.uintLessThan(usize, text_alpha.len)];
        const want = globBacktrack(tb[0..tl], pb[0..pl]);
        if (globNfa(tb[0..tl], pb[0..pl]) != want) {
            std.debug.print("mismatch: pat=\"{s}\" text=\"{s}\" want={}\n", .{ pb[0..pl], tb[0..tl], want });
            return error.TestUnexpectedResult;
        }
    }
}

test "FilterEngine: path globs use the path relative to the search root" {
    var engine = FilterEngine.init(std.testing.allocator);
    defer engine.deinit();
    engine.use_defaults = false;
    const roots = [_][]const u8{ ".", "/repo" };
    engine.roots = &roots;
    try engine.addIncludedPattern("packages/core/**/*.ts");
    try std.testing.expect(engine.has_path_patterns);
    try std.testing.expect(!engine.isFileExcludedIn("./packages/core/src", "a.ts"));
    try std.testing.expect(!engine.isFileExcludedIn("/repo/packages/core", "b.ts"));
    try std.testing.expect(engine.isFileExcludedIn("./packages/cli/src", "a.ts"));
    try std.testing.expect(engine.isFileExcludedIn("./packages/core/src", "a.js"));

    var ex = FilterEngine.init(std.testing.allocator);
    defer ex.deinit();
    ex.use_defaults = false;
    const r2 = [_][]const u8{"src"};
    ex.roots = &r2;
    try ex.addExcludedPattern("/gen/**");
    try ex.addExcludedPattern("*.{lock,min.js}");
    try std.testing.expect(ex.isFileExcludedIn("src/gen/x", "a.zig"));
    try std.testing.expect(!ex.isFileExcludedIn("src/core", "a.zig"));
    try std.testing.expect(ex.isFileExcludedIn("src/core", "yarn.lock"));
    try std.testing.expect(ex.isFileExcludedIn("src", "app.min.js"));
    // A root-level file: the relative path is just the name.
    try std.testing.expect(!ex.isFileExcludedIn("src", "main.zig"));
}

test "FilterEngine: cached suffix globs preserve path, case, brace, and rule precedence" {
    var plain = FilterEngine.init(std.testing.allocator);
    defer plain.deinit();
    plain.use_defaults = false;
    try std.testing.expect(!plain.has_path_patterns);
    try std.testing.expect(!plain.isFileExcluded("main.zig"));

    var engine = FilterEngine.init(std.testing.allocator);
    defer engine.deinit();
    engine.use_defaults = false;
    const roots = [_][]const u8{"repo"};
    engine.roots = &roots;

    // Many rules exercise repeated misses before the common `**/*.ext` suffix
    // rule.
    var pattern_buf: [32]u8 = undefined;
    for (0..40) |i| {
        const pattern = try std.fmt.bufPrint(&pattern_buf, "src/miss{d}.zig", .{i});
        try engine.addIncludedPattern(pattern);
    }
    try engine.addIncludedPattern("**/*.zig");
    try engine.addExcludedPattern("**/blocked.zig");
    try std.testing.expect(engine.has_path_patterns);
    try std.testing.expect(!engine.isFileExcludedIn("repo/src/deep", "ok.zig"));
    try std.testing.expect(engine.isFileExcludedIn("repo/src/deep", "UPPER.ZIG"));
    // Exclusions remain ahead of inclusion rules.
    try std.testing.expect(engine.isFileExcludedIn("repo/src/deep", "blocked.zig"));

    var braces = FilterEngine.init(std.testing.allocator);
    defer braces.deinit();
    braces.use_defaults = false;
    const brace_roots = [_][]const u8{"repo"};
    braces.roots = &brace_roots;
    try braces.addIncludedPattern("src/{core,cli}/**/*.{zig,rs}");
    try std.testing.expect(!braces.isFileExcludedIn("repo/src/core/lib", "main.rs"));
    try std.testing.expect(braces.isFileExcludedIn("repo/src/other/lib", "main.rs"));

    var names = FilterEngine.init(std.testing.allocator);
    defer names.deinit();
    names.use_defaults = false;
    try names.addExcludedPattern("*.log");
    try std.testing.expect(!names.has_path_patterns);
    try std.testing.expect(names.isFileExcluded("run.log"));
    try std.testing.expect(!names.isFileExcluded("run.LOG"));
}

test "FilterEngine: normalized paths and default exclusions with include globs" {
    var engine = FilterEngine.init(std.testing.allocator);
    defer engine.deinit();
    engine.use_defaults = false;
    const roots = [_][]const u8{".\\repo\\"};
    engine.roots = &roots;
    try engine.addIncludedPattern("packages/{core,cli}/src/**/*.ts");
    try engine.addExcludedPattern("**/generated/**");

    var path_buf: [128]u8 = undefined;
    const normalized = engine.relPath(&path_buf, ".\\repo\\packages\\core\\src\\deep", "core.ts") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("packages/core/src/deep/core.ts", normalized);
    try std.testing.expect(!engine.isFileExcludedIn(".\\repo\\packages\\core\\src\\deep", "core.ts"));
    try std.testing.expect(!engine.isFileExcludedIn(".\\repo\\packages\\cli\\src", "cli.ts"));
    try std.testing.expect(engine.isFileExcludedIn(".\\repo\\packages\\other\\src", "other.ts"));
    try std.testing.expect(engine.isFileExcludedIn(".\\repo\\packages\\core\\src\\generated", "gen.ts"));

    var defaults = FilterEngine.init(std.testing.allocator);
    defer defaults.deinit();
    const default_roots = [_][]const u8{"repo/"};
    defaults.roots = &default_roots;
    try defaults.addIncludedPattern("**/*.{d.ts,min.js,log}");
    try std.testing.expect(!defaults.isFileExcludedIn("repo/types", "api.d.ts"));
    try std.testing.expect(defaults.isFileExcludedIn("repo/assets", "bundle.min.js"));
    try std.testing.expect(defaults.isFileExcludedIn("repo", "trace.log"));
}

test "FilterEngine: IgnoreFiles notes pyvenv.cfg and CACHEDIR.TAG and prunes below depth 0" {
    var engine = FilterEngine.init(std.testing.allocator);
    defer engine.deinit();

    var p_venv: FilterEngine.IgnoreFiles = .none;
    p_venv.note("pyvenv.cfg");
    try std.testing.expect(p_venv.venv_or_cache);
    try std.testing.expect(!p_venv.any()); // no ignore files to open
    try std.testing.expect(!engine.shouldPruneMarkedDir(p_venv, 0));
    try std.testing.expect(engine.shouldPruneMarkedDir(p_venv, 1));

    var p_cache: FilterEngine.IgnoreFiles = .none;
    p_cache.note("CACHEDIR.TAG");
    try std.testing.expect(engine.shouldPruneMarkedDir(p_cache, 2));

    engine.use_defaults = false;
    try std.testing.expect(!engine.shouldPruneMarkedDir(p_venv, 1));
}

test "glob directory exclusions use relative paths and leave other ancestors traversable" {
    var engine = FilterEngine.init(std.testing.allocator);
    defer engine.deinit();
    engine.roots = &.{"repo"};
    try engine.addGlob("*.zig");
    try engine.addGlob("!nested/**");
    try engine.addGlob("nested/**/*.zig");
    try std.testing.expect(!engine.isDirExcludedAt(null, "repo", "nested"));
    try std.testing.expect(engine.isDirExcludedAt(null, "repo/nested", "deep"));
    try std.testing.expect(!engine.isFileExcludedIn("repo/nested", "keep.zig"));
    try engine.addGlob("nested/deep/");
    try std.testing.expect(!engine.isDirExcludedAt(null, "repo/nested", "deep"));
    try engine.addGlob("!cache/");
    try std.testing.expect(engine.isDirExcluded("cache"));
    try engine.addGlob("cache");
    try std.testing.expect(!engine.isFileExcluded("cache"));
    try engine.addGlob("!cache/");
    try std.testing.expect(!engine.isFileExcluded("cache"));
}
