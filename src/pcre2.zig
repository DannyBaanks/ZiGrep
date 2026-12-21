//! Optional PCRE2-8 backend. Compiled codes and limits are immutable across
//! workers. Each match has its own scratch space and errors reach the CLI.
const std = @import("std");
const c = @import("pcre2_api");
const search = @import("search.zig");
const Allocator = std.mem.Allocator;

pub const Program = struct {
    codes: []*c.pcre2_code_8,
    limits: *c.pcre2_match_context_8,
    failure: std.atomic.Value(c_int) = .init(0),

    pub fn compile(arena: Allocator, patterns: []const []const u8, o: search.BuildOptions) !Program {
        const limits = c.pcre2_match_context_create_8(null) orelse return error.OutOfMemory;
        errdefer c.pcre2_match_context_free_8(limits);
        _ = c.pcre2_set_match_limit_8(limits, 10_000_000);
        _ = c.pcre2_set_depth_limit_8(limits, 1_000);
        _ = c.pcre2_set_heap_limit_8(limits, 20 * 1024); // KiB per match
        // MATCH_INVALID_UTF is a compile option; invalid subject sequences
        // become barriers between valid UTF fragments rather than characters.
        var flags: u32 = c.PCRE2_UTF | c.PCRE2_UCP | c.PCRE2_MATCH_INVALID_UTF | c.PCRE2_NEVER_BACKSLASH_C;
        if (o.icase) flags |= c.PCRE2_CASELESS;
        if (o.multiline) flags |= c.PCRE2_MULTILINE else flags |= c.PCRE2_DOLLAR_ENDONLY;
        if (o.dotall or o.null_data) flags |= c.PCRE2_DOTALL;
        var compile_context: ?*c.pcre2_compile_context_8 = null;
        defer if (compile_context) |context| c.pcre2_compile_context_free_8(context);
        if (o.crlf) {
            compile_context = c.pcre2_compile_context_create_8(null) orelse return error.OutOfMemory;
            if (c.pcre2_set_newline_8(compile_context, @intCast(c.PCRE2_NEWLINE_CRLF)) != 0)
                return error.PcreConfigurationFailed;
        }
        const codes = try arena.alloc(*c.pcre2_code_8, patterns.len);
        var compiled: usize = 0;
        errdefer for (codes[0..compiled]) |code| c.pcre2_code_free_8(code);
        // Compile independently: captures and back-references are local to -e.
        for (patterns, codes) |pat, *code| {
            var source = pat;
            if (o.word) source = try std.fmt.allocPrint(arena, "(?<!\\w)(?:{s})(?!\\w)", .{source});
            if (o.line) source = try std.fmt.allocPrint(arena, "^(?:{s})$", .{source});
            var err: c_int = 0;
            var offset: usize = 0;
            code.* = c.pcre2_compile_8(source.ptr, source.len, flags, &err, &offset, compile_context) orelse {
                var msg: [256]u8 = undefined;
                std.debug.print("zgrep: PCRE2 pattern {d} at byte {d}: {s}\n", .{ compiled + 1, offset, message(err, &msg) });
                return error.BadRegex;
            };
            compiled += 1;
        }
        return .{ .codes = codes, .limits = limits };
    }

    pub fn deinit(self: *Program) void {
        for (self.codes) |code| c.pcre2_code_free_8(code);
        c.pcre2_match_context_free_8(self.limits);
    }

    fn message(err: c_int, buf: []u8) []const u8 {
        const n = c.pcre2_get_error_message_8(err, buf.ptr, buf.len);
        return if (n < 0) "unknown PCRE2 error" else buf[0..@intCast(n)];
    }

    pub fn failed(self: *const Program) bool {
        const err = self.failure.load(.acquire);
        if (err == 0) return false;
        var msg: [256]u8 = undefined;
        std.debug.print("zgrep: PCRE2 match failed: {s}\n", .{message(err, &msg)});
        return true;
    }

    pub fn searcher(self: *Program, o: search.BuildOptions) search.Searcher {
        var s = search.Searcher.init("", o.algo);
        s.kind = .external;
        s.external = .{ .context = self, .match = match };
        s.multiline = o.multiline;
        s.crlf = o.crlf;
        s.null_data = o.null_data;
        return s;
    }

    fn match(ctx: *anyopaque, hay: []const u8, from: usize, retry: bool) ?search.Match {
        const self: *Program = @ptrCast(@alignCast(ctx));
        if (from > hay.len or self.failure.load(.acquire) != 0) return null;
        // Only group zero is printed. rc == 0 means other captures were
        // truncated in the output vector, and is still a successful match.
        const scratch = c.pcre2_match_data_create_8(1, null) orelse {
            self.failure.store(c.PCRE2_ERROR_NOMEMORY, .release);
            return null;
        };
        defer c.pcre2_match_data_free_8(scratch);
        const flags: u32 = if (retry) c.PCRE2_ANCHORED | c.PCRE2_NOTEMPTY_ATSTART else 0;
        var best: ?search.Match = null;
        for (self.codes) |code| {
            const rc = c.pcre2_match_8(code, hay.ptr, hay.len, from, flags, scratch, self.limits);
            if (rc == c.PCRE2_ERROR_NOMATCH) continue;
            if (rc < 0) {
                self.failure.store(rc, .release);
                return null;
            }
            const v = c.pcre2_get_ovector_pointer_8(scratch);
            if (best == null or v[0] < best.?.start) best = .{ .start = v[0], .end = v[1] };
            if (v[0] == from) break;
        }
        return best;
    }
};

test "PCRE2 --crlf anchors use CRLF in multiline subjects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var program = try Program.compile(arena.allocator(), &.{ "foo$", "^bar$" }, .{
        .multiline = true,
        .crlf = true,
    });
    defer program.deinit();
    const engine = program.searcher(.{ .multiline = true, .crlf = true });
    const hay = "foo\r\nbar\r\n";
    var spans = try engine.spanIterator(arena.allocator(), hay, 0);
    defer spans.deinit();
    try std.testing.expectEqualStrings("foo", spans.next().?.slice(hay));
    try std.testing.expectEqualStrings("bar", spans.next().?.slice(hay));
    try std.testing.expect(spans.next() == null);

    var lf_program = try Program.compile(arena.allocator(), &.{"foo$"}, .{ .multiline = true });
    defer lf_program.deinit();
    try std.testing.expect(lf_program.searcher(.{ .multiline = true }).find(hay, 0) == null);
}

test "PCRE2 -x and -w wrappers retain line and Unicode word edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var exact = try Program.compile(arena.allocator(), &.{"foo"}, .{
        .line = true,
        .multiline = true,
        .crlf = true,
    });
    defer exact.deinit();
    const exact_searcher = exact.searcher(.{ .line = true, .multiline = true, .crlf = true });
    try std.testing.expectEqual(@as(?usize, 6), exact_searcher.find("xfoo\r\nfoo\r\n", 0));
    try std.testing.expect(exact_searcher.find("xfoo\r\nbarfoo\r\n", 0) == null);

    var word = try Program.compile(arena.allocator(), &.{"cat"}, .{ .word = true, .multiline = true });
    defer word.deinit();
    const word_searcher = word.searcher(.{ .word = true, .multiline = true });
    const hay = "scat\n猫cat!\n猫 cat!\n";
    var spans = try word_searcher.spanIterator(arena.allocator(), hay, 0);
    defer spans.deinit();
    try std.testing.expectEqualStrings("cat", spans.next().?.slice(hay));
    try std.testing.expect(spans.next() == null);
}

test "PCRE2 -x and -w wrappers enclose alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var exact = try Program.compile(arena.allocator(), &.{"^foo|bar$"}, .{
        .line = true,
        .multiline = true,
    });
    defer exact.deinit();
    const exact_searcher = exact.searcher(.{ .line = true, .multiline = true });
    const exact_hay = "foo\nbar\nfooX\nXbar\n";
    var exact_spans = try exact_searcher.spanIterator(arena.allocator(), exact_hay, 0);
    defer exact_spans.deinit();
    for ([_][]const u8{"foo", "bar"}) |expected|
        try std.testing.expectEqualStrings(expected, exact_spans.next().?.slice(exact_hay));
    try std.testing.expect(exact_spans.next() == null);

    var word = try Program.compile(arena.allocator(), &.{"cat|dog"}, .{ .word = true });
    defer word.deinit();
    const word_searcher = word.searcher(.{ .word = true });
    const word_hay = "cat scatter hotdog dog!";
    var word_spans = try word_searcher.spanIterator(arena.allocator(), word_hay, 0);
    defer word_spans.deinit();
    for ([_][]const u8{"cat", "dog"}) |expected|
        try std.testing.expectEqualStrings(expected, word_spans.next().?.slice(word_hay));
    try std.testing.expect(word_spans.next() == null);
}

test "PCRE2 references stay local to each pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var program = try Program.compile(arena.allocator(), &.{ "(a)\\1", "(b)\\1", "(c)(d)\\2\\1" }, .{});
    defer program.deinit();
    const hay = "aabbcddc";
    var spans = try program.searcher(.{}).spanIterator(arena.allocator(), hay, 0);
    defer spans.deinit();
    for ([_][]const u8{ "aa", "bb", "cddc" }) |expected|
        try std.testing.expectEqualStrings(expected, spans.next().?.slice(hay));
    try std.testing.expect(spans.next() == null);
}

test "PCRE2 documented lookarounds print only the matched text with -o" {
    const scan = @import("scan.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var program = try Program.compile(arena.allocator(), &.{"(?<=precio=)\\d+(?= EUR)"}, .{});
    defer program.deinit();
    var engine = program.searcher(.{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    _ = try scan.scanBuffer(
        std.testing.allocator,
        "precio=123 EUR\nprecio=abc EUR\n",
        &engine,
        "stdin",
        false,
        .lines,
        .{ .only_matching = true },
        &out,
    );
    try std.testing.expectEqualStrings("123\n", out.items);
    try std.testing.expect(!program.failed());
}

test "PCRE2 invalid UTF-8 is a barrier and empty matches advance by scalar" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const hay = "\xffa\xc3\xa9";

    var dot = try Program.compile(arena.allocator(), &.{"."}, .{});
    defer dot.deinit();
    var spans = try dot.searcher(.{}).spanIterator(arena.allocator(), hay, 0);
    defer spans.deinit();
    for ([_][]const u8{ "a", "\xc3\xa9" }) |expected|
        try std.testing.expectEqualStrings(expected, spans.next().?.slice(hay));
    try std.testing.expect(spans.next() == null);
    try std.testing.expectEqual(@as(c_int, 0), dot.failure.load(.acquire));

    var empty = try Program.compile(arena.allocator(), &.{"(?=.)"}, .{});
    defer empty.deinit();
    var empty_spans = try empty.searcher(.{}).spanIterator(arena.allocator(), hay, 0);
    defer empty_spans.deinit();
    for ([_]usize{ 1, 2 }) |start| {
        const match = empty_spans.next().?;
        try std.testing.expectEqual(start, match.start);
        try std.testing.expectEqual(start, match.end);
    }
    try std.testing.expect(empty_spans.next() == null);
}

test "PCRE2 empty alternative retries a non-empty -o match at the same offset" {
    const scan = @import("scan.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var program = try Program.compile(arena.allocator(), &.{"(?=a)|a"}, .{});
    defer program.deinit();
    var engine = program.searcher(.{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    _ = try scan.scanBuffer(
        std.testing.allocator,
        "a\n",
        &engine,
        "stdin",
        false,
        .lines,
        .{ .only_matching = true },
        &out,
    );
    try std.testing.expectEqualStrings("a\n", out.items);
    try std.testing.expect(!program.failed());
}

test "PCRE2 match-limit errors reach the program failure state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var program = try Program.compile(arena.allocator(), &.{"(*LIMIT_MATCH=1)^(a+)+$"}, .{});
    defer program.deinit();
    try std.testing.expect(program.searcher(.{}).find("aaaaaaaaaaaaaaaa!", 0) == null);
    try std.testing.expect(program.failure.load(.acquire) < 0);
}
