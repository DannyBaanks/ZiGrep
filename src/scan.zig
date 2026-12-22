//! File scanning: open → size → bounded read → binary probe →
//! match → `path:line:text` emission.
//!
//! Line tracking is incremental and never rescans the buffer: `line_start` and
//! `line_no` only move forward, and each emitted line is skipped past in one
//! step (`pos = line_end + 1`), so the whole file is walked a constant number
//! of times regardless of how many lines match.
//!
//! After a match on a line the scan resumes at the *next* line. That is
//! exactly grep semantics: one output line per matching line, not one per
//! occurrence.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Searcher = @import("search.zig").Searcher;
const Match = @import("search.zig").Match;
const out_json = @import("out_json.zig");
const platform = @import("platform.zig");
const search = @import("search.zig");
const io_engine = @import("io_engine.zig");
const vfs = @import("vfs.zig");

pub const Mode = enum {
    /// `path:line:text`
    lines,
    /// `path:count` for every scanned file (grep `-c` behaviour).
    count,
    /// `path:count` where count is the number of MATCHES (rg `--count-matches`).
    count_matches,
    /// `path` for files with at least one match.
    files,
    /// `path` for files with NO matches (-L behaviour).
    files_without_match,
    /// No output at all; exit status only.
    quiet,
};

/// What zgrep says about a file the binary rule (`searchBytes`) treats as
/// binary. Its content is never printed in any of them.
pub const BinaryReport = enum {
    /// `--binary-files=without-match` (default): skipped silently.
    off,
    /// `--binary-files=note` (zgrep): skipped, not searched, and reported with
    /// its format: `zgrep: P: binary file skipped (pdf)` on stderr, or a
    /// `binary` event with `"searched":false` under `--json`.
    note,
    /// `--binary-files=binary` (grep): searched as bytes; a match is reported
    /// as `zgrep: P: binary file matches (pdf)` on stderr (grep 3.11 does the
    /// same) or a `binary` event with `"matched":true`, and counts as a match
    /// for the exit code, `-l` and `-c`, like grep.
    matches,
};

pub const ScanConfig = struct {
    /// Set by `searchBytes` only: the binary rule's late-NUL check, fused
    /// into the fast line loop of `scanBuffer` from this offset on (see
    /// `BufferResult.nul_handled`). null: no check (the default for every
    /// other caller).
    late_nul_from: ?usize = null,
    invert: bool = false,
    max_count: ?usize = null,
    /// Lines of context before/after a selected line (`-A` / `-B` / `-C`).
    before_context: usize = 0,
    after_context: usize = 0,
    /// Print the line-number prefix (default on, like GNU grep -n).
    show_line_no: bool = false,
    /// `-Z`: terminate file names with NUL instead of ':' / newline.
    null_filename: bool = false,
    /// `-o`: one output line per (non-empty) match instead of per line.
    only_matching: bool = false,
    /// `--column`: print the 1-based byte column of the first match.
    column: bool = false,
    /// `--color=always`: highlight the match spans.
    color: bool = false,
    /// `--replace REPLACEMENT` (rg): substitute every match with the
    /// replacement text. Without `-o` the whole line is printed with the
    /// matches substituted; with `-o` the record is just the replacement.
    replace: ?[]const u8 = null,
    /// `--passthru` with `-r`: also print the lines that do not match.
    passthru: bool = false,
    /// M4 `--provenance` (only with `json`): a `provenance` event (sha256,
    /// size, mtime) before the events of every file that produced any.
    provenance: bool = false,
    /// `--binary-files=note|binary`: what to say about binary files (see
    /// `BinaryReport`). The default says nothing (only `--stats` counts them).
    binary_report: BinaryReport = .off,
    /// `-b`: prefix each line with its byte offset in the file (grep).
    byte_offset: bool = false,
    /// `--crlf`: treat CRLF as the line terminator, dropping the CR (rg).
    crlf: bool = false,
    /// `--heading`: print the path as a header line before the first output
    /// of the file, instead of prefixing every line (rg).
    heading: bool = false,
    /// `--vimgrep`: one output line per match, each with the whole line (rg).
    vimgrep: bool = false,
    /// `--null-data` (grep -z): NUL is the record separator.
    null_data: bool = false,
    /// `-U`: the whole file is one record, so a match may span newlines.
    multiline: bool = false,
    /// `--json`: structured output (JSONL, schema zgrep/1) instead of text.
    json: bool = false,
    /// `--raw-output` or non-TTY stdout: preserve path and match bytes verbatim.
    /// Set to `false` by the CLI when writing text directly to an interactive TTY.
    raw_output: bool = true,
    /// `--stop-on-nonmatch`: stop once a non-matching line follows a match.
    stop_on_nonmatch: bool = false,
    /// `--encoding`: how bytes become the haystack.
    encoding: Encoding = .auto,
    /// Lines already consumed before `data` (streamed scan of a file too big
    /// to hold in memory): line numbers continue from here. 0 everywhere
    /// else.
    line_base: usize = 0,

    /// True when the emission needs the match spans, so the fast
    /// "jump to the next match" path cannot be used.
    pub fn needs_spans(self: ScanConfig) bool {
        return self.only_matching or self.column or self.color or self.replace != null or self.passthru;
    }
};

/// NUL probe window used to decide a file is binary, aligned with GNU grep's
/// first-block check and ripgrep's default heuristic.
pub const binary_probe_bytes = 8192;

/// Checks for UTF-16 Byte Order Marks (BOM):
/// 0xFF 0xFE = Little-Endian, 0xFE 0xFF = Big-Endian.
/// `--encoding` decides how a file's bytes become the haystack:
///   * `none`  -> raw bytes, no BOM sniffing at all (rg's `none`)
///   * `auto`  -> BOM sniff only, the default and what this scanner already did
///   * `utf-16le` / `utf-16be` -> decode, ignoring any BOM
///   * `utf-16` -> BOM decides, else LE (rg does the same)
///   * `utf-8` / `latin1` -> bytes as-is
pub const Encoding = enum { auto, none, utf8, utf16, utf16le, utf16be, latin1 };

/// Byte-order mark flavour, named so both the sniffer and the forced value
/// return the SAME type.
pub const BomKind = enum { le, be };

pub fn parseEncoding(name: []const u8) ?Encoding {
    if (std.mem.eql(u8, name, "auto")) return .auto;
    if (std.mem.eql(u8, name, "none")) return .none;
    if (std.mem.eql(u8, name, "utf-8")) return .utf8;
    if (std.mem.eql(u8, name, "utf-16")) return .utf16;
    if (std.mem.eql(u8, name, "utf-16le")) return .utf16le;
    if (std.mem.eql(u8, name, "utf-16be")) return .utf16be;
    if (std.mem.eql(u8, name, "latin1")) return .latin1;
    return null;
}

/// The BOM this encoding forces, if any. `auto`/`none` return null.
pub fn forcedBom(enc: Encoding) ?BomKind {
    return switch (enc) {
        .utf16le => .le,
        .utf16be => .be,
        else => null,
    };
}

pub fn isUtf16Bom(bytes: []const u8) ?BomKind {
    if (bytes.len < 2) return null;
    if (bytes[0] == 0xFF and bytes[1] == 0xFE) return .le;
    if (bytes[0] == 0xFE and bytes[1] == 0xFF) return .be;
    return null;
}

/// Decodes UTF-16 text to UTF-8 without treating it as binary.
pub fn decodeUtf16ToUtf8(gpa: Allocator, raw: []const u8, is_le: bool) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    // Auto/forced UTF-16 decoding also accepts input without a BOM. Only
    // consume the prefix when it is actually present; otherwise the old
    // unconditional skip silently dropped the first code unit.
    var i: usize = if (isUtf16Bom(raw) != null) 2 else 0;
    while (i + 1 < raw.len) {
        const u = if (is_le)
            @as(u16, raw[i]) | (@as(u16, raw[i + 1]) << 8)
        else
            @as(u16, raw[i + 1]) | (@as(u16, raw[i]) << 8);
        var codepoint: u21 = u;
        if (u >= 0xD800 and u <= 0xDBFF and raw.len - i >= 4) {
            const low = if (is_le)
                @as(u16, raw[i + 2]) | (@as(u16, raw[i + 3]) << 8)
            else
                @as(u16, raw[i + 3]) | (@as(u16, raw[i + 2]) << 8);
            if (low >= 0xDC00 and low <= 0xDFFF) {
                codepoint = 0x10000 + (@as(u21, u - 0xD800) << 10) + @as(u21, low - 0xDC00);
                i += 2;
            }
        }
        if (codepoint < 0x80) {
            try out.append(gpa, @intCast(codepoint));
        } else {
            var buf: [4]u8 = undefined;
            // Dropping an unpaired surrogate would make text on its two
            // sides adjacent and could manufacture a literal match.
            const len = std.unicode.utf8Encode(codepoint, &buf) catch {
                try out.appendSlice(gpa, &std.unicode.replacement_character_utf8);
                // A high surrogate and just one byte left at EOF form a
                // single truncated pair, as in ripgrep's UTF-16 decoder.
                if (std.unicode.utf16IsHighSurrogate(u) and raw.len - i == 3) {
                    i = raw.len;
                    break;
                }
                i += 2;
                continue;
            };
            try out.appendSlice(gpa, buf[0..len]);
        }
        i += 2;
    }
    if (i < raw.len) try out.appendSlice(gpa, &std.unicode.replacement_character_utf8);
    return out.toOwnedSlice(gpa);
}

pub const FileScan = struct {
    matched: bool = false,
    lines: usize = 0,
    /// Matches, not lines (only filled when `--count-matches` is on).
    matches: usize = 0,
    /// Bytes actually searched (excludes binary skips and failures).
    bytes: usize = 0,
    /// The binary rule applied: the only row this file can have is a
    /// `binary` event, which carries its own path.
    binary: bool = false,
    err: ?linux.E = null,
};

pub const BufferResult = struct {
    /// `late_nul_from` was honoured (the fast loop ran): the scan already
    /// stopped at the line of the first late NUL, `nul_cut` says where.
    nul_handled: bool = false,
    nul_cut: ?usize = null,
    matched: bool = false,
    lines: usize = 0,
    /// Matches, not lines: only filled when `--count-matches` is on.
    matches: usize = 0,
};

fn appendDecimal(out: *std.ArrayList(u8), gpa: Allocator, value: usize) Allocator.Error!void {
    var buf: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
    try out.appendSlice(gpa, s);
}

fn emitLine(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    path: []const u8,
    show_path: bool,
    show_line_no: bool,
    sep: u8,
    line_no: usize,
    text: []const u8,
    null_filename: bool,
    byte_offset: ?usize,
    json_kind: out_json.Kind,
    json_span: ?Match,
    line_start: usize,
    config: ScanConfig,
) Allocator.Error!void {
    if (config.json) {
        try out_json.emitLineEvent(out, gpa, .{
            .path = path,
            .line_no = line_no,
            .line_start = line_start,
            .line_bytes = text,
            .span = json_span,
            .kind = json_kind,
            .text = text,
            .inverted = config.invert and json_kind == .match,
        });
        return;
    }
    // With `--heading` the path went on its own header line, so the per-line
    // prefix is off.
    const with_path = show_path and !heading_mode;
    if (with_path) {
        try platform.appendTerminalText(out, gpa, path, config.raw_output);
        // The NUL after the path belongs to `-Z` (--null). `--null-data` (-z)
        // only changes the RECORD separator: the field separators stay ':'.
        try out.append(gpa, if (null_filename) 0 else sep);
    }
    if (show_line_no) {
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{line_no}) catch unreachable;
        try out.appendSlice(gpa, s);
        try out.append(gpa, sep);
    }
    if (byte_offset) |bo| {
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{bo}) catch unreachable;
        try out.appendSlice(gpa, s);
        try out.append(gpa, sep);
    }
    try platform.appendTerminalText(out, gpa, text, config.raw_output);
    try out.append(gpa, out_sep);
}

/// The visible end of the line that starts at `from`: the position of the
/// `\n`, or the end of the buffer, minus the `\r` when `--crlf` is on.
/// Callers must still advance with the RAW end (the byte after `\n`).
fn visibleLineEnd(data: []const u8, from: usize, crlf: bool) usize {
    const e = std.mem.findScalarPos(u8, data, from, '\n') orelse data.len;
    if (crlf and e > from and data[e - 1] == '\r') return e - 1;
    return e;
}

/// `--heading`: the header line that replaces the per-line path prefix.
fn emitHeading(out: *std.ArrayList(u8), gpa: Allocator, path: []const u8, raw_output: bool) Allocator.Error!void {
    try platform.appendTerminalText(out, gpa, path, raw_output);
    try out.append(gpa, '\n');
}

const color_off = "\x1b[0m";
const color_match = "\x1b[01;31m";
const color_lineno = "\x1b[32m";

/// Shared `path<sep>line<sep>` prefix. `colored` wraps the line number the way
/// GNU grep does (green); `sep` is ':' for a match and '-' for context.
fn emitPrefix(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    path: []const u8,
    show_path: bool,
    show_line_no: bool,
    sep: u8,
    line_no: usize,
    null_filename: bool,
    colored: bool,
    byte_offset: ?usize,
    raw_output: bool,
) Allocator.Error!void {
    if (show_path and !heading_mode) {
        try platform.appendTerminalText(out, gpa, path, raw_output);
        try out.append(gpa, if (null_filename) 0 else sep);
    }
    if (show_line_no) {
        if (colored) try out.appendSlice(gpa, color_lineno);
        var buf: [24]u8 = undefined;
        const t = std.fmt.bufPrint(&buf, "{d}", .{line_no}) catch unreachable;
        try out.appendSlice(gpa, t);
        if (colored) try out.appendSlice(gpa, color_off);
        try out.append(gpa, sep);
    }
    // `-b`: the offset goes after the line number and before the text, which
    // is where grep puts it.
    if (byte_offset) |bo| {
        var buf: [24]u8 = undefined;
        const t = std.fmt.bufPrint(&buf, "{d}", .{bo}) catch unreachable;
        try out.appendSlice(gpa, t);
        try out.append(gpa, sep);
    }
}

/// One output line per non-empty match (`grep -o`, `rg -r REPLACEMENT`).
/// Zero-width matches are dropped, exactly like grep -o.
fn emitMatches(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    searcher: *const Searcher,
    cfg: ScanConfig,
    path: []const u8,
    show_path: bool,
    line_no: usize,
    line_start: usize,
    line: []const u8,
) Allocator.Error!void {
    var matches = try searcher.spanIterator(gpa, line, 0);
    defer matches.deinit();
    while (matches.next()) |m| {
        if (m.end > m.start) {
            if (cfg.json) {
                try out_json.emitLineEvent(out, gpa, .{
                    .path = path,
                    .line_no = line_no,
                    .line_start = line_start,
                    .line_bytes = line,
                    .span = m,
                    .kind = .occurrence,
                    .text = if (cfg.replace) |rep| rep else line[m.start..m.end],
                });
                continue;
            }
            // `-b -o`: grep prints the offset of the MATCH, absolute in the
            // file, so it is line_start + m.start.
            const off: ?usize = if (cfg.byte_offset) line_start + m.start else null;
            try emitPrefix(out, gpa, path, show_path, cfg.show_line_no, ':', line_no, cfg.null_filename, cfg.color, off, cfg.raw_output);
            try platform.appendTerminalText(out, gpa, if (cfg.replace) |rep| rep else line[m.start..m.end], cfg.raw_output);
            try out.append(gpa, out_sep);
        }
    }
}

/// `--replace` WITHOUT `-o`: the WHOLE line, with every match substituted by
/// the replacement text. rg keeps the rest of the line (`needle here` becomes
/// `X here`), and `--passthru --replace` only makes sense with that behaviour:
/// the non-matching lines are printed whole, so the matching ones have to be
/// printed whole too.
///
/// With `-o` the record is just the replacement (see `emitMatches`).
fn emitReplacedLine(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    searcher: *const Searcher,
    cfg: ScanConfig,
    path: []const u8,
    show_path: bool,
    line_no: usize,
    line_start: usize,
    line: []const u8,
) Allocator.Error!void {
    const rep = cfg.replace.?;
    if (cfg.json) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        var matches = try searcher.spanIterator(gpa, line, 0);
        defer matches.deinit();
        var from: usize = 0;
        var first: ?Match = null;
        while (matches.next()) |m| {
            if (first == null) first = m;
            if (m.end == m.start) {
                continue;
            }
            try buf.appendSlice(gpa, line[from..m.start]);
            try buf.appendSlice(gpa, rep);
            from = m.end;
        }
        if (from <= line.len) try buf.appendSlice(gpa, line[from..]);
        try out_json.emitLineEvent(out, gpa, .{
            .path = path,
            .line_no = line_no,
            .line_start = line_start,
            .line_bytes = line,
            .span = first,
            .kind = .match,
            .text = buf.items,
        });
        return;
    }
    const off: ?usize = if (cfg.byte_offset) line_start else null;
    try emitPrefix(out, gpa, path, show_path, cfg.show_line_no, ':', line_no, cfg.null_filename, cfg.color, off, cfg.raw_output);
    var matches = try searcher.spanIterator(gpa, line, 0);
    defer matches.deinit();
    var from: usize = 0;
    while (matches.next()) |m| {
        if (m.end == m.start) {
            continue;
        }
        try platform.appendTerminalText(out, gpa, line[from..m.start], cfg.raw_output);
        try platform.appendTerminalText(out, gpa, rep, cfg.raw_output);
        from = m.end;
    }
    if (from <= line.len) try platform.appendTerminalText(out, gpa, line[from..], cfg.raw_output);
    try out.append(gpa, out_sep);
}

/// Line number and start of the line holding a position, advanced forward
/// only (the spans of a buffer come in order), so numbering every match of a
/// file costs one pass over it.
const LineCursor = struct {
    data: []const u8,
    pos: usize = 0,
    no: usize = 1,
    start: usize = 0,

    fn seek(self: *LineCursor, to: usize) void {
        std.debug.assert(to >= self.pos);
        const chunk = self.data[self.pos..to];
        self.no += std.mem.count(u8, chunk, "\n");
        if (std.mem.findScalarLast(u8, chunk, '\n')) |k| self.start = self.pos + k + 1;
        self.pos = to;
    }
};

/// Every match of a `-U` buffer, in order, with rg's iteration rule (the
/// Rust regex `find_iter`): an empty match right where the previous one
/// ended is not a new match, and neither is one past the final '\n'.
fn multilineSpans(gpa: Allocator, data: []const u8, searcher: *const Searcher) Allocator.Error![]Match {
    var spans: std.ArrayList(Match) = .empty;
    errdefer spans.deinit(gpa);
    var it = try searcher.spanIterator(gpa, data, 0);
    defer it.deinit();
    var prev_end: ?usize = null;
    while (it.next()) |m| {
        if (m.start == m.end) {
            if (prev_end != null and prev_end.? == m.start) continue;
            if (m.start == data.len and data.len > 0 and data[data.len - 1] == '\n') continue;
        }
        try spans.append(gpa, m);
        prev_end = m.end;
    }
    return spans.toOwnedSlice(gpa);
}

/// Start of the line after the one holding the last byte of `m` (the line
/// of `m.start` when it is empty): where the lines `m` covers end.
fn spanLinesEnd(data: []const u8, m: Match) usize {
    const last = if (m.end > m.start) m.end - 1 else m.start;
    const nl = std.mem.findScalarPos(u8, data, @min(last, data.len), '\n') orelse return data.len;
    return nl + 1;
}

/// `-U` (rg --multiline) with a pattern that can match '\n': the buffer is
/// one record and EVERY match is reported. It used to stop at the first one
/// (`findSpan(data, 0)` once per file): `-U -c 'foo\nbar'` said 1 where rg
/// says 2, and `-U -o` printed 2 lines of a file where rg printed millions.
///
/// rg's output, mode by mode:
///   * matches whose lines touch or are adjacent form one block (rg's
///     multi-line sink merges them); `-m N` counts blocks;
///   * lines: every line of a block once, with its own number and offset;
///   * `-o`: every line piece of every match that is not empty, numbered by
///     its own line, `-b` giving the offset of the MATCH (rg does the same);
///     with `-r` one replacement per match;
///   * `-r` alone: the block's bytes with each match replaced, printed line
///     by line and numbered from the block's first line;
///   * `--column`: the column of the block's first match, on every line;
///   * `-c` and `--count-matches`: matches, not lines (rg counts with
///     find_iter over the matched blocks).
fn scanBufferMulti(
    gpa: Allocator,
    data: []const u8,
    searcher: *const Searcher,
    path: []const u8,
    show_path: bool,
    mode: Mode,
    config: ScanConfig,
    out: *std.ArrayList(u8),
) Allocator.Error!BufferResult {
    var res: BufferResult = .{};
    const spans = try multilineSpans(gpa, data, searcher);
    defer gpa.free(spans);
    if (spans.len == 0) return res;
    res.matched = true;
    if (mode == .quiet or mode == .files or mode == .files_without_match) {
        res.lines = 1;
        return res;
    }

    // Two forward-only cursors: one finds where the blocks end, the other
    // numbers what gets printed (a fresh one per block was quadratic).
    var cursor: LineCursor = .{ .data = data };
    var emit_cursor: LineCursor = .{ .data = data };
    var printed_any = false;
    var blocks: usize = 0;
    var i: usize = 0;
    while (i < spans.len) {
        if (config.max_count) |mc| {
            if (blocks >= mc) break;
        }
        // The block: spans[i..j], over the lines [blk_start, blk_end).
        var blk_end = spanLinesEnd(data, spans[i]);
        var j = i + 1;
        while (j < spans.len) : (j += 1) {
            cursor.seek(spans[j].start);
            const ls = cursor.start;
            if (ls > blk_end) break;
            blk_end = @max(blk_end, spanLinesEnd(data, spans[j]));
        }
        const block = spans[i..j];
        blocks += 1;
        res.lines += block.len;
        res.matches += block.len;
        if (mode == .lines) {
            if (heading_mode and !config.json and !printed_any) {
                try emitHeading(out, gpa, path, config.raw_output);
            }
            printed_any = true;
            try emitMultiBlock(out, gpa, config, path, show_path, data, block, blk_end, &emit_cursor);
        }
        i = j;
    }
    return res;
}

/// Prints one block of `scanBufferMulti` (see there for the rules).
fn emitMultiBlock(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    cfg: ScanConfig,
    path: []const u8,
    show_path: bool,
    data: []const u8,
    block: []const Match,
    blk_end: usize,
    cur: *LineCursor,
) Allocator.Error!void {
    if (cfg.only_matching) {
        for (block) |m| {
            if (m.end == m.start) continue;
            cur.seek(m.start);
            if (cfg.replace) |rep| {
                const le = visibleLineEnd(data, cur.start, cfg.crlf);
                if (cfg.json) {
                    try out_json.emitLineEvent(out, gpa, .{
                        .path = path,
                        .line_no = cur.no,
                        .line_start = cur.start,
                        .line_bytes = data[cur.start..le],
                        .span = .{ .start = @min(m.start, le) - cur.start, .end = @min(m.end, le) - cur.start },
                        .kind = .occurrence,
                        .text = rep,
                    });
                    continue;
                }
                try emitPrefix(out, gpa, path, show_path, cfg.show_line_no, ':', cur.no, cfg.null_filename, cfg.color, if (cfg.byte_offset) m.start else null, cfg.raw_output);
                try platform.appendTerminalText(out, gpa, rep, cfg.raw_output);
                try out.append(gpa, out_sep);
                continue;
            }
            // One record per line piece of the match, empty pieces dropped.
            var p = m.start;
            while (p < m.end) {
                cur.seek(p);
                const nl = std.mem.findScalarPos(u8, data[0..m.end], p, '\n');
                var piece_end = nl orelse m.end;
                const le = visibleLineEnd(data, cur.start, cfg.crlf);
                if (piece_end > le) piece_end = @max(p, le);
                if (piece_end > p) {
                    if (cfg.json) {
                        try out_json.emitLineEvent(out, gpa, .{
                            .path = path,
                            .line_no = cur.no,
                            .line_start = cur.start,
                            .line_bytes = data[cur.start..le],
                            .span = .{ .start = p - cur.start, .end = piece_end - cur.start },
                            .kind = .occurrence,
                            .text = data[p..piece_end],
                        });
                    } else {
                        try emitPrefix(out, gpa, path, show_path, cfg.show_line_no, ':', cur.no, cfg.null_filename, cfg.color, if (cfg.byte_offset) m.start else null, cfg.raw_output);
                        if (cfg.color) try out.appendSlice(gpa, color_match);
                        try platform.appendTerminalText(out, gpa, data[p..piece_end], cfg.raw_output);
                        if (cfg.color) try out.appendSlice(gpa, color_off);
                        try out.append(gpa, out_sep);
                    }
                }
                p = (nl orelse break) + 1;
            }
        }
        return;
    }

    cur.seek(block[0].start);
    const first_no = cur.no;
    const blk_start = cur.start;
    var vis_end = blk_end;
    if (vis_end > blk_start and data[vis_end - 1] == '\n') vis_end -= 1;
    if (cfg.crlf and vis_end > blk_start and data[vis_end - 1] == '\r') vis_end -= 1;

    if (cfg.replace) |rep| {
        // rg: the block's bytes with every match replaced (a replaced '\n'
        // joins two lines), then printed line by line, numbered from the
        // block's first line.
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        var from = blk_start;
        for (block) |m| {
            if (m.end == m.start) continue;
            try buf.appendSlice(gpa, data[from..m.start]);
            try buf.appendSlice(gpa, rep);
            from = m.end;
        }
        if (from < blk_end) try buf.appendSlice(gpa, data[from..blk_end]);
        if (buf.items.len > 0 and buf.items[buf.items.len - 1] == '\n') buf.items.len -= 1;
        if (cfg.json) {
            const m0 = block[0];
            try out_json.emitLineEvent(out, gpa, .{
                .path = path,
                .line_no = first_no,
                .line_start = blk_start,
                .line_bytes = data[blk_start..vis_end],
                .span = .{ .start = @min(m0.start, vis_end) - blk_start, .end = @min(m0.end, vis_end) - blk_start },
                .kind = .match,
                .text = buf.items,
            });
            return;
        }
        // rg's `-b` here counts the REPLACED bytes printed so far.
        var no = first_no;
        var off = blk_start;
        var pieces = std.mem.splitScalar(u8, buf.items, '\n');
        while (pieces.next()) |piece| : (no += 1) {
            const text = if (cfg.crlf and piece.len > 0 and piece[piece.len - 1] == '\r') piece[0 .. piece.len - 1] else piece;
            try emitPrefix(out, gpa, path, show_path, cfg.show_line_no, ':', no, cfg.null_filename, cfg.color, if (cfg.byte_offset) off else null, cfg.raw_output);
            try platform.appendTerminalText(out, gpa, text, cfg.raw_output);
            try out.append(gpa, out_sep);
            off += piece.len + 1;
        }
        return;
    }

    // Every line of the block once. `k` is the first span that may still
    // touch the current line (spans are ordered and do not overlap).
    var ls = blk_start;
    var no = first_no;
    var k: usize = 0;
    while (ls < blk_end) {
        const raw = std.mem.findScalarPos(u8, data, ls, '\n') orelse data.len;
        const le = if (cfg.crlf and raw > ls and data[raw - 1] == '\r') raw - 1 else raw;
        const line = data[ls..le];
        // Skip the spans that ended before this line: a non-empty one that
        // ends at `ls` consumed the previous line's '\n' and stops there.
        while (k < block.len and (if (block[k].end > block[k].start) block[k].end <= ls else block[k].start < ls)) k += 1;
        // The first span on this line, clipped to it (a match that started
        // on an earlier line starts at column 1 here, as in rg).
        var first: ?Match = null;
        if (k < block.len and block[k].start <= raw) {
            const m = block[k];
            const s = @max(m.start, ls) - ls;
            first = .{ .start = @min(s, line.len), .end = @min(@max(m.end, ls) - ls, line.len) };
        }
        if (cfg.json) {
            try out_json.emitLineEvent(out, gpa, .{
                .path = path,
                .line_no = no,
                .line_start = ls,
                .line_bytes = line,
                .span = first,
                .kind = .match,
                .text = line,
            });
        } else {
            try emitPrefix(out, gpa, path, show_path, cfg.show_line_no, ':', no, cfg.null_filename, cfg.color, if (cfg.byte_offset) ls else null, cfg.raw_output);
            if (cfg.column) {
                // rg prints the column of the BLOCK's first match on every
                // line of the block.
                var cbuf: [24]u8 = undefined;
                const c = std.fmt.bufPrint(&cbuf, "{d}:", .{block[0].start - blk_start + 1}) catch unreachable;
                try out.appendSlice(gpa, c);
            }
            if (cfg.color) {
                var from: usize = 0;
                var q = k;
                while (q < block.len and block[q].start <= raw) : (q += 1) {
                    const m = block[q];
                    const s = @min(@max(m.start, ls) - ls, line.len);
                    const e = @min(@max(m.end, ls) - ls, line.len);
                    if (e <= s or s < from) continue;
                    try platform.appendTerminalText(out, gpa, line[from..s], cfg.raw_output);
                    try out.appendSlice(gpa, color_match);
                    try platform.appendTerminalText(out, gpa, line[s..e], cfg.raw_output);
                    try out.appendSlice(gpa, color_off);
                    from = e;
                }
                try platform.appendTerminalText(out, gpa, line[from..], cfg.raw_output);
            } else {
                try platform.appendTerminalText(out, gpa, line, cfg.raw_output);
            }
            try out.append(gpa, out_sep);
        }
        if (raw >= data.len) break;
        ls = raw + 1;
        no += 1;
    }
}

/// `-U`: rg prints each LINE the match spans, separately.
fn emitSpannedLines(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    cfg: ScanConfig,
    path: []const u8,
    show_path: bool,
    data: []const u8,
    span: Match,
) Allocator.Error!void {
    var ls = span.start;
    while (ls > 0 and data[ls - 1] != '\n') ls -= 1;
    var no: usize = 1;
    var k: usize = 0;
    while (k < ls) : (k += 1) {
        if (data[k] == '\n') no += 1;
    }
    var i = ls;
    while (i < data.len) {
        const raw = std.mem.findScalarPos(u8, data, i, '\n') orelse data.len;
        const end = if (cfg.crlf and raw > i and data[raw - 1] == '\r') raw - 1 else raw;
        try emitLine(out, gpa, path, show_path, cfg.show_line_no, ':', no, data[i..end], cfg.null_filename, if (cfg.byte_offset) i else null, .match, null, i, cfg);
        if (raw >= span.end) break;
        i = raw + 1;
        no += 1;
    }
}

/// `-U -o`: the match itself, newlines included, as one output record.
fn emitSpanOnce(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    cfg: ScanConfig,
    path: []const u8,
    show_path: bool,
    line_no: usize,
    line_start: usize,
    text: []const u8,
) Allocator.Error!void {
    if (cfg.json) {
        try out_json.emitLineEvent(out, gpa, .{
            .path = path,
            .line_no = line_no,
            .line_start = line_start,
            .line_bytes = text,
            .span = .{ .start = 0, .end = text.len },
            .kind = .occurrence,
            .text = text,
        });
        return;
    }
    const off: ?usize = if (cfg.byte_offset) line_start else null;
    try emitPrefix(out, gpa, path, show_path, cfg.show_line_no, ':', line_no, cfg.null_filename, cfg.color, off, cfg.raw_output);
    try platform.appendTerminalText(out, gpa, text, cfg.raw_output);
    try out.append(gpa, out_sep);
}

/// The whole line, optionally with `--column` after the line number and the
/// match spans highlighted (`--color`).
fn emitLineSpanned(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    searcher: *const Searcher,
    cfg: ScanConfig,
    path: []const u8,
    show_path: bool,
    line_no: usize,
    line: []const u8,
    span_override: ?Match,
    line_start: usize,
) Allocator.Error!void {
    var span_iter: ?search.SpanIterator = null;
    defer if (span_iter) |*it| it.deinit();
    var first = span_override;
    var first_from_iter = false;
    if (first == null and (cfg.column or cfg.json)) {
        span_iter = try searcher.spanIterator(gpa, line, 0);
        first = span_iter.?.next();
        first_from_iter = true;
    }
    if (cfg.json) {
        try out_json.emitLineEvent(out, gpa, .{
            .path = path,
            .line_no = line_no,
            .line_bytes = line,
            .line_start = line_start,
            .span = first,
            .kind = .match,
            .text = line,
            .inverted = cfg.invert,
        });
        return;
    }
    // With `--heading` the path is on its own line, so no per-line prefix.
    if (show_path and !heading_mode) {
        try platform.appendTerminalText(out, gpa, path, cfg.raw_output);
        try out.append(gpa, if (cfg.null_filename) 0 else ':');
    }
    if (cfg.show_line_no) {
        if (cfg.color) try out.appendSlice(gpa, color_lineno);
        var buf: [24]u8 = undefined;
        const t = std.fmt.bufPrint(&buf, "{d}", .{line_no}) catch unreachable;
        try out.appendSlice(gpa, t);
        if (cfg.color) try out.appendSlice(gpa, color_off);
        try out.append(gpa, ':');
    }
    if (span_override) |m| {
        var cbuf: [24]u8 = undefined;
        const c = std.fmt.bufPrint(&cbuf, "{d}:", .{m.start + 1}) catch unreachable;
        try out.appendSlice(gpa, c);
    } else if (first) |m| {
        var cbuf: [24]u8 = undefined;
        const c = std.fmt.bufPrint(&cbuf, "{d}:", .{m.start + 1}) catch unreachable;
        try out.appendSlice(gpa, c);
    }
    if (!cfg.color) {
        try platform.appendTerminalText(out, gpa, line, cfg.raw_output);
        try out.append(gpa, out_sep);
        return;
    }
    if (span_iter == null) span_iter = try searcher.spanIterator(gpa, line, 0);
    var from: usize = 0;
    var current = if (first_from_iter) first else span_iter.?.next();
    while (current) |m| {
        current = span_iter.?.next();
        if (m.end == m.start) {
            continue;
        }
        try platform.appendTerminalText(out, gpa, line[from..m.start], cfg.raw_output);
        try out.appendSlice(gpa, color_match);
        try platform.appendTerminalText(out, gpa, line[m.start..m.end], cfg.raw_output);
        try out.appendSlice(gpa, color_off);
        from = m.end;
    }
    try platform.appendTerminalText(out, gpa, line[from..], cfg.raw_output);
    try out.append(gpa, out_sep);
}

/// The record separator: `\n` normally, NUL with `--null-data`.
inline fn recordSep(config: ScanConfig) u8 {
    return if (config.null_data) 0 else '\n';
}

/// Output record separator: '\n', or NUL with `--null-data` (grep -z prints
/// NUL-separated records). Set once by main before the scan starts.
pub var out_sep: u8 = '\n';

/// `--heading` is on for this run (rg prints the file path as a header line
/// instead of a per-line prefix, but only with more than one input).
pub var heading_mode: bool = false;

const LineRef = struct { start: usize, end: usize, no: usize };

/// Ordered line scan used by `-v` and by `-A`/`-B`/`-C`. The jump-to-next-match
/// path in `scanBuffer` cannot see the lines between matches, so context needs
/// this loop; it also keeps one output line per selected line (grep semantics).
fn scanBufferLines(
    gpa: Allocator,
    data: []const u8,
    searcher_in: *const Searcher,
    path: []const u8,
    show_path: bool,
    mode: Mode,
    config: ScanConfig,
    out: *std.ArrayList(u8),
) Allocator.Error!BufferResult {
    // `-U` with a pattern that can cross a newline: every match of the
    // buffer, as rg -U reports them. `-v` and `--passthru` keep the record
    // loop below; a pattern that cannot match '\n' is searched line by line
    // (rg does the same: `-U -c foo` counts lines).
    var searcher = searcher_in;
    const multi = config.multiline and searcher.canMatchNewline();
    if (multi and !config.invert and !config.passthru) {
        return scanBufferMulti(gpa, data, searcher, path, show_path, mode, config, out);
    }
    // ... with its spans per line too (`^`/`$` are per line either way).
    var line_searcher: Searcher = undefined;
    if (config.multiline and !multi) {
        line_searcher = searcher.*;
        line_searcher.multiline = false;
        searcher = &line_searcher;
    }

    var res: BufferResult = .{};

    var ring: []LineRef = &.{};
    if (config.before_context > 0) {
        ring = try gpa.alloc(LineRef, config.before_context);
    }
    defer if (ring.len > 0) gpa.free(ring);
    var ring_len: usize = 0;
    var ring_pos: usize = 0;

    const context_enabled = config.before_context > 0 or config.after_context > 0;
    const spans = config.needs_spans();

    // `-U`: the whole file is ONE record, so a match may span newlines; the
    // printer then emits every line the span covers.
    var multi_span: ?Match = null;

    var line_start: usize = 0;
    var line_no: usize = 1 + config.line_base;
    var last_printed: usize = 0;
    var printed_any = false;
    var after_left: usize = 0;
    var maxed = false;

    while (line_start < data.len) {
        const raw_end = if (multi)
            data.len
        else
            std.mem.findScalarPos(u8, data, line_start, recordSep(config)) orelse data.len;
        const line_end = if (config.crlf and raw_end > line_start and data[raw_end - 1] == '\r')
            raw_end - 1
        else
            raw_end;
        const line_slice = data[line_start..line_end];
        // What gets PRINTED. With `--crlf` the CR is not part of the line for
        // matching purposes, but it is part of the bytes of the file, so it
        // goes back out (that is what rg and grep do).
        const print_slice = data[line_start..raw_end];
        const has_match = blk: {
            if (multi) {
                multi_span = searcher.findSpan(data, 0);
                break :blk multi_span != null;
            }
            break :blk searcher.find(line_slice, 0) != null;
        };
        const selected = if (config.invert) !has_match else has_match;
        // `--stop-on-nonmatch` (rg): the first non-selected line AFTER a
        // selected one ends the file. That line is still handled below (it can
        // be after-context or a --passthru line, as in rg); the loop stops
        // right after it. Lines before the first selected line never stop it.
        // This flag used to be parsed and documented but never read (M11 R28).
        const stop_after_this = config.stop_on_nonmatch and !selected and res.lines > 0;

        if (selected and !maxed) {
            res.matched = true;
            res.lines += 1;
            if (mode == .quiet or mode == .files or mode == .files_without_match) return res;

            if (mode == .count_matches) {
                var matches = try searcher.spanIterator(gpa, line_slice, 0);
                defer matches.deinit();
                while (matches.next()) |m| {
                    if (m.end > m.start) res.matches += 1;
                }
            }

            if (mode == .lines) {
                if (heading_mode and !config.json and !printed_any) {
                    try emitHeading(out, gpa, path, config.raw_output);
                    printed_any = true;
                }
                if (multi) {
                    if (multi_span) |sp| {
                        if (config.only_matching) {
                            try emitSpanOnce(out, gpa, config, path, show_path, line_no, line_start, data[sp.start..sp.end]);
                        } else {
                            try emitSpannedLines(out, gpa, config, path, show_path, data, sp);
                        }
                    }
                } else if (config.vimgrep) {
                    // rg: every match on its own line, each one printing the
                    // WHOLE line with its column. That can repeat a line once
                    // per match; rg warns about exactly that.
                    var matches = try searcher.spanIterator(gpa, line_slice, 0);
                    defer matches.deinit();
                    while (matches.next()) |m| {
                        try emitLineSpanned(out, gpa, searcher, config, path, show_path, line_no, print_slice, m, line_start);
                        if (m.end <= m.start) break;
                    }
                } else if (spans and (config.only_matching or config.replace != null)) {
                    // `grep -o -v` prints nothing: -o describes the matches of
                    // a selected line, and with -v there are none.
                    if (!config.invert) {
                        if (config.replace != null and !config.only_matching) {
                            // rg: --replace substitutes the match INSIDE the
                            // line and the rest of the line survives.
                            try emitReplacedLine(out, gpa, searcher, config, path, show_path, line_no, line_start, line_slice);
                        } else {
                            try emitMatches(out, gpa, searcher, config, path, show_path, line_no, line_start, line_slice);
                        }
                    }
                } else if (spans) {
                    try emitLineSpanned(out, gpa, searcher, config, path, show_path, line_no, print_slice, null, line_start);
                } else {
                    if (ring.len > 0 and ring_len > 0) {
                        const first = if (line_no > config.before_context) line_no - config.before_context else 1;
                        var k: usize = 0;
                        while (k < ring_len) : (k += 1) {
                            const at = (ring_pos + ring.len - ring_len + k) % ring.len;
                            const ref = ring[at];
                            if (ref.no < first or ref.no <= last_printed) continue;
                            if (context_enabled and printed_any and ref.no > last_printed + 1 and !config.json) try out.appendSlice(gpa, "--\n");
                            try emitLine(out, gpa, path, show_path, config.show_line_no, '-', ref.no, data[ref.start..ref.end], config.null_filename, if (config.byte_offset) ref.start else null, .context, null, ref.start, config);
                            last_printed = ref.no;
                            printed_any = true;
                        }
                    }
                    if (context_enabled and printed_any and line_no > last_printed + 1 and !config.json) try out.appendSlice(gpa, "--\n");
                    try emitLine(out, gpa, path, show_path, config.show_line_no, ':', line_no, print_slice, config.null_filename, if (config.byte_offset) line_start else null, .match, if (config.json) searcher.matchSpan(line_slice, 0) else null, line_start, config);
                    last_printed = line_no;
                    printed_any = true;
                }
            }

            after_left = if (mode == .lines) config.after_context else 0;
            if (config.max_count) |mc| {
                if (res.lines >= mc) maxed = true;
            }
        } else if (config.passthru and mode == .lines and !selected) {
            // --passthru prints the non-matching lines untouched; with -r the
            // matches of the matching lines were already substituted above.
            // In --json a passthru line is its own event type (schema zgrep/1
            // declares `passthru`), never a `match`: an agent that filters on
            // type=="match" must count only the real matches.
            if (!spans or config.json) {
                try emitLine(out, gpa, path, show_path, config.show_line_no, ':', line_no, print_slice, config.null_filename, if (config.byte_offset) line_start else null, .passthru, null, line_start, config);
            } else {
                try emitLineSpanned(out, gpa, searcher, config, path, show_path, line_no, print_slice, null, line_start);
            }
        } else if (mode == .lines and after_left > 0 and line_no > last_printed) {
            if (context_enabled and printed_any and line_no > last_printed + 1 and !config.json) try out.appendSlice(gpa, "--\n");
            try emitLine(out, gpa, path, show_path, config.show_line_no, '-', line_no, print_slice, config.null_filename, if (config.byte_offset) line_start else null, .context, null, line_start, config);
            last_printed = line_no;
            printed_any = true;
            after_left -= 1;
        } else if (maxed and after_left == 0) {
            break;
        }
        if (stop_after_this) break;

        if (ring.len > 0) {
            ring[ring_pos] = .{ .start = line_start, .end = raw_end, .no = line_no };
            ring_pos = (ring_pos + 1) % ring.len;
            if (ring_len < ring.len) ring_len += 1;
        }

        if (raw_end >= data.len) break;
        line_start = raw_end + 1;
        line_no += 1;
    }

    return res;
}

/// Searches one in-memory buffer and, in `lines` mode, appends the matching
/// lines to `out`. Separated from the syscall layer so it can be unit tested
/// against known ground truth without touching the filesystem.
/// True when `scanBuffer` decides with one `searcher.find(data, 0)` and stops
/// (-l / -L / -q without -m, on the fast path).
fn usesEarlyExit(mode: Mode, config: ScanConfig) bool {
    if (config.invert or config.before_context > 0 or config.after_context > 0 or config.needs_spans() or config.null_data or config.multiline or config.json or config.stop_on_nonmatch) return false;
    return config.max_count == null and (mode == .quiet or mode == .files or mode == .files_without_match);
}

/// The UTF-16 decoding a file gets under `--encoding` (null: searched as bytes).
pub fn bomFor(data: []const u8, config: ScanConfig) ?BomKind {
    if (config.encoding == .none) return null;
    if (forcedBom(config.encoding)) |f| return f;
    if (config.encoding == .utf16) return isUtf16Bom(data) orelse .le;
    return isUtf16Bom(data);
}

/// File signatures ("magic numbers") that mark a binary format from its first
/// bytes. They complement the NUL rule, they cannot replace it: on a real tree
/// of 114 723 files (2026-11-12, evidence/binary-rule/magic_survey.py) 3 602
/// binaries had a NUL in the first 8 KiB but no signature (raw .f32/.pcm/.bin
/// data, captured output), while 7 had a signature but no NUL (PDFs, whose
/// header is ASCII text, and one ELF). Only signatures that ordinary text
/// cannot start with are listed: either they hold non-text bytes, or (`%PDF-`)
/// they are the format. `MZ`, `RIFF`, `ID3`, `OggS`… are left out on purpose:
/// a text file can begin with those letters, and those formats contain NUL
/// bytes early anyway.
const binary_magics = [_]struct { sig: []const u8, name: []const u8 }{
    .{ .sig = "%PDF-", .name = "pdf" },
    .{ .sig = "\x7fELF", .name = "elf" },
    .{ .sig = "\x89PNG\r\n\x1a\n", .name = "png" },
    .{ .sig = "\xff\xd8\xff", .name = "jpeg" },
    .{ .sig = "PK\x03\x04", .name = "zip" },
    .{ .sig = "\x1f\x8b", .name = "gzip" },
    .{ .sig = "\xfd7zXZ\x00", .name = "xz" },
    .{ .sig = "\x28\xb5\x2f\xfd", .name = "zstd" },
    .{ .sig = "7z\xbc\xaf\x27\x1c", .name = "7z" },
    .{ .sig = "\x00asm", .name = "wasm" },
    .{ .sig = "\xca\xfe\xba\xbe", .name = "mach-o/class" },
    .{ .sig = "\xcf\xfa\xed\xfe", .name = "mach-o" },
    .{ .sig = "\xfe\xed\xfa\xcf", .name = "mach-o" },
    .{ .sig = "\x1a\x45\xdf\xa3", .name = "matroska" },
    .{ .sig = "\x93NUMPY", .name = "npy" },
    .{ .sig = "\x89HDF\r\n\x1a\n", .name = "hdf5" },
};

/// The binary format named by the first bytes of `data`, or null.
pub fn binaryMagic(data: []const u8) ?[]const u8 {
    const i = binaryMagicIndex(data) orelse return null;
    return binary_magics[i].name;
}

fn binaryMagicIndex(data: []const u8) ?usize {
    for (binary_magics, 0..) |m, i| {
        if (std.mem.startsWith(u8, data, m.sig)) return i;
    }
    return null;
}

/// Index of the "no signature, NUL in the probe window" kind in the counters.
pub const binary_kind_nul = binary_magics.len;
pub const binary_kind_count = binary_magics.len + 1;

/// Name of a binary kind: the format, or "nul".
pub fn binaryKindName(kind: usize) []const u8 {
    return if (kind < binary_magics.len) binary_magics[kind].name else "nul";
}

/// Binary files seen in this run, per kind (`--stats`). Incremented by the
/// scan threads, read once by main after they finish.
pub var binary_counts: [binary_kind_count]std.atomic.Value(usize) = @splat(.init(0));

pub const TextScan = struct {
    br: BufferResult = .{},
    /// The haystack was this UTF-16 file decoded to UTF-8.
    bom: ?BomKind = null,
    /// Treated as binary (signature or NUL in the first `binary_probe_bytes`).
    binary: bool = false,
    /// With `binary`: which kind (`binaryKindName`).
    binary_kind: usize = 0,
    /// Bytes searched: 0 when skipped, the text before the first NUL when a
    /// later NUL cut the file, else all of it.
    searched: usize = 0,
};

/// Searches the bytes of one file (or stdin) with ZiGrep's binary rule.
///
/// Every path (sync small/large, portable, io_uring, stdin) goes through
/// here, so they cannot drift apart again (they had: io_uring ignored
/// `--null-data` and `--encoding`, two paths lost `--count-matches`).
///
/// The rule, unless `-a` (`allow_binary`), `--null-data` (NUL is the record
/// separator) or a UTF-16 decoding is in force:
///   - a binary signature at the start (`binaryMagic`: PDF, ELF, PNG, zip…)
///     or a NUL in the first `binary_probe_bytes`: the file is binary and is not
///     searched at all (as before; grep -I / rg skip it too);
///   - a NUL further in: the file is text up to the line that holds the first
///     NUL, and nothing from that line on is ever printed or counted.
/// Before 2026-11-12 a NUL after the probe window went unnoticed and the
/// binary lines were printed as text. The check only costs anything for
/// files that matched, and for -l/-q/-L only up to the first match.
pub fn searchBytes(
    gpa: Allocator,
    data: []const u8,
    searcher: *const Searcher,
    path: []const u8,
    show_path: bool,
    mode: Mode,
    allow_binary: bool,
    config: ScanConfig,
    out: *std.ArrayList(u8),
) Allocator.Error!TextScan {
    if (bomFor(data, config)) |bom| {
        const decoded = try decodeUtf16ToUtf8(gpa, data, bom == .le);
        defer gpa.free(decoded);
        return .{ .br = try scanBuffer(gpa, decoded, searcher, path, show_path, mode, config, out), .bom = bom, .searched = data.len };
    }
    const nul_is_binary = !allow_binary and !config.null_data;
    const probe = @min(data.len, binary_probe_bytes);
    if (nul_is_binary) {
        const kind: ?usize = binaryMagicIndex(data) orelse
            if (std.mem.findScalar(u8, data[0..probe], 0)) |_| binary_kind_nul else null;
        if (kind) |k| return binaryFile(gpa, data, searcher, path, mode, config, out, k);
    }

    const start = out.items.len;
    // Where the kernel supports it, the late-NUL check runs inside the search
    // (`scanBuffer`, `late_nul_from`); otherwise the second pass below.
    var cfg = config;
    if (nul_is_binary and data.len > probe) cfg.late_nul_from = probe;
    const br = try scanBuffer(gpa, data, searcher, path, show_path, mode, cfg, out);
    if (br.nul_handled) return .{ .br = br, .searched = br.nul_cut orelse data.len };
    if (!nul_is_binary or !br.matched or data.len <= probe) return .{ .br = br, .searched = data.len };

    // Only the bytes the search had to read can hide a NUL that matters: the
    // first matching line for the early-exit modes, the whole file otherwise.
    const region_end = if (usesEarlyExit(mode, config)) blk: {
        const m = searcher.find(data, 0) orelse data.len;
        break :blk std.mem.findScalarPos(u8, data, m, '\n') orelse data.len;
    } else data.len;
    if (region_end <= probe) return .{ .br = br, .searched = data.len };
    const nul = std.mem.findScalarPos(u8, data[0..region_end], probe, 0) orelse return .{ .br = br, .searched = data.len };

    const cut = if (std.mem.findScalarLast(u8, data[0..nul], '\n')) |nl| nl + 1 else 0;
    out.shrinkRetainingCapacity(start);
    return .{ .br = try scanBuffer(gpa, data[0..cut], searcher, path, show_path, mode, config, out), .searched = cut };
}

/// `zgrep: P: binary file VERB (FORMAT)` on stderr, as one safe write.
fn binaryNotice(gpa: Allocator, path: []const u8, verb: []const u8, kind: usize, raw_output: bool) void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    line.appendSlice(gpa, "zgrep: ") catch {
        platform.writeStderrLine("zgrep: binary-file diagnostic omitted (out of memory)\n");
        return;
    };
    platform.appendTerminalText(&line, gpa, path, raw_output) catch {
        platform.writeStderrLine("zgrep: binary-file diagnostic omitted (out of memory)\n");
        return;
    };
    line.appendSlice(gpa, ": binary file ") catch {
        platform.writeStderrLine("zgrep: binary-file diagnostic omitted (out of memory)\n");
        return;
    };
    line.appendSlice(gpa, verb) catch {
        platform.writeStderrLine("zgrep: binary-file diagnostic omitted (out of memory)\n");
        return;
    };
    line.appendSlice(gpa, " (") catch {
        platform.writeStderrLine("zgrep: binary-file diagnostic omitted (out of memory)\n");
        return;
    };
    line.appendSlice(gpa, binaryKindName(kind)) catch {
        platform.writeStderrLine("zgrep: binary-file diagnostic omitted (out of memory)\n");
        return;
    };
    line.appendSlice(gpa, ")\n") catch {
        platform.writeStderrLine("zgrep: binary-file diagnostic omitted (out of memory)\n");
        return;
    };
    platform.writeStderrLine(line.items);
}

/// A file the rule treats as binary: count it, and report it as the
/// `--binary-files` policy asks. Its content is never printed.
fn binaryFile(
    gpa: Allocator,
    data: []const u8,
    searcher: *const Searcher,
    path: []const u8,
    mode: Mode,
    config: ScanConfig,
    out: *std.ArrayList(u8),
    kind: usize,
) Allocator.Error!TextScan {
    _ = binary_counts[kind].fetchAdd(1, .monotonic);
    var ts: TextScan = .{ .binary = true, .binary_kind = kind };
    switch (config.binary_report) {
        .off => {},
        .note => {
            if (mode == .quiet) return ts;
            if (config.json) {
                try out_json.emitBinaryEvent(out, gpa, path, binaryKindName(kind), false, null);
            } else {
                binaryNotice(gpa, path, "skipped", kind, config.raw_output);
            }
        },
        .matches => {
            // Searched as bytes; only the verdict (and the counts) come out.
            // Lines mode needs just "is there a match"; the per-file modes
            // need their own count, which `emitOncePerFile` prints.
            var sub = config;
            sub.json = false;
            sub.binary_report = .off;
            const sub_mode: Mode = if (mode == .lines) .quiet else mode;
            var scratch: std.ArrayList(u8) = .empty;
            defer scratch.deinit(gpa);
            ts.br = try scanBuffer(gpa, data, searcher, path, false, sub_mode, sub, &scratch);
            ts.searched = data.len;
            // Only in lines mode: with -l/-L/-c the file/count row already
            // reports it (grep prints no notice there either), and a second
            // row would count the same file twice as a result.
            if (ts.br.matched and mode == .lines) {
                if (config.json) {
                    try out_json.emitBinaryEvent(out, gpa, path, binaryKindName(kind), true, true);
                } else {
                    binaryNotice(gpa, path, "matches", kind, config.raw_output);
                }
            }
        },
    }
    return ts;
}

// Long s and the Kelvin sign are the only non-ASCII members of ASCII
// simple-fold classes. Check both in one pass. Only the lead byte must be
// inside the vector, so a sequence spanning two blocks is still recognized.
fn hasWideAsciiFold(data: []const u8) bool {
    const V = @Vector(32, u8);
    const long_s: V = @splat("ſ"[0]);
    const kelvin: V = @splat("K"[0]);
    var i: usize = 0;
    while (data.len - i >= 32) : (i += 32) {
        const block: V = data[i..][0..32].*;
        var mask: u32 = @bitCast((block == long_s) | (block == kelvin));
        while (mask != 0) : (mask &= mask - 1) {
            const tail = data[i + @ctz(mask) ..];
            if (std.mem.startsWith(u8, tail, "ſ") or std.mem.startsWith(u8, tail, "K")) return true;
        }
    }
    return std.mem.find(u8, data[i..], "ſ") != null or std.mem.find(u8, data[i..], "K") != null;
}

test "wide ASCII fold probe handles vector boundaries and truncated UTF-8" {
    var data = [_]u8{'x'} ** 100;
    for ([_][]const u8{ "ſ", "K", "Å", "€", "\xc5", "\xe2\x84" }) |seq| {
        for (0..97) |i| {
            const end = i + seq.len;
            @memcpy(data[i..end], seq);
            const expected = std.mem.eql(u8, seq, "ſ") or std.mem.eql(u8, seq, "K");
            try std.testing.expectEqual(expected, hasWideAsciiFold(data[0..end]));
            try std.testing.expectEqual(expected, hasWideAsciiFold(&data));
            try std.testing.expect(!hasWideAsciiFold(data[0 .. end - 1]));
            @memset(data[i..end], 'x');
        }
    }
}

/// Count matching records without recovering their starts one by one. The
/// start is only needed if a late NUL cuts a matching record, so find it on
/// that binary-rule edge instead of walking backwards after every match.
fn scanBufferCount(data: []const u8, searcher: *const Searcher, config: ScanConfig) BufferResult {
    var res: BufferResult = .{};
    const sep = recordSep(config);
    const fused = config.late_nul_from != null and searcher.supportsFindOrNul();
    res.nul_handled = fused;

    // Logs often repeat the same short header through the first literal hit.
    // Matching every byte through that hit preserves any skipped records,
    // proves the offset is still the first hit and respects the NUL cutoff.
    // Limit the speculative comparison to one 32-byte block.
    const can_repeat = searcher.kind == .literal and searcher.needle.len != 0 and
        !searcher.word and !searcher.icase and searcher.wide == null;
    var prefix: []const u8 = "";
    var pos: usize = 0;
    while (pos < data.len) {
        const m = if (prefix.len != 0 and std.mem.startsWith(u8, data[pos..], prefix))
            pos + (prefix.len - searcher.needle.len)
        else if (fused) blk: {
            const h = searcher.findOrNul(data, pos) orelse break;
            if (h.nul) {
                res.nul_cut = if (std.mem.findScalarLast(u8, data[0..h.pos], sep)) |last| last + 1 else 0;
                break;
            }
            break :blk h.pos;
        } else searcher.find(data, pos) orelse break;

        const raw_end = if (fused) blk: {
            const e = search.lineEndOrNul(data, m);
            if (e < data.len and data[e] == 0) {
                res.nul_cut = if (std.mem.findScalarLast(u8, data[0..e], sep)) |last| last + 1 else 0;
                break;
            }
            break :blk e;
        } else std.mem.findScalarPos(u8, data, m, sep) orelse data.len;

        res.matched = true;
        res.lines += 1;
        if (config.max_count) |mc| if (res.lines >= mc) break;

        if (raw_end >= data.len) break;
        prefix = if (can_repeat and m - pos + searcher.needle.len <= 32)
            data[pos .. m + searcher.needle.len]
        else
            "";
        pos = raw_end + 1;
    }
    return res;
}

pub fn scanBuffer(
    gpa: Allocator,
    data: []const u8,
    base_searcher: *const Searcher,
    path: []const u8,
    show_path: bool,
    mode: Mode,
    config: ScanConfig,
    out: *std.ArrayList(u8),
) Allocator.Error!BufferResult {
    var res: BufferResult = .{};
    // Large buffers: the literal's SIMD anchor pair is re-chosen from this
    // buffer's own byte frequencies (once per buffer, ~64 KiB sampled).
    // A regex gets the same through its literal prefilter.
    var pf_tuned: Searcher = undefined;
    const tuned: ?Searcher = base_searcher.retunedFor(data) orelse base_searcher.retunedRegex(data, &pf_tuned);
    var selected: Searcher = undefined;
    var searcher: *const Searcher = if (tuned) |*t| t else base_searcher;

    // ASCII literals retain their SIMD kernel unless a non-ASCII equivalent
    // could occur. Decide once per buffer, never once per occurrence.
    if (searcher.wide) |wide| {
        if (wide.ascii and !hasWideAsciiFold(data)) {
            selected = searcher.*;
            selected.wide = null;
            searcher = &selected;
        }
    }

    if (data.len == 0) {
        return res;
    }

    if (config.max_count != null and config.max_count.? == 0) {
        return res;
    }

    // Inverted matching and/or line context both need every line in order;
    // the jump-to-next-match fast path below cannot provide context.
    // The fast path splits on '\n' internally (the DFA's own line handling),
    // so with `--null-data` a record that contains \n could never match.
    if (config.invert or config.before_context > 0 or config.after_context > 0 or config.needs_spans() or config.null_data or config.multiline or config.json or config.stop_on_nonmatch) {
        return scanBufferLines(gpa, data, searcher, path, show_path, mode, config, out);
    }

    // Early-exit optimization for files (-l, -L) and quiet (-q) modes:
    // Once any match is found, we don't need to scan remaining lines.
    if (usesEarlyExit(mode, config)) {
        if (searcher.find(data, 0) != null) {
            res.matched = true;
            res.lines = 1;
        }
        return res;
    }

    if (mode == .count) return scanBufferCount(data, searcher, config);

    var line_start: usize = 0;
    var line_no: usize = 1 + config.line_base;
    var pos: usize = 0;
    var heading_out = false;

    // The binary rule's late-NUL check, fused (`late_nul_from`): the
    // literal kernel compares its 32-byte loads with 0 too (`findOrNul`),
    // so the file is read once. A NUL ends the text at the start of its
    // line. It used to be a second pass over the whole file after the
    // search (~5-8 ms of 21-38 on 254 MB with 20 000 matches; 2026-11-12).
    // A first attempt checked 256 KiB segments right before searching them:
    // same cost, the pass was compute-bound, not memory-bound.
    const fused = config.late_nul_from != null and searcher.supportsFindOrNul();
    res.nul_handled = fused;

    // `pos < data.len` (rather than `true`) is what stops an empty pattern
    // from inventing a phantom line after a trailing newline.
    while (pos < data.len) {
        const m = if (fused) blk: {
            const h = searcher.findOrNul(data, pos) orelse break;
            if (h.nul) {
                res.nul_cut = if (std.mem.findScalarLast(u8, data[0..h.pos], '\n')) |nl| nl + 1 else 0;
                break;
            }
            break :blk h.pos;
        } else searcher.find(data, pos) orelse break;
        // Advance the line cursor to the line that contains the match. One
        // backward search finds where that line starts; the separators in
        // between are only COUNTED (vectorised countScalar) when the number
        // is printed. It used to call findScalarPos once per intermediate
        // line even with -n off, the default since 0.4.0.
        if (m > line_start) {
            const gap = data[line_start..m];
            if (std.mem.findScalarLast(u8, gap, recordSep(config))) |last| {
                if (config.show_line_no) line_no += std.mem.countScalar(u8, gap, recordSep(config));
                line_start += last + 1;
            }
        }
        // The RAW end is the byte of the '\n' itself; the VISIBLE end is one
        // byte earlier when `--crlf` is on (the CR is not part of the line).
        // The cursor must advance with the RAW end: advancing with the visible
        // one lands ON the '\n', so every CRLF line after the first was
        // counted twice (lines 1, 3, 5... instead of 1, 2, 3...).
        // Fused late-NUL check: one SIMD walk finds the end of the line OR a
        // NUL in its rest (`findOrNul` vouched for every byte before `m`).
        // A NUL drops the line and ends the text.
        const raw_end = if (fused) blk: {
            const e = search.lineEndOrNul(data, m);
            if (e < data.len and data[e] == 0) {
                res.nul_cut = line_start;
                break;
            }
            break :blk e;
        } else std.mem.findScalarPos(u8, data, m, recordSep(config)) orelse data.len;
        const line_end = if (config.crlf and raw_end > m and data[raw_end - 1] == '\r')
            raw_end - 1
        else
            raw_end;

        res.matched = true;
        res.lines += 1;
        if (mode == .count_matches) {
            // The fast path reports one line per match, but `--count-matches`
            // counts MATCHES: every match of the line has to be counted.
            const line_slice = data[line_start..line_end];
            var matches = try searcher.spanIterator(gpa, line_slice, 0);
            defer matches.deinit();
            while (matches.next()) |mm| {
                if (mm.end > mm.start) res.matches += 1;
            }
        }
        if (mode == .lines) {
            if (heading_mode and !config.json and !config.null_filename and !heading_out) {
                try emitHeading(out, gpa, path, config.raw_output);
                heading_out = true;
            }
            // The printed text keeps the CR: `--crlf` changes how a line is
            // MATCHED (the CR is not part of it), not which bytes come out.
            try emitLine(out, gpa, path, show_path, config.show_line_no, ':', line_no, data[line_start..raw_end], config.null_filename, if (config.byte_offset) line_start else null, .match, null, line_start, config);
        }
        if (config.max_count) |mc| {
            if (res.lines >= mc) break;
        }

        if (raw_end >= data.len) break;
        // Skip the remainder of this line: grep reports a line once.
        pos = raw_end + 1;
        line_start = raw_end + 1;
        line_no += 1;
    }
    return res;
}

/// Scans a single file. Never returns `error`; failures are reported through
/// `FileScan.err` so one unreadable file cannot abort a whole run.
///
/// An optional `scratch` buffer (e.g. 128 KB) enables zero-allocation reads for
/// small/medium files, completely avoiding allocator mutex lock contention.
///
/// `probe_state` solo llega con `--io-engine=auto`: mientras la muestra siga
/// abierta, la primera lectura del fichero se intenta con
/// `preadv2(RWF_NOWAIT)` y, si devuelve bytes, se escanean (la sonda y la
/// lectura son la misma). Con `sync`/`uring` o fuera de Linux llega `null` y
/// el camino es exactamente el de siempre.
pub fn scanFile(
    io: std.Io,
    gpa: Allocator,
    searcher: *const Searcher,
    path: [:0]const u8,
    show_path: bool,
    mode: Mode,
    binary: bool,
    config: ScanConfig,
    out: *std.ArrayList(u8),
    scratch: ?[]u8,
    probe_state: ?*io_engine.State,
) FileScan {
    return scanFileVerified(io, gpa, searcher, path, .{}, show_path, mode, binary, config, out, scratch, probe_state);
}

/// Scans a queued file only if its eventual open resolves to the object that
/// traversal observed. Explicit operands use the default policy above;
/// traversed descendants supply a descriptor-relative identity.
pub fn scanFileVerified(
    io: std.Io,
    gpa: Allocator,
    searcher: *const Searcher,
    path: [:0]const u8,
    open_policy: vfs.OpenPolicy,
    show_path: bool,
    mode: Mode,
    binary: bool,
    config: ScanConfig,
    out: *std.ArrayList(u8),
    scratch: ?[]u8,
    probe_state: ?*io_engine.State,
) FileScan {
    if (builtin.os.tag == .linux) {
        return scanFileLinux(gpa, searcher, path, open_policy, show_path, mode, binary, config, out, scratch, probe_state);
    }
    return scanFilePortable(io, gpa, searcher, path, open_policy, show_path, mode, binary, config, out, scratch, probe_state);
}

fn scanFilePortable(
    io: std.Io,
    gpa: Allocator,
    searcher: *const Searcher,
    path: [:0]const u8,
    open_policy: vfs.OpenPolicy,
    show_path: bool,
    mode: Mode,
    binary: bool,
    config: ScanConfig,
    out: *std.ArrayList(u8),
    scratch: ?[]u8,
    probe_state: ?*io_engine.State,
) FileScan {
    // `preadv2(RWF_NOWAIT)` es de Linux; fuera de Linux no hay sonda que
    // fusionar y el modo `auto` degrada a síncrono sin más.
    _ = probe_state;
    var res: FileScan = .{};
    const prov_start = out.items.len;
    // A non-Linux host never produces FileIdentity values. Refuse an
    // unexpected policy instead of silently reopening an object we cannot
    // prove is the queued one.
    if (open_policy.expected_identity != null) {
        res.err = .ACCES;
        return res;
    }
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        res.err = mapIoError(err);
        return res;
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| {
        res.err = mapIoError(err);
        return res;
    };
    const size = std.math.cast(usize, stat.size) orelse {
        res.err = .FBIG;
        return res;
    };
    const mtime_from: MtimeFrom = .{ .value = @intCast(stat.mtime.nanoseconds) };
    if (size == 0) {
        if (finishFile(out, gpa, path, show_path, mode, res, config, prov_start, "", .file, mtime_from)) |err| res.err = err;
        return res;
    }

    if (scratch) |buffer| {
        if (size < buffer.len) {
            const read = file.readPositionalAll(io, buffer[0..size], 0) catch |err| {
                res.err = mapIoError(err);
                return res;
            };
            if (read != size) {
                res.err = .IO;
                return res;
            }
            processBuffer(gpa, searcher, buffer[0..read], path, show_path, mode, binary, config, out, &res);
            if (finishFile(out, gpa, path, show_path, mode, res, config, prov_start, buffer[0..read], provSourceOf(buffer[0..read], config), mtime_from)) |err| res.err = err;
            return res;
        }
    }

    // Keep the searched bytes in owned storage. A concurrent truncation can
    // make this positional read short, but cannot invalidate bytes after the
    // read and raise a process-wide mapping fault while they are searched.
    const data = gpa.alloc(u8, size) catch {
        res.err = .NOMEM;
        return res;
    };
    defer gpa.free(data);
    const read = file.readPositionalAll(io, data, 0) catch |err| {
        res.err = mapIoError(err);
        return res;
    };
    if (read != size) {
        res.err = .IO;
        return res;
    }
    processBuffer(gpa, searcher, data, path, show_path, mode, binary, config, out, &res);
    if (finishFile(out, gpa, path, show_path, mode, res, config, prov_start, data, provSourceOf(data, config), mtime_from)) |err| res.err = err;
    return res;
}

fn processBuffer(
    gpa: Allocator,
    searcher: *const Searcher,
    data: []const u8,
    path: []const u8,
    show_path: bool,
    mode: Mode,
    binary: bool,
    config: ScanConfig,
    out: *std.ArrayList(u8),
    res: *FileScan,
) void {
    const ts = searchBytes(gpa, data, searcher, path, show_path, mode, binary, config, out) catch {
        res.err = .NOMEM;
        return;
    };
    res.matched = ts.br.matched;
    res.lines = ts.br.lines;
    res.matches = ts.br.matches;
    res.bytes = ts.searched;
    res.binary = ts.binary;
}

fn mapIoError(err: anyerror) linux.E {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => .ACCES,
        error.FileNotFound => .NOENT,
        error.IsDir => .ISDIR,
        error.SystemResources => .NOMEM,
        else => .IO,
    };
}

fn scanFileLinux(
    gpa: Allocator,
    searcher: *const Searcher,
    path: [:0]const u8,
    open_policy: vfs.OpenPolicy,
    show_path: bool,
    mode: Mode,
    binary: bool,
    config: ScanConfig,
    out: *std.ArrayList(u8),
    scratch: ?[]u8,
    probe_state: ?*io_engine.State,
) FileScan {
    var res: FileScan = .{};
    const prov_start = out.items.len;
    // Bytes already consumed from a descriptor that cannot seek back.
    var prefix: []const u8 = &.{};

    const rc = linux.openat(linux.AT.FDCWD, path, .{
        .CLOEXEC = true,
        .NOFOLLOW = open_policy.expected_identity != null and !open_policy.follow_final_symlink,
    }, 0);
    const open_err = linux.errno(rc);
    if (open_err != .SUCCESS) {
        res.err = open_err;
        return res;
    }
    const fd: i32 = @intCast(@as(isize, @bitCast(rc)));
    if (!vfs.openedIdentityMatches(fd, open_policy)) {
        _ = linux.close(fd);
        res.err = .ACCES;
        return res;
    }
    defer _ = linux.close(fd);

    // Fast-path: read directly into scratch buffer if provided (no lseek, no heap alloc, no mutex).
    if (scratch) |sbuf| {
        var got: usize = 0;
        var read_err: ?linux.E = null;

        // Motor híbrido, rebanada 2: mientras el modo `auto` no haya decidido,
        // la primera lectura ES la sonda. En caliente `preadv2` devuelve los
        // bytes del fichero y se escanean tal cual (antes se tiraban y el
        // fichero se volvía a leer: dos copias del mismo trozo). En frío el
        // EAGAIN cuesta 2,3 µs y la lectura de abajo hace el trabajo normal.
        if (probe_state) |st| {
            if (st.armed()) {
                const p = io_engine.probe(fd, sbuf);
                switch (p) {
                    .cached => |n| {
                        got = n;
                        // `preadv2` no mueve el offset del fd: hay que dejarlo
                        // donde terminó la sonda o la lectura de abajo
                        // repetiría los primeros bytes.
                        if (n > 0) _ = linux.lseek(fd, @intCast(n), linux.SEEK.SET);
                    },
                    .cold, .unsupported => {},
                }
                _ = st.record(p);
            }
        }

        while (got < sbuf.len) {
            const rr = linux.read(fd, sbuf.ptr + got, sbuf.len - got);
            const e = linux.errno(rr);
            if (e == .INTR) continue;
            if (e != .SUCCESS) {
                read_err = e;
                break;
            }
            if (rr == 0) break; // EOF reached!
            got += rr;
        }

        if (read_err) |e| {
            res.err = e;
            return res;
        }

        // Did the entire file fit in the scratch buffer?
        if (got < sbuf.len) {
            if (got == 0) {
                if (finishFile(out, gpa, path, show_path, mode, res, config, prov_start, "", .file, .{ .fd = fd })) |e| res.err = e;
                return res;
            }
            const data = sbuf[0..got];
            const ts = searchBytes(gpa, data, searcher, path, show_path, mode, binary, config, out) catch {
                res.err = .NOMEM;
                return res;
            };
            res.matched = ts.br.matched;
            res.lines = ts.br.lines;
            res.matches = ts.br.matches;
            res.bytes = ts.searched;
            res.binary = ts.binary;
            const utf16_bom = ts.bom;
            if (finishFile(out, gpa, path, show_path, mode, res, config, prov_start, data, if (utf16_bom != null) .file_utf16 else .file, .{ .fd = fd })) |e| res.err = e;
            return res;
        }
        // File >= sbuf.len: rewind to 0 for the owned-read fallback. A
        // descriptor that cannot seek keeps what was already read.
        if (linux.errno(linux.lseek(fd, 0, linux.SEEK.SET)) != .SUCCESS) prefix = sbuf[0..got];
    }

    // The size, when the file can say it. Pseudo files cannot: /proc "seq"
    // files (kallsyms, maps...) reject SEEK_END with EINVAL and most of /proc
    // and /sys report 0 bytes while holding data. GNU grep reads those to
    // EOF; zgrep used to answer nothing at all (`-c ' T ' /proc/kallsyms`).
    var known_size: ?usize = null;
    var read_why: linux.E = .SUCCESS;
    if (prefix.len == 0) {
        const szr = linux.lseek(fd, 0, linux.SEEK.END);
        if (linux.errno(szr) == .SUCCESS) {
            const size: usize = @intCast(@as(isize, @bitCast(szr)));
            if (size > 0) known_size = size;
        }
        _ = linux.lseek(fd, 0, linux.SEEK.SET);
    }

    const data: []u8 = if (known_size) |size| blk: {
        // Copy the size snapshot into owned storage before searching it. If a
        // writer truncates the file, readFully reports the short read as .IO;
        // once complete, later file changes cannot invalidate this slice.
        const d = gpa.alloc(u8, size) catch {
            // The file does not fit in memory (`ulimit -v`, a 32-bit host):
            // search it in bounded windows instead of answering a silent
            // "no match".
            scanStreamed(gpa, fd, searcher, path, show_path, mode, binary, config, out, &res, stream_window_max, stream_window_min);
            if (res.err == null) {
                if (finishFile(out, gpa, path, show_path, mode, res, config, prov_start, "", .file, .{ .fd = fd })) |e| res.err = e;
            }
            return res;
        };
        if (readFully(fd, d)) |e| {
            gpa.free(d);
            res.err = e;
            return res;
        }
        break :blk d;
    } else readToEnd(gpa, fd, prefix, &read_why) orelse {
        res.err = read_why;
        return res;
    };
    defer gpa.free(data);
    if (data.len == 0) {
        if (finishFile(out, gpa, path, show_path, mode, res, config, prov_start, "", .file, .{ .fd = fd })) |e| res.err = e;
        return res;
    }

    // --- search (binary rule in searchBytes) ------------------------------
    const ts = searchBytes(gpa, data, searcher, path, show_path, mode, binary, config, out) catch {
        res.err = .NOMEM;
        return res;
    };
    res.matched = ts.br.matched;
    res.lines = ts.br.lines;
    res.matches = ts.br.matches;
    res.bytes = ts.searched;
    res.binary = ts.binary;
    const utf16_bom = ts.bom;

    // --- modes that emit once per file ------------------------------------
    // `-c` reports every scanned file, including binary-skipped ones as 0,
    // which is what `grep -c` does.
    if (finishFile(out, gpa, path, show_path, mode, res, config, prov_start, data, if (utf16_bom != null) .file_utf16 else .file, .{ .fd = fd })) |e| res.err = e;
    return res;
}

/// The portable path decides UTF-16 inside `processBuffer`; this repeats
/// that decision so the provenance event can say how the offsets relate.
fn provSourceOf(data: []const u8, config: ScanConfig) ProvSource {
    if (config.encoding == .none) return .file;
    if (forcedBom(config.encoding) != null or config.encoding == .utf16) return .file_utf16;
    return if (isUtf16Bom(data) != null) .file_utf16 else .file;
}

pub const ProvSource = enum {
    file,
    file_utf16,
    pre,
    stdin,
    fn name(self: ProvSource) []const u8 {
        return switch (self) {
            .file => "file",
            .file_utf16 => "file-utf16",
            .pre => "pre",
            .stdin => "stdin",
        };
    }
};

/// Where the mtime of a provenance event comes from.
pub const MtimeFrom = union(enum) {
    /// No file behind the bytes (stdin, preprocessor output).
    none,
    /// The open descriptor that was read (Linux sync path).
    fd: i32,
    /// `statx` by path (io_uring path, where the fd is already closed).
    path,
    /// Already known (portable path: the `stat` it did before reading).
    value: i128,
};

fn mtimeNs(from: MtimeFrom, path: [:0]const u8) ?i128 {
    switch (from) {
        .none => return null,
        .value => |v| return v,
        .fd, .path => {
            if (builtin.os.tag != .linux) return null;
            var sx: linux.Statx = undefined;
            const mask: linux.STATX = .{ .MTIME = true };
            const rc = switch (from) {
                .fd => |fd| linux.statx(fd, "", 0x1000, mask, &sx), // AT_EMPTY_PATH
                else => linux.statx(linux.AT.FDCWD, path, 0, mask, &sx),
            };
            if (linux.errno(rc) != .SUCCESS) return null;
            return @as(i128, sx.mtime.sec) * std.time.ns_per_s + sx.mtime.nsec;
        },
    }
}

/// End of one file: the once-per-file events (`-c`/`-l`/`-L`), then, with
/// `--json --provenance` and only if this file produced output, its
/// `provenance` event inserted at `start` — before all its events. The hash is
/// of `data`, the bytes that were actually searched; files with no output are
/// never hashed (that is what keeps `--provenance` cheap on sparse searches).
pub fn finishFile(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    path: [:0]const u8,
    show_path: bool,
    mode: Mode,
    res: FileScan,
    config: ScanConfig,
    start: usize,
    data: []const u8,
    source: ProvSource,
    mtime_from: MtimeFrom,
) ?linux.E {
    const rows_end = out.items.len;
    if (emitOncePerFile(out, gpa, path, show_path, mode, res, config.null_filename, config.json, config.raw_output)) |e| return e;
    if (!config.json) return null;
    // compact: line rows carry no path, so they need the file header; the
    // -l/-c rows and the `binary` row carry their own path and only get one
    // for --provenance.
    // A binary that was not searched (`note`) gets no provenance: there is
    // nothing searched to vouch for, and hashing a multi-GB binary just to
    // say "skipped" would cost more than the whole search.
    const prov = config.provenance and out.items.len > start and !(res.binary and res.bytes == 0);
    const needs = if (out_json.compact)
        (rows_end > start and !res.binary) or prov
    else
        prov;
    if (needs) {
        insertFileHeader(out, gpa, path, start, data, source, if (config.provenance) mtimeNs(mtime_from, path) else null, prov) catch return .NOMEM;
    }
    return null;
}

/// What goes in front of one file's output: in `zgrep/1` the `provenance`
/// event (only with `--provenance`); in `zgrep/1c` the `{"path":..}` header,
/// which carries the provenance fields when they were asked for. Only
/// `--provenance` hashes.
pub fn insertFileHeader(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    path: []const u8,
    start: usize,
    data: []const u8,
    source: ProvSource,
    mtime_ns: ?i128,
    provenance: bool,
) Allocator.Error!void {
    if (!out_json.compact) {
        if (provenance) try insertProvenance(out, gpa, path, start, data, source, mtime_ns);
        return;
    }
    var ev: std.ArrayList(u8) = .empty;
    defer ev.deinit(gpa);
    if (provenance) {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
        try out_json.emitCompactFileHeader(&ev, gpa, path, .{ .sha256 = &digest, .size = data.len, .mtime_ns = mtime_ns, .source = source.name() });
    } else {
        try out_json.emitCompactFileHeader(&ev, gpa, path, null);
    }
    try out.insertSlice(gpa, start, ev.items);
}

pub fn insertProvenance(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    path: []const u8,
    start: usize,
    data: []const u8,
    source: ProvSource,
    mtime_ns: ?i128,
) Allocator.Error!void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    var ev: std.ArrayList(u8) = .empty;
    defer ev.deinit(gpa);
    try out_json.emitProvenanceEvent(&ev, gpa, path, &digest, data.len, mtime_ns, source.name());
    try out.insertSlice(gpa, start, ev.items);
}

/// Emits the once-per-file part of `-c`, `-l`, and `-L`.
/// Returns null on success or the errno if the buffer could not grow.
pub fn emitOncePerFile(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    path: []const u8,
    show_path: bool,
    mode: Mode,
    res: FileScan,
    null_filename: bool,
    json: bool,
    raw_output: bool,
) ?linux.E {
    if (json) {
        if (mode == .count or mode == .count_matches) {
            out_json.emitCountEvent(out, gpa, path, if (mode == .count) res.lines else null, if (mode == .count_matches) res.matches else null) catch return .NOMEM;
        } else if (mode == .files and res.matched) {
            out_json.emitFileEvent(out, gpa, path, true) catch return .NOMEM;
        } else if (mode == .files_without_match and !res.matched) {
            out_json.emitFileEvent(out, gpa, path, false) catch return .NOMEM;
        }
        return null;
    }
    if (mode == .count or mode == .count_matches) {
        if (show_path) {
            platform.appendTerminalText(out, gpa, path, raw_output) catch return .NOMEM;
            out.append(gpa, if (null_filename) 0 else ':') catch return .NOMEM;
        }
        appendDecimal(out, gpa, if (mode == .count_matches) res.matches else res.lines) catch return .NOMEM;
        out.append(gpa, '\n') catch return .NOMEM;
    } else if (mode == .files and res.matched) {
        platform.appendTerminalText(out, gpa, path, raw_output) catch return .NOMEM;
        out.append(gpa, if (null_filename) 0 else '\n') catch return .NOMEM;
    } else if (mode == .files_without_match and !res.matched) {
        platform.appendTerminalText(out, gpa, path, raw_output) catch return .NOMEM;
        out.append(gpa, if (null_filename) 0 else '\n') catch return .NOMEM;
    }
    return null;
}

/// `-A/-B/-C` with more than one file: GNU grep prints a `--` line between the
/// context groups of different files. Callers snapshot `out.items.len` before
/// appending a file and call this afterwards.
pub fn insertGroupSeparator(out: *std.ArrayList(u8), gpa: Allocator, before_len: usize) void {
    if (before_len > 0 and out.items.len > before_len) {
        out.insertSlice(gpa, before_len, "--\n") catch {};
    }
}

/// Reads exactly `buf.len` bytes. Returns null on success or the errno.
/// Reads `fd` to EOF into an owned buffer that starts with `prefix` (bytes
/// already consumed). For descriptors whose size is unknown: /proc and /sys
/// pseudo files, or anything else `lseek(SEEK_END)` cannot measure.
fn readToEnd(gpa: Allocator, fd: i32, prefix: []const u8, why: *linux.E) ?[]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var ok = false;
    defer if (!ok) buf.deinit(gpa);
    buf.appendSlice(gpa, prefix) catch {
        why.* = .NOMEM;
        return null;
    };
    while (true) {
        buf.ensureUnusedCapacity(gpa, @max(64 * 1024, buf.items.len / 2)) catch {
            why.* = .NOMEM;
            return null;
        };
        const free = buf.unusedCapacitySlice();
        const rr = linux.read(fd, free.ptr, free.len);
        const e = linux.errno(rr);
        if (e == .INTR) continue;
        if (e != .SUCCESS) {
            why.* = e;
            return null;
        }
        if (rr == 0) break;
        buf.items.len += rr;
    }
    const owned = buf.toOwnedSlice(gpa) catch {
        why.* = .NOMEM;
        return null;
    };
    ok = true;
    return owned;
}

/// Window bounds of `scanStreamed`: it starts at the largest that can be
/// allocated and halves down to the smallest before giving up.
const stream_window_max: usize = 64 * 1024 * 1024;
const stream_window_min: usize = 1024 * 1024;

/// What `scanStreamed` can search window by window with the same result as
/// one whole-buffer search: every record is decided on its own and only the
/// line number has to be carried across windows. Context, byte offsets,
/// `-U`, UTF-16, JSON (absolute offsets, provenance hash of the whole file)
/// and `--stop-on-nonmatch` look across records or need the whole file.
fn streamable(config: ScanConfig) bool {
    return !config.multiline and config.before_context == 0 and config.after_context == 0 and
        !config.byte_offset and !config.json and !config.provenance and !config.stop_on_nonmatch and
        !config.heading and config.encoding != .utf16 and forcedBom(config.encoding) == null;
}

/// Searches `fd` (positioned at 0) in windows of whole records, carrying the
/// partial last record into the next window. Used when the whole file
/// cannot be allocated: a 600 MB file under `ulimit -v 300000` used to be a
/// silent "no match" (rc 1). Applies the binary rule of `searchBytes`: a
/// signature or a NUL in the first `binary_probe_bytes` makes it binary, a
/// later NUL ends the text at the start of its line. A configuration it
/// cannot stream, or a single record bigger than memory, is `.NOMEM` (an
/// error, exit 2), never a "no match".
fn scanStreamed(
    gpa: Allocator,
    fd: i32,
    searcher: *const Searcher,
    path: []const u8,
    show_path: bool,
    mode: Mode,
    allow_binary: bool,
    config: ScanConfig,
    out: *std.ArrayList(u8),
    res: *FileScan,
    window_max: usize,
    window_min: usize,
) void {
    if (!streamable(config)) {
        res.err = .NOMEM;
        return;
    }
    var cap = window_max;
    var buf: []u8 = while (true) {
        if (gpa.alloc(u8, cap)) |b| break b else |_| {}
        if (cap / 2 < window_min) {
            res.err = .NOMEM;
            return;
        }
        cap /= 2;
    };
    defer gpa.free(buf);

    const sep = recordSep(config);
    const nul_is_binary = !allow_binary and !config.null_data;
    var filled: usize = 0;
    var eof = false;
    var first = true;
    var lines_before: usize = 0;
    while (true) {
        while (!eof and filled < buf.len) {
            const rr = linux.read(fd, buf.ptr + filled, buf.len - filled);
            const e = linux.errno(rr);
            if (e == .INTR) continue;
            if (e != .SUCCESS) {
                res.err = e;
                return;
            }
            if (rr == 0) {
                eof = true;
                break;
            }
            filled += rr;
        }
        if (filled == 0) return;

        const end = if (eof) filled else if (std.mem.findScalarLast(u8, buf[0..filled], sep)) |i| i + 1 else {
            // One record longer than the window: grow it or give up.
            buf = gpa.realloc(buf, buf.len * 2) catch {
                res.err = .NOMEM;
                return;
            };
            continue;
        };
        var window = buf[0..end];

        if (first) {
            first = false;
            if (bomFor(window, config) != null) {
                res.err = .NOMEM; // UTF-16 is decoded whole: not streamable
                return;
            }
            const probe = @min(window.len, binary_probe_bytes);
            const is_binary = nul_is_binary and (binaryMagicIndex(window) != null or std.mem.findScalar(u8, window[0..probe], 0) != null);
            if (is_binary) {
                // `--binary-files=binary` would need every window searched
                // for the verdict; the other policies never search it.
                if (config.binary_report == .matches) {
                    res.err = .NOMEM;
                    return;
                }
                const ts = searchBytes(gpa, window, searcher, path, show_path, mode, allow_binary, config, out) catch {
                    res.err = .NOMEM;
                    return;
                };
                res.binary = ts.binary;
                res.bytes = ts.searched;
                return;
            }
        }

        // A late NUL: the text ends at the start of its line.
        var last = eof;
        if (nul_is_binary) {
            if (std.mem.findScalar(u8, window, 0)) |nul| {
                window = window[0 .. if (std.mem.findScalarLast(u8, window[0..nul], '\n')) |nl| nl + 1 else 0];
                last = true;
            }
        }

        var cfg = config;
        cfg.line_base = lines_before;
        if (config.max_count) |mc| cfg.max_count = mc - @min(mc, res.lines);
        const br = scanBuffer(gpa, window, searcher, path, show_path, mode, cfg, out) catch {
            res.err = .NOMEM;
            return;
        };
        res.matched = res.matched or br.matched;
        res.lines += br.lines;
        res.matches += br.matches;
        res.bytes += window.len;

        if (last) return;
        if (br.matched and (mode == .quiet or mode == .files or mode == .files_without_match)) return;
        if (config.max_count) |mc| if (res.lines >= mc) return;
        if (config.show_line_no) lines_before += std.mem.countScalar(u8, window, sep);

        const rest = filled - end;
        std.mem.copyForwards(u8, buf[0..rest], buf[end..filled]);
        filled = rest;
    }
}

fn readFully(fd: i32, buf: []u8) ?linux.E {
    var got: usize = 0;
    while (got < buf.len) {
        const rr = linux.read(fd, buf.ptr + got, buf.len - got);
        const e = linux.errno(rr);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return e;
        if (rr == 0) return .IO; // truncated: size changed under us
        got += rr;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests: known ground truth for line tracking and emission format.
// ---------------------------------------------------------------------------

test "readFully: EOF before the snapshot length is an IO error" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "short.txt", .data = "abc" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, ".zig-cache/tmp/{s}/short.txt", .{tmp.sub_path[0..]});
    const rc = linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: i32 = @intCast(@as(isize, @bitCast(rc)));
    defer _ = linux.close(fd);

    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(?linux.E, .IO), readFully(fd, &buf));
}

fn runWithConfig(
    data: []const u8,
    needle: []const u8,
    mode: Mode,
    config: ScanConfig,
    path: []const u8,
    show_path: bool,
) ![]u8 {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const searcher = Searcher.init(needle, .auto);
    _ = try scanBuffer(gpa, data, &searcher, path, show_path, mode, config, &out);
    return out.toOwnedSlice(gpa);
}

fn run(
    data: []const u8,
    needle: []const u8,
    mode: Mode,
    path: []const u8,
    show_path: bool,
) ![]u8 {
    // Los tests de abajo fijan el comportamiento CON `-n`, que es el que
    // tenian cuando se escribieron. El default nuevo (sin numeros) tiene su
    // propio test, para que los dos comportamientos queden clavados.
    return runWithConfig(data, needle, mode, .{ .show_line_no = true }, path, show_path);
}

test "scanBuffer: sin -n no hay numero de linea (default 0.4.0)" {
    const got = try runWithConfig("alpha\nbeta gamma\ngamma\n", "gamma", .lines, .{}, "f.txt", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\beta gamma
        \\gamma
        \\
    , got);
}

test "scanBuffer: -n enciende la numeracion explicitamente" {
    const got = try runWithConfig("alpha\nbeta gamma\ngamma\n", "gamma", .lines, .{ .show_line_no = true }, "f.txt", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\2:beta gamma
        \\3:gamma
        \\
    , got);
}

test "scanBuffer --json: un evento por coincidencia, con bytes absolutos" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const searcher = Searcher.init("HIT", .auto);
    _ = try scanBuffer(std.testing.allocator, "one\ntwo\nHIT\n", &searcher, "a.txt", true, .lines, .{ .json = true }, &out);
    try std.testing.expectEqualStrings(
        \\{"schema":"zgrep/1","type":"match","path":"a.txt","line":3,"column":1,"byte_start":8,"byte_end":11,"match":"HIT","text":"HIT","inverted":false}
        \\
    , out.items);
}

test "scanBuffer --json: --passthru emite passthru, nunca match" {
    // Bug de la auditoria de M2: las lineas no coincidentes salian como
    // type:"match" con inverted:true, y un agente que filtra por match
    // contaba 5 en vez de 2.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const searcher = Searcher.init("HIT", .auto);
    _ = try scanBuffer(std.testing.allocator, "a\nHIT\nb\n", &searcher, "f", false, .lines, .{ .json = true, .passthru = true }, &out);
    try std.testing.expectEqualStrings(
        \\{"schema":"zgrep/1","type":"passthru","path":"f","line":1,"column":null,"byte_start":null,"byte_end":null,"match":null,"text":"a","inverted":false}
        \\{"schema":"zgrep/1","type":"match","path":"f","line":2,"column":1,"byte_start":2,"byte_end":5,"match":"HIT","text":"HIT","inverted":false}
        \\{"schema":"zgrep/1","type":"passthru","path":"f","line":3,"column":null,"byte_start":null,"byte_end":null,"match":null,"text":"b","inverted":false}
        \\
    , out.items);
}

test "scanBuffer --json: inverted sale del flag -v" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const searcher = Searcher.init("HIT", .auto);
    _ = try scanBuffer(std.testing.allocator, "a\nHIT\n", &searcher, "f", false, .lines, .{ .json = true, .invert = true }, &out);
    try std.testing.expectEqualStrings(
        \\{"schema":"zgrep/1","type":"match","path":"f","line":1,"column":null,"byte_start":null,"byte_end":null,"match":null,"text":"a","inverted":true}
        \\
    , out.items);
}

test "scanBuffer --json: sin --json la salida de texto no cambia" {
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(std.testing.allocator);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(std.testing.allocator);
    const searcher = Searcher.init("HIT", .auto);
    _ = try scanBuffer(std.testing.allocator, "one\nHIT\n", &searcher, "a.txt", true, .lines, .{}, &a);
    _ = try scanBuffer(std.testing.allocator, "one\nHIT\n", &searcher, "a.txt", true, .lines, .{ .json = false }, &b);
    try std.testing.expectEqualStrings(a.items, b.items);
    // y ninguno de los dos es JSON
    try std.testing.expect(std.mem.indexOf(u8, a.items, "\"schema\"") == null);
}

test "text output escapes path and content controls when TTY escaping is active" {
    heading_mode = false;
    out_sep = '\n';
    const got = try runWithConfig(
        "HIT\x1b]52;payload\x07\r\x08 ñ€\xc2\x85\n",
        "HIT",
        .lines,
        .{ .raw_output = false },
        "bad\x1b[2J\r.txt",
        true,
    );
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        "bad\\x1b[2J\\x0d.txt:HIT\\x1b]52;payload\\x07\\x0d\\x08 ñ€\\u0085\n",
        got,
    );
}

test "color output escapes data on TTY but preserves trusted ANSI" {
    heading_mode = false;
    out_sep = '\n';
    const got = try runWithConfig(
        "HIT\x1b[2J\n",
        "HIT",
        .lines,
        .{ .color = true, .raw_output = false },
        "f.txt",
        false,
    );
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("\x1b[01;31mHIT\x1b[0m\\x1b[2J\n", got);
}

test "raw output preserves path and content bytes verbatim (default for pipes)" {
    heading_mode = false;
    out_sep = '\n';
    const got = try runWithConfig(
        "HIT\x1b[2J\r\n",
        "HIT",
        .lines,
        .{},
        "bad\x1b]0;title\x07.txt",
        true,
    );
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("bad\x1b]0;title\x07.txt:HIT\x1b[2J\r\n", got);
}

test "heading and file-list paths use terminal escaping on TTY" {
    out_sep = '\n';
    heading_mode = true;
    defer heading_mode = false;

    const got = try runWithConfig("HIT\n", "HIT", .lines, .{ .heading = true, .raw_output = false }, "bad\x1b[2J.txt", true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("bad\\x1b[2J.txt\nHIT\n", got);

    var files: std.ArrayList(u8) = .empty;
    defer files.deinit(std.testing.allocator);
    _ = emitOncePerFile(&files, std.testing.allocator, "bad\x1b]0;x\x07.txt", true, .files, .{ .matched = true }, false, false, false);
    try std.testing.expectEqualStrings("bad\\x1b]0;x\\x07.txt\n", files.items);
}

test "scanBufferLines --json: contexto con span null y tipo context" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const searcher = Searcher.init("HIT", .auto);
    _ = try scanBufferLines(std.testing.allocator, "one\ntwo\nHIT\nfour\n", &searcher, "a.txt", true, .lines, .{ .json = true, .before_context = 1, .after_context = 1 }, &out);
    // tres eventos, y NINGUNO es la linea "--" del separador de grupos
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, out.items, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\n--\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"type\":\"context\"") != null);
}

test "scanBufferLines --json: -o emite un evento por ocurrencia" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const searcher = Searcher.init("TOKEN", .auto);
    _ = try scanBufferLines(std.testing.allocator, "aa TOKEN bb TOKEN\nplain\n", &searcher, "o.txt", true, .lines, .{ .json = true, .only_matching = true }, &out);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.items, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"type\":\"occurrence\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"byte_start\":3") != null);
}

test "scanBuffer: line numbers and content" {
    const got = try run("alpha\nbeta gamma\ngamma\n", "gamma", .lines, "f.txt", true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\f.txt:2:beta gamma
        \\f.txt:3:gamma
        \\
    , got);
}

test "scanBuffer: one output line per matching line, not per occurrence" {
    const got = try run("aa aa\naa\n", "aa", .lines, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("1:aa aa\n2:aa\n", got);
}

test "scanBuffer: match after a line with no newline at EOF" {
    const got = try run("one\ntwo\nthree", "three", .lines, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("3:three\n", got);
}

test "scanBuffer: match at start, empty lines preserved" {
    const got = try run("\n\nhit\n", "hit", .lines, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("3:hit\n", got);
}

test "scanBuffer: no match produces no output" {
    const got = try run("one\ntwo\n", "zzz", .lines, "f", true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("", got);
}

test "scanBuffer: empty needle matches every line" {
    const got = try run("a\nbb\n", "", .lines, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("1:a\n2:bb\n", got);
}

test "scanBuffer: a needle containing a newline never matches a line" {
    // `main.zig` rejects such patterns up front; this pins the lower layer so
    // a future change cannot silently reintroduce cross-line matching.
    const got = try run("a\nb\n", "a\nb", .lines, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("1:a\n", got);
}

test "scanBuffer: line cursor survives long gaps between matches" {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(std.testing.allocator);
    var i: usize = 1;
    while (i <= 500) : (i += 1) {
        try data.appendSlice(
            std.testing.allocator,
            if (i == 42 or i == 500) "MARKER\n" else "filler line\n",
        );
    }
    const got = try run(data.items, "MARKER", .lines, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("42:MARKER\n500:MARKER\n", got);
}

test "scanBuffer: invert-match (-v)" {
    const data = "apple\nbanana\ncherry\napricot\n";
    const got = try runWithConfig(data, "ap", .lines, .{ .invert = true, .show_line_no = true }, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("2:banana\n3:cherry\n", got);
}

test "--stop-on-nonmatch: stops at the first non-matching line after a match (rg semantics)" {
    const data = "x0\na1\na2\nb\na3\nb2\n";
    const cases = [_]struct { cfg: ScanConfig, want: []const u8 }{
        // x0 comes before any match, so it does not stop the scan; b does.
        .{ .cfg = .{ .stop_on_nonmatch = true, .show_line_no = true }, .want = "2:a1\n3:a2\n" },
        // The stopping line is still after-context, as in rg -A1.
        .{ .cfg = .{ .stop_on_nonmatch = true, .show_line_no = true, .after_context = 1 }, .want = "2:a1\n3:a2\n4-b\n" },
        // -v: x0 is selected, a1 is not, so only x0.
        .{ .cfg = .{ .stop_on_nonmatch = true, .show_line_no = true, .invert = true }, .want = "1:x0\n" },
        // Without the flag nothing changes (a3 is found).
        .{ .cfg = .{ .show_line_no = true }, .want = "2:a1\n3:a2\n5:a3\n" },
    };
    for (cases) |c| {
        const got = try runWithConfig(data, "a", .lines, c.cfg, "f", false);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(c.want, got);
    }
}

test "scanBuffer: max-count (-m)" {
    const data = "hit 1\nhit 2\nhit 3\nhit 4\n";
    const got = try runWithConfig(data, "hit", .lines, .{ .max_count = 2, .show_line_no = true }, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("1:hit 1\n2:hit 2\n", got);
}

test "scanBuffer: invert-match with max-count (-v -m)" {
    const data = "apple\nbanana\ncherry\ndate\n";
    const got = try runWithConfig(data, "apple", .lines, .{ .invert = true, .max_count = 2, .show_line_no = true }, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("2:banana\n3:cherry\n", got);
}

test "scanFile: files-without-match (-L)" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const searcher = Searcher.init("non_existent_token_xyz", .auto);
    const res = scanFile(std.testing.io, gpa, &searcher, "src/root.zig", false, .files_without_match, false, .{ .show_line_no = true,}, &out, null, null);
    try std.testing.expect(!res.matched);
    try std.testing.expectEqualStrings("src/root.zig\n", out.items);
}

test "scanFile: queued file identity gates reads" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const gpa = std.testing.allocator;
    const metadata = vfs.stat(std.testing.io, "src/root.zig", false) orelse return error.SkipZigTest;
    const identity = metadata.identity orelse return error.SkipZigTest;
    const searcher = Searcher.init("Module root", .auto);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    const accepted = scanFileVerified(std.testing.io, gpa, &searcher, "src/root.zig", .{
        .expected_identity = identity,
        .follow_final_symlink = false,
    }, false, .quiet, false, .{}, &out, null, null);
    try std.testing.expect(accepted.err == null);
    try std.testing.expect(accepted.matched);

    var wrong_identity = identity;
    wrong_identity.inode +%= 1;
    const rejected = scanFileVerified(std.testing.io, gpa, &searcher, "src/root.zig", .{
        .expected_identity = wrong_identity,
        .follow_final_symlink = false,
    }, false, .quiet, false, .{}, &out, null, null);
    try std.testing.expectEqual(linux.E.ACCES, rejected.err.?);
    try std.testing.expectEqual(@as(usize, 0), rejected.bytes);
}

test "scanFile: large files remain searchable through owned reads" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const body = try gpa.alloc(u8, 256 * 1024 + 32);
    defer gpa.free(body);
    @memset(body, 'a');
    const marker = "needle";
    @memcpy(body[body.len - marker.len - 1 .. body.len - 1], marker);
    body[body.len - 1] = '\n';

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "large.txt", .data = body });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, ".zig-cache/tmp/{s}/large.txt", .{tmp.sub_path[0..]});

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const searcher = Searcher.init(marker, .auto);
    const res = scanFile(std.testing.io, gpa, &searcher, path, false, .count, false, .{}, &out, null, null);

    try std.testing.expect(res.err == null);
    try std.testing.expect(res.matched);
    try std.testing.expectEqual(@as(usize, 1), res.lines);
    try std.testing.expectEqual(body.len, res.bytes);
    try std.testing.expectEqualStrings("1\n", out.items);
}

test "scanFile: en auto la sonda es la primera lectura y sus bytes se escanean" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "alpha\nbeta needle\ngamma\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f.txt", .data = body });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, ".zig-cache/tmp/{s}/f.txt", .{tmp.sub_path[0..]});

    var scratch: [4096]u8 = undefined;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const searcher = Searcher.init("needle", .auto);
    var st = io_engine.State{};

    const res = scanFile(std.testing.io, gpa, &searcher, path, false, .lines, false, .{ .show_line_no = true,}, &out, &scratch, &st);
    try std.testing.expect(res.err == null);
    try std.testing.expect(res.matched);
    try std.testing.expectEqual(@as(usize, 1), res.lines);
    try std.testing.expectEqual(body.len, res.bytes);
    try std.testing.expectEqualStrings("2:beta needle\n", out.items);
    // La sonda corrió sobre el mismo fd: un hit y ningún miss. Si el offset
    // del fd no se hubiera colocado tras la sonda, la lectura habría repetido
    // los primeros bytes y `bytes`/`lines` no darían esto.
    try std.testing.expectEqual(@as(u32, 1), st.probes.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), st.hits.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), st.misses.load(.monotonic));
}

test "utf16: BOM detection and LE decoding" {
    // UTF-16 LE: BOM (0xFF, 0xFE) followed by "Hello\n"
    const utf16_sample = [_]u8{
        0xFF, 0xFE, // BOM LE
        'H',  0x00,
        'e',  0x00,
        'l',  0x00,
        'l',  0x00,
        'o',  0x00,
        '\n', 0x00,
    };
    try std.testing.expectEqual(isUtf16Bom(&utf16_sample), .le);
    const decoded = try decodeUtf16ToUtf8(std.testing.allocator, &utf16_sample, true);
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("Hello\n", decoded);
}

test "utf16: replace malformed units without merging text or swallowing the next pair" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { raw: []const u8, le: bool, expected: []const u8 }{
        .{ .raw = "A\x00\x00\xd8B\x00", .le = true, .expected = "A�B" },
        .{ .raw = "\x00A\xdc\x00\x00B", .le = false, .expected = "A�B" },
        .{ .raw = "\x00\xd8\x01\xd8\x00\xdc", .le = true, .expected = "�𐐀" },
        .{ .raw = "\xd8\x00", .le = false, .expected = "�" },
        .{ .raw = "\xd8\x00\xdc", .le = false, .expected = "�" },
        .{ .raw = "\x00\xdcX", .le = true, .expected = "��" },
        .{ .raw = "\xff\xfeX", .le = true, .expected = "�" },
    };
    for (cases) |case| {
        const decoded = try decodeUtf16ToUtf8(gpa, case.raw, case.le);
        defer gpa.free(decoded);
        try std.testing.expectEqualStrings(case.expected, decoded);
    }
}

test "searchBytes: UTF-16 replacement separates literals and counts toward -bo and JSON offsets" {
    for ([_][]const u8{ "\xff\xfeA\x00\x00\xd8B\x00", "\xfe\xff\x00A\xdc\x00\x00B" }) |raw| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        const joined = try runBytes(raw, "AB", .lines, false, .{}, &out);
        try std.testing.expect(!joined.br.matched);
        _ = try runBytes(raw, "B", .lines, false, .{ .only_matching = true, .byte_offset = true }, &out);
        try std.testing.expectEqualStrings("4:B\n", out.items);
        out.clearRetainingCapacity();
        _ = try runBytes(raw, "B", .lines, false, .{ .json = true }, &out);
        try std.testing.expect(std.mem.find(u8, out.items, "\"column\":5,\"byte_start\":4,\"byte_end\":5") != null);
    }
}

test "searchBytes: UTF-16 without a BOM keeps the first code unit" {
    const gpa = std.testing.allocator;
    const cases = [_]struct {
        raw: []const u8,
        encoding: Encoding,
    }{
        .{ .raw = "H\x00I\x00T\x00\n\x00", .encoding = .utf16 },
        .{ .raw = "H\x00I\x00T\x00\n\x00", .encoding = .utf16le },
        .{ .raw = "\x00H\x00I\x00T\x00\n", .encoding = .utf16be },
        .{ .raw = "\xFF\xFEH\x00I\x00T\x00\n\x00", .encoding = .auto },
        .{ .raw = "\xFE\xFF\x00H\x00I\x00T\x00\n", .encoding = .auto },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const searcher = Searcher.init("HIT", .auto);
        const ts = try searchBytes(gpa, case.raw, &searcher, "f", false, .lines, false, .{ .encoding = case.encoding }, &out);
        try std.testing.expect(ts.br.matched);
        try std.testing.expectEqual(@as(usize, 1), ts.br.lines);
        try std.testing.expectEqualStrings("HIT\n", out.items);
    }
}

test "searchBytes: UTF-16 surrogate pairs keep -Fi, -o and -c parity with UTF-8" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const matcher = try search.build(arena.allocator(), &.{"𐐨"}, .{ .fixed = true, .icase = true });

    // Two Deseret capital letters: one on a CRLF line and one on an EOF line
    // without LF. Each is the UTF-16 pair D801 DC00 (LE or BE).
    const utf8 = "x 𐐀\r\nY 𐐀";
    const utf16le = [_]u8{
        0xFF, 0xFE, 'x', 0, ' ', 0, 0x01, 0xD8, 0x00, 0xDC, '\r', 0, '\n', 0,
        'Y', 0, ' ', 0, 0x01, 0xD8, 0x00, 0xDC,
    };
    const utf16be = [_]u8{
        0xFE, 0xFF, 0, 'x', 0, ' ', 0xD8, 0x01, 0xDC, 0x00, 0, '\r', 0, '\n',
        0, 'Y', 0, ' ', 0xD8, 0x01, 0xDC, 0x00,
    };
    const cases = [_][]const u8{
        utf8,
        &utf16le,
        &utf16be,
    };
    const requests = [_]struct {
        mode: Mode,
        only_matching: bool,
        expected: []const u8,
    }{
        .{ .mode = .lines, .only_matching = false, .expected = "x 𐐀\r\nY 𐐀\n" },
        .{ .mode = .lines, .only_matching = true, .expected = "𐐀\n𐐀\n" },
        .{ .mode = .count, .only_matching = false, .expected = "" },
    };

    for (cases) |raw| {
        for (requests) |request| {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            const result = try searchBytes(gpa, raw, &matcher, "f", false, request.mode, false, .{
                .encoding = .auto,
                .crlf = true,
                .only_matching = request.only_matching,
            }, &out);
            try std.testing.expect(result.br.matched);
            try std.testing.expectEqual(@as(usize, 2), result.br.lines);
            try std.testing.expectEqualStrings(request.expected, out.items);
        }
    }
}

// ---------------------------------------------------------------------------
// Tests: -A / -B / -C context, --no-line-number, -Z, and their interaction
// with -v and -m. Every expected output here was captured from GNU grep 3.11
// and then repeated against ripgrep 14.1.0.
// ---------------------------------------------------------------------------

const ctx_data = "l1\nl2\nHIT a\nl4\nl5\nl6\nl7\nHIT b\nl9\nHIT c\nl11\n";

test "scanBuffer: -A1 -B1 without file names" {
    const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .before_context = 1, .after_context = 1, .show_line_no = true }, "a.txt", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\2-l2
        \\3:HIT a
        \\4-l4
        \\--
        \\7-l7
        \\8:HIT b
        \\9-l9
        \\10:HIT c
        \\11-l11
        \\
    , got);
}

test "scanBuffer: -A2 -B2 with file names" {
    const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .before_context = 2, .after_context = 2, .show_line_no = true }, "a.txt", true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\a.txt-1-l1
        \\a.txt-2-l2
        \\a.txt:3:HIT a
        \\a.txt-4-l4
        \\a.txt-5-l5
        \\a.txt-6-l6
        \\a.txt-7-l7
        \\a.txt:8:HIT b
        \\a.txt-9-l9
        \\a.txt:10:HIT c
        \\a.txt-11-l11
        \\
    , got);
}

test "scanBuffer: after-context only and before-context only" {
    {
        const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .show_line_no = true, .after_context = 1 }, "a.txt", false);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(
            \\3:HIT a
            \\4-l4
            \\--
            \\8:HIT b
            \\9-l9
            \\10:HIT c
            \\11-l11
            \\
        , got);
    }
    {
        const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .show_line_no = true, .before_context = 1 }, "a.txt", false);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(
            \\2-l2
            \\3:HIT a
            \\--
            \\7-l7
            \\8:HIT b
            \\9-l9
            \\10:HIT c
            \\
        , got);
    }
}

test "scanBuffer: a match inside a previous after-context is printed once, as a match" {
    // Lines 8, 9, 10 are consecutive matches; only the group separator makes
    // groups at all here, and grep does not print one between adjacent matches.
    const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .show_line_no = true, .before_context = 1 }, "a.txt", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\2-l2
        \\3:HIT a
        \\--
        \\7-l7
        \\8:HIT b
        \\9-l9
        \\10:HIT c
        \\
    , got);
}

test "scanBuffer: context wider than the file stays a single group" {
    const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .show_line_no = true, .before_context = 10, .after_context = 10 }, "a.txt", true);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\a.txt-1-l1
        \\a.txt-2-l2
        \\a.txt:3:HIT a
        \\a.txt-4-l4
        \\a.txt-5-l5
        \\a.txt-6-l6
        \\a.txt-7-l7
        \\a.txt:8:HIT b
        \\a.txt-9-l9
        \\a.txt:10:HIT c
        \\a.txt-11-l11
        \\
    , got);
}

test "scanBuffer: max-count stops matching but still drains after-context" {
    const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .show_line_no = true, .after_context = 2, .max_count = 1 }, "a.txt", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\3:HIT a
        \\4-l4
        \\5-l5
        \\
    , got);
}

test "scanBuffer: -C1 merges nearby groups and preserves an unterminated EOF line" {
    const data = "pre0\nHIT a\nmid2\nHIT b\nHIT c\nmid5\nskip6\nskip7\nHIT d\nskip9\nskip10\nskip11\nHIT eof";
    const got = try runWithConfig(data, "HIT", .lines, .{ .show_line_no = true, .before_context = 1, .after_context = 1 }, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\1-pre0
        \\2:HIT a
        \\3-mid2
        \\4:HIT b
        \\5:HIT c
        \\6-mid5
        \\--
        \\8-skip7
        \\9:HIT d
        \\10-skip9
        \\--
        \\12-skip11
        \\13:HIT eof
        \\
    , got);
}

test "scanBuffer: -v -m2 -C1 merges context and drains through EOF" {
    const data = "HIT0\none\nHIT2\ntwo\nthree\nHIT5\nfour";
    const got = try runWithConfig(data, "HIT", .lines, .{ .invert = true, .max_count = 2, .show_line_no = true, .before_context = 1, .after_context = 1 }, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\1-HIT0
        \\2:one
        \\3-HIT2
        \\4:two
        \\5-three
        \\
    , got);
}

test "scanBuffer: --no-line-number keeps the context separator" {
    const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .before_context = 1, .after_context = 1, .show_line_no = false }, "a.txt", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\l2
        \\HIT a
        \\l4
        \\--
        \\l7
        \\HIT b
        \\l9
        \\HIT c
        \\l11
        \\
    , got);
    // With file names the path separator still marks match vs context.
    const named = try runWithConfig(ctx_data, "HIT", .lines, .{ .before_context = 1, .show_line_no = false }, "a.txt", true);
    defer std.testing.allocator.free(named);
    try std.testing.expectEqualStrings(
        \\a.txt-l2
        \\a.txt:HIT a
        \\--
        \\a.txt-l7
        \\a.txt:HIT b
        \\a.txt-l9
        \\a.txt:HIT c
        \\
    , named);
}

test "scanBuffer: context is still counted, not emitted, in -c mode" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const searcher = Searcher.init("HIT", .auto);
    const br = try scanBuffer(std.testing.allocator, ctx_data, &searcher, "a.txt", true, .count, .{ .before_context = 2, .after_context = 2 }, &out);
    try std.testing.expectEqualStrings("", out.items);
    try std.testing.expectEqual(@as(usize, 3), br.lines);
}

test "scanBuffer: invert without context prints no group separators" {
    // Regression: the ordered path used by -v once leaked the `--` group
    // separator even with -A/-B/-C disabled (oracle case "invert-match -v").
    const data = "one\ntwo\nthree\nfour\nfive\nsix\n";
    const got = try runWithConfig(data, "zzz", .lines, .{ .invert = true, .show_line_no = true }, "f", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("1:one\n2:two\n3:three\n4:four\n5:five\n6:six\n", got);
    const inc = try runWithConfig(data, "e", .lines, .{ .invert = true, .show_line_no = true }, "f", false);
    defer std.testing.allocator.free(inc);
    try std.testing.expectEqualStrings("2:two\n4:four\n6:six\n", inc);
    // same, with after-context: matches become context of an inverted match
    const with_ctx = try runWithConfig(data, "e", .lines, .{ .show_line_no = true, .invert = true, .after_context = 1 }, "f", false);
    defer std.testing.allocator.free(with_ctx);
    try std.testing.expectEqualStrings("2:two\n3-three\n4:four\n5-five\n6:six\n", with_ctx);
}

test "scanBuffer: -A1 -B1 still honours invert (-v)" {
    const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .show_line_no = true, .invert = true, .after_context = 1 }, "a.txt", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(
        \\1:l1
        \\2:l2
        \\3-HIT a
        \\4:l4
        \\5:l5
        \\6:l6
        \\7:l7
        \\8-HIT b
        \\9:l9
        \\10-HIT c
        \\11:l11
        \\
    , got);
}

test "scanBuffer: -Z prints a NUL after the file name" {
    {
        const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .show_line_no = true, .null_filename = true }, "a.txt", true);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("a.txt\x003:HIT a\na.txt\x008:HIT b\na.txt\x0010:HIT c\n", got);
    }
    {
        const got = try runWithConfig(ctx_data, "HIT", .lines, .{ .show_line_no = true, .null_filename = true, .after_context = 1 }, "a.txt", true);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("a.txt\x003:HIT a\na.txt\x004-l4\n--\na.txt\x008:HIT b\na.txt\x009-l9\na.txt\x0010:HIT c\na.txt\x0011-l11\n", got);
    }
    {
        const got = try runWithConfig(ctx_data, "HIT", .count, .{ .show_line_no = true, .null_filename = true }, "a.txt", true);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("", got);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        const searcher = Searcher.init("HIT", .auto);
        const br = try scanBuffer(std.testing.allocator, ctx_data, &searcher, "a.txt", true, .count, .{ .null_filename = true }, &out);
        _ = emitOncePerFile(&out, std.testing.allocator, "a.txt", true, .count, .{ .matched = br.matched, .lines = br.lines }, true, false, false);
        try std.testing.expectEqualStrings("a.txt\x003\n", out.items);
    }
    {
        const got = try runWithConfig(ctx_data, "HIT", .files, .{ .null_filename = true }, "a.txt", true);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("", got);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        const searcher = Searcher.init("HIT", .auto);
        const br = try scanBuffer(std.testing.allocator, ctx_data, &searcher, "a.txt", true, .files, .{ .null_filename = true }, &out);
        _ = emitOncePerFile(&out, std.testing.allocator, "a.txt", true, .files, .{ .matched = br.matched, .lines = br.lines }, true, false, false);
        try std.testing.expectEqualStrings("a.txt\x00", out.items);
    }
}

test "scanBuffer: --count-matches counts MATCHES, not lines" {
    // The fast path (no context, no spans) reports one line per match, so
    // the count of matches has to be counted inside the line: it used to
    // print 0 for every file.
    const data = "aa aa\naa\n";
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        const searcher = Searcher.init("aa", .auto);
        const br = try scanBuffer(std.testing.allocator, data, &searcher, "f.txt", true, .count_matches, .{}, &out);
        try std.testing.expectEqual(@as(usize, 3), br.matches);
        try std.testing.expectEqual(@as(usize, 2), br.lines);
        _ = emitOncePerFile(&out, std.testing.allocator, "f.txt", true, .count_matches, .{ .matched = br.matched, .lines = br.lines, .matches = br.matches }, false, false, false);
        try std.testing.expectEqualStrings("f.txt:3\n", out.items);
    }
    // With `-o` the path is the line-by-line one; the count must agree.
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        const searcher = Searcher.init("aa", .auto);
        const br = try scanBuffer(std.testing.allocator, data, &searcher, "f.txt", true, .count_matches, .{ .only_matching = true }, &out);
        try std.testing.expectEqual(@as(usize, 3), br.matches);
    }
}

test "scanBuffer: span modes reuse adversarial regex boundaries" {
    // `a.*z` remains live through the whole record while `a` accepts at each
    // byte. All span-producing modes must preserve those four matches without
    // replaying the remaining suffix for every occurrence.
    const searcher = try search.build(std.heap.page_allocator, &.{"a.*z|a"}, .{});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);

    _ = try scanBuffer(std.testing.allocator, "aaaa\n", &searcher, "f", false, .lines, .{ .only_matching = true }, &out);
    try std.testing.expectEqualStrings("a\na\na\na\n", out.items);

    out.clearRetainingCapacity();
    const counted = try scanBuffer(std.testing.allocator, "aaaa\n", &searcher, "f", false, .count_matches, .{}, &out);
    try std.testing.expectEqual(@as(usize, 4), counted.matches);

    out.clearRetainingCapacity();
    _ = try scanBuffer(std.testing.allocator, "aaaa\n", &searcher, "f", false, .lines, .{ .replace = "X" }, &out);
    try std.testing.expectEqualStrings("XXXX\n", out.items);
}

test "scanBuffer -w on the regex path: spans hold the word, not its separators" {
    // `-w` used to compile to `(^|\W)P($|\W)`, so every span-producing mode
    // got the separators: `-o` printed "foo " and ",foo", `-b` was off by
    // one, --replace ate the spaces ("XfooXbar"). grep/rg: "foo" x3.
    const pa = std.heap.page_allocator;
    const data = "foo foo,foo bar\n";
    for ([_]search.BuildOptions{ .{ .word = true }, .{ .word = true, .fixed = true } }) |bo| {
        // -F with several patterns goes to the regex path too.
        const pats: []const []const u8 = if (bo.fixed) &.{ "foo", "zzz" } else &.{"fo+"};
        const searcher = try search.build(pa, pats, bo);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);

        _ = try scanBuffer(std.testing.allocator, data, &searcher, "f", false, .lines, .{ .only_matching = true, .byte_offset = true }, &out);
        try std.testing.expectEqualStrings("0:foo\n4:foo\n8:foo\n", out.items);

        out.clearRetainingCapacity();
        _ = try scanBuffer(std.testing.allocator, data, &searcher, "f", false, .lines, .{ .replace = "X" }, &out);
        try std.testing.expectEqualStrings("X X,X bar\n", out.items);

        out.clearRetainingCapacity();
        const counted = try scanBuffer(std.testing.allocator, data, &searcher, "f", false, .count_matches, .{}, &out);
        try std.testing.expectEqual(@as(usize, 3), counted.matches);
    }
    // GNU grep retries later starts: only the last "foo" is a whole word.
    const searcher = try search.build(pa, &.{"fo+"}, .{ .word = true });
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    _ = try scanBuffer(std.testing.allocator, "foofoo foo\nfoofoo\n", &searcher, "f", false, .lines, .{ .only_matching = true, .byte_offset = true }, &out);
    try std.testing.expectEqualStrings("7:foo\n", out.items);
}

test "scanBuffer: -z makes NUL the RECORD separator, not the field separator" {
    // GNU grep -z prints `1:record<NUL>`, the ':' stays a colon.
    out_sep = 0;
    defer out_sep = '\n';
    const got = try runWithConfig("needle\x00other needle\x00", "needle", .lines, .{ .null_data = true, .show_line_no = true }, "f.txt", false);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("1:needle\x002:other needle\x00", got);
}

test "scanBuffer: --crlf counts CRLF lines once and keeps the CR in the output" {
    // The CR is not part of the line for MATCHING, but it is part of the
    // bytes of the file, so it goes back out (rg and grep do the same).
    // The line numbers used to be 1, 3, 5... because every CRLF was counted
    // twice.
    const data = "needle one\r\nneedle two\r\nplain\r\n";
    {
        const got = try runWithConfig(data, "needle", .lines, .{ .crlf = true, .show_line_no = true }, "f.txt", false);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("1:needle one\r\n2:needle two\r\n", got);
    }
    // Without --crlf the CR is part of the line, so `$` does not match
    // before it. With --crlf it does: the CR is the terminator, not content.
    // The `crlf` flag of the searcher is what makes `$` accept before the CR
    // (the CLI wires it in `search.build`).
    // `search.build` hands the compiled `Program` to the caller that passed the
    // allocator and no owner frees it (the CLI keeps it alive for the whole
    // run). An arena per case keeps `std.testing.allocator` leak-free without
    // pretending the engine has a deinit it does not have.
    {
        var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_inst.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        const searcher = try search.build(arena_inst.allocator(), &.{"needle one$"}, .{ .crlf = false });
        _ = try scanBuffer(std.testing.allocator, data, &searcher, "f.txt", false, .lines, .{}, &out);
        try std.testing.expectEqualStrings("", out.items);
    }
    {
        var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_inst.deinit();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        const searcher = try search.build(arena_inst.allocator(), &.{"needle one$"}, .{ .crlf = true });
        _ = try scanBuffer(std.testing.allocator, data, &searcher, "f.txt", false, .lines, .{ .crlf = true, .show_line_no = true }, &out);
        try std.testing.expectEqualStrings("1:needle one\r\n", out.items);
    }
}

test "scanBuffer: --replace substitutes inside the line, the rest of it survives" {
    // rg: `needle here` becomes `X here`. It used to print only `X`, which
    // also made `--passthru --replace` incoherent.
    {
        const got = try runWithConfig("needle here\nsecond needle\n", "needle", .lines, .{ .replace = "X", .show_line_no = true }, "f.txt", false);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("1:X here\n2:second X\n", got);
    }
    // With `-o` the record is just the replacement.
    {
        const got = try runWithConfig("needle here\nsecond needle\n", "needle", .lines, .{ .replace = "X", .only_matching = true, .show_line_no = true }, "f.txt", false);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("1:X\n2:X\n", got);
    }
    // Every match of the line is substituted, not only the first.
    {
        const got = try runWithConfig("aa aa\n", "aa", .lines, .{ .replace = "X", .show_line_no = true }, "f.txt", false);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings("1:X X\n", got);
    }
}

test "insertProvenance: un evento antes de los del fichero, sha256 de los bytes buscados" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, "PREVIO\n");
    const start = out.items.len;
    try out.appendSlice(gpa, "{\"schema\":\"zgrep/1\",\"type\":\"match\"}\n");
    try insertProvenance(&out, gpa, "f.txt", start, "abc", .file, 42);
    // sha256("abc"), el vector de prueba de FIPS 180-2.
    try std.testing.expectEqualStrings(
        \\PREVIO
        \\{"schema":"zgrep/1","type":"provenance","path":"f.txt","sha256":"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","size":3,"mtime_ns":42,"source":"file"}
        \\{"schema":"zgrep/1","type":"match"}
        \\
    , out.items);
}

test "finishFile: sin salida del fichero no hay provenance (no se hashea)" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const cfg: ScanConfig = .{ .json = true, .provenance = true };
    try std.testing.expect(finishFile(&out, gpa, "f.txt", false, .lines, .{}, cfg, 0, "abc", .file, .none) == null);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    // -c emite siempre su evento de recuento, asi que si lleva provenance
    try std.testing.expect(finishFile(&out, gpa, "f.txt", false, .count, .{}, cfg, 0, "abc", .file, .none) == null);
    try std.testing.expect(std.mem.startsWith(u8, out.items, "{\"schema\":\"zgrep/1\",\"type\":\"provenance\""));
}

fn runBytes(data: []const u8, needle: []const u8, mode: Mode, allow_binary: bool, config: ScanConfig, out: *std.ArrayList(u8)) !TextScan {
    const searcher = Searcher.init(needle, .auto);
    return searchBytes(std.testing.allocator, data, &searcher, "f", false, mode, allow_binary, config, out);
}

fn referenceCountByRecord(data: []const u8, searcher: *const Searcher, config: ScanConfig) usize {
    const sep = recordSep(config);
    var count: usize = 0;
    var start: usize = 0;
    while (start < data.len) {
        const end = std.mem.findScalarPos(u8, data, start, sep) orelse data.len;
        var selected = searcher.find(data[start..end], 0) != null;
        if (config.invert) selected = !selected;
        if (selected) {
            count += 1;
            if (config.max_count) |mc| if (count >= mc) break;
        }
        if (end == data.len) break;
        start = end + 1;
    }
    return count;
}

fn expectCountMatchesRecordReference(data: []const u8, searcher: *const Searcher, config: ScanConfig) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    const result = try scanBuffer(std.testing.allocator, data, searcher, "f", false, .count, config, &out);
    const expected = referenceCountByRecord(data, searcher, config);
    try std.testing.expectEqual(expected, result.lines);
    try std.testing.expectEqual(expected != 0, result.matched);
}

test "scanBufferCount agrees with a per-record reference at prefix and mode boundaries" {
    const literal = Searcher.init("needle", .auto);

    // The reusable prefix includes every byte through the first literal hit.
    // Exercise the 31/32 byte limit and the first byte beyond it, while
    // changing headers both before and after matching records.
    inline for (.{ 31, 32, 33 }) |prefix_len| {
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(std.testing.allocator);
        const header_len = prefix_len - "needle".len;
        for (0..header_len) |_| try data.append(std.testing.allocator, 'H');
        try data.appendSlice(std.testing.allocator, "needle first\n");
        for (0..header_len) |_| try data.append(std.testing.allocator, 'H');
        try data.appendSlice(std.testing.allocator, "needle tail needle\n");
        try data.append(std.testing.allocator, 'J');
        for (1..header_len) |_| try data.append(std.testing.allocator, 'H');
        try data.appendSlice(std.testing.allocator, "needle changed header\n");
        try data.append(std.testing.allocator, 'J');
        for (1..header_len) |_| try data.append(std.testing.allocator, 'H');
        try data.appendSlice(std.testing.allocator, "needle final");
        try std.testing.expectEqual(@as(usize, 4), referenceCountByRecord(data.items, &literal, .{}));
        try expectCountMatchesRecordReference(data.items, &literal, .{});
    }

    // -m caps matching records; -w and -x use their own match semantics.
    try expectCountMatchesRecordReference("miss\nneedle one\nneedle two\nneedle three", &literal, .{ .max_count = 2 });
    try expectCountMatchesRecordReference("needle\r\nmiss\r\nneedle", &literal, .{ .crlf = true });
    var word = literal;
    word.word = true;
    try expectCountMatchesRecordReference("needle\nxneedle\nneedle_x\n!needle!\n", &word, .{});

    const whole_line = try search.build(std.heap.page_allocator, &.{"needle"}, .{ .fixed = true, .line = true });
    try expectCountMatchesRecordReference("needle\nxneedle\nneedle \nneedle", &whole_line, .{});

    // -a treats NUL as ordinary data, -z makes it the record separator, and
    // inversion selects the records that do not contain the literal.
    {
        const data = "before\x00needle\nneedle\n";
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        const text = try runBytes(data, "needle", .count, true, .{}, &out);
        try std.testing.expect(!text.binary);
        try std.testing.expectEqual(referenceCountByRecord(data, &literal, .{}), text.br.lines);
    }
    const null_data = try search.build(std.heap.page_allocator, &.{"needle"}, .{ .fixed = true, .null_data = true });
    try expectCountMatchesRecordReference("needle\ninside\x00other needle\x00none", &null_data, .{ .null_data = true });
    try expectCountMatchesRecordReference("needle\nnone\nneedle too\nother", &literal, .{ .invert = true });
}

test "scanBufferCount checks late NUL after reusing a repeated prefix" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const data = ("x" ** binary_probe_bytes) ++ "\nneedle seed\nhdr=needle first\nhdr=needle\x00hidden\nhdr=needle after";
    const result = try runBytes(data, "needle", .count, false, .{}, &out);
    const nul = std.mem.findScalar(u8, data, 0).?;
    const cut = (std.mem.findScalarLast(u8, data[0..nul], '\n') orelse unreachable) + 1;
    try std.testing.expectEqual(@as(usize, 2), result.br.lines);
    try std.testing.expectEqual(@as(?usize, cut), result.br.nul_cut);
    try std.testing.expectEqual(cut, result.searched);

    // -a keeps both the matching record containing NUL and later records.
    const allowed = try runBytes(data, "needle", .count, true, .{}, &out);
    try std.testing.expectEqual(@as(usize, 4), allowed.br.lines);
    try std.testing.expectEqual(data.len, allowed.searched);
}

test "searchBytes: repeated prefixes still respect record limits, word boundaries and late NULs" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const records = "event one\nevent two event\nother event\n\nevent\neventual\nev";
    const counted = try runBytes(records, "event", .count, true, .{}, &out);
    try std.testing.expectEqual(5, counted.br.lines);
    const limited = try runBytes(records, "event", .count, true, .{ .max_count = 2 }, &out);
    try std.testing.expectEqual(2, limited.br.lines);
    var word = Searcher.init("event", .auto);
    word.word = true;
    const words = try searchBytes(gpa, records, &word, "f", false, .count, true, .{}, &out);
    try std.testing.expectEqual(4, words.br.lines);

    const before = ("x" ** binary_probe_bytes) ++ "\nevent one\nevent two\n";
    inline for (.{ "event\x00", "eve\x00nt", "other\x00event" }) |last| {
        const data = before ++ last ++ "\nevent";
        const cut = try runBytes(data, "event", .count, false, .{}, &out);
        try std.testing.expectEqual(2, cut.br.lines);
        try std.testing.expectEqual(before.len, cut.searched);
    }
}

test "searchBytes: a repeated literal offset must also match the preceding bytes" {
    const gpa = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    // A hit at the previous offset can hide an earlier, separate record.
    const prefix = "header=hit\nheader=hit\n";
    const changed = try runBytes(prefix ++ "hit\n...hit\nheader=hit", "hit", .count, true, .{}, &out);
    try std.testing.expectEqual(5, changed.br.lines);

    // The same offset can also land beyond the binary cutoff.
    const before = ("x" ** binary_probe_bytes) ++ "\n" ++ prefix;
    const cut = try runBytes(before ++ "head\x00r=hit\nheader=hit", "hit", .count, false, .{}, &out);
    try std.testing.expectEqual(2, cut.br.lines);
    try std.testing.expectEqual(before.len, cut.searched);
}

test "searchBytes: -Fic counts long ASCII and Unicode equivalents before a late NUL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pattern = "kilo-status-123456";
    const matcher = try search.build(a, &.{pattern}, .{ .fixed = true, .icase = true });
    // Put the Kelvin sign across a SIMD block boundary. Both paths must
    // count records, even when a record contains two matches.
    for ([_][]const u8{ "KILO-STATUS-123456", "KILO-ſTATUS-123456" }) |text| {
        var input: std.ArrayList(u8) = .empty;
        try input.appendNTimes(a, 'x', 31);
        try input.appendSlice(a, text);
        try input.appendSlice(a, " " ++ pattern ++ "\r\n");
        try input.appendNTimes(a, 'x', binary_probe_bytes);
        try input.appendSlice(a, text);
        try input.append(a, '\n');
        const cut = input.items.len;
        try input.appendSlice(a, pattern ++ "\x00\n" ++ pattern);
        var out: std.ArrayList(u8) = .empty;
        const result = try searchBytes(a, input.items, &matcher, "f", false, .count, false, .{ .crlf = true }, &out);
        try std.testing.expectEqual(2, result.br.lines);
        try std.testing.expectEqual(cut, result.searched);
        const limited = try searchBytes(a, input.items, &matcher, "f", false, .count, false, .{ .max_count = 1 }, &out);
        try std.testing.expectEqual(1, limited.br.lines);
        const all = try searchBytes(a, input.items, &matcher, "f", false, .count, true, .{}, &out);
        try std.testing.expectEqual(4, all.br.lines);
    }
}

test "searchBytes: the binary rule (NUL in the probe window, NUL later, -a, -z)" {
    const gpa = std.testing.allocator;
    var pad: std.ArrayList(u8) = .empty;
    defer pad.deinit(gpa);
    // A file whose first NUL is after the probe window:
    //   line 1 matches, then > 8 KiB of text, then a line with a NUL that
    //   also matches, then one more matching line.
    try pad.appendSlice(gpa, "needle one\n");
    try pad.appendNTimes(gpa, 'x', binary_probe_bytes + 100);
    try pad.appendSlice(gpa, "\nbin\x00needle\nneedle three\n");
    const late = pad.items;
    const cut = std.mem.findScalarLast(u8, late[0..std.mem.findScalar(u8, late, 0).?], '\n').? + 1;

    // NUL inside the probe window: binary, not searched.
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const ts = try runBytes("needle\x00\nneedle\n", "needle", .lines, false, .{}, &out);
        try std.testing.expect(ts.binary and !ts.br.matched);
        try std.testing.expectEqual(@as(usize, 0), out.items.len);
    }
    // Late NUL, lines: only the text before the NUL's line is printed.
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const ts = try runBytes(late, "needle", .lines, false, .{}, &out);
        try std.testing.expectEqualStrings("needle one\n", out.items);
        try std.testing.expectEqual(@as(usize, 1), ts.br.lines);
        try std.testing.expectEqual(cut, ts.searched);
    }
    // -c counts the same lines.
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const ts = try runBytes(late, "needle", .count, false, .{}, &out);
        try std.testing.expectEqual(@as(usize, 1), ts.br.lines);
        try std.testing.expectEqual(cut, ts.searched);
    }
    // -l: a match before the NUL lists the file; a match only after it does not.
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try std.testing.expect((try runBytes(late, "needle", .files, false, .{}, &out)).br.matched);
        try std.testing.expect(!(try runBytes(late, "three", .files, false, .{}, &out)).br.matched);
        try std.testing.expect(!(try runBytes(late, "three", .quiet, false, .{}, &out)).br.matched);
        // -L lists it then (no match in the text part).
        try std.testing.expect(!(try runBytes(late, "three", .files_without_match, false, .{}, &out)).br.matched);
        // The slow path (--json) agrees with the fast one.
        try std.testing.expect(!(try runBytes(late, "three", .files, false, .{ .json = true }, &out)).br.matched);
    }
    // -a: everything is text.
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const ts = try runBytes(late, "needle", .count, true, .{}, &out);
        try std.testing.expectEqual(@as(usize, 3), ts.br.lines);
        try std.testing.expectEqual(late.len, ts.searched);
    }
    // --null-data: NUL is the separator, never "binary".
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const ts = try runBytes("needle\x00other\x00needle\x00", "needle", .count, false, .{ .null_data = true }, &out);
        try std.testing.expect(!ts.binary);
        try std.testing.expectEqual(@as(usize, 2), ts.br.lines);
    }
    // A signature is enough even without a NUL (a PDF header is ASCII).
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const ts = try runBytes("%PDF-1.5\nneedle in a pdf\n", "needle", .lines, false, .{}, &out);
        try std.testing.expect(ts.binary and out.items.len == 0);
        // -a still searches it; text that merely mentions a format does not trip it.
        try std.testing.expect((try runBytes("%PDF-1.5\nneedle\n", "needle", .count, true, .{}, &out)).br.matched);
        try std.testing.expect(!(try runBytes("PDF-1.5 needle\n", "needle", .count, false, .{}, &out)).binary);
        try std.testing.expect(!(try runBytes("MZ needle\n", "needle", .count, false, .{}, &out)).binary);
    }
    // --count-matches survives (two paths used to drop it).
    {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const ts = try runBytes("needle needle\n", "needle", .count_matches, false, .{}, &out);
        try std.testing.expectEqual(@as(usize, 2), ts.br.matches);
    }
}

test "scanBuffer: a pattern that matches the empty string selects empty lines (grep, rg)" {
    // Found by scripts/diff_fuzz.zig: `x*`, `^`, `(a|)` skipped empty lines.
    for ([_][]const u8{ "x*", "^", "(a|)", "a?", "^b*", "c*$", "c?$" }) |pat| {
        var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_inst.deinit();
        const a = arena_inst.allocator();
        const s = try @import("search.zig").build(a, &.{pat}, .{});
        var out: std.ArrayList(u8) = .empty;
        const br = try scanBuffer(a, "a\n\nb\n", &s, "f", false, .count, .{}, &out);
        try std.testing.expectEqual(@as(usize, 3), br.lines);
        const bj = try scanBuffer(a, "\n", &s, "f", false, .count, .{ .json = true }, &out);
        try std.testing.expectEqual(@as(usize, 1), bj.lines);
    }
}

test "scanBuffer -o: leftmost-longest even when a nullable alternative matches first" {
    // Found by scripts/diff_fuzz.zig: the empty `x*` at 0 hid `.$` = "C".
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    const s = try @import("search.zig").build(a, &.{ ".$", "x*" }, .{});
    var out: std.ArrayList(u8) = .empty;
    _ = try scanBuffer(a, "C\n", &s, "f", false, .lines, .{ .only_matching = true }, &out);
    try std.testing.expectEqualStrings("C\n", out.items);
}

test "scanBuffer -w with an empty pattern: only lines with an empty word match" {
    // Found by scripts/diff_fuzz.zig: `-w ''` selected every line.
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    for ([_]bool{ true, false }) |fixed| {
        const s = try @import("search.zig").build(a, &.{""}, .{ .word = true, .fixed = fixed });
        var out: std.ArrayList(u8) = .empty;
        // grep -wc '' : "b" no, "a b" no, "" yes, " " yes, "b " yes
        const br = try scanBuffer(a, "b\na b\n\n \nb \n", &s, "f", false, .lines, .{ .show_line_no = true }, &out);
        try std.testing.expectEqualStrings("3:\n4: \n5:b \n", out.items);
        try std.testing.expectEqual(@as(usize, 3), br.lines);
    }
}

test "-i regex prefilter keeps lines whose literal holds a 0x80-0x9E byte" {
    // Found by scripts/diff_fuzz.zig: `xa\x80.` -i lost "xa\x80x".
    var arena_inst = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_inst.deinit();
    const a = arena_inst.allocator();
    for ([_][]const u8{ "xa\x80.", "\tA\x80(x|y)", "ab\x9e." }) |pat| {
        const s = try @import("search.zig").build(a, &.{pat}, .{ .icase = true });
        var out: std.ArrayList(u8) = .empty;
        const hay = if (std.mem.indexOfScalar(u8, pat, 0x9e) != null) "ab\x9ex\n" else if (pat[0] == '\t') "\ta\x80x\n" else "xa\x80x\n";
        const br = try scanBuffer(a, hay, &s, "f", false, .count, .{}, &out);
        try std.testing.expectEqual(@as(usize, 1), br.lines);
    }
}

/// Test helper: `data` searched by `scanStreamed` (tiny windows, so records
/// straddle windows and one outgrows the window) and by `searchBytes` over
/// the whole buffer must print and count exactly the same.
fn expectStreamedMatchesWhole(data: []const u8, needle: []const u8, mode: Mode, config: ScanConfig) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "big.txt", .data = data });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, ".zig-cache/tmp/{s}/big.txt", .{tmp.sub_path[0..]});
    const rc = linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: i32 = @intCast(@as(isize, @bitCast(rc)));
    defer _ = linux.close(fd);

    const searcher = Searcher.init(needle, .auto);
    var whole: std.ArrayList(u8) = .empty;
    defer whole.deinit(gpa);
    const ts = try searchBytes(gpa, data, &searcher, "f", true, mode, false, config, &whole);

    var streamed: std.ArrayList(u8) = .empty;
    defer streamed.deinit(gpa);
    var res: FileScan = .{};
    scanStreamed(gpa, fd, &searcher, "f", true, mode, false, config, &streamed, &res, 64, 16);
    try std.testing.expect(res.err == null);
    try std.testing.expectEqualStrings(whole.items, streamed.items);
    try std.testing.expectEqual(ts.br.matched, res.matched);
    if (mode != .files and mode != .files_without_match and mode != .quiet) {
        try std.testing.expectEqual(ts.br.lines, res.lines);
        try std.testing.expectEqual(ts.br.matches, res.matches);
    }
}

test "scanStreamed: windowed search equals the whole-buffer search" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    var i: usize = 0;
    while (i < 300) : (i += 1) {
        var line_buf: [64]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "row {d} {s}\n", .{ i, if (i % 7 == 0) "hit hit" else "miss" });
        try data.appendSlice(gpa, line);
        // One record longer than the 64-byte window, with a match at its end.
        if (i == 150) {
            try data.appendNTimes(gpa, 'x', 300);
            try data.appendSlice(gpa, " hit\n");
        }
    }
    try data.appendSlice(gpa, "last line without newline hit");

    try expectStreamedMatchesWhole(data.items, "hit", .lines, .{});
    try expectStreamedMatchesWhole(data.items, "hit", .lines, .{ .show_line_no = true });
    try expectStreamedMatchesWhole(data.items, "hit", .lines, .{ .show_line_no = true, .invert = true });
    try expectStreamedMatchesWhole(data.items, "hit", .lines, .{ .show_line_no = true, .max_count = 5 });
    try expectStreamedMatchesWhole(data.items, "hit", .lines, .{ .show_line_no = true, .only_matching = true });
    try expectStreamedMatchesWhole(data.items, "hit", .count, .{});
    try expectStreamedMatchesWhole(data.items, "hit", .count, .{ .max_count = 7 });
    try expectStreamedMatchesWhole(data.items, "hit", .count_matches, .{});
    try expectStreamedMatchesWhole(data.items, "hit", .files, .{});
    try expectStreamedMatchesWhole(data.items, "nothing", .files_without_match, .{});
    try expectStreamedMatchesWhole(data.items, "nothing", .count, .{});

    // A NUL past the probe window ends the text at the start of its line,
    // exactly as in `searchBytes`.
    try data.appendNTimes(gpa, 'a', binary_probe_bytes);
    try data.appendSlice(gpa, "\nbefore hit\nbinary \x00 hit\nafter hit\n");
    try expectStreamedMatchesWhole(data.items, "hit", .lines, .{ .show_line_no = true });
    try expectStreamedMatchesWhole(data.items, "hit", .count, .{});
}

test "scanStreamed: a configuration that needs the whole file is an error, not a no-match" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const searcher = Searcher.init("x", .auto);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var res: FileScan = .{};
    scanStreamed(gpa, -1, &searcher, "f", false, .lines, false, .{ .after_context = 1 }, &out, &res, 64, 16);
    try std.testing.expectEqual(@as(?linux.E, .NOMEM), res.err);
}

test "scanFile: pseudo files of unknown size are read to EOF" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    // /proc/self/maps is a seq file: SEEK_END fails with EINVAL (it used to
    // be reported as the scan's error). /proc/self/status reports 0 bytes.
    // No scratch buffer, so the size path is the one exercised.
    for ([_][:0]const u8{ "/proc/self/maps", "/proc/self/status" }) |p| {
        const searcher = Searcher.init("-", .auto);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const res = scanFile(std.testing.io, gpa, &searcher, p, false, .count, false, .{}, &out, null, null);
        try std.testing.expect(res.err == null);
        try std.testing.expect(res.matched);
        try std.testing.expect(res.lines > 0);
    }
}

fn runMulti(data: []const u8, pattern: []const u8, mode: Mode, config: ScanConfig) !struct { out: []u8, res: BufferResult } {
    // `search.build` allocations live for the process (the CLI never frees
    // them); the page allocator keeps `std.testing.allocator` leak-free.
    const searcher = try search.build(std.heap.page_allocator, &.{pattern}, .{ .multiline = true });
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(std.testing.allocator);
    var cfg = config;
    cfg.multiline = true;
    const res = try scanBuffer(std.testing.allocator, data, &searcher, "f", false, mode, cfg, &out);
    return .{ .out = try out.toOwnedSlice(std.testing.allocator), .res = res };
}

test "scanBuffer -U: every match of the buffer is reported, not only the first" {
    // It used to call findSpan(data, 0) once per file: `-U -c 'foo\nbar'`
    // said 1 here (rg -U: 2) and `-U -o` printed only the first match.
    const gpa = std.testing.allocator;
    const data = "foo\nbar\nxx\nfoo\nbar\n";
    // A literal with a newline and a real regex take different searchers.
    for ([_][]const u8{ "foo\\nbar", "fo+\\nbar" }) |pat| {
        {
            const r = try runMulti(data, pat, .count, .{});
            defer gpa.free(r.out);
            try std.testing.expectEqual(@as(usize, 2), r.res.lines);
        }
        {
            const r = try runMulti(data, pat, .lines, .{ .show_line_no = true });
            defer gpa.free(r.out);
            try std.testing.expectEqualStrings("1:foo\n2:bar\n4:foo\n5:bar\n", r.out);
        }
        {
            // rg -U -o: one record per line piece; -b is the MATCH's offset.
            const r = try runMulti(data, pat, .lines, .{ .only_matching = true, .byte_offset = true, .show_line_no = true });
            defer gpa.free(r.out);
            try std.testing.expectEqualStrings("1:0:foo\n2:0:bar\n4:11:foo\n5:11:bar\n", r.out);
        }
        {
            const r = try runMulti(data, pat, .files, .{});
            defer gpa.free(r.out);
            try std.testing.expect(r.res.matched);
        }
        {
            // --json: one event per output line, with absolute bytes.
            const r = try runMulti(data, pat, .lines, .{ .json = true, .only_matching = true });
            defer gpa.free(r.out);
            try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, r.out, "\"type\":\"occurrence\""));
            try std.testing.expect(std.mem.find(u8, r.out, "\"line\":4,\"column\":1,\"byte_start\":11,\"byte_end\":14") != null);
        }
    }
    // Matches that share or touch lines: each line is printed once, and
    // -c / --count-matches count matches (rg -U: 3 and 3).
    const data2 = "foo\nbar foo\nbar\nzz foo\nbar\n";
    {
        const r = try runMulti(data2, "foo\\nbar", .lines, .{ .show_line_no = true });
        defer gpa.free(r.out);
        try std.testing.expectEqualStrings("1:foo\n2:bar foo\n3:bar\n4:zz foo\n5:bar\n", r.out);
    }
    {
        const r = try runMulti(data2, "foo\\nbar", .count_matches, .{});
        defer gpa.free(r.out);
        try std.testing.expectEqual(@as(usize, 3), r.res.matches);
    }
    {
        const r = try runMulti(data2, "foo\\nbar", .lines, .{ .only_matching = true, .show_line_no = true });
        defer gpa.free(r.out);
        try std.testing.expectEqualStrings("1:foo\n2:bar\n2:foo\n3:bar\n4:foo\n5:bar\n", r.out);
    }
}

test "scanBuffer -U: a pattern that cannot match a newline is searched by lines" {
    // rg's rule (and ours): `-U -c foo` counts LINES. As one record, every
    // match of the buffer would be counted.
    const gpa = std.testing.allocator;
    const r = try runMulti("foo foo\nx\nfoo\n", "fo+", .count, .{});
    defer gpa.free(r.out);
    try std.testing.expectEqual(@as(usize, 2), r.res.lines);
}

test "scanBuffer -U: a negated class crosses the newline (rg -U)" {
    // `[^x]` dropped '\n' even with -U, so `a[^x]b` never matched "a\nb":
    // `-U -c` said 0 here, rg -U says 1.
    const gpa = std.testing.allocator;
    const r = try runMulti("xa\nbx\n", "a[^x]b", .count, .{});
    defer gpa.free(r.out);
    try std.testing.expectEqual(@as(usize, 1), r.res.lines);
}

test "scanBuffer -z: a regex with a long required literal sees whole records" {
    // The literal prefilter split the haystack on '\n', which is not a
    // record boundary with -z: `foo.bar` missed the record "foo\nbar" and
    // `^bar` matched it mid-record (grep -z: 1 and 0).
    const data = "foo\nbar\x00foo\x00";
    inline for (.{ .{ "foo.bar", 1 }, .{ "^bar", 0 } }) |c| {
        const searcher = try search.build(std.heap.page_allocator, &.{c[0]}, .{ .null_data = true });
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        const res = try scanBuffer(std.testing.allocator, data, &searcher, "f", false, .count, .{ .null_data = true }, &out);
        try std.testing.expectEqual(@as(usize, c[1]), res.lines);
    }
}
