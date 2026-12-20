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
        var flags: u32 = c.PCRE2_UTF | c.PCRE2_UCP | c.PCRE2_MATCH_INVALID_UTF | c.PCRE2_NEVER_BACKSLASH_C;
        if (o.icase) flags |= c.PCRE2_CASELESS;
        if (o.multiline) flags |= c.PCRE2_MULTILINE else flags |= c.PCRE2_DOLLAR_ENDONLY;
        if (o.dotall or o.null_data) flags |= c.PCRE2_DOTALL;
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
            code.* = c.pcre2_compile_8(source.ptr, source.len, flags, &err, &offset, null) orelse {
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
