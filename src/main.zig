//! zgrep — a grep-compatible fixed-string search tool.
//!
//! Pipeline: parse CLI → classify operands → `getdents64` walk (single
//! threaded, grep's traversal order) → parallel scan with a bounded run-ahead
//! window → the main thread emits results **in file order** and frees them
//! immediately, so output is deterministic and memory stays bounded.
//!
//! Concurrency model (no mutexes, no condition variables):
//!   * `next`        — workers `fetchAdd` here to claim a file index.
//!   * `emit_cursor` — how far the main thread has written. A worker holding
//!     index `i` spins only while `i - emit_cursor >= window`; the worker
//!     holding `emit_cursor` itself always sees a distance of 0 and therefore
//!     can never be blocked, which is what makes the scheme deadlock-free.
//!   * `ready`       — release/acquire flag per file slot.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const platform = @import("platform.zig");
const search = @import("search.zig");
const walk = @import("walk.zig");
const scan = @import("scan.zig");
const kamikaze = @import("kamikaze.zig");
const filter = @import("filter.zig");
const nav = @import("nav.zig");
const types = @import("types.zig");
const vfs = @import("vfs.zig");
const io_engine = @import("io_engine.zig");
const clean = @import("clean.zig");
const setup = @import("setup.zig");
const batch = @import("batch.zig");
const out_json = @import("out_json.zig");

const have_pcre2 = @import("build_options").pcre2;
const PcreProgram = if (have_pcre2) @import("pcre2.zig").Program else void;
const Algo = search.Algo;
const Mode = scan.Mode;
const Allocator = std.mem.Allocator;

const version = "0.7.0";

/// Size budget for the zero-thread micro-tree fast path: a tree whose regular
/// files add up to less than this is scanned on the calling thread, with no
/// thread pool (same ignore rules as the swarm).
/// `--force-swarm` opts out and restores the concurrent swarm.
const micro_tree_max_bytes: usize = 2 * 1024 * 1024;

const usage =
    \\zgrep — grep-compatible search (literal + regex) with concurrent kamikaze swarm, written in Zig
    \\
    \\usage: zgrep [OPTIONS] PATTERN [PATH...]
    \\       zgrep [OPTIONS] [-e PATTERN...] [PATH...]
    \\       cat FILE | zgrep [OPTIONS] PATTERN
    \\
    \\options:
    \\  -F                fixed-string pattern(s); without it PATTERN is a regex
    \\  -E                extended regex (the default; kept for grep compat)
    \\  -P, --pcre2       PCRE2 UTF/UCP, lookaround and back-references
    \\                    (optional build: zig build -Dpcre2=true)
    \\  -G, --basic-regexp
    \\                    basic regex (grep's default). zgrep speaks ERE, so
    \\                    the pattern is TRANSLATED, not ignored
    \\  -e PATTERN        search for PATTERN; repeat for several (any may match)
    \\  -f, --file=FILE   read patterns from FILE (one per line, repeatable)
    \\  -x, --line-regexp match whole lines only
    \\  -i, --ignore-case ignore case (Unicode simple folding for literals)
    \\  -v, --invert-match
    \\                    select non-matching lines
    \\  -w, --word-regexp match whole words only
    \\  -r                recurse into directories (always on; kept for grep compat)
    \\  -n, --line-number
    \\                    prefix each match with its line number (OFF by
    \\                    default, like GNU grep and like rg when piped:
    \\                    the machine-readable case; 0.4.0 changes this from
    \\                    "always on", see GUIA §4l)
    \\      --no-line-number
    \\                    keep them off (accepted for compatibility)
    \\      --raw-output  emit path and match bytes verbatim on a TTY
    \\                    (pipes and files are always verbatim; JSON stays escaped)
    \\      --json         structured output (JSONL, one event per output
    \\                    record): match, context, passthru, occurrence, file
    \\                    or count, with path, line, column, byte_start,
    \\                    byte_end and text. Schema zgrep/1, additive only.
    \\      --json=compact
    \\                    the same information as --json in ~0.4x the
    \\                    tokens (schema zgrep/1c): a {"path"} header per
    \\                    file and one positional row per line,
    \\                    [t,line,col,byte_start,len,text]; see GUIA §4p
    \\      --spill[=DIR]  with a budget: what it omits is written, exactly as
    \\                    it would have been printed, to a 0600 JSONL file in
    \\                    DIR (default $XDG_CACHE_HOME/zgrep/spill); the
    \\                    summary carries its path, sha256, bytes and events
    \\      --provenance  with --json: before the events of each file with
    \\                    output, a provenance event with the sha256 and size
    \\                    of the bytes searched and the file's mtime_ns
    \\      --queries-file FILE|-
    \\                    run every JSONL query {"id","pattern","paths"?,
    \\                    "flags"?} in this one process (JSON, sorted); each
    \\                    event carries query_id, each query ends with a
    \\                    query_end event and the stream with a summary
    \\      --max-results N
    \\                    stop emitting results after N (match, occurrence,
    \\                    file, count) for the whole call; keeps counting
    \\                    what it omits. Needs --json or --queries-file
    \\      --max-output-tokens N
    \\                    same, for output size (tokens estimated per
    \\                    character class, calibrated against a real BPE so
    \\                    it does not underestimate); never cuts an event.
    \\                    The final summary says truncated, reason,
    \\                    returned, omitted, output_tokens_est
    \\      --max-columns N
    \\                    with --json: a line longer than N bytes is emitted
    \\                    as a window of at most N bytes around the match
    \\                    (the match is never cut, nor is a UTF-8 character),
    \\                    plus win_start and line_len, so the whole line is
    \\                    read back from the file; rows with no match are
    \\                    never cut. Measured: ~58 % fewer real tokens on a
    \\                    tree with long lines (evidence/agent-native/m9)
    \\  -c, --count       print only a count of matching lines per file
    \\  -l, --files-with-matches
    \\                    print only the names of files with matches
    \\  -L, --files-without-match
    \\                    print only the names of files without matches
    \\  -q, --quiet, --silent
    \\                    quiet: no output, exit status only
    \\  -m, --max-count=NUM
    \\                    stop after NUM matching lines per file
    \\  -A, --after-context=NUM
    \\                    print NUM lines of context after a match
    \\  -B, --before-context=NUM
    \\                    print NUM lines of context before a match
    \\  -C, --context=NUM print NUM lines of context around a match
    \\  -H                print the file name with each result
    \\  -h                do not print the file name with each result
    \\  -a, --text        treat binary files as text
    \\  -Z, -0, --null    print a NUL after each file name
    \\  -o, --only-matching
    \\                    print only the matched part of each line
    \\      --count-matches
    \\                    like --count, but counting matches instead of lines
    \\      --column     print the 1-based byte column of the first match (rg)
    \\      --color[=WHEN]
    \\                    highlight matches (always|never|auto; auto = never)
    \\      --replace=TEXT
    \\                    with -o semantics, print TEXT instead of each match (rg)
    \\      --passthru   also print the lines that do not match (with -r)
    \\      --exec, --execute, -X CMD
    \\                    run CMD for every file with a match; {} is the path.
    \\                    Without {} the path is appended (find -exec style)
    \\  -s, --no-messages suppress error messages about unreadable files
    \\  -j, --threads N   worker threads (default: number of CPUs)
    \\  -S, --smart-case  case-insensitive unless PATTERN has an uppercase
    \\  -t, --type NAME   restrict to a file type (py, zig, md, ...)
    \\      --type-not NAME
    \\                    skip a file type instead
    \\      --type-list    list every known type and exit
    \\      --max-depth=N  limit descent to N levels (0 skips directory operands)
    \\      --max-filesize=N[KMGT]
    \\                    skip files larger than N (rg)
    \\  -b, --byte-offset print byte offsets in the searched text (UTF-8 after UTF-16 decoding)
    \\      --crlf        treat CRLF as the line terminator, not just \n
    \\  -z, --null-data  NUL separates records instead of \n (grep -z)
    \\  -U, --multiline   a match may span newlines (rg)
    \\      --multiline-dotall
    \\                    with -U, `.` also crosses a newline
    \\      --stop-on-nonmatch
    \\                    stop once a non-matching line follows a matching one
    \\      --pre=CMD    search the stdout of CMD instead of the file (rg);
    \\                    {} in CMD is the file path
    \\      --encoding=ENC
    \\                    auto | none | utf-8 | utf-16 | utf-16le | utf-16be |
    \\                    latin1  (default auto: BOM sniff only)
    \\      --pre-glob=GLOB
    \\                    only apply --pre to files matching GLOB
    \\      --heading     print the file path above each file's matches (rg)
    \\      --no-heading  print it as a per-line prefix instead (default)
    \\  -p, --pretty       alias for --color=always --heading --line-number
    \\      --vimgrep     one line per match, with line and column (rg)
    \\      --cache       analyse the Zig caches on disk, show what is safe to
    \\                    delete and ASK before deleting anything
    \\      --dry-run     with --cache or --setup: only show, change nothing
    \\      --force       with --cache or --setup: no prompt (for scripts)
    \\      --setup       configure the AI coding agents on this machine
    \\                    (Claude Code, Codex, agy/Gemini, OpenISy, opencode)
    \\                    to search with this tool: shows the changes, asks
    \\                    [s/N], keeps a .bak-ziggrep of every file it edits
    \\      --setup=LIST  only these agents: claude,codex,agy,openisy,opencode
    \\      --undo        with --setup: remove exactly what --setup added
    \\      --cache-root=PATH
    \\                    root to scan for caches (repeatable; default $HOME/Development)
    \\      --cache-depth=N
    \\                    how deep below a root to look (default 2)
    \\      --cache-include-out
    \\                    also consider zig-out (DANGER: installs live there)
    \\      --cache-no-global
    \\                    do not include ~/.cache/zig
    \\      --binary-files=TYPE
    \\                    without-match (default: binaries are skipped silently)
    \\                    note   skipped, and each one reported with its format
    \\                           (stderr, or a `binary` event with --json)
    \\                    binary searched; a match is reported as "binary file
    \\                           matches (FORMAT)", never its content (grep)
    \\                    text   same as -a
    \\  -k, --kamikaze, --dataflow
    \\                    streaming dataflow with concurrent kamikaze swarm (default)
    \\      --sort, --deterministic
    \\                    emit results in deterministic order by path (disables streaming)
    \\  -N, --nav, --befunge SPEC
    \\                    Befunge 2D vector navigation (^, v, >, <, u, d, r, l)
    \\                    combos: v^ / du (ceiling maxdepth 1), ^v / ud (trampoline root skip)
    \\      --exclude-dir=DIR
    \\                    skip directory matching DIR (comma-separated or globs)
    \\      --exclude-ext=EXT
    \\                    skip file extensions (e.g. log,tmp,lock)
    \\      --include-ext=EXT
    \\                    only search file extensions (e.g. zig,rs,py)
    \\  -g, --glob=GLOB   include files, or use !GLOB to exclude files and
    \\                    directories. Last matching glob wins.
    \\      --exclude=GLOB
    \\                    skip files matching GLOB (e.g. *.min.js)
    \\      --exclude-from=FILE
    \\                    read more --exclude globs from FILE, one per line
    \\      --include=GLOB
    \\                    only search files matching GLOB. Last matching
    \\                    include/exclude wins (also --exclude-from). Syntax follows
    \\                    rg -g: * ? ** [abc] [!a-z] {a,b}; a glob with
    \\                    '/' matches the path relative to the search root
    \\                    (leading '/' anchors it), e.g. 'src/**/*.{ts,tsx}'
    \\      --no-ignore   do not read .dataignore / .gitignore or apply defaults
    \\      --no-default-ignore
    \\                    do not apply built-in default ignore lists
    \\      --no-hidden   skip hidden files and directories
    \\      --force-swarm
    \\                    always use the concurrent kamikaze swarm (never the
    \\                    zero-thread micro-tree fast path)
    \\      --algo MODE   auto | bmh | memchr   (default: auto)
    \\      --stats       print timing and throughput to stderr
    \\      --uring       use Linux io_uring asynchronous batched I/O engine
    \\                     (exact alias of --io-engine=uring)
    \\      --io-engine=  sync | uring | auto   (default: auto). auto makes the
    \\                     first read of each probed file a preadv2(RWF_NOWAIT)
    \\                     probe: if the page is in RAM its bytes are scanned
    \\                     directly; if the tree is cold it promotes to
    \\                     io_uring. sync is the old behaviour, byte for byte
    \\      --help        print this help
    \\  -V, --version     print the version
    \\
    \\regex dialect (same as rg): . [a-z] [^x] [[:alpha:]] \d \w \s * + ? {n,m} | ( ) ^ $
    \\word boundaries \b and \B are supported (zero-width assertions).
    \\back-references and lookaround require -P (optional PCRE2 backend).
    \\a plain string with no metacharacters takes the fast literal path.
    \\patterns containing a newline are rejected.
    \\when no PATH is given or when PATH is '-', standard input is read.
    \\
    \\exit status: 0 match found, 1 no match, 2 error
    \\
;

/// `--color` tri-state. `auto` is deliberately folded to `never`: deciding
/// it properly needs isatty(stdout), which is not worth the flag.
pub const ColorMode = enum { never, always, auto };

/// `--binary-files=TYPE` (grep, plus zgrep's `note`). Binary content is never
/// printed; `binary` (grep) reports a match as "binary file matches" without
/// content, `note` reports every skipped binary with its format. `binary`
/// used to be rejected because the engine could not search a binary without
/// printing it; since 2026-11-12 (`scan.BinaryReport`) it can.
pub const BinaryFiles = enum { text, without_match, note, binary };

pub const usage_error = error{Usage};

fn binaryReport(b: BinaryFiles) scan.BinaryReport {
    return switch (b) {
        .note => .note,
        .binary => .matches,
        .text, .without_match => .off,
    };
}

/// `binary_files=N binary_formats=pdf:1,nul:3` for `--stats`.
fn printBinaryStats() void {
    var total: usize = 0;
    for (&scan.binary_counts) |*c| total += c.load(.monotonic);
    std.debug.print("binary: binary_files={d} binary_formats=", .{total});
    var first = true;
    for (&scan.binary_counts, 0..) |*c, k| {
        const n = c.load(.monotonic);
        if (n == 0) continue;
        std.debug.print("{s}{s}:{d}", .{ if (first) "" else ",", scan.binaryKindName(k), n });
        first = false;
    }
    if (first) std.debug.print("-", .{});
    std.debug.print("\n", .{});
}

const GlobArg = union(enum) {
    include: []const u8,
    exclude: []const u8,
    exclude_from: []const u8,
    glob: []const u8,
};

pub const Options = struct {
    mode: Mode = .lines,
    /// `-q` / `--quiet` / `--silent`. Kept apart from `mode` because it must
    /// WIN over every mode that prints, whatever the order of the flags.
    quiet: bool = false,
    algo: Algo = .auto,
    threads: usize = 0, // 0 = auto (use the CPU count)
    show_path: ?bool = null,
    show_stats: bool = false,
    binary: bool = false,
    kamikaze: bool = true,
    sort: bool = false,
    use_uring: bool = false,
    /// `sync` | `uring` | `auto` (default `auto`). `--uring` sigue siendo un
    /// alias exacto de `uring`. `auto` arranca en el enjambre síncrono y
    /// promociona a io_uring si la sonda ve el árbol frío; `sync` reproduce
    /// el comportamiento anterior byte a byte.
    io_engine_mode: io_engine.Mode = .auto,
    invert_match: bool = false,
    max_count: ?usize = null,
    nav_plan: nav.NavPlan = .{},
    no_ignore: bool = false,
    no_default_ignore: bool = false,
    /// Always use the concurrent kamikaze swarm; never the zero-thread
    /// micro-tree fast path.
    force_swarm: bool = false,
    exclude_dirs: [64][]const u8 = undefined,
    exclude_dirs_count: usize = 0,
    exclude_exts: [64][]const u8 = undefined,
    exclude_exts_count: usize = 0,
    include_exts: [64][]const u8 = undefined,
    include_exts_count: usize = 0,
    // Keep argv order across include, exclude and file-sourced rules.
    globs: [136]GlobArg = undefined,
    glob_count: usize = 0,
    skip_hidden: bool = false,
    fixed: bool = false,
    ignore_case: bool = false,
    word: bool = false,
    /// `-x`: the pattern must match a whole line.
    line_regexp: bool = false,
    /// `-s` / `--no-messages`: do not report unreadable files.
    no_messages: bool = false,
    /// Line numbers are OFF by default (`-n`/`--line-number` turns them on), like
    /// GNU grep and like rg when the output is a pipe. `--column` implies them
    /// (rg), unless `--no-line-number` appears anywhere on the command line.
    show_line_no: bool = false,
    /// `--no-line-number` was given: it wins over the implicit `-n` of
    /// `--column`, in any order (rg semantics, measured).
    no_line_number_explicit: bool = false,
    /// `-Z` / `-0`: terminate file names with NUL instead of ':' / newline.
    null_filename: bool = false,
    /// `-A` / `-B` / `-C` line context.
    before_context: usize = 0,
    after_context: usize = 0,
    /// `-f FILE`: patterns come from files as well.
    pattern_files: [16][]const u8 = undefined,
    pattern_files_count: usize = 0,
    /// `-o`: one output line per (non-empty) match.
    only_matching: bool = false,
    /// `--column`: print the 1-based byte column of the first match (rg).
    column: bool = false,
    /// `--color=always|never|auto`. auto = never: there is no isatty check, so
    /// auto never colours, not even on a terminal (see ColorMode).
    color: ColorMode = .never,
    /// `--replace=TEXT` (rg): substitute every match with TEXT. The rest of
    /// the line survives (rg); with `-o` the record is just the replacement.
    replace: ?[]const u8 = null,
    /// `--passthru`: also print lines that do not match.
    passthru: bool = false,
    /// `--exec=CMD`: run CMD for every file with matches (find -exec style).
    /// Turns off the normal output; the command's streams are inherited.
    exec_cmd: ?[]const u8 = null,
    /// `--vimgrep`: one output line per match, with column (rg).
    vimgrep: bool = false,
    /// `-G`: the patterns are BRE, translated to ERE before compiling.
    basic_regexp: bool = false,
    pcre2: bool = false,
    /// `-S`: insensitive unless the pattern has an uppercase letter (rg).
    smart_case: bool = false,
    /// `-t TYPE` (include) / `--type-not TYPE` (exclude) counts.
    type_include: [8]types.Type = undefined,
    type_include_count: usize = 0,
    type_exclude: [8]types.Type = undefined,
    type_exclude_count: usize = 0,
    /// `--type-list`: print the type registry and exit.
    print_type_list: bool = false,
    /// `--binary-files=TYPE` (grep): text = -a, without-match = default.
    binary_files: BinaryFiles = .without_match,
    /// `--exclude-from=FILE` (grep): globs, one per line.
    exclude_from_count: usize = 0,
    /// `--max-depth=N` (rg; long only, `-d` is grep's --directories).
    max_depth: ?usize = null,
    /// `--max-filesize=N[KMGT]` (rg): 0 = unlimited.
    max_filesize: usize = 0,
    /// M3: `--queries-file FILE` runs every JSONL query in this one process.
    queries_file: ?[]const u8 = null,
    /// M8: `--spill[=DIR]`: what the budget omits goes to a JSONL file whose
    /// path, sha256, size and event count travel in the summary.
    spill: bool = false,
    spill_dir: ?[]const u8 = null,
    /// M5: `--json=compact` (schema zgrep/1c), same information, ~0.4x tokens.
    json_compact: bool = false,
    /// In a batch, the stream header is written once by the batch, not per query.
    suppress_stream_header: bool = false,
    /// M4: `--provenance` adds a `provenance` event (sha256, size, mtime) per
    /// file with output. JSON only.
    provenance: bool = false,
    /// M3: budget over the whole call, with explicit truncation (`summary`).
    max_results: ?usize = null,
    max_output_tokens: ?usize = null,
    /// M9: `--max-columns N` (JSON only): a row whose LINE is longer than N
    /// bytes emits a window of at most N bytes around the match instead of the
    /// whole line, plus where it starts and how long the line is (GUIA §4s).
    /// Null = off: byte for byte the pre-M9 output.
    max_columns: ?usize = null,
    /// `-b`: byte offset of the match within the file (grep semantics).
    byte_offset: bool = false,
    /// `--json`: structured JSONL output (schema zgrep/1) instead of text.
    json: bool = false,
    /// `--raw-output`: byte-preserving text and path diagnostics even on a TTY.
    /// Non-TTY pipes/files are always verbatim; interactive TTYs escape terminal
    /// control sequences unless this flag is set.
    raw_output: bool = false,
    /// `--cache`: analyse and clean the Zig build caches.
    cache: bool = false,
    /// `--cache` itself was typed (not implied by --dry-run / --force).
    cache_explicit: bool = false,
    /// `--setup`: configure the AI agents on this machine to use ziggrep.
    setup: bool = false,
    /// `--undo` (with --setup): remove what --setup added.
    setup_undo: bool = false,
    /// `--setup=claude,codex,...`: only these agents.
    setup_only: ?[]const u8 = null,
    cache_dry_run: bool = false,
    cache_force: bool = false,
    cache_include_out: bool = false,
    cache_include_global: bool = true,
    cache_depth: usize = 2,
    cache_roots: [16][]const u8 = undefined,
    cache_roots_count: usize = 0,
    /// `--crlf`: CRLF is the line terminator (rg); `--no-crlf` turns it off.
    crlf: bool = false,
    /// `--heading`: print the path as a header line above each file's matches.
    heading: bool = false,
    /// `--null-data` / `-z`: NUL is the record separator (grep -z). NOT rg's
    /// `-z`, which is --search-zip; grep semantics win.
    null_data: bool = false,
    /// `-U`: a match may span newlines (rg's --multiline).
    multiline: bool = false,
    /// `--multiline-dotall`: with -U, `.` also crosses a newline.
    multiline_dotall: bool = false,
    /// `--stop-on-nonmatch`: stop once a non-matching line follows a match.
    stop_on_nonmatch: bool = false,
    /// `--pre=CMD` (rg): search the stdout of CMD instead of the file. `{}`
    /// or no placeholder at all means the file path (rg requires `{}`).
    pre_cmd: ?[]const u8 = null,
    /// `--pre-glob=GLOB`: only apply --pre to the files that match GLOB.
    pre_glob: ?[]const u8 = null,
    /// `--encoding`: auto | none | utf-8 | utf-16 | utf-16le | utf-16be | latin1.
    encoding: []const u8 = "auto",
    patterns: [16][]const u8 = undefined,
    patterns_count: usize = 0,
    /// Set when `parseArgs` fails so the caller can print one clean message.
    /// `parseArgs` itself never writes to a stream, which keeps it testable.
    fail: ?Failure = null,
    /// `--help` / `--version` were requested. They are answers, not
    /// diagnostics, so the caller prints them on stdout and exits with 0.
    print_help: bool = false,
    print_version: bool = false,
};

pub const Failure = struct {
    what: []const u8,
    arg: []const u8,
};

pub const Parsed = struct {
    pattern: [:0]const u8,
    operands: []const [:0]const u8,
};

const Slot = struct {
    buf: std.ArrayList(u8) = .empty,
    done: bool = false,
    matched: bool = false,
    lines: usize = 0,
    bytes: usize = 0,
    err: ?linux.E = null,
    ready: std.atomic.Value(bool) = .init(false),
};

const Ctx = struct {
    io: std.Io,
    files: []const [:0]const u8,
    open_policies: []const vfs.OpenPolicy,
    slots: []Slot,
    searcher: *const search.Searcher,
    mode: Mode,
    show_path: bool,
    binary: bool,
    scan_config: scan.ScanConfig,
    gpa: Allocator,
    window: usize,
    next: std.atomic.Value(usize) = .init(0),
    emit_cursor: std.atomic.Value(usize) = .init(0),
    found: std.atomic.Value(bool) = .init(false),
    /// `--pre=CMD` (rg): search the command's stdout instead of the file.
    pre_cmd: []const u8 = "",
    /// `--pre-glob=GLOB`: only --pre the files matching GLOB.
    /// Null when the option was not given: then EVERY file goes through --pre.
    pre_glob: ?[]const u8 = null,
    /// arena for the argv of --pre/--exec.
    arena: Allocator = undefined,
    /// `--exec` runs with the quiet mode (no output) but must NOT stop the
    /// scan at the first match: every matching file has to be collected.
    exec_mode: bool = false,
};

const default_scratch_bytes = 256 * 1024; // 256 KB covers ~99.5% of files

fn scanOne(ctx: *Ctx, idx: usize, scratch: ?[]u8) void {
    const slot = &ctx.slots[idx];

    // `--pre`: rg searches the stdout of a command instead of the file (the
    // way you search inside archives). It is done here, on the ordered path,
    // because that is the one that knows which file it is about to scan.
    if (ctx.pre_cmd.len > 0 and preApplies(ctx.pre_glob, ctx.files[idx])) {
        if (runPre(ctx.gpa, ctx.io, ctx.arena, ctx.pre_cmd, ctx.files[idx])) |text| {
            defer ctx.gpa.free(text);
            const br = scan.scanBuffer(
                ctx.gpa,
                text,
                ctx.searcher,
                ctx.files[idx],
                ctx.show_path,
                ctx.mode,
                ctx.scan_config,
                &slot.buf,
            ) catch {
                slot.done = true;
                slot.err = .NOMEM;
                slot.ready.store(true, .release);
                return;
            };
            if (ctx.scan_config.json and (ctx.scan_config.provenance or out_json.compact) and slot.buf.items.len > 0) {
                // --pre: what was searched is the command's output, so that is
                // what the hash covers (source "pre"), not the file on disk.
                scan.insertFileHeader(&slot.buf, ctx.gpa, ctx.files[idx], 0, text, .pre, null, ctx.scan_config.provenance) catch {
                    slot.err = .NOMEM;
                };
            }
            slot.done = true;
            slot.matched = br.matched;
            slot.lines = br.lines;
            slot.bytes = text.len;
            slot.ready.store(true, .release);
            return;
        }
        // the command failed: skip the file, like rg
        slot.done = true;
        slot.ready.store(true, .release);
        return;
    }

    const res = scan.scanFileVerified(
        ctx.io,
        ctx.gpa,
        ctx.searcher,
        ctx.files[idx],
        ctx.open_policies[idx],
        ctx.show_path,
        ctx.mode,
        ctx.binary,
        ctx.scan_config,
        &slot.buf,
        scratch,
        null, // el camino ordenado no participa en la muestra del motor
    );
    slot.done = true;
    slot.matched = res.matched;
    slot.lines = res.lines;
    slot.bytes = res.bytes;
    slot.err = res.err;
    const is_hit = if (ctx.mode == .files_without_match) !res.matched else res.matched;
    if (is_hit) ctx.found.store(true, .release);
    slot.ready.store(true, .release);
}

fn worker(ctx: *Ctx) void {
    const scratch = ctx.gpa.alloc(u8, default_scratch_bytes) catch null;
    defer if (scratch) |s| ctx.gpa.free(s);

    while (true) {
        if (ctx.mode == .quiet and !ctx.exec_mode and ctx.found.load(.acquire)) return;
        const idx = ctx.next.fetchAdd(1, .monotonic);
        if (idx >= ctx.files.len) return;
        // Bounded run-ahead: keep at most `window` files' output alive.
        var spins: usize = 0;
        while (idx -| ctx.emit_cursor.load(.acquire) >= ctx.window) {
            spins += 1;
            if (spins >= 16) {
                sleepBrief(ctx.io);
                spins = 0;
            } else {
                std.Thread.yield() catch {};
            }
        }
        scanOne(ctx, idx, scratch);
    }
}

fn sleepBrief(io: std.Io) void {
    platform.sleepBrief(io);
}

const Out = struct {
    io: std.Io,
    buf: [1 << 16]u8 = undefined,
    len: usize = 0,
    err: ?linux.E = null,

    fn flush(self: *Out) void {
        if (self.err != null) {
            self.len = 0;
            return;
        }
        if (!platform.writeStdout(self.io, self.buf[0..self.len])) {
            self.err = .IO;
        }
        self.len = 0;
    }

    fn writeAll(self: *Out, bytes: []const u8) void {
        if (self.err != null) return;
        var b = bytes;
        while (b.len > 0) {
            const space = self.buf.len - self.len;
            if (space == 0) {
                self.flush();
                if (self.err != null) return;
                continue;
            }
            const n = @min(space, b.len);
            @memcpy(self.buf[self.len..][0..n], b[0..n]);
            self.len += n;
            b = b[n..];
        }
    }
};

fn nowMonotonicNs(io: std.Io) u64 {
    return platform.nowNs(io);
}

fn eName(err: linux.E) []const u8 {
    return @tagName(err);
}

/// Writes a path-bearing diagnostic through the same terminal-neutralization
/// boundary as text results. Error names are internal, printable constants.
fn writePathError(gpa: Allocator, path: []const u8, detail: []const u8, raw_output: bool) void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    line.appendSlice(gpa, "zgrep: ") catch {
        platform.writeStderrLine("zgrep: path diagnostic omitted (out of memory)\n");
        return;
    };
    platform.appendTerminalText(&line, gpa, path, raw_output) catch {
        platform.writeStderrLine("zgrep: path diagnostic omitted (out of memory)\n");
        return;
    };
    line.appendSlice(gpa, ": ") catch {
        platform.writeStderrLine("zgrep: path diagnostic omitted (out of memory)\n");
        return;
    };
    line.appendSlice(gpa, detail) catch {
        platform.writeStderrLine("zgrep: path diagnostic omitted (out of memory)\n");
        return;
    };
    line.append(gpa, '\n') catch {
        platform.writeStderrLine("zgrep: path diagnostic omitted (out of memory)\n");
        return;
    };
    platform.writeStderrLine(line.items);
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

/// Parses a line-count argument (`-A2`, `--context 3`, ...). A non-numeric
/// value is a usage error, not a silent zero.
fn parseContextArg(opts: *Options, value: []const u8, what: []const u8) usage_error!usize {
    return parseCount(value) orelse {
        opts.fail = .{ .what = what, .arg = value };
        return error.Usage;
    };
}

pub const max_exec_args = 64;

/// The argv of one `--exec` command. Returned BY VALUE: the array lives inside
/// this struct, so the caller owns a copy. Returning a slice to a local array
/// here is what a first version did, and it silently truncated the path
/// appended at the end (stack reuse) while the `{}`-substituted tokens, which
/// are heap-allocated by `concat`, still worked.
pub const ExecArgv = struct {
    items: [max_exec_args][]const u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const ExecArgv) []const []const u8 {
        return self.items[0..self.len];
    }
};

/// Splits an `--exec` template into argv:
///   * whitespace separates arguments (no quoting: use `sh -c '...'` for that)
///   * `{}` inside a non-program argument is replaced by the file path, which
///     is what makes `python3 main.py {}` work (find only allows `{}` alone)
///   * if no `{}` appears at all, the path is appended (find -exec style)
///   * a relative path beginning with `-` gets a native current-directory
///     prefix when it would begin an argument, so the child cannot parse the
///     file name as one of its options
/// The first token must explicitly name the program: a missing token or a `{}`
/// in that token would let the matched path become the executable.
fn commandTemplateHasProgram(template: []const u8) bool {
    var has_non_whitespace = false;
    for (template) |c| {
        if (!std.ascii.isWhitespace(c)) {
            has_non_whitespace = true;
            break;
        }
    }
    if (!has_non_whitespace) return false;

    var it = std.mem.tokenizeAny(u8, template, " \t");
    const program = it.next() orelse return false;
    return std.mem.indexOf(u8, program, "{}") == null;
}

pub fn expandExecArgv(gpa: Allocator, template: []const u8, path: []const u8) Allocator.Error!?ExecArgv {
    if (!commandTemplateHasProgram(template)) return null;
    var argv = ExecArgv{};
    var replaced = false;
    const operand_prefix: []const u8 = if (path.len > 0 and path[0] == '-')
        if (builtin.os.tag == .windows) ".\\" else "./"
    else
        "";
    var it = std.mem.tokenizeAny(u8, template, " \t");
    while (it.next()) |tok| {
        if (argv.len >= max_exec_args) break;
        if (std.mem.indexOf(u8, tok, "{}")) |at| {
            replaced = true;
            const replacement_prefix: []const u8 = if (at == 0) operand_prefix else "";
            argv.items[argv.len] = try std.mem.concat(gpa, u8, &.{
                tok[0..at],
                replacement_prefix,
                path,
                tok[at + 2 ..],
            });
        } else {
            argv.items[argv.len] = tok;
        }
        argv.len += 1;
    }
    if (!replaced and argv.len < max_exec_args) {
        argv.items[argv.len] = if (operand_prefix.len > 0)
            try std.mem.concat(gpa, u8, &.{ operand_prefix, path })
        else
            path;
        argv.len += 1;
    }
    return argv;
}

/// Runs one `--exec` command with all three streams inherited, so the child
/// behaves exactly as if the user had typed it. Returns the exit code, or
/// `null` when the process could not be spawned at all.
fn runExecCmd(io: std.Io, argv: []const []const u8) ?u8 {
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return null;
    const term = child.wait(io) catch return null;
    return switch (term) {
        .exited => |code| code,
        else => 128,
    };
}

/// Applies `--exec` to every file that matched. Sequential on purpose for v1:
/// the command is arbitrary user code (a Python interpreter, say) and running
/// N of them in parallel produces interleaved, useless output.
fn runExecAll(
    io: std.Io,
    gpa: Allocator,
    files: []const [:0]const u8,
    matched: []const bool,
    template: []const u8,
    no_messages: bool,
    raw_output: bool,
) bool {
    var ok = true;
    for (files, 0..) |path, idx| {
        if (idx >= matched.len or !matched[idx]) continue;
        // The argv is copied into a local buffer before the spawn: the struct
        // returned by `expandExecArgv` is 1 KB and ReleaseFast kept parts of it
        // in registers, which made the last argument (the appended path) read
        // as empty inside the child.
        var argv_buf: [max_exec_args][]const u8 = undefined;
        const argv_opt = expandExecArgv(gpa, template, path) catch {
            if (!no_messages) writePathError(gpa, path, eName(.NOMEM), raw_output);
            ok = false;
            continue;
        };
        const argv = argv_opt orelse {
            if (!no_messages) std.debug.print("zgrep: --exec must name a command before any path placeholder\n", .{});
            return false;
        };
        @memcpy(argv_buf[0..argv.len], argv.items[0..argv.len]);
        if (runExecCmd(io, argv_buf[0..argv.len])) |code| {
            if (code != 0) ok = false;
        } else {
            if (!no_messages) std.debug.print("zgrep: could not run: {s}\n", .{argv.items[0]});
            ok = false;
        }
    }
    return ok;
}

/// `-t py` / `--type-not py`: adds the registry's extensions to the include
/// or exclude lists. An unknown name is a usage error, like rg.
fn addType(opts: *Options, name: []const u8, include: bool) usage_error!void {
    const t = types.lookup(name) orelse {
        opts.fail = .{ .what = "unknown type name (see --type-list)", .arg = name };
        return error.Usage;
    };
    const list = if (include) &opts.type_include else &opts.type_exclude;
    const count = if (include) &opts.type_include_count else &opts.type_exclude_count;
    if (count.* >= list.len) {
        opts.fail = .{ .what = "too many -t types (max 8)", .arg = name };
        return error.Usage;
    }
    list[count.*] = t;
    count.* += 1;
}

/// `--max-filesize` value: plain bytes or with a K/M/G/T suffix (rg accepts
/// both upper and lower case, and `+N` means "greater than").
fn parseSize(value: []const u8) ?usize {
    var v = value;
    if (v.len > 0 and v[0] == '+') v = v[1..];
    if (v.len == 0) return null;
    const mult: usize = switch (v[v.len - 1]) {
        'k', 'K' => 1024,
        'm', 'M' => 1024 * 1024,
        'g', 'G' => 1024 * 1024 * 1024,
        't', 'T' => 1024 * 1024 * 1024 * 1024,
        else => 1,
    };
    if (mult != 1) v = v[0 .. v.len - 1];
    return (parseCount(v) orelse return null) *| mult;
}

/// `-t`/`--type-not`: the registry's extensions become include/ext filters.
fn applyTypes(filter_engine: *filter.FilterEngine, opts: *const Options) void {
    // Entries without a leading '.' (Dockerfile, Makefile) are whole file
    // names, not extensions: matchesExt needs a '.' before an extension, so
    // `-t docker` used to miss a file named exactly Dockerfile (M11 R29).
    for (opts.type_include[0..opts.type_include_count]) |t| {
        for (t.exts) |ext| {
            if (ext.len > 0 and ext[0] != '.') filter_engine.addIncludedName(ext) catch {} else filter_engine.addIncludedExts(ext) catch {};
        }
    }
    for (opts.type_exclude[0..opts.type_exclude_count]) |t| {
        for (t.exts) |ext| {
            if (ext.len > 0 and ext[0] != '.') filter_engine.addExcludedName(ext) catch {} else filter_engine.addExcludedExts(ext) catch {};
        }
    }
}

fn appendGlob(opts: *Options, glob: GlobArg, arg: []const u8) usage_error!void {
    if (glob == .glob and glob.glob.len == 0) return;
    if (opts.glob_count == opts.globs.len) {
        opts.fail = .{ .what = "too many file glob options (max 136)", .arg = arg };
        return error.Usage;
    }
    if (glob == .exclude_from) {
        if (opts.exclude_from_count == 8) {
            opts.fail = .{ .what = "too many --exclude-from files (max 8)", .arg = arg };
            return error.Usage;
        }
        opts.exclude_from_count += 1;
    }
    opts.globs[opts.glob_count] = glob;
    opts.glob_count += 1;
}

fn applyGlobs(io: std.Io, arena: Allocator, filter_engine: *filter.FilterEngine, opts: *const Options) !void {
    for (opts.globs[0..opts.glob_count]) |glob| {
        const path = switch (glob) {
            .glob => |pat| {
                try filter_engine.addGlob(pat);
                continue;
            },
            .include => |pat| {
                try filter_engine.addIncludedPattern(pat);
                continue;
            },
            .exclude => |pat| {
                try filter_engine.addExcludedPattern(pat);
                continue;
            },
            .exclude_from => |file_path| file_path,
        };
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch continue;
        defer file.close(io);
        const size = std.math.cast(usize, (file.stat(io) catch continue).size) orelse continue;
        const bytes = arena.alloc(u8, size) catch continue;
        const got = file.readPositionalAll(io, bytes, 0) catch continue;
        var start: usize = 0;
        while (start < got) {
            const end = std.mem.findScalarPos(u8, bytes[0..got], start, '\n') orelse got;
            var line = bytes[start..end];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            if (line.len > 0) try filter_engine.addExcludedPattern(line);
            if (end >= got) break;
            start = end + 1;
        }
    }
}

const pre_max_stdout_bytes: usize = 64 << 20;
const pre_max_stderr_bytes: usize = 1 << 20;
const pre_timeout_ms: u64 = 30_000;

/// Runs the `--pre` command for `path` and returns its stdout, or null when
/// the command failed (the file is then skipped, like rg). Both captured
/// streams and the child's lifetime are bounded: a file-sensitive
/// preprocessor must not be able to exhaust the scanner or block it forever.
fn runPre(gpa: Allocator, io: std.Io, allocator: Allocator, template: []const u8, path: []const u8) ?[]const u8 {
    const argv = (expandExecArgv(allocator, template, path) catch return null) orelse return null;
    const result = std.process.run(gpa, io, .{
        .argv = argv.slice(),
        // `run` services stdout and stderr concurrently. The deadline also
        // bounds a child after either capture reaches its limit and stops
        // draining, while `run` owns terminating and reaping that child.
        .stdout_limit = std.Io.Limit.limited(pre_max_stdout_bytes),
        .stderr_limit = std.Io.Limit.limited(pre_max_stderr_bytes),
        .timeout = .{ .duration = .{
            .raw = .fromMilliseconds(@intCast(pre_timeout_ms)),
            .clock = .awake,
        } },
    }) catch return null;
    gpa.free(result.stderr);
    return result.stdout;
}

/// `--pre-glob` decides whether a file goes through --pre. rg uses its glob
/// syntax; zgrep reuses the filter engine's.
///
/// No `--pre-glob` means EVERY file goes through --pre. That has to be
/// spelled out: `globMatch(text, "")` is false (an empty pattern only matches
/// an empty text), so an empty glob used to make `preApplies` say "no" for
/// every file and the `--pre` command was silently ignored: zgrep searched
/// the FILE instead of the command's output, with no error and no warning
/// (measured 2026-11-12 on Windows: `zgrep --pre "cmd /c echo needle X" needle
/// f.txt` printed f.txt's own lines). The bug was on every platform, not just
/// Windows: it was the empty glob, not the OS.
fn preApplies(glob: ?[]const u8, path: []const u8) bool {
    const g = glob orelse return true;
    if (g.len == 0) return true;
    const name = std.fs.path.basename(path);
    return filter.globMatch(name, g) or filter.globMatch(path, g);
}

/// The encodings zgrep can actually honour. Anything else is a usage error
/// instead of a silent raw-bytes fallback.
fn validEncoding(v: []const u8) ?[]const u8 {
    const names = [_][]const u8{ "auto", "none", "utf-8", "utf-16", "utf-16le", "utf-16be", "latin1" };
    for (names) |n| {
        if (std.mem.eql(u8, v, n)) return n;
    }
    return null;
}

fn add_cache_root(opts: *Options, path: []const u8) usage_error!void {
    if (opts.cache_roots_count >= opts.cache_roots.len) {
        opts.fail = .{ .what = "too many --cache-root (max 16)", .arg = path };
        return error.Usage;
    }
    opts.cache = true;
    opts.cache_roots[opts.cache_roots_count] = path;
    opts.cache_roots_count += 1;
}

const patternHasUpper = @import("casefold.zig").hasUpper;

/// `--nav SPEC`: parse errors become usage errors with a specific message.
fn parseNav(opts: *Options, spec: []const u8, invalid_what: []const u8) usage_error!nav.NavPlan {
    return nav.NavPlan.parse(spec) catch |err| {
        opts.fail = .{
            .what = switch (err) {
                error.ContradictoryNavPlan => "contradictory navigation spec: v^ (only the root's files) and ^v (skip the root's files) together search nothing",
                else => invalid_what,
            },
            .arg = spec,
        };
        return error.Usage;
    };
}

/// Is an executable `name` in one of the PATH directories?
fn onPath(io: std.Io, arena: Allocator, path_env: []const u8, name: []const u8) bool {
    const sep: u8 = if (builtin.os.tag == .windows) ';' else ':';
    var it = std.mem.splitScalar(u8, path_env, sep);
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fs.path.join(arena, &.{ dir, name }) catch continue;
        std.Io.Dir.cwd().access(io, full, .{}) catch continue;
        return true;
    }
    return false;
}

fn parseCount(value: []const u8) ?usize {
    return std.fmt.parseInt(usize, value, 10) catch null;
}

/// Hard limit for the worker pool (mirrors `kamikaze.max_threads`).
pub const max_threads: usize = kamikaze.max_threads;

/// Parses a worker-thread count and rejects values that would blow the pool
/// up. Every worker is an OS thread with its own stack, so an absurd value
/// (`-j 18446744073709551615`) turns the spawn loop into an endless
/// create-and-exit cycle that pins the machine at 100% CPU.
///
/// `what` names the offending option so the usage message stays specific.
fn parseThreadCount(opts: *Options, value: []const u8, what: []const u8) usage_error!usize {
    const n = parseCount(value) orelse {
        opts.fail = .{ .what = what, .arg = value };
        return error.Usage;
    };
    if (n > max_threads) {
        opts.fail = .{
            .what = std.fmt.comptimePrint("thread count out of range (max {d})", .{max_threads}),
            .arg = value,
        };
        return error.Usage;
    }
    return n;
}

/// Reads patterns from a `-f` file: one per line, a trailing `\r` stripped, and
/// the empty final element after a trailing newline ignored (GNU grep
/// semantics). The lines live in the arena for the life of the process.
fn readPatternFile(
    arena: Allocator,
    io: std.Io,
    path: []const u8,
    list: *std.ArrayListUnmanaged([]const u8),
) !void {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return err;
    defer file.close(io);
    const size = std.math.cast(usize, (file.stat(io) catch |err| return err).size) orelse return error.ReadFailed;
    const bytes = try arena.alloc(u8, size);
    const got = file.readPositionalAll(io, bytes, 0) catch |err| return err;
    const data = bytes[0..got];
    var start: usize = 0;
    while (start < data.len) {
        const end = std.mem.findScalarPos(u8, data, start, '\n') orelse data.len;
        var line = data[start..end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        try list.append(arena, line);
        if (end >= data.len) break;
        start = end + 1;
    }
}

fn trimQuotes(s: []const u8) []const u8 {
    var res = s;
    if (res.len >= 2 and ((res[0] == '"' and res[res.len - 1] == '"') or (res[0] == '\'' and res[res.len - 1] == '\''))) {
        res = res[1 .. res.len - 1];
    }
    return res;
}

/// Splits argv into options, the pattern and the path operands.
/// `opts` is mutated in place; on a usage problem the caller exits with 2.
pub fn parseArgs(allocator: Allocator, args: []const [:0]const u8, opts: *Options) usage_error!Parsed {
    var i: usize = 1;
    var end_of_opts = false;
    var positionals: std.ArrayList([:0]const u8) = .empty;
    errdefer positionals.deinit(allocator);

    while (i < args.len) : (i += 1) {
        const a = args[i];
        const is_option = !end_of_opts and a.len >= 2 and a[0] == '-';
        if (!is_option) {
            positionals.append(allocator, a) catch return error.Usage;
            continue;
        }
        if (std.mem.eql(u8, a, "--")) {
            end_of_opts = true;
            continue;
        }

        if (a[1] == '-') {
            const body = a[2..];
            if (std.mem.eql(u8, body, "help")) {
                opts.print_help = true;
                return .{ .pattern = "", .operands = &[_][:0]const u8{} };
            } else if (std.mem.eql(u8, body, "version")) {
                opts.print_version = true;
                return .{ .pattern = "", .operands = &[_][:0]const u8{} };
            } else if (std.mem.eql(u8, body, "stats")) {
                opts.show_stats = true;
            } else if (std.mem.startsWith(u8, body, "algo=")) {
                const v = body["algo=".len..];
                opts.algo = if (std.mem.eql(u8, v, "auto"))
                    .auto
                else if (std.mem.eql(u8, v, "bmh"))
                    .bmh
                else if (std.mem.eql(u8, v, "memchr"))
                    .memchr
                else {
                    opts.fail = .{ .what = "unknown --algo (want auto|bmh|memchr)", .arg = v };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "algo")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                const v = args[i];
                opts.algo = if (std.mem.eql(u8, v, "auto"))
                    .auto
                else if (std.mem.eql(u8, v, "bmh"))
                    .bmh
                else if (std.mem.eql(u8, v, "memchr"))
                    .memchr
                else {
                    opts.fail = .{ .what = "unknown --algo (want auto|bmh|memchr)", .arg = v };
                    return error.Usage;
                };
            } else if (std.mem.startsWith(u8, body, "threads=")) {
                const v = body["threads=".len..];
                opts.threads = try parseThreadCount(opts, v, "bad value for --threads");
            } else if (std.mem.eql(u8, body, "threads")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.threads = try parseThreadCount(opts, args[i], "bad value for --threads");
            } else if (std.mem.eql(u8, body, "kamikaze") or std.mem.eql(u8, body, "dataflow")) {
                opts.kamikaze = true;
                opts.sort = false;
            } else if (std.mem.eql(u8, body, "uring") or std.mem.eql(u8, body, "io-uring")) {
                opts.use_uring = true;
                opts.io_engine_mode = .uring;
            } else if (std.mem.startsWith(u8, a, "--io-engine=")) {
                const value = a["--io-engine=".len..];
                if (std.mem.eql(u8, value, "sync")) {
                    opts.use_uring = false;
                    opts.io_engine_mode = .sync;
                } else if (std.mem.eql(u8, value, "uring")) {
                    opts.use_uring = true;
                    opts.io_engine_mode = .uring;
                } else if (std.mem.eql(u8, value, "auto")) {
                    opts.use_uring = false;
                    opts.io_engine_mode = .auto;
                } else {
                    opts.fail = .{
                        .what = "bad value for --io-engine (expected auto|sync|uring)",
                        .arg = value,
                    };
                    return error.Usage;
                }
            } else if (std.mem.eql(u8, body, "sort") or std.mem.eql(u8, body, "deterministic")) {
                opts.sort = true;
                opts.kamikaze = false;
            } else if (std.mem.startsWith(u8, body, "nav=") or std.mem.startsWith(u8, body, "befunge=")) {
                const spec = if (std.mem.startsWith(u8, body, "nav="))
                    body["nav=".len..]
                else
                    body["befunge=".len..];
                opts.nav_plan = try parseNav(opts, spec, "invalid Befunge navigation spec (use ^, v, >, <, u, d, r, l)");
            } else if (std.mem.eql(u8, body, "nav") or std.mem.eql(u8, body, "befunge")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.nav_plan = try parseNav(opts, args[i], "invalid Befunge navigation spec (use ^, v, >, <, u, d, r, l)");
            } else if (std.mem.eql(u8, body, "ignore-case")) {
                opts.ignore_case = true;
            } else if (std.mem.eql(u8, body, "invert-match")) {
                opts.invert_match = true;
            } else if (std.mem.eql(u8, body, "files-without-match")) {
                opts.mode = .files_without_match;
            } else if (std.mem.eql(u8, body, "files-with-matches")) {
                opts.mode = .files;
            } else if (std.mem.eql(u8, body, "count")) {
                opts.mode = .count;
            } else if (std.mem.eql(u8, body, "quiet") or std.mem.eql(u8, body, "silent")) {
                opts.quiet = true;
            } else if (std.mem.startsWith(u8, body, "max-count=")) {
                const v = body["max-count=".len..];
                opts.max_count = parseCount(v) orelse {
                    opts.fail = .{ .what = "bad value for --max-count", .arg = v };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "max-count")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.max_count = parseCount(args[i]) orelse {
                    opts.fail = .{ .what = "bad value for --max-count", .arg = args[i] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "word-regexp")) {
                opts.word = true;
            } else if (std.mem.eql(u8, body, "basic-regexp")) {
                opts.basic_regexp = true;
            } else if (std.mem.eql(u8, body, "line-regexp")) {
                opts.line_regexp = true;
            } else if (std.mem.eql(u8, body, "no-messages")) {
                opts.no_messages = true;
            } else if (std.mem.eql(u8, body, "no-line-number")) {
                opts.show_line_no = false;
                opts.no_line_number_explicit = true;
            } else if (std.mem.eql(u8, body, "line-number")) {
                opts.show_line_no = true;
            } else if (std.mem.eql(u8, body, "raw-output")) {
                opts.raw_output = true;
            } else if (std.mem.eql(u8, body, "json") or std.mem.eql(u8, body, "json=full")) {
                // Structured output. The text decoration flags (--color,
                // --heading, --column, separadores) have no effect here: in
                // JSON that information is a field, not a prefix.
                opts.json = true;
                opts.json_compact = false;
            } else if (std.mem.eql(u8, body, "json=compact")) {
                opts.json = true;
                opts.json_compact = true;
            } else if (std.mem.startsWith(u8, body, "json=")) {
                opts.fail = .{ .what = "--json takes full or compact", .arg = a };
                return error.Usage;
            } else if (std.mem.eql(u8, body, "null")) {
                opts.null_filename = true;
            } else if (std.mem.startsWith(u8, body, "replace=")) {
                opts.replace = body["replace=".len..];
                // rg does NOT imply -o here: `rg --replace X needle` prints the
                // WHOLE line with the match substituted (`needle here` ->
                // `X here`). Only with an explicit `-o` does the record shrink
                // to the replacement.
            } else if (std.mem.eql(u8, body, "replace")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.replace = args[i];
            } else if (std.mem.startsWith(u8, body, "exec=")) {
                opts.exec_cmd = body["exec=".len..];
            } else if (std.mem.startsWith(u8, body, "execute=")) {
                opts.exec_cmd = body["execute=".len..];
            } else if (std.mem.eql(u8, body, "exec") or std.mem.eql(u8, body, "execute")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.exec_cmd = args[i];
            } else if (std.mem.eql(u8, body, "smart-case")) {
                opts.smart_case = true;
            } else if (std.mem.startsWith(u8, body, "type=")) {
                const v = body["type=".len..];
                addType(opts, v, true) catch return error.Usage;
            } else if (std.mem.eql(u8, body, "type")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                addType(opts, args[i], true) catch return error.Usage;
            } else if (std.mem.startsWith(u8, body, "type-not=")) {
                addType(opts, body["type-not=".len..], false) catch return error.Usage;
            } else if (std.mem.eql(u8, body, "type-not")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                addType(opts, args[i], false) catch return error.Usage;
            } else if (std.mem.eql(u8, body, "type-list")) {
                opts.print_type_list = true;
                return .{ .pattern = "", .operands = &[_][:0]const u8{} };
            } else if (std.mem.startsWith(u8, body, "binary-files=")) {
                const v = body["binary-files=".len..];
                opts.binary_files = if (std.mem.eql(u8, v, "text"))
                    .text
                else if (std.mem.eql(u8, v, "without-match"))
                    .without_match
                else if (std.mem.eql(u8, v, "note"))
                    .note
                else if (std.mem.eql(u8, v, "binary"))
                    .binary
                else {
                    opts.fail = .{ .what = "bad value for --binary-files (expected without-match|note|binary|text)", .arg = v };
                    return error.Usage;
                };
            } else if (std.mem.startsWith(u8, body, "exclude-from=")) {
                try appendGlob(opts, .{ .exclude_from = body["exclude-from=".len..] }, a);
            } else if (std.mem.eql(u8, body, "exclude-from")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                try appendGlob(opts, .{ .exclude_from = args[i] }, a);
            } else if (std.mem.startsWith(u8, body, "max-depth=")) {
                opts.max_depth = parseCount(body["max-depth=".len..]) orelse {
                    opts.fail = .{ .what = "bad value for --max-depth", .arg = body["max-depth=".len..] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "max-depth")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.max_depth = parseCount(args[i]) orelse {
                    opts.fail = .{ .what = "bad value for --max-depth", .arg = args[i] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "spill")) {
                opts.spill = true;
            } else if (std.mem.startsWith(u8, body, "spill=")) {
                opts.spill = true;
                opts.spill_dir = body["spill=".len..];
                if (opts.spill_dir.?.len == 0) {
                    opts.fail = .{ .what = "--spill= needs a directory", .arg = a };
                    return error.Usage;
                }
            } else if (std.mem.eql(u8, body, "provenance")) {
                opts.provenance = true;
            } else if (std.mem.startsWith(u8, body, "queries-file=")) {
                opts.queries_file = body["queries-file=".len..];
            } else if (std.mem.eql(u8, body, "queries-file")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.queries_file = args[i];
            } else if (std.mem.startsWith(u8, body, "max-results=")) {
                opts.max_results = parseCount(body["max-results=".len..]) orelse {
                    opts.fail = .{ .what = "bad value for --max-results", .arg = body["max-results=".len..] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "max-results")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.max_results = parseCount(args[i]) orelse {
                    opts.fail = .{ .what = "bad value for --max-results", .arg = args[i] };
                    return error.Usage;
                };
            } else if (std.mem.startsWith(u8, body, "max-output-tokens=")) {
                opts.max_output_tokens = parseCount(body["max-output-tokens=".len..]) orelse {
                    opts.fail = .{ .what = "bad value for --max-output-tokens", .arg = body["max-output-tokens=".len..] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "max-output-tokens")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.max_output_tokens = parseCount(args[i]) orelse {
                    opts.fail = .{ .what = "bad value for --max-output-tokens", .arg = args[i] };
                    return error.Usage;
                };
            } else if (std.mem.startsWith(u8, body, "max-columns=")) {
                opts.max_columns = parseCount(body["max-columns=".len..]) orelse {
                    opts.fail = .{ .what = "bad value for --max-columns", .arg = body["max-columns=".len..] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "max-columns")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.max_columns = parseCount(args[i]) orelse {
                    opts.fail = .{ .what = "bad value for --max-columns", .arg = args[i] };
                    return error.Usage;
                };
            } else if (std.mem.startsWith(u8, body, "max-filesize=")) {
                opts.max_filesize = parseSize(body["max-filesize=".len..]) orelse {
                    opts.fail = .{ .what = "bad value for --max-filesize", .arg = body["max-filesize=".len..] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "max-filesize")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.max_filesize = parseSize(args[i]) orelse {
                    opts.fail = .{ .what = "bad value for --max-filesize", .arg = args[i] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "multiline") or std.mem.eql(u8, body, "multiline-dotall")) {
                opts.multiline = true;
                if (std.mem.eql(u8, body, "multiline-dotall")) opts.multiline_dotall = true;
            } else if (std.mem.eql(u8, body, "no-multiline")) {
                opts.multiline = false;
            } else if (std.mem.startsWith(u8, body, "pre=")) {
                opts.pre_cmd = body["pre=".len..];
            } else if (std.mem.eql(u8, body, "pre")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.pre_cmd = args[i];
            } else if (std.mem.startsWith(u8, body, "encoding=")) {
                const v = body["encoding=".len..];
                opts.encoding = if (std.mem.eql(u8, v, "auto") or
                    std.mem.eql(u8, v, "none") or
                    std.mem.eql(u8, v, "utf-8") or
                    std.mem.eql(u8, v, "utf-16") or
                    std.mem.eql(u8, v, "utf-16le") or
                    std.mem.eql(u8, v, "utf-16be") or
                    std.mem.eql(u8, v, "latin1"))
                    v
                else {
                    opts.fail = .{ .what = "unknown encoding (zgrep supports auto|none|utf-8|utf-16|utf-16le|utf-16be|latin1)", .arg = v };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "encoding")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.encoding = validEncoding(args[i]) orelse {
                    opts.fail = .{ .what = "unknown encoding (zgrep supports auto|none|utf-8|utf-16|utf-16le|utf-16be|latin1)", .arg = args[i] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "no-encoding")) {
                opts.encoding = "auto";
            } else if (std.mem.startsWith(u8, body, "pre-glob=")) {
                opts.pre_glob = body["pre-glob=".len..];
            } else if (std.mem.eql(u8, body, "pre-glob")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.pre_glob = args[i];
            } else if (std.mem.eql(u8, body, "stop-on-nonmatch")) {
                opts.stop_on_nonmatch = true;
            } else if (std.mem.eql(u8, body, "null-data")) {
                opts.null_data = true;
            } else if (std.mem.eql(u8, body, "heading") or std.mem.eql(u8, body, "group-by-file")) {
                opts.heading = true;
            } else if (std.mem.eql(u8, body, "no-heading")) {
                opts.heading = false;
            } else if (std.mem.eql(u8, body, "pretty")) {
                // rg's convenience alias: --color=always --heading --line-number.
                opts.color = .always;
                opts.heading = true;
                opts.show_line_no = true;
            } else if (std.mem.eql(u8, body, "vimgrep")) {
                // rg: every match on its own line, with line and column.
                opts.column = true;
                opts.show_line_no = true;
                opts.show_path = true;
                opts.only_matching = true;
                opts.vimgrep = true;
            } else if (std.mem.eql(u8, body, "crlf")) {
                opts.crlf = true;
            } else if (std.mem.eql(u8, body, "no-crlf")) {
                opts.crlf = false;
            } else if (std.mem.eql(u8, body, "cache")) {
                opts.cache = true;
                opts.cache_explicit = true;
            } else if (std.mem.eql(u8, body, "setup")) {
                opts.setup = true;
            } else if (std.mem.startsWith(u8, body, "setup=")) {
                opts.setup = true;
                opts.setup_only = body["setup=".len..];
                if (setup.unknownId(opts.setup_only.?)) |bad| {
                    opts.fail = .{ .what = "unknown agent for --setup (use claude, codex, agy, openisy, opencode)", .arg = bad };
                    return error.Usage;
                }
            } else if (std.mem.eql(u8, body, "undo")) {
                opts.setup_undo = true;
            } else if (std.mem.eql(u8, body, "dry-run")) {
                // A modifier of --cache / --setup, never an action of its own
                // (checked after the loop).
                opts.cache_dry_run = true;
            } else if (std.mem.eql(u8, body, "force")) {
                // A modifier of --cache / --setup, never an action of its own:
                // `zigrep --force -n pat .` used to imply --cache and delete
                // every Zig cache under $HOME without a prompt.
                opts.cache_force = true;
            } else if (std.mem.startsWith(u8, body, "cache-root=")) {
                add_cache_root(opts, body["cache-root=".len..]) catch return error.Usage;
            } else if (std.mem.eql(u8, body, "cache-root")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                add_cache_root(opts, args[i]) catch return error.Usage;
            } else if (std.mem.startsWith(u8, body, "cache-depth=")) {
                opts.cache_depth = parseCount(body["cache-depth=".len..]) orelse {
                    opts.fail = .{ .what = "bad value for --cache-depth", .arg = body["cache-depth=".len..] };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "cache-include-out")) {
                opts.cache = true;
                opts.cache_include_out = true;
            } else if (std.mem.eql(u8, body, "cache-no-global")) {
                opts.cache = true;
                opts.cache_include_global = false;
            } else if (std.mem.eql(u8, body, "byte-offset")) {
                opts.byte_offset = true;
            } else if (std.mem.eql(u8, body, "only-matching")) {
                opts.only_matching = true;
            } else if (std.mem.eql(u8, body, "count-matches")) {
                opts.mode = .count_matches;
            } else if (std.mem.eql(u8, body, "column")) {
                opts.column = true;
            } else if (std.mem.eql(u8, body, "passthru")) {
                opts.passthru = true;
            } else if (std.mem.eql(u8, body, "color") or std.mem.eql(u8, body, "colour")) {
                opts.color = .always;
            } else if (std.mem.startsWith(u8, body, "color=")) {
                const v = body["color=".len..];
                opts.color = if (std.mem.eql(u8, v, "always"))
                    .always
                else if (std.mem.eql(u8, v, "never"))
                    .never
                else if (std.mem.eql(u8, v, "auto"))
                    .auto
                else {
                    opts.fail = .{ .what = "bad value for --color (expected always|never|auto)", .arg = v };
                    return error.Usage;
                };
            } else if (std.mem.eql(u8, body, "text")) {
                opts.binary = true;
            } else if (std.mem.startsWith(u8, body, "after-context=")) {
                const v = body["after-context=".len..];
                opts.after_context = try parseContextArg(opts, v, "bad value for --after-context");
            } else if (std.mem.eql(u8, body, "after-context")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.after_context = try parseContextArg(opts, args[i], "bad value for --after-context");
            } else if (std.mem.startsWith(u8, body, "before-context=")) {
                const v = body["before-context=".len..];
                opts.before_context = try parseContextArg(opts, v, "bad value for --before-context");
            } else if (std.mem.eql(u8, body, "before-context")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.before_context = try parseContextArg(opts, args[i], "bad value for --before-context");
            } else if (std.mem.startsWith(u8, body, "context=")) {
                const v = body["context=".len..];
                opts.before_context = try parseContextArg(opts, v, "bad value for --context");
                opts.after_context = opts.before_context;
            } else if (std.mem.eql(u8, body, "context")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                opts.before_context = try parseContextArg(opts, args[i], "bad value for --context");
                opts.after_context = opts.before_context;
            } else if (std.mem.startsWith(u8, body, "file=")) {
                if (opts.pattern_files_count >= opts.pattern_files.len) {
                    opts.fail = .{ .what = "too many -f pattern files (max 16)", .arg = a };
                    return error.Usage;
                }
                opts.pattern_files[opts.pattern_files_count] = body["file=".len..];
                opts.pattern_files_count += 1;
            } else if (std.mem.eql(u8, body, "file")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                if (opts.pattern_files_count >= opts.pattern_files.len) {
                    opts.fail = .{ .what = "too many -f pattern files (max 16)", .arg = a };
                    return error.Usage;
                }
                opts.pattern_files[opts.pattern_files_count] = args[i];
                opts.pattern_files_count += 1;
            } else if (std.mem.eql(u8, body, "pcre2") or std.mem.eql(u8, body, "perl-regexp")) {
                opts.pcre2 = true;
            } else if (std.mem.eql(u8, body, "fixed-strings")) {
                opts.fixed = true;
            } else if (std.mem.eql(u8, body, "extended-regexp")) {
                // default dialect
            } else if (std.mem.startsWith(u8, body, "regexp=")) {
                if (opts.patterns_count >= opts.patterns.len) {
                    opts.fail = .{ .what = "too many -e patterns (max 16)", .arg = a };
                    return error.Usage;
                }
                opts.patterns[opts.patterns_count] = body["regexp=".len..];
                opts.patterns_count += 1;
            } else if (std.mem.eql(u8, body, "regexp")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                if (opts.patterns_count >= opts.patterns.len) {
                    opts.fail = .{ .what = "too many -e patterns (max 16)", .arg = a };
                    return error.Usage;
                }
                opts.patterns[opts.patterns_count] = args[i];
                opts.patterns_count += 1;
            } else if (std.mem.eql(u8, body, "no-hidden")) {
                opts.skip_hidden = true;
            } else if (std.mem.eql(u8, body, "no-ignore")) {
                opts.no_ignore = true;
            } else if (std.mem.eql(u8, body, "no-default-ignore")) {
                opts.no_default_ignore = true;
            } else if (std.mem.eql(u8, body, "force-swarm") or std.mem.eql(u8, body, "swarm")) {
                opts.force_swarm = true;
            } else if (std.mem.startsWith(u8, body, "exclude-dir=")) {
                if (opts.exclude_dirs_count < opts.exclude_dirs.len) {
                    opts.exclude_dirs[opts.exclude_dirs_count] = trimQuotes(body["exclude-dir=".len..]);
                    opts.exclude_dirs_count += 1;
                }
            } else if (std.mem.eql(u8, body, "exclude-dir")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                if (opts.exclude_dirs_count < opts.exclude_dirs.len) {
                    opts.exclude_dirs[opts.exclude_dirs_count] = trimQuotes(args[i]);
                    opts.exclude_dirs_count += 1;
                }
            } else if (std.mem.startsWith(u8, body, "exclude-ext=")) {
                if (opts.exclude_exts_count < opts.exclude_exts.len) {
                    opts.exclude_exts[opts.exclude_exts_count] = trimQuotes(body["exclude-ext=".len..]);
                    opts.exclude_exts_count += 1;
                }
            } else if (std.mem.eql(u8, body, "exclude-ext")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                if (opts.exclude_exts_count < opts.exclude_exts.len) {
                    opts.exclude_exts[opts.exclude_exts_count] = trimQuotes(args[i]);
                    opts.exclude_exts_count += 1;
                }
            } else if (std.mem.startsWith(u8, body, "include-ext=")) {
                if (opts.include_exts_count < opts.include_exts.len) {
                    opts.include_exts[opts.include_exts_count] = trimQuotes(body["include-ext=".len..]);
                    opts.include_exts_count += 1;
                }
            } else if (std.mem.eql(u8, body, "include-ext")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                if (opts.include_exts_count < opts.include_exts.len) {
                    opts.include_exts[opts.include_exts_count] = trimQuotes(args[i]);
                    opts.include_exts_count += 1;
                }
            } else if (std.mem.startsWith(u8, body, "glob=")) {
                try appendGlob(opts, .{ .glob = trimQuotes(body["glob=".len..]) }, a);
            } else if (std.mem.eql(u8, body, "glob")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                try appendGlob(opts, .{ .glob = trimQuotes(args[i]) }, a);
            } else if (std.mem.startsWith(u8, body, "exclude=")) {
                try appendGlob(opts, .{ .exclude = trimQuotes(body["exclude=".len..]) }, a);
            } else if (std.mem.eql(u8, body, "exclude")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                try appendGlob(opts, .{ .exclude = trimQuotes(args[i]) }, a);
            } else if (std.mem.startsWith(u8, body, "include=")) {
                try appendGlob(opts, .{ .include = trimQuotes(body["include=".len..]) }, a);
            } else if (std.mem.eql(u8, body, "include")) {
                i += 1;
                if (i >= args.len) {
                    opts.fail = .{ .what = "option requires an argument", .arg = a };
                    return error.Usage;
                }
                try appendGlob(opts, .{ .include = trimQuotes(args[i]) }, a);
            } else {
                opts.fail = .{ .what = "unrecognized option", .arg = a };
                return error.Usage;
            }
            continue;
        }

        // Clustered short options: -rnF, -cj4, -Hh ...
        const chars = a[1..];
        var ci: usize = 0;
        while (ci < chars.len) : (ci += 1) {
            switch (chars[ci]) {
                // Accepted no-ops: zgrep is always recursive, never follows
                // symlinks, and already skips binary files the way `-I` asks
                // for. `-n` keeps its real meaning (line numbers are on by
                // default) and `-s` is `--no-messages`, which used to be a
                // silent no-op.
                // Accepted no-ops: zgrep is always recursive, never follows
                // symlinks, and already skips binary files the way `-I` asks
                // for. `-E` is the default dialect. `-G` is NOT a no-op
                // anymore: a silent ERE read of a BRE pattern changed its
                // meaning, which is worse than not supporting it.
                'r', 'I' => {},
                'E' => {},
                'P' => opts.pcre2 = true,
                'G' => opts.basic_regexp = true,
                'n' => opts.show_line_no = true,
                's' => opts.no_messages = true,
                'x' => opts.line_regexp = true,
                'o' => opts.only_matching = true,
                'S' => opts.smart_case = true,
                'z' => opts.null_data = true,
                'U' => opts.multiline = true,
                'p' => {
                    opts.color = .always;
                    opts.heading = true;
                    opts.show_line_no = true;
                },
                'b' => opts.byte_offset = true,
                't' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    addType(opts, value, true) catch return error.Usage;
                    ci = chars.len;
                },
                'X' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    opts.exec_cmd = value;
                    ci = chars.len;
                },
                'Z', '0' => opts.null_filename = true,
                'F' => opts.fixed = true,
                'i', 'y' => opts.ignore_case = true,
                'v' => opts.invert_match = true,
                'w' => opts.word = true,
                'm' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    if (parseCount(value)) |mc| {
                        opts.max_count = mc;
                    } else {
                        opts.nav_plan = try parseNav(opts, value, "invalid Befunge navigation spec or max-count number");
                    }
                    ci = chars.len;
                },
                'N' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    opts.nav_plan = nav.NavPlan.parse(value) catch {
                        opts.fail = .{ .what = "invalid Befunge navigation spec", .arg = value };
                        return error.Usage;
                    };
                    ci = chars.len;
                },
                'k' => {
                    opts.kamikaze = true;
                    opts.sort = false;
                },
                'c' => opts.mode = .count,
                'l' => opts.mode = .files,
                'L' => opts.mode = .files_without_match,
                'q' => opts.quiet = true,
                'H' => opts.show_path = true,
                'h' => opts.show_path = false,
                'a' => opts.binary = true,
                'V' => {
                    opts.print_version = true;
                    return .{ .pattern = "", .operands = &[_][:0]const u8{} };
                },
                'g' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    try appendGlob(opts, .{ .glob = trimQuotes(value) }, a);
                    ci = chars.len;
                },
                'e' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    if (opts.patterns_count >= opts.patterns.len) {
                        opts.fail = .{ .what = "too many -e patterns (max 16)", .arg = value };
                        return error.Usage;
                    }
                    opts.patterns[opts.patterns_count] = value;
                    opts.patterns_count += 1;
                    ci = chars.len;
                },
                'f' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    if (opts.pattern_files_count >= opts.pattern_files.len) {
                        opts.fail = .{ .what = "too many -f pattern files (max 16)", .arg = value };
                        return error.Usage;
                    }
                    opts.pattern_files[opts.pattern_files_count] = value;
                    opts.pattern_files_count += 1;
                    ci = chars.len;
                },
                'A' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    opts.after_context = try parseContextArg(opts, value, "bad value for -A");
                    ci = chars.len;
                },
                'B' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    opts.before_context = try parseContextArg(opts, value, "bad value for -B");
                    ci = chars.len;
                },
                'C' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    opts.before_context = try parseContextArg(opts, value, "bad value for -C");
                    opts.after_context = opts.before_context;
                    ci = chars.len;
                },
                'j' => {
                    const rest = chars[ci + 1 ..];
                    const value: []const u8 = if (rest.len > 0) rest else blk: {
                        i += 1;
                        if (i >= args.len) {
                            opts.fail = .{ .what = "option requires an argument", .arg = a };
                            return error.Usage;
                        }
                        break :blk args[i];
                    };
                    opts.threads = try parseThreadCount(opts, value, "bad value for -j");
                    ci = chars.len; // value consumed the rest of this cluster
                },
                else => {
                    opts.fail = .{ .what = "unrecognized option", .arg = a };
                    return error.Usage;
                },
            }
        }
    }

    if (opts.pcre2 and (opts.fixed or opts.basic_regexp)) {
        opts.fail = .{ .what = "-P cannot be combined with -F or -G", .arg = "-P" };
        return error.Usage;
    }

    // rg: `--column` implies `--line-number`; a column alone ("6:beta") is
    // indistinguishable from a line number for a machine reader.
    if (opts.column and !opts.no_line_number_explicit) opts.show_line_no = true;
    // `-q` always wins over the modes that PRINT (`-c`, `-l`, `-L`,
    // `--count-matches`), whatever the order on the command line: GNU grep and
    // ripgrep both print NOTHING with `-q -c` / `-q -l` and only answer with
    // the exit status. zgrep used to keep the LAST mode, so `zgrep -q -c pat
    // f` printed the counts and `zgrep -c -q pat f` printed nothing: the same
    // search, two answers, depending on the order. Found by the tri-way
    // differential fuzzer on Windows (2026-11-12, knob 6: 5 cases where
    // ripgrep and GNU grep agreed on an empty output and zgrep printed 21
    // count rows).
    if (opts.quiet) opts.mode = .quiet;
    // `--dry-run` and `--force` only modify `--cache` / `--setup`. On their own
    // they used to imply `--cache`, so `zigrep --force -n pat .` (a search
    // with a stray flag) deleted every Zig cache under $HOME without asking.
    // Refuse before anything runs; --help / --version still answer.
    if ((opts.cache_dry_run or opts.cache_force) and !opts.cache_explicit and !opts.setup and
        !opts.print_help and !opts.print_version)
    {
        opts.fail = .{
            .what = if (opts.cache_force)
                "--force only works with --cache or --setup (nothing was deleted or changed)"
            else
                "--dry-run only works with --cache or --setup",
            .arg = if (opts.cache_force) "--force" else "--dry-run",
        };
        return error.Usage;
    }
    // A matched path is data, never the executable. Reject empty templates and
    // templates that substitute the path into argv[0] before scanning starts.
    if (opts.exec_cmd) |template| {
        if (!commandTemplateHasProgram(template)) {
            opts.fail = .{ .what = "--exec must name a command before any path placeholder", .arg = "--exec" };
            return error.Usage;
        }
    }
    // `--json` promises stdout carries ONLY zgrep/1 events. `--exec` hands the
    // child our stdout, so the two cannot be honoured together: refuse instead
    // of mixing free text into the event stream (contract.md §8).
    if (opts.json and opts.exec_cmd != null) {
        opts.fail = .{ .what = "--json cannot be combined with --exec (the command's output would break the JSONL stream)", .arg = "--exec" };
        return error.Usage;
    }

    if (opts.spill and opts.max_results == null and opts.max_output_tokens == null) {
        opts.fail = .{ .what = "--spill needs --max-results or --max-output-tokens (without a budget nothing is omitted)", .arg = "" };
        return error.Usage;
    }
    if (opts.provenance and !opts.json and opts.queries_file == null) {
        opts.fail = .{ .what = "--provenance needs --json (or --queries-file): the hash travels in a provenance event", .arg = "" };
        return error.Usage;
    }
    if ((opts.max_results != null or opts.max_output_tokens != null) and !opts.json and opts.queries_file == null) {
        // The truncation marker is a JSON event; text output has no honest
        // place for it, so the budget is a JSON-only contract.
        opts.fail = .{ .what = "--max-results / --max-output-tokens need --json (or --queries-file)", .arg = "" };
        return error.Usage;
    }
    if (opts.max_columns) |mc| {
        // A window of 0 bytes carries nothing: it would silently drop lines.
        if (mc == 0) {
            opts.fail = .{ .what = "--max-columns needs a positive number of bytes (a 0-byte window carries nothing)", .arg = "" };
            return error.Usage;
        }
        // The window travels in the JSON fields (`text`, `win_start`,
        // `line_len`); text output would print a line cut with no way to say
        // where the rest is.
        if (!opts.json and opts.queries_file == null) {
            opts.fail = .{ .what = "--max-columns needs --json (or --queries-file): the window travels in the text, win_start and line_len fields", .arg = "" };
            return error.Usage;
        }
    }
    if (opts.queries_file != null) {
        if (opts.patterns_count > 0 or opts.pattern_files_count > 0) {
            opts.fail = .{ .what = "--queries-file takes the patterns from the file; drop -e / -f", .arg = "" };
            return error.Usage;
        }
        // No PATTERN positional: every positional is a default path.
        const ops = positionals.toOwnedSlice(allocator) catch return error.Usage;
        return .{ .pattern = "", .operands = ops };
    }
    if (opts.patterns_count > 0 or opts.pattern_files_count > 0) {
        // Patterns came from -e / --regexp / -f: all positionals are operands (paths).
        const ops = positionals.toOwnedSlice(allocator) catch return error.Usage;
        return .{ .pattern = "", .operands = ops };
    }
    // `--setup` owns --dry-run / --force when present (alone they are a usage
    // error, checked above); `--undo` only means something with it.
    if (opts.setup) {
        if (opts.cache_explicit) {
            opts.fail = .{ .what = "--setup and --cache are separate actions: use one", .arg = "" };
            return error.Usage;
        }
        opts.cache = false;
        return .{ .pattern = "", .operands = &[_][:0]const u8{} };
    }
    if (opts.setup_undo) {
        opts.fail = .{ .what = "--undo goes with --setup (ziggrep --setup --undo)", .arg = "" };
        return error.Usage;
    }
    // `--cache` is an action, not a search: it must not demand a PATTERN.
    if (opts.cache) return .{ .pattern = "", .operands = &[_][:0]const u8{} };
    if (positionals.items.len == 0) {
        opts.fail = .{ .what = "missing PATTERN", .arg = "" };
        return error.Usage;
    }
    const p = positionals.items[0];
    const ops = if (positionals.items.len > 1)
        allocator.dupe([:0]const u8, positionals.items[1..]) catch return error.Usage
    else
        allocator.alloc([:0]const u8, 0) catch return error.Usage;
    positionals.deinit(allocator);
    return .{ .pattern = p, .operands = ops };
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

/// Whether `--heading` actually turns the per-line path prefix into a header.
///
/// The header replaces a path that WOULD have been printed, so it is bound to
/// `show_path` and nothing else. It used to be `valid_operands.len > 1`, which
/// is a different question: `--heading` with a single directory operand
/// recursed into several files and printed no headers at all, while `-H` with
/// one file printed none either. `show_path` already encodes both rules.
///
/// Pinned by `test "headingOn follows show_path, not the operand count"`.
fn headingOn(heading: bool, show_path: bool) bool {
    return heading and show_path;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    std.process.exit(try runCli(init, arena, args));
}

/// The user's home directory.
///
/// On Windows the home is `%USERPROFILE%`: PowerShell and cmd do NOT define
/// `HOME` (only Git Bash and MSYS do), so reading only `HOME` sent every
/// path built from it to the CURRENT DIRECTORY. `--cache` then listed
/// `<cwd>/.cache/zig` as if it were the global Zig cache and offered to
/// delete it, and `--spill` wrote into `<cwd>/.cache/zgrep/spill`.
///
/// `HOME` still wins when it is set (that is what a POSIX shell and the
/// MSYS environments expect), and `USERPROFILE` is the fallback. When
/// neither exists the caller decides what to do.
fn pickHome(home: ?[]const u8, userprofile: ?[]const u8) ?[]const u8 {
    if (home) |h| {
        if (h.len > 0) return h;
    }
    if (userprofile) |u| {
        if (u.len > 0) return u;
    }
    return null;
}

fn homeDir(init: std.process.Init) ?[]const u8 {
    return pickHome(
        init.environ_map.get("HOME"),
        init.environ_map.get("USERPROFILE"),
    );
}

/// M8: where the spill of this call goes. `--spill=DIR` or
/// `$XDG_CACHE_HOME/zgrep/spill` (else `~/.cache/zgrep/spill`); the name is
/// unique per call (wall-clock ns + pid), created exclusive and 0600.
fn configureSpill(init: std.process.Init, arena: Allocator, opts: *const Options, em: *batch.Emitter) !void {
    if (!opts.spill) return;
    const dir: []const u8 = opts.spill_dir orelse blk: {
        if (init.environ_map.get("XDG_CACHE_HOME")) |x| if (x.len > 0) break :blk try std.fmt.allocPrint(arena, "{s}/zgrep/spill", .{x});
        const home = homeDir(init) orelse {
            std.debug.print("zgrep: --spill: neither HOME nor USERPROFILE is set; use --spill=DIR\n", .{});
            return error.HomeNotFound;
        };
        break :blk try std.fmt.allocPrint(arena, "{s}/.cache/zgrep/spill", .{home});
    };
    const ns = std.Io.Clock.now(.real, init.io).nanoseconds;
    const pid: i64 = if (builtin.os.tag == .linux) std.os.linux.getpid() else 0;
    em.spill_dir = dir;
    em.spill_name = try std.fmt.allocPrint(arena, "spill-{d}-{d}.jsonl", .{ ns, pid });
}

/// Dispatch: a batch (`--queries-file`), a budgeted single search
/// (`--max-results` / `--max-output-tokens` with `--json`), or the plain search.
fn runCli(init: std.process.Init, arena: Allocator, args: []const [:0]const u8) !u8 {
    var opts: Options = .{};
    // A bad command line is reported by runSearch, with its usual message.
    const parsed = parseArgs(arena, args, &opts) catch return runSearch(init, arena, args);
    if (opts.queries_file) |qf| return runBatch(init, arena, args, parsed.operands, qf, &opts);
    if (opts.max_results != null or opts.max_output_tokens != null) {
        var em: batch.Emitter = .{
            .io = init.io,
            .gpa = init.gpa,
            .max_results = opts.max_results,
            .max_output_tokens = opts.max_output_tokens,
            .compact = opts.json_compact,
        };
        defer em.deinit();
        try configureSpill(init, arena, &opts, &em);
        em.install();
        defer em.uninstall();
        const rc = try runSearch(init, arena, args);
        // The summary always goes out; in compact mode the stream header must
        // precede it even when the search itself printed nothing.
        if (opts.json_compact and platform.stdout_prefix_pending.swap(false, .acq_rel)) {
            _ = platform.writeStdoutRaw(init.io, out_json.compact_stream_header);
        }
        _ = try em.summary(null);
        return rc;
    }
    return runSearch(init, arena, args);
}

fn readAllStdin(io: std.Io, arena: Allocator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var chunk: [64 * 1024]u8 = undefined;
    const f = std.Io.File.stdin();
    while (true) {
        const n = f.readStreaming(io, &.{chunk[0..]}) catch break;
        if (n == 0) break;
        try buf.appendSlice(arena, chunk[0..n]);
    }
    return buf.items;
}

/// Set while runBatch drives its queries: the compact stream header is the
/// batch's, written once, not each query's.
var batch_running: bool = false;

fn isOperandArg(a: [:0]const u8, operands: []const [:0]const u8) bool {
    for (operands) |op| if (op.ptr == a.ptr) return true;
    return false;
}

// A query's own "flags" come from a FILE (often written by a model): they are
// data, so they may only change WHAT matches and HOW it is reported. This is
// an allow-list on purpose: a deny-list (--exec, --cache) let `--pre CMD`
// run a command per file and `--setup` edit the agents' config from a
// queries file. Anything not listed here (actions, commands, engine knobs,
// per-call budgets, extra pattern or exclude files) is refused; the caller
// can still put it on the command line, which is theirs.

/// Long flags without a value.
const batch_long_flags = [_][]const u8{
    "ignore-case",       "invert-match",       "files-without-match", "files-with-matches",
    "count",             "count-matches",      "quiet",               "silent",
    "word-regexp",       "basic-regexp",       "extended-regexp",     "fixed-strings",
    "line-regexp",       "no-messages",        "no-line-number",      "line-number",
    "null",              "null-data",          "only-matching",       "smart-case",
    "multiline",         "multiline-dotall",   "no-multiline",        "stop-on-nonmatch",
    "passthru",          "text",               "crlf",                "no-crlf",
    "byte-offset",       "column",             "no-ignore",           "no-default-ignore",
    "no-hidden",         "no-encoding",        "heading",             "no-heading",
    "group-by-file",     "vimgrep",            "pretty",              "color",
    "colour",            "json",               "raw-output",          "provenance",
    "sort",              "deterministic",
};
/// Long flags with a value: `--name=V` or `--name V`.
const batch_long_valued = [_][]const u8{
    "after-context", "before-context", "context",      "max-count",
    "include",       "exclude",        "exclude-dir",  "include-ext",
    "exclude-ext",   "type",           "type-not",     "max-depth",
    "max-filesize",  "replace",        "nav",          "befunge",
    "encoding",      "glob",
};
/// Long flags whose value only comes after `=`.
const batch_long_eq_only = [_][]const u8{ "json", "color", "binary-files" };
/// Short flags without a value (they may be clustered: `-iw`).
const batch_short_flags = "rIEGnsxoSzUbZ0FiyvwclLqHhap";
/// Short flags with a value: the rest of the cluster or the next token.
const batch_short_valued = "tmNABCg";

fn inFlagList(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The first token of a query's "flags" that is not on the batch allow-list
/// (walked exactly as parseArgs consumes values), or null if all are allowed.
fn batchFlagNotAllowed(flags: []const []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < flags.len) : (i += 1) {
        const f = flags[i];
        // A bare word would be a path (paths go in "paths"); `--` would turn
        // the pattern into a path.
        if (f.len < 2 or f[0] != '-' or std.mem.eql(u8, f, "--")) return f;
        if (f[1] == '-') {
            const body = f[2..];
            const eq = std.mem.indexOfScalar(u8, body, '=');
            const name = if (eq) |e| body[0..e] else body;
            if (inFlagList(&batch_long_valued, name)) {
                if (eq == null) {
                    // The value is the next token; without one, parseArgs
                    // would take the batch's own `-e`.
                    if (i + 1 >= flags.len) return f;
                    i += 1;
                }
                continue;
            }
            if (eq == null and inFlagList(&batch_long_flags, name)) continue;
            if (eq != null and inFlagList(&batch_long_eq_only, name)) continue;
            return f;
        }
        var ci: usize = 1;
        while (ci < f.len) : (ci += 1) {
            const c = f[ci];
            if (std.mem.indexOfScalar(u8, batch_short_valued, c) != null) {
                if (ci + 1 == f.len) {
                    if (i + 1 >= flags.len) return f;
                    i += 1;
                }
                break;
            }
            if (std.mem.indexOfScalar(u8, batch_short_flags, c) == null) return f;
        }
    }
    return null;
}

/// The batch's error for a refused per-query flag. The token is data from the
/// queries file: it is cut and its control bytes replaced before it reaches
/// stderr or the `error` field.
fn batchFlagError(arena: Allocator, bad: []const u8) Allocator.Error![]const u8 {
    const shown = try arena.dupe(u8, bad[0..@min(bad.len, 64)]);
    for (shown) |*b| {
        if (b.* < 0x20 or b.* == 0x7f) b.* = '?';
    }
    return std.fmt.allocPrint(arena, "'{s}' is not allowed in a query's \"flags\": only flags that change what matches and how it is reported are (actions, commands and options that apply per call go on the command line)", .{shown});
}

/// Why a query's own argv cannot run inside a batch, or null if it can.
fn batchQueryProblem(vo: *const Options, gopts: *const Options) ?[]const u8 {
    if (vo.json_compact != gopts.json_compact) return "the JSON dialect (--json / --json=compact) is per call, not per query";
    if (vo.print_help or vo.print_version or vo.print_type_list) return "informational actions (--help, --version, --type-list) are not queries";
    if (vo.cache) return "--cache is not a query";
    if (vo.setup or vo.setup_undo) return "--setup is not a query";
    if (vo.exec_cmd != null) return "--exec is not allowed in a batch (its output would break the JSONL stream)";
    if (vo.pattern_files_count > 0 or vo.patterns_count != 1) return "a query has exactly one pattern: use \"pattern\", not -e / -f in \"flags\"";
    if (vo.queries_file != null) return "--queries-file cannot nest";
    if (vo.spill) return "--spill is per call: put it on the command line, not in \"flags\"";
    if (vo.max_results != null or vo.max_output_tokens != null) return "the budget is per call: put --max-results / --max-output-tokens on the command line, not in \"flags\"";
    if (vo.max_columns != null) return "--max-columns is per call: put it on the command line, not in \"flags\"";
    return null;
}

/// `--queries-file FILE|-`: every JSONL query runs in THIS process, in file
/// order, as `zgrep --json --sort <global flags> <query flags> -e PATTERN -- PATHS`.
/// Each event carries `query_id`; each query ends with `query_end`; the stream
/// ends with `summary`. Exit status: 2 if any query failed, else 0 if any
/// matched, else 1. `--sort` makes the batch deterministic, so it is
/// byte-comparable with N separate invocations (`batch_conformance.py`).
fn runBatch(
    init: std.process.Init,
    arena: Allocator,
    args: []const [:0]const u8,
    global_operands: []const [:0]const u8,
    queries_path: []const u8,
    gopts: *const Options,
) !u8 {
    const io = init.io;
    const raw_stderr = gopts.raw_output or !platform.stderrIsTty(io);
    const text: []const u8 = if (std.mem.eql(u8, queries_path, "-"))
        try readAllStdin(io, arena)
    else
        std.Io.Dir.cwd().readFileAlloc(io, queries_path, arena, .limited(64 << 20)) catch |e| {
            writePathError(init.gpa, queries_path, @errorName(e), raw_stderr);
            return 2;
        };
    var perr: batch.ParseError = undefined;
    const queries = batch.parseQueries(arena, text, &perr) catch |e| switch (e) {
        error.Invalid => {
            var detail_buf: [256]u8 = undefined;
            const detail = std.fmt.bufPrint(&detail_buf, "{d}: {s}", .{ perr.line_no, perr.what }) catch "invalid query";
            writePathError(init.gpa, queries_path, detail, raw_stderr);
            return 2;
        },
        error.OutOfMemory => return e,
    };

    // The global part of every query's argv: the command line minus
    // --queries-file, the default paths and a `--` (re-added before the paths).
    var base: std.ArrayList([:0]const u8) = .empty;
    try base.appendSlice(arena, &.{ args[0], "--json", "--sort" });
    {
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const a = args[i];
            // Batch-level options belong to the call, not to each query.
            var skip_value = false;
            var skip_self = false;
            if (std.mem.eql(u8, a, "--spill") or std.mem.startsWith(u8, a, "--spill=")) continue;
            inline for (.{ "--queries-file", "--max-results", "--max-output-tokens", "--max-columns" }) |opt| {
                if (std.mem.eql(u8, a, opt)) skip_value = true;
                if (std.mem.startsWith(u8, a, opt ++ "=")) skip_self = true;
            }
            if (skip_value) {
                i += 1;
                continue;
            }
            if (skip_self) continue;
            if (std.mem.eql(u8, a, "--")) continue;
            if (isOperandArg(a, global_operands)) continue;
            try base.append(arena, a);
        }
    }

    var em: batch.Emitter = .{
        .io = io,
        .gpa = init.gpa,
        .max_results = gopts.max_results,
        .max_output_tokens = gopts.max_output_tokens,
        .compact = gopts.json_compact,
    };
    defer em.deinit();
    try configureSpill(init, arena, gopts, &em);
    if (gopts.json_compact) _ = platform.writeStdoutRaw(io, out_json.compact_stream_header);
    em.install();
    defer em.uninstall();
    batch_running = true;
    defer batch_running = false;
    // M9: the column budget is per CALL (a query cannot set it in "flags"),
    // and it is not copied into each query's argv, so the batch installs it
    // here for the whole stream. `runSearch` only clears it outside a batch.
    out_json.max_columns = gopts.max_columns orelse 0;

    var any_error = false;
    var any_match = false;
    for (queries) |q| {
        var qarena = std.heap.ArenaAllocator.init(init.gpa);
        defer qarena.deinit();
        const qa = qarena.allocator();

        var argv: std.ArrayList([:0]const u8) = .empty;
        try argv.appendSlice(qa, base.items);
        for (q.flags) |f| try argv.append(qa, try qa.dupeZ(u8, f));
        try argv.append(qa, "-e");
        try argv.append(qa, try qa.dupeZ(u8, q.pattern));
        try argv.append(qa, "--");
        var npaths: usize = 0;
        var stdin_path = false;
        if (q.paths) |ps| {
            for (ps) |p| {
                if (std.mem.eql(u8, p, "-")) stdin_path = true;
                try argv.append(qa, try qa.dupeZ(u8, p));
                npaths += 1;
            }
        } else {
            for (global_operands) |p| {
                try argv.append(qa, p);
                npaths += 1;
            }
        }

        try em.beginQuery(q.id_json);
        var problem: ?[]const u8 = null;
        if (npaths == 0) problem = "no paths: give \"paths\" or default paths on the command line (a batch never reads stdin)";
        if (stdin_path) problem = "\"-\" (stdin) is not a path in a batch";
        // The allow-list runs on the query's own tokens BEFORE they are even
        // parsed: a flag from the file that is not on it never takes effect.
        if (problem == null) {
            if (batchFlagNotAllowed(q.flags)) |bad| problem = try batchFlagError(qa, bad);
        }
        if (problem == null) {
            var vo: Options = .{};
            if (parseArgs(qa, argv.items, &vo)) |_| {
                problem = batchQueryProblem(&vo, gopts);
            } else |_| {
                problem = if (vo.fail) |f| f.what else "invalid flags";
            }
        }
        if (problem) |why| {
            std.debug.print("zgrep: query {s}: {s}\n", .{ q.id_json, why });
            any_error = true;
            _ = try em.endQuery(2, why);
            continue;
        }
        const rc = try runSearch(init, qa, argv.items);
        if (rc == 2) any_error = true;
        if (rc == 0) any_match = true;
        _ = try em.endQuery(rc, null);
    }
    _ = try em.summary(queries.len);
    if (any_error) return 2;
    return if (any_match) 0 else 1;
}

/// True when the stdin quiet-mode probe cannot change the search's verdict.
/// A complete record makes regex anchors stable, but the default binary rule
/// can still invalidate a match if a NUL occurs in the first probe window.
const QuietStdinSafety = struct {
    binary_probe_checked: bool = false,
    binary_probe_text: bool = false,
    nul_checked: usize = scan.binary_probe_bytes,
    nul_line_start: ?usize = null,
};

fn quietStdinMatchIsSafe(data: []const u8, match_end: usize, opts: Options, safety: *QuietStdinSafety) bool {
    const encoding = scan.parseEncoding(opts.encoding) orelse .auto;
    if (scan.bomFor(data, .{ .encoding = encoding }) != null) return false;
    if (opts.binary or opts.binary_files == .binary or opts.null_data) return true;
    if (data.len < scan.binary_probe_bytes) return false;
    if (!safety.binary_probe_checked) {
        safety.binary_probe_text = scan.binaryMagic(data) == null and
            std.mem.findScalar(u8, data[0..scan.binary_probe_bytes], 0) == null;
        safety.binary_probe_checked = true;
    }
    if (!safety.binary_probe_text) return false;

    // A NUL after the probe truncates the record containing it. Earlier
    // complete records remain valid, including while the pipe stays open.
    // `data` only grows, so each byte after the binary probe needs inspection
    // once; remember the first NUL's record boundary for later reads.
    if (safety.nul_line_start == null and safety.nul_checked < data.len) {
        if (std.mem.findScalarPos(u8, data, safety.nul_checked, 0)) |nul| {
            safety.nul_line_start = if (std.mem.findScalarLast(u8, data[0..nul], '\n')) |nl|
                nl + 1
            else
                0;
        }
        safety.nul_checked = data.len;
    }
    if (safety.nul_line_start) |line_start| return match_end <= line_start;
    return true;
}

/// Search only records whose delimiter has arrived. The caller keeps `checked`
/// across reads, so a short read never becomes a synthetic start or end anchor.
fn findCompleteQuietStdinMatch(searcher: *const search.Searcher, data: []const u8, checked: *usize, separator: u8) ?usize {
    while (std.mem.indexOfScalarPos(u8, data, checked.*, separator)) |at| {
        const end = at + 1;
        // The line DFA understands LF, but -z matches a single subject
        // and its NUL terminator is never part of that subject.
        const limit = if (separator == 0) at else end;
        const record = data[checked.*..limit];
        checked.* = end;
        if (searcher.find(record, 0) != null) return end;
    }
    return null;
}

fn quietStdinEarlyProbeAllowed(opts: Options) bool {
    return opts.mode == .quiet and !opts.invert_match and !opts.pcre2 and
        opts.max_count == null and !opts.multiline and !opts.stop_on_nonmatch;
}

/// One complete zgrep invocation: parses `args` and runs it, returning the
/// exit status instead of calling `std.process.exit`, so a batch
/// (`--queries-file`, M3) can run N searches in one process. Every former
/// `exit` is a `return` at the same place; all worker threads are joined
/// before any of them (audited for M3).
pub fn runSearch(init: std.process.Init, arena: Allocator, args: []const [:0]const u8) !u8 {
    const gpa = init.gpa;
    // Per-run globals: a previous run of the same process must not leak them.
    // M9 is the exception on purpose: the column budget is per CALL, the batch
    // installs it once for the whole stream and no query can change it, so it
    // is only cleared when this search is not running inside a batch.
    scan.out_sep = '\n';
    scan.heading_mode = false;
    out_json.compact = false;
    if (!batch_running) out_json.max_columns = 0;

    var opts: Options = .{};
    const parsed = parseArgs(arena, args, &opts) catch {
        if (opts.fail) |f| {
            if (f.arg.len > 0) {
                std.debug.print("zgrep: {s}: '{s}'\n", .{ f.what, f.arg });
            } else {
                std.debug.print("zgrep: {s}\n", .{f.what});
            }
        } else {
            std.debug.print("zgrep: invalid arguments\n", .{});
        }
        std.debug.print("try 'zgrep --help' for usage\n", .{});
        return 2;
    };
    const pattern = parsed.pattern;
    const operands = parsed.operands;

    // `--help` and `--version` are answers, not diagnostics: they go to
    // stdout, like every other grep. Printing them to stderr made PowerShell
    // show a red RemoteException on a perfectly healthy run, and it aborted
    // the installer (which runs with $ErrorActionPreference = "Stop", where a
    // native command writing to stderr raises a terminating error).
    if (opts.print_help or opts.print_version) {
        if (opts.print_version) {
            _ = platform.writeStdout(init.io, std.fmt.comptimePrint("zgrep {s}\n", .{version}));
        } else {
            _ = platform.writeStdout(init.io, usage);
        }
        return 0;
    }

    // `--setup` is an action too: plan, ask, apply (setup.zig).
    if (opts.setup) {
        const home = homeDir(init) orelse {
            std.debug.print("zgrep: --setup: neither HOME nor USERPROFILE is set\n", .{});
            return 2;
        };
        const invoked = std.fs.path.stem(std.fs.path.basename(args[0]));
        var cmd: []const u8 = invoked;
        var note: ?[]const u8 = null;
        // `zgrep` is also gzip's tool on Linux: the rule names a command that
        // cannot be confused with it when one is on PATH.
        if (std.mem.eql(u8, invoked, "zgrep")) {
            const path_env = init.environ_map.get("PATH") orelse "";
            if (onPath(init.io, arena, path_env, "ziggrep")) {
                cmd = "ziggrep";
            } else if (onPath(init.io, arena, path_env, "zigrep")) {
                cmd = "zigrep";
            } else {
                note = "invoked as `zgrep`, a name gzip also uses on Linux; the rule will say `zgrep`. Install the `zigrep` name to avoid the clash.";
            }
        }
        return setup.run(init.io, gpa, home, .{
            .dry_run = opts.cache_dry_run,
            .force = opts.cache_force,
            .undo = opts.setup_undo,
            .only = opts.setup_only,
            .cmd = cmd,
            .cmd_note = note,
        });
    }

    // `--cache` is an action, not a search: it answers with the analysis and
    // the outcome of the (optional) deletion, then exits.
    if (opts.cache) {
        var roots: [16][:0]const u8 = undefined;
        var nroots: usize = 0;
        // Same resolution as --spill and --setup: on Windows the home is
        // %USERPROFILE%, and without this the roots would point at the
        // current directory and the global cache would be looked for in
        // `<cwd>/.cache/zig`.
        const home_path: []const u8 = homeDir(init) orelse {
            std.debug.print("zgrep: --cache: neither HOME nor USERPROFILE is set; use --cache-root=PATH\n", .{});
            return 2;
        };
        if (opts.cache_roots_count > 0) {
            for (opts.cache_roots[0..opts.cache_roots_count]) |r| {
                if (nroots >= roots.len) break;
                roots[nroots] = if (r.len > 1 and r[0] == '~')
                    (std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ home_path, r[1..] }, 0) catch @as([:0]const u8, @ptrCast(r)))
                else
                    @as([:0]const u8, @ptrCast(r));
                nroots += 1;
            }
        } else {
            roots[0] = std.fmt.allocPrintSentinel(arena, "{s}/Development", .{home_path}, 0) catch ".";
            nroots = 1;
        }
        const code = clean.run(init.io, gpa, home_path, .{
            .roots = roots[0..nroots],
            .include_global = opts.cache_include_global,
            .include_out = opts.cache_include_out,
            .depth = opts.cache_depth,
            .dry_run = opts.cache_dry_run,
            .force = opts.cache_force,
        });
        return code;
    }

    // `--type-list` is an answer too: the registry, on stdout, exit 0.
    if (opts.print_type_list) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(gpa);
        types.writeList(&buf, gpa) catch {
            std.debug.print("zgrep: out of memory\n", .{});
            return 2;
        };
        _ = platform.writeStdout(init.io, buf.items);
        return 0;
    }

    // From here on it is a search: fix the JSON dialect for this run, and in
    // compact mode open the stream with its schema header (a batch writes it
    // once for the whole call).
    out_json.compact = opts.json and opts.json_compact;
    // M9: the column budget comes from this command line, EXCEPT inside a
    // batch: there it is per CALL (the batch installed it before the queries
    // and no query's argv carries it), so the batch value stands.
    out_json.max_columns = if (batch_running) out_json.max_columns else (opts.max_columns orelse 0);
    platform.stdout_prefix_pending.store(false, .release);
    if (out_json.compact and !batch_running) {
        // Lazily: written before the first output line, never on an empty run.
        platform.stdout_prefix = out_json.compact_stream_header;
        platform.stdout_prefix_pending.store(true, .release);
    }

    if (opts.threads == 0) {
        if (init.environ_map.get("ZIGREP_THREADS") orelse
            init.environ_map.get("ZGREP_THREADS") orelse
            init.environ_map.get("THREADS")) |val|
        {
            if (parseCount(val)) |t| {
                // An out-of-range value is a hard error, not something to
                // silently ignore: it would explode the worker pool.
                if (t > max_threads) {
                    std.debug.print("zgrep: {s}: thread count out of range (max {d})\n", .{ val, max_threads });
                    return 2;
                }
                opts.threads = t;
            }
        }
    }

    // Escape terminal control sequences only when writing to an interactive TTY
    // (unless the user explicitly opts out with `--raw-output`). Pipes and
    // redirected files always preserve raw bytes for grep/rg compatibility.
    const raw_stdout = opts.raw_output or !platform.stdoutIsTty(init.io);
    const raw_stderr = opts.raw_output or !platform.stderrIsTty(init.io);

    // Patterns come from -e, from -f files, or from the first positional.
    // With -f an empty file means "select nothing", which `build` models with
    // the `.never` kind.
    var pattern_list: std.ArrayListUnmanaged([]const u8) = .empty;
    defer pattern_list.deinit(arena);
    if (opts.patterns_count > 0 or opts.pattern_files_count > 0) {
        pattern_list.appendSlice(arena, opts.patterns[0..opts.patterns_count]) catch return usage_error.Usage;
        for (opts.pattern_files[0..opts.pattern_files_count]) |pf| {
            readPatternFile(arena, init.io, pf, &pattern_list) catch |err| {
                if (!opts.no_messages) {
                    writePathError(gpa, pf, @errorName(err), raw_stderr);
                }
                return 2;
            };
        }
    } else {
        pattern_list.append(arena, pattern) catch return usage_error.Usage;
    }
    const patterns: []const []const u8 = pattern_list.items;
    for (patterns) |pp| {
        if (std.mem.indexOfScalar(u8, pp, '\n') != null) {
            std.debug.print("zgrep: patterns containing a newline are not supported\n", .{});
            return 2;
        }
    }
    // No path operand means "read standard input" (GNU grep semantics, added
    // upstream with the Grupo 1 work). When stdin is an interactive terminal
    // there is nothing to read, so report the usage error instead of hanging.
    if (operands.len == 0) {
        const stdin_is_tty = std.Io.File.stdin().isTty(init.io) catch false;
        if (stdin_is_tty) {
            std.debug.print("{s}zgrep: no path\n", .{usage});
            return 2;
        }
    }

    const show_path: bool = if (opts.show_path) |v|
        v
    else
        !(operands.len == 1 and isRegularFile(init.io, operands[0]));

    // `--exec` needs to know WHICH files matched, which only the ordered
    // path keeps; the streaming pipeline reports a single boolean. For v1 the
    // exec therefore runs on the sorted path, after the scan. This changes
    // nothing about the bytes read, only the order the commands run in.
    if (opts.exec_cmd != null and !opts.sort) opts.sort = true;
    // `--heading` groups by file, and the streaming path emits in completion
    // order: two files' groups would interleave and a header would point at
    // the wrong cluster. rg keeps the argument order, which is what --sort
    // reproduces.
    if (opts.heading and !opts.sort) opts.sort = true;
    // --pre also runs per file, so it needs the ordered path.
    if (opts.pre_cmd != null and !opts.sort) opts.sort = true;
    // find -exec has no normal output. The quiet early-exits below are what
    // make `-q` fast, but they would stop the scan at the FIRST match and the
    // command would never reach the other files, so they stay off with --exec.
    if (opts.exec_cmd != null) opts.mode = .quiet;

    const t0 = nowMonotonicNs(init.io);

    // `-S`: insensitive unless some pattern has an uppercase letter (rg rule).
    if (opts.smart_case and !opts.ignore_case) {
        var has_upper = false;
        for (patterns) |pat| {
            if (patternHasUpper(pat)) {
                has_upper = true;
                break;
            }
        }
        if (!has_upper) opts.ignore_case = true;
    }
    // `--binary-files=text` is exactly `-a`; `without-match` is the default.
    if (opts.binary_files == .text) opts.binary = true;

    const build_opts: search.BuildOptions = .{
        .algo = opts.algo,
        .fixed = opts.fixed,
        .icase = opts.ignore_case,
        .word = opts.word,
        .line = opts.line_regexp,
        .crlf = opts.crlf,
        .basic = opts.basic_regexp,
        .multiline = opts.multiline,
        .dotall = opts.multiline_dotall,
        .null_data = opts.null_data,
    };
    var perl: ?PcreProgram = null;
    defer if (have_pcre2) {
        if (perl) |*program| program.deinit();
    };
    const searcher = if (opts.pcre2) blk: {
        if (!have_pcre2) {
            std.debug.print("zgrep: -P requires PCRE2 support (rebuild with zig build -Dpcre2=true)\n", .{});
            return 2;
        }
        perl = PcreProgram.compile(arena, patterns, build_opts) catch |err| {
            if (err == error.OutOfMemory) std.debug.print("zgrep: out of memory\n", .{});
            return 2;
        };
        break :blk perl.?.searcher(build_opts);
    } else search.build(gpa, patterns, build_opts) catch |e| switch (e) {
        error.BadRegex => {
            std.debug.print("zgrep: invalid regex: {s}\n", .{@import("regex.zig").last_error});
            return 2;
        },
        error.OutOfMemory => {
            std.debug.print("zgrep: out of memory\n", .{});
            return 2;
        },
    };

    // Output separator is per-run, not per-line. Set BEFORE the stdin branch,
    // which returns early: `-z` on stdin used to print '\n'-separated records
    // (hidden while every NUL-containing stdin was misreported as binary).
    scan.out_sep = if (opts.null_data) 0 else '\n';

    const is_stdin = operands.len == 0 or (operands.len == 1 and std.mem.eql(u8, operands[0], "-"));
    if (is_stdin) {
        var stdin_buf: std.ArrayList(u8) = .empty;
        defer stdin_buf.deinit(gpa);
        var stdin_read_error: ?[]const u8 = null;
        var quiet_checked: usize = 0;
        var quiet_match_end: ?usize = null;
        var quiet_safety: QuietStdinSafety = .{};
        // Pre-reserve capacity if stdin is redirected from a file with known size
        if (std.Io.File.stdin().stat(init.io) catch null) |st| {
            if (st.size > 0) stdin_buf.ensureTotalCapacity(gpa, @intCast(st.size)) catch {};
        }

        const stdin_file = std.Io.File.stdin();
        var chunk: [128 * 1024]u8 = undefined;
        while (true) {
            const rr = stdin_file.readStreaming(init.io, &.{chunk[0..]}) catch |err| {
                if (err == error.EndOfStream) break;
                stdin_read_error = @errorName(err);
                break;
            };
            if (rr == 0) break;
            try stdin_buf.appendSlice(gpa, chunk[0..rr]);
            if (quietStdinEarlyProbeAllowed(opts)) {
                const separator: u8 = if (opts.null_data) 0 else '\n';
                // An incomplete record may span many reads. Only revisit
                // its prefix once a delimiter actually arrives.
                if (quiet_match_end == null and std.mem.indexOfScalar(u8, chunk[0..rr], separator) != null) {
                    quiet_match_end = findCompleteQuietStdinMatch(&searcher, stdin_buf.items, &quiet_checked, separator);
                }
                if (quiet_match_end) |match_end| {
                    if (quietStdinMatchIsSafe(stdin_buf.items, match_end, opts, &quiet_safety)) return 0;
                }
            }
        }
        if (stdin_read_error) |err| {
            if (!opts.no_messages) writePathError(gpa, "(standard input)", err, raw_stderr);
        }

        const scan_cfg = scan.ScanConfig{
            .invert = opts.invert_match,
            .max_count = opts.max_count,
            .before_context = opts.before_context,
            .after_context = opts.after_context,
            .show_line_no = opts.show_line_no,
            .null_filename = opts.null_filename,
            .only_matching = opts.only_matching,
            .column = opts.column,
            .color = opts.color == .always,
            .replace = opts.replace,
            .passthru = opts.passthru,
            .byte_offset = opts.byte_offset,
            .crlf = opts.crlf,
            .heading = false, // stdin is a single stream: no header ever
            .vimgrep = opts.vimgrep,
            .null_data = opts.null_data,
            .multiline = opts.multiline,
            .stop_on_nonmatch = opts.stop_on_nonmatch,
            .encoding = scan.parseEncoding(opts.encoding) orelse .auto,
            .json = opts.json,
            .raw_output = raw_stdout,
            .provenance = opts.provenance,
            .binary_report = binaryReport(opts.binary_files),
        };
        const path_label = "(standard input)";
        const show_p = opts.show_path orelse false;

        const data = stdin_buf.items;
        // Same rule as files (scan.searchBytes): a NUL in the first probe
        // window means binary unless -a, a UTF-16 decoding, or --null-data
        // (where NUL is the record separator); a later NUL ends the text. A
        // binary input is treated as NOT matching (`--binary-files=
        // without-match`, the default): no lines, `-c` prints 0, rc 1. This
        // used to print "Binary file (standard input) matches" and return 0
        // WITHOUT searching, so any binary stdin "matched" every pattern
        // (M11 round 2, R24).
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);

        const ts = scan.searchBytes(gpa, data, &searcher, path_label, show_p, opts.mode, opts.binary, scan_cfg, &out) catch {
            return 2;
        };
        if (have_pcre2 and perl != null and perl.?.failed()) return 2;
        const br = ts.br;

        // stdin uses the same once-per-file emitter as files: the hand-written
        // copy printed `-c` as text under --json and nothing for
        // --count-matches.
        const stdin_rows_end = out.items.len;
        if (scan.emitOncePerFile(&out, gpa, path_label, show_p, opts.mode, .{ .matched = br.matched, .lines = br.lines, .matches = br.matches }, opts.null_filename, opts.json, raw_stdout)) |_| return 2;

        // Same rule as files (scan.finishFile): compact needs the header only in
        // front of line rows; -c/-l rows carry their own path.
        const stdin_prov = opts.provenance and !(ts.binary and ts.searched == 0);
        if (opts.json and out.items.len > 0 and (stdin_prov or (opts.json_compact and stdin_rows_end > 0 and !ts.binary))) {
            // stdin: the hash is of the bytes read (raw, before any UTF-16
            // decode); there is no file, so no mtime.
            try scan.insertFileHeader(&out, gpa, path_label, 0, data, .stdin, null, stdin_prov);
        }
        if (out.items.len > 0 and opts.mode != .quiet) {
            _ = platform.writeStdout(init.io, out.items);
        }

        const is_hit = if (opts.mode == .files_without_match) !br.matched else br.matched;
        if (stdin_read_error != null and !(opts.mode == .quiet and br.matched)) return 2;
        return if (is_hit) 0 else 1;
    }

    const cpu_count: usize = @max(1, std.Thread.getCpuCount() catch 4);
    const worker_count: usize = if (opts.threads != 0) @max(1, opts.threads) else cpu_count;

    // Check operands validity
    var valid_operands: std.ArrayList([:0]const u8) = .empty;
    var had_error = false;
    var all_files = true;
    for (operands) |op| {
        const info = vfs.statFile(init.io, op, .{}) catch |err| {
            if (!opts.no_messages) writePathError(gpa, op, @errorName(err), raw_stderr);
            had_error = true;
            continue;
        };
        if (info.kind != .directory and info.kind != .file) continue;
        // Depth zero includes explicit files, but never opens a directory.
        // Both walkers use zero internally for unlimited traversal.
        if (info.kind == .directory and opts.max_depth == 0) continue;
        if (info.kind != .file) all_files = false;
        try valid_operands.append(arena, op);
    }
    // Several explicit FILES are answered in argument order, like GNU grep
    // (and like rg in practice). The streaming swarm pops its work LIFO, so
    // `zgrep pat a b c` used to print c, b, a: an agent that zips the output
    // with its own argument list got it backwards. Directories keep the
    // streaming path (rg does not promise an order there either; --sort does).
    if (valid_operands.items.len > 1 and all_files) opts.sort = true;

    if (valid_operands.items.len == 0) return if (had_error) 2 else 1;

    // rg prints the header only with more than one input: with a single
    // file it would waste a line. The rule is about the FILES, not about the
    // operands: `zgrep --heading pat dir/` prints the header even when the
    // directory holds one file, because that is what rg does. The file list
    // is only known on the ordered path, and `--heading` forces it.
    // Output separator is per-run, not per-line.
    scan.out_sep = if (opts.null_data) 0 else '\n';

    // --- Kamikaze Scout & Streaming Dataflow Path (Default) ----------------
    if (!opts.sort) {
        var k_stats: kamikaze.KamikazeStats = .{};
    var engine_state: io_engine.State = .{};
        var filter_engine = filter.FilterEngine.init(gpa);
        defer filter_engine.deinit();

        filter_engine.no_ignore = opts.no_ignore;
        filter_engine.use_defaults = !opts.no_default_ignore and !opts.no_ignore;
        filter_engine.skip_hidden = opts.skip_hidden;
        // Path globs (`--include='src/**/*.ts'`) are relative to the operand.
        filter_engine.roots = valid_operands.items;

        for (opts.exclude_dirs[0..opts.exclude_dirs_count]) |d| {
            try filter_engine.addExcludedDirs(d);
        }
        for (opts.exclude_exts[0..opts.exclude_exts_count]) |e| {
            try filter_engine.addExcludedExts(e);
        }
        for (opts.include_exts[0..opts.include_exts_count]) |e| {
            try filter_engine.addIncludedExts(e);
        }
        try applyGlobs(init.io, arena, &filter_engine, &opts);
        applyTypes(&filter_engine, &opts);

        // The upward `.dataignore` / `.gitignore` walk is *not* done here: the
        // pipeline defers it until it knows the tree is too big for the
        // zero-thread micro-tree fast path.

        const scan_cfg = scan.ScanConfig{
            .invert = opts.invert_match,
            .max_count = opts.max_count,
            .before_context = opts.before_context,
            .after_context = opts.after_context,
            .show_line_no = opts.show_line_no,
            .null_filename = opts.null_filename,
            .only_matching = opts.only_matching,
            .column = opts.column,
            .color = opts.color == .always,
            .replace = opts.replace,
            .passthru = opts.passthru,
            .byte_offset = opts.byte_offset,
            .crlf = opts.crlf,
            // `--heading` forces the ordered path (see above), so it can never
            // be on here.
            .heading = false,
            .vimgrep = opts.vimgrep,
            .null_data = opts.null_data,
            .multiline = opts.multiline,
            .stop_on_nonmatch = opts.stop_on_nonmatch,
            .encoding = scan.parseEncoding(opts.encoding) orelse .auto,
            .json = opts.json,
            .raw_output = raw_stdout,
            .provenance = opts.provenance,
            .binary_report = binaryReport(opts.binary_files),
        };

        var run_diag: kamikaze.RunDiag = .{
            .no_messages = opts.no_messages,
            .raw_stderr = raw_stderr,
        };
        const matched = kamikaze.runKamikazePipeline(
            init.io,
            gpa,
            &searcher,
            valid_operands.items,
            &filter_engine,
            opts.nav_plan,
            opts.mode,
            opts.binary,
            show_path,
            scan_cfg,
            worker_count,
            &k_stats,
            opts.use_uring,
            opts.force_swarm,
            micro_tree_max_bytes,
            opts.io_engine_mode,
            &engine_state,
            opts.max_depth orelse 0,
            opts.max_filesize,
            &run_diag,
        ) catch |err| {
            std.debug.print("zgrep: kamikaze failed: {s}\n", .{@errorName(err)});
            return 2;
        };

        const t1 = nowMonotonicNs(init.io);
        if (opts.show_stats) {
            const elapsed_ns: u64 = if (t1 > t0) @intCast(t1 - t0) else 1;
            const elapsed_s: f64 = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
            const mb_s: f64 = if (elapsed_s > 0)
                (@as(f64, @floatFromInt(k_stats.bytes_scanned)) / (1024.0 * 1024.0)) / elapsed_s
            else
                0;
            std.debug.print(
                "kamikaze: dirs={d} files={d} bytes={d} matched_files={d} matched_lines={d} threads={d} micro_path={s} io_engine={s} probe_hits={d} probe_misses={d} elapsed_s={d:.4} throughput_MBps={d:.1}\n",
                .{
                    k_stats.dirs_scouted,
                    k_stats.files_scanned,
                    k_stats.bytes_scanned,
                    k_stats.matched_files,
                    k_stats.matched_lines,
                    if (k_stats.workers != 0) k_stats.workers else 1,
                    if (k_stats.micro_path) "yes" else "no",
                    if (k_stats.micro_path) "micro" else if (k_stats.io_engine_uring) "uring" else "sync",
                    k_stats.probe_hits,
                    k_stats.probe_misses,
                    elapsed_s,
                    mb_s,
                },
            );
            printBinaryStats();
        }

        // POSIX/GNU grep (and rg): with -q a match wins over an error, so
        // `zgrep -q pat present missing` is 0, not 2. --exec also runs in
        // quiet mode but keeps "any error is 2".
        if (have_pcre2 and perl != null and perl.?.failed()) return 2;
        if (matched and opts.mode == .quiet and opts.exec_cmd == null) return 0;
        // A file or directory the swarm could not read, or a failed write to
        // stdout, is exit 2 like GNU grep (it used to be a silent 0/1).
        if (had_error or run_diag.failed()) return 2;
        if (matched) return 0;
        return 1;
    }

    // --- collect the file list (deterministic sorted walk with filter engine) -
    var filter_engine = filter.FilterEngine.init(gpa);
    defer filter_engine.deinit();

    filter_engine.no_ignore = opts.no_ignore;
    filter_engine.use_defaults = !opts.no_default_ignore and !opts.no_ignore;
    filter_engine.skip_hidden = opts.skip_hidden;
    filter_engine.roots = valid_operands.items;

    for (opts.exclude_dirs[0..opts.exclude_dirs_count]) |d| {
        try filter_engine.addExcludedDirs(d);
    }
    for (opts.exclude_exts[0..opts.exclude_exts_count]) |e| {
        try filter_engine.addExcludedExts(e);
    }
    for (opts.include_exts[0..opts.include_exts_count]) |e| {
        try filter_engine.addIncludedExts(e);
    }
    try applyGlobs(init.io, arena, &filter_engine, &opts);
    applyTypes(&filter_engine, &opts);
    filter_engine.loadIgnoreFiles(init.io, valid_operands.items);

    var files: std.ArrayList([:0]const u8) = .empty;
    var open_policies: std.ArrayList(vfs.OpenPolicy) = .empty;
    for (valid_operands.items) |op| {
        const info = vfs.statFile(init.io, op, .{}) catch |err| {
            if (!opts.no_messages) writePathError(gpa, op, @errorName(err), raw_stderr);
            had_error = true;
            continue;
        };
        if (info.kind == .directory) {
            walk.walk(init.io, arena, &.{op}, &files, &open_policies, &filter_engine, opts.nav_plan, opts.max_depth orelse 0, opts.max_filesize) catch |err| {
                if (!opts.no_messages) writePathError(gpa, op, walkErrName(err), raw_stderr);
                had_error = true;
            };
        } else if (info.kind == .file) {
            const metadata = vfs.stat(init.io, op, true) orelse {
                if (!opts.no_messages) writePathError(gpa, op, eName(.IO), raw_stderr);
                had_error = true;
                continue;
            };
            files.append(arena, op) catch {
                if (!opts.no_messages) writePathError(gpa, op, eName(.NOMEM), raw_stderr);
                had_error = true;
                continue;
            };
            open_policies.append(arena, .{
                .expected_identity = metadata.identity,
                .follow_final_symlink = true,
            }) catch {
                _ = files.pop();
                if (!opts.no_messages) writePathError(gpa, op, eName(.NOMEM), raw_stderr);
                had_error = true;
            };
        }
    }

    // rg prints the path as a header line instead of a per-line prefix, and
    // only when the path would be printed AT ALL: one explicit file and no
    // `-H` means no path and therefore no header, while a directory (even
    // with a single file inside) or `-H` means a header. That is exactly the
    // `show_path` rule, so the header follows the path.
    const heading_on = headingOn(opts.heading, show_path);
    scan.heading_mode = heading_on;

    const slots: []Slot = try gpa.alloc(Slot, files.items.len);
    defer gpa.free(slots);
    for (slots) |*s| s.* = .{};

    // `--exec`: which files matched, so the command can run on them.
    var exec_matched: []bool = &.{};
    var exec_buf: []bool = &.{};
    defer if (exec_buf.len > 0) gpa.free(exec_buf);
    if (opts.exec_cmd) |_| {
        const allocd: ?[]bool = gpa.alloc(bool, files.items.len) catch null;
        if (allocd) |m| {
            @memset(m, false);
            exec_buf = m;
            exec_matched = m;
        }
    }

    // Lazy thread spawning: clone()ing a pool costs more than reading a small
    // tree (measured: ~2 ms vs ~0.3 ms for 8 files), so the main thread runs
    // small jobs alone and only wakes the pool past this many files.
    const spawn_threshold = 32;
    const use_threads = worker_count > 1 and files.items.len > spawn_threshold;
    // Never more workers than files; `--stats` reports what really ran.
    var used_workers: usize = if (use_threads) @min(worker_count, files.items.len) else 1;
    // Quiet mode buffers no output, so it needs no run-ahead limit at all —
    // otherwise the cursor would never advance and the workers would deadlock.
    const window: usize = if (opts.mode == .quiet) std.math.maxInt(usize) else 128;

    var ctx: Ctx = .{
        .io = init.io,
        .files = files.items,
        .open_policies = open_policies.items,
        .slots = slots,
        .searcher = &searcher,
        .mode = opts.mode,
        .show_path = show_path,
        .binary = opts.binary,
        .scan_config = .{
            .invert = opts.invert_match,
            .max_count = opts.max_count,
            .before_context = opts.before_context,
            .after_context = opts.after_context,
            .show_line_no = opts.show_line_no,
            .null_filename = opts.null_filename,
            .only_matching = opts.only_matching,
            .column = opts.column,
            .color = opts.color == .always,
            .replace = opts.replace,
            .passthru = opts.passthru,
            .byte_offset = opts.byte_offset,
            .crlf = opts.crlf,
            .heading = heading_on,
            .vimgrep = opts.vimgrep,
            .null_data = opts.null_data,
            .multiline = opts.multiline,
            .stop_on_nonmatch = opts.stop_on_nonmatch,
            .encoding = scan.parseEncoding(opts.encoding) orelse .auto,
            .json = opts.json,
            .raw_output = raw_stdout,
            .provenance = opts.provenance,
            .binary_report = binaryReport(opts.binary_files),
        },
        .gpa = gpa,
        .window = window,
        .exec_mode = opts.exec_cmd != null,
        .pre_cmd = opts.pre_cmd orelse "",
        .pre_glob = opts.pre_glob,
        .arena = arena,
    };

    var out: Out = .{ .io = init.io };
    const main_scratch = gpa.alloc(u8, default_scratch_bytes) catch null;
    defer if (main_scratch) |s| gpa.free(s);

    // GNU grep and ripgrep separate disjoint context groups from different
    // files with a `--' line; keep that so context output is identical.
    const context_mode = opts.mode == .lines and (opts.before_context > 0 or opts.after_context > 0);
    var prev_emitted = false;

    if (!use_threads) {
        var idx: usize = 0;
        while (idx < files.items.len) : (idx += 1) {
            if (opts.mode == .quiet and opts.exec_cmd == null and ctx.found.load(.acquire)) break;
            scanOne(&ctx, idx, main_scratch);
            if (idx < exec_matched.len) exec_matched[idx] = slots[idx].matched;
            if (opts.mode != .quiet) {
                if (slots[idx].buf.items.len > 0) {
                    // Igual que en el camino con hilos: separador de grupos y
                    // blanco de heading son decoracion de texto, no de JSON.
                    if (context_mode and prev_emitted and !opts.json) out.writeAll("--\n");
                    if (heading_on and prev_emitted and !opts.json) out.writeAll("\n");
                    out.writeAll(slots[idx].buf.items);
                    prev_emitted = true;
                }
                slots[idx].buf.deinit(gpa);
                slots[idx].buf = .empty;
            }
        }
        out.flush();
    } else {
        // -q probe: scan the first few files on this thread while nothing
        // else exists yet; a hit exits without ever spawning a worker.
        if (opts.mode == .quiet and opts.exec_cmd == null) {
            const probe = @min(@as(usize, 3), files.items.len);
            var k: usize = 0;
            while (k < probe and !ctx.found.load(.acquire)) : (k += 1) scanOne(&ctx, k, main_scratch);
            ctx.next.store(k, .release);
            if (have_pcre2 and perl != null and perl.?.failed()) return 2;
            if (ctx.found.load(.acquire)) return 0;
        }
        var helpers = kamikaze.Helpers.start(gpa, used_workers, worker, &ctx);
        defer helpers.join(gpa);
        used_workers = helpers.workers();

        if (opts.mode == .quiet and opts.exec_cmd == null) {
            worker(&ctx);
        } else {
            // Emit in file order while workers run ahead, helping with the
            // work instead of idling.
            var w: usize = 0;
            var miss: usize = 0;
            while (w < slots.len) {
                if (slots[w].ready.load(.acquire)) {
                    if (w < exec_matched.len) exec_matched[w] = slots[w].matched;
                    if (slots[w].buf.items.len > 0) {
                        // El separador de grupos y la linea en blanco de
                        // `--heading` son decoracion de TEXTO: en modo JSON
                        // rompen el stream (cazado por el diferencial de M1:
                        // una linea "--" entre los eventos de dos ficheros).
                        if (context_mode and prev_emitted and !opts.json) out.writeAll("--\n");
                        if (heading_on and prev_emitted and !opts.json) out.writeAll("\n");
                        out.writeAll(slots[w].buf.items);
                        prev_emitted = true;
                    }
                    slots[w].buf.deinit(gpa);
                    slots[w].buf = .empty;
                    ctx.emit_cursor.store(w + 1, .release);
                    w += 1;
                    miss = 0;
                    continue;
                }
                // Only claim an index we are actually going to scan: a
                // claimed-but-skipped index would never become ready.
                if (ctx.next.load(.monotonic) -| ctx.emit_cursor.load(.acquire) < window) {
                    const idx = ctx.next.fetchAdd(1, .monotonic);
                    if (idx < slots.len) {
                        scanOne(&ctx, idx, main_scratch);
                        if (idx < exec_matched.len) exec_matched[idx] = slots[idx].matched;
                        miss = 0;
                        continue;
                    }
                }
                miss += 1;
                if (miss >= 8) {
                    sleepBrief(init.io);
                    miss = 0;
                } else {
                    std.Thread.yield() catch {};
                }
            }
            out.flush();
        }
    }

    if (out.err) |e| {
        std.debug.print("zgrep: write: {s}\n", .{eName(e)});
        had_error = true;
    }

    // --- aggregate ---------------------------------------------------------
    var stats_err: usize = 0;
    var stats_files: usize = 0;
    var stats_bytes: usize = 0;
    var stats_matched_files: usize = 0;
    var stats_matched_lines: usize = 0;
    for (slots, 0..) |*s, i| {
        if (s.err) |e| {
            if (!opts.no_messages) writePathError(gpa, ctx.files[i], eName(e), raw_stderr);
            stats_err += 1;
        } else if (s.done) {
            stats_files += 1;
            stats_bytes += s.bytes;
            const is_hit = if (ctx.mode == .files_without_match) !s.matched else s.matched;
            if (is_hit) {
                stats_matched_files += 1;
                stats_matched_lines += s.lines;
            }
        }
        s.buf.deinit(gpa);
        s.buf = .empty;
    }

    if (have_pcre2 and perl != null and perl.?.failed()) return 2;
    // `--exec`: run the command on every file that matched. A non-zero child
    // exit is an error (grep's exit 2 slot), never a "no match".
    var exec_failed = false;
    if (opts.exec_cmd) |tmpl| {
        if (exec_matched.len > 0) {
            if (!runExecAll(init.io, gpa, files.items, exec_matched, tmpl, opts.no_messages, raw_stderr)) {
                exec_failed = true;
            }
        }
    }

    const t1 = nowMonotonicNs(init.io);
    if (opts.show_stats) {
        const elapsed_ns: u64 = t1 -| t0;
        const secs = @as(f64, @floatFromInt(elapsed_ns)) / 1e9;
        const mbps = if (secs > 0) @as(f64, @floatFromInt(stats_bytes)) / secs / 1e6 else 0;
        std.debug.print(
            "zgrep-stats: files={d} bytes={d} matched_files={d} matched_lines={d} errors={d} threads={d} elapsed_s={d:.4} throughput_MBps={d:.1}\n",
            .{ stats_files, stats_bytes, stats_matched_files, stats_matched_lines, stats_err, used_workers, secs, mbps },
        );
        printBinaryStats();
    }

    if (exec_failed) return 2;
    // -q: a match wins over an error (GNU grep, rg); see the streaming path.
    if (stats_matched_files > 0 and opts.mode == .quiet and opts.exec_cmd == null) return 0;
    if (had_error or stats_err > 0) return 2;
    if (stats_matched_files > 0) return 0;
    return 1;
}

fn walkErrName(err: walk.Error) []const u8 {
    return switch (err) {
        error.OutOfMemory => eName(.NOMEM),
        error.OpenFailed => eName(.ACCES),
        error.ReadFailed => eName(.IO),
        error.TooDeep => eName(.LOOP),
    };
}

fn isRegularFile(io: std.Io, path: [:0]const u8) bool {
    const info = vfs.statFile(io, path, .{}) catch return false;
    return info.kind == .file;
}

// ---------------------------------------------------------------------------

test "parseArgs: pattern and operands after clustered short options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var opts: Options = .{};
    const args = [_][:0]const u8{ "zgrep", "-rnF", "pat", "dir1", "dir2" };
    const p = try parseArgs(arena.allocator(), &args, &opts);
    try std.testing.expectEqualStrings("pat", p.pattern);
    try std.testing.expectEqual(@as(usize, 2), p.operands.len);
    try std.testing.expectEqual(Mode.lines, opts.mode);
    try std.testing.expectEqual(Algo.auto, opts.algo);
}

test "parseArgs: -c, -l, -q select modes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-c", "p", "d" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(Mode.count, o.mode);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-l", "p", "d" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(Mode.files, o.mode);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-q", "p", "d" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(Mode.quiet, o.mode);
    }
}

test "quiet stdin probes only complete records, not read fragments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    inline for (.{ "foo$", "^bar" }) |pattern| {
        const searcher = try search.build(gpa, &.{pattern}, .{});
        var checked: usize = 0;
        try std.testing.expect(findCompleteQuietStdinMatch(&searcher, "foo", &checked, '\n') == null);
        try std.testing.expect(findCompleteQuietStdinMatch(&searcher, "foobar\n", &checked, '\n') == null);
    }

    const end_anchor = try search.build(gpa, &.{"foo$"}, .{});
    var checked: usize = 0;
    try std.testing.expectEqual(@as(?usize, 4), findCompleteQuietStdinMatch(&end_anchor, "foo\n", &checked, '\n'));

    const start_anchor = try search.build(gpa, &.{"^bar"}, .{});
    checked = 0;
    try std.testing.expectEqual(@as(?usize, 8), findCompleteQuietStdinMatch(&start_anchor, "foo\nbar\n", &checked, '\n'));
}

test "quiet stdin probe joins split patterns and handles CRLF records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();

    const split_pattern = try search.build(gpa, &.{"needle"}, .{});
    var checked: usize = 0;
    try std.testing.expect(findCompleteQuietStdinMatch(&split_pattern, "prefix nee", &checked, '\n') == null);
    try std.testing.expectEqual(@as(usize, 0), checked);
    try std.testing.expectEqual(@as(?usize, 14), findCompleteQuietStdinMatch(&split_pattern, "prefix needle\n", &checked, '\n'));

    const crlf_line = try search.build(gpa, &.{"foo$"}, .{ .crlf = true });
    checked = 0;
    try std.testing.expectEqual(@as(?usize, 5), findCompleteQuietStdinMatch(&crlf_line, "foo\r\n", &checked, '\n'));

    const empty_crlf_line = try search.build(gpa, &.{"^$"}, .{ .crlf = true });
    checked = 0;
    try std.testing.expectEqual(@as(?usize, 2), findCompleteQuietStdinMatch(&empty_crlf_line, "\r\n", &checked, '\n'));
}

test "quiet stdin excludes the NUL separator from -z matches" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const extra = try search.build(arena.allocator(), &.{"^foo.$"}, .{ .null_data = true });
    const exact = try search.build(arena.allocator(), &.{"^foo$"}, .{ .null_data = true });
    var checked: usize = 0;
    try std.testing.expect(findCompleteQuietStdinMatch(&extra, "foo\x00", &checked, 0) == null);
    checked = 0;
    try std.testing.expectEqual(@as(?usize, 4), findCompleteQuietStdinMatch(&exact, "foo\x00", &checked, 0));
}

test "quiet stdin early success respects binary probe, BOM, -z and -m0" {
    var opts: Options = .{ .mode = .quiet };
    var safety: QuietStdinSafety = .{};
    try std.testing.expect(!quietStdinMatchIsSafe("foo\n", 4, opts, &safety));

    opts.binary = true;
    try std.testing.expect(quietStdinMatchIsSafe("foo\n", 4, opts, &safety));
    opts.binary = false;
    opts.null_data = true;
    try std.testing.expect(quietStdinMatchIsSafe("foo\x00", 4, opts, &safety));
    opts.null_data = false;

    var probe: [scan.binary_probe_bytes + 2]u8 = undefined;
    @memset(&probe, 'x');
    @memcpy(probe[0..4], "foo\n");
    safety = .{};
    try std.testing.expect(quietStdinMatchIsSafe(&probe, 4, opts, &safety));
    try std.testing.expectEqual(probe.len, safety.nul_checked);
    probe[20] = 0;
    safety = .{};
    try std.testing.expect(!quietStdinMatchIsSafe(&probe, 4, opts, &safety));
    probe[20] = 'x';
    probe[scan.binary_probe_bytes] = 0;
    probe[scan.binary_probe_bytes + 1] = '\n';
    safety = .{};
    try std.testing.expect(quietStdinMatchIsSafe(&probe, 4, opts, &safety));
    try std.testing.expectEqual(@as(?usize, 4), safety.nul_line_start);
    try std.testing.expect(!quietStdinMatchIsSafe(&probe, probe.len, opts, &safety));
    try std.testing.expectEqual(probe.len, safety.nul_checked);

    probe[0] = 0xff;
    probe[1] = 0xfe;
    safety = .{};
    try std.testing.expect(!quietStdinMatchIsSafe(&probe, 4, opts, &safety));

    opts.max_count = 0;
    try std.testing.expect(!quietStdinEarlyProbeAllowed(opts));
}

test "parseArgs: -j takes the rest of the cluster or the next argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-cj4", "p", "d" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 4), o.threads);
        try std.testing.expectEqual(Mode.count, o.mode);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-j", "7", "p", "d" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 7), o.threads);
    }
}

test "parseArgs: long options" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o: Options = .{};
    const a = [_][:0]const u8{ "zgrep", "--algo=bmh", "--threads=3", "--stats", "p", "d" };
    _ = try parseArgs(arena.allocator(), &a, &o);
    try std.testing.expectEqual(Algo.bmh, o.algo);
    try std.testing.expectEqual(@as(usize, 3), o.threads);
    try std.testing.expect(o.show_stats);
}

test "parseArgs: an absurd thread count is a usage error, not a worker-pool bomb" {
    // Regression: `-j 18446744073709551615` used to reach the spawn loop,
    // which then created and joined threads forever, pinning the machine at
    // 100% CPU. Found by the adversarial fuzzer on Windows.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cases = [_][]const [:0]const u8{
        &.{ "zgrep", "-j", "18446744073709551615", "p", "d" },
        &.{ "zgrep", "--threads=18446744073709551615", "p", "d" },
        &.{ "zgrep", "--threads", "999999", "p", "d" },
        &.{ "zgrep", "-j999999", "p", "d" },
    };
    for (cases) |a| {
        var o: Options = .{};
        try std.testing.expectError(error.Usage, parseArgs(alloc, a, &o));
        const f = o.fail orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings("thread count out of range (max 1024)", f.what);
    }
    // The boundary itself stays valid.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-j", "1024", "p", "d" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 1024), o.threads);
    }
}

test "parseArgs: a non-numeric thread count is still a usage error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o: Options = .{};
    const a = [_][:0]const u8{ "zgrep", "-j", "abc", "p", "d" };
    try std.testing.expectError(error.Usage, parseArgs(arena.allocator(), &a, &o));
    const f = o.fail orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("bad value for -j", f.what);
}

test "parseArgs: -- ends option parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o: Options = .{};
    const a = [_][:0]const u8{ "zgrep", "--", "-not-a-flag", "d" };
    const p = try parseArgs(arena.allocator(), &a, &o);
    try std.testing.expectEqualStrings("-not-a-flag", p.pattern);
    try std.testing.expectEqual(@as(usize, 1), p.operands.len);
}

test "parseArgs: --version and -V ask for the version instead of searching" {
    // The version is an answer, not a diagnostic: it goes to stdout, so
    // PowerShell does not show a red RemoteException on a healthy run (and
    // the installer, which runs with $ErrorActionPreference = "Stop", does
    // not abort on it).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--version" };
        _ = try parseArgs(arena.allocator(), &a, &o);
        try std.testing.expect(o.print_version);
        try std.testing.expect(!o.print_help);
        try std.testing.expect(o.fail == null);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-V" };
        _ = try parseArgs(arena.allocator(), &a, &o);
        try std.testing.expect(o.print_version);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--help" };
        _ = try parseArgs(arena.allocator(), &a, &o);
        try std.testing.expect(o.print_help);
        try std.testing.expect(!o.print_version);
    }
}

test "parseArgs: unknown option is a usage error with a reason" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o: Options = .{};
    // -z is --null-data now, so use an option that really does not exist.
    const a = [_][:0]const u8{ "zgrep", "-Q", "p", "d" };
    try std.testing.expectError(error.Usage, parseArgs(arena.allocator(), &a, &o));
    const f = o.fail orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings("unrecognized option", f.what);
    try std.testing.expectEqualStrings("-Q", f.arg);
}

test "parseArgs: missing pattern is a usage error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o: Options = .{};
    const a = [_][:0]const u8{"zgrep"};
    try std.testing.expectError(error.Usage, parseArgs(arena.allocator(), &a, &o));
}

test "parseArgs: -k, --kamikaze, --dataflow, --exclude-dir, --no-hidden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-k", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.kamikaze);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--dataflow", "--exclude-dir=.git", "--no-hidden", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.kamikaze);
        try std.testing.expect(o.skip_hidden);
        try std.testing.expectEqual(@as(usize, 1), o.exclude_dirs_count);
        try std.testing.expectEqualStrings(".git", o.exclude_dirs[0]);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--exclude-ext=log,tmp", "--include-ext=zig", "--no-ignore", "--no-default-ignore", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.no_ignore);
        try std.testing.expect(o.no_default_ignore);
        try std.testing.expectEqual(@as(usize, 1), o.exclude_exts_count);
        try std.testing.expectEqualStrings("log,tmp", o.exclude_exts[0]);
        try std.testing.expectEqual(@as(usize, 1), o.include_exts_count);
        try std.testing.expectEqualStrings("zig", o.include_exts[0]);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--sort", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.sort);
        try std.testing.expect(!o.kamikaze);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-m", "^v", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.nav_plan.has_trampoline);
        try std.testing.expect(!o.nav_plan.has_ceiling);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--nav=v^", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.nav_plan.has_ceiling);
        try std.testing.expect(!o.nav_plan.has_trampoline);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--deterministic", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.sort);
        try std.testing.expect(!o.kamikaze);
    }
}

test "expandExecArgv: {} substitution and find -exec appending" {
    const gpa = std.testing.allocator;
    {
        const argv = (try expandExecArgv(gpa, "echo {}", "a.txt")).?;
        try std.testing.expectEqual(@as(usize, 2), argv.len);
        try std.testing.expectEqualStrings("echo", argv.items[0]);
        try std.testing.expectEqualStrings("a.txt", argv.items[1]);
        gpa.free(argv.items[1]); // substituted tokens own their memory
    }
    {
        // no {}: the path is appended, like find -exec
        // sin {}: el path se ANADE al final (regresion: devolvia slice al
        // stack y llegaba vacio)
        const argv = (try expandExecArgv(gpa, "wc -l", "b.txt")).?;
        try std.testing.expectEqual(@as(usize, 3), argv.len);
        try std.testing.expectEqualStrings("b.txt", argv.items[2]);
    }
    {
        // repeated spaces must not create empty arguments
        const argv = (try expandExecArgv(gpa, "cmd   arg   {}", "c.txt")).?;
        try std.testing.expectEqual(@as(usize, 3), argv.len);
        try std.testing.expectEqualStrings("c.txt", argv.items[2]);
        gpa.free(argv.items[2]);
    }
    // The matched path must never be promoted into argv[0].
    try std.testing.expect((try expandExecArgv(gpa, "", "./matched-file")) == null);
    try std.testing.expect((try expandExecArgv(gpa, " \t\r\n", "./matched-file")) == null);
    try std.testing.expect((try expandExecArgv(gpa, "{} --flag", "./matched-file")) == null);
    try std.testing.expect((try expandExecArgv(gpa, "./{}", "matched-file")) == null);
}

test "expandExecArgv: leading-dash paths stay child operands" {
    const gpa = std.testing.allocator;
    const safe_help = if (builtin.os.tag == .windows) ".\\--help" else "./--help";
    const safe_output = if (builtin.os.tag == .windows) ".\\-o" else "./-o";
    {
        const argv = (try expandExecArgv(gpa, "tool {}", "--help")).?;
        defer gpa.free(argv.items[1]);
        try std.testing.expectEqual(@as(usize, 2), argv.len);
        try std.testing.expectEqualStrings(safe_help, argv.items[1]);
    }
    {
        const argv = (try expandExecArgv(gpa, "tool", "-o")).?;
        defer gpa.free(argv.items[1]);
        try std.testing.expectEqual(@as(usize, 2), argv.len);
        try std.testing.expectEqualStrings(safe_output, argv.items[1]);
    }
    {
        const argv = (try expandExecArgv(gpa, "tool --input={}", "--help")).?;
        defer gpa.free(argv.items[1]);
        try std.testing.expectEqualStrings("--input=--help", argv.items[1]);
    }
}

test "parseArgs: --exec, --execute, -X" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--exec", "echo {}", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqualStrings("echo {}", o.exec_cmd.?);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--execute=echo {}", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqualStrings("echo {}", o.exec_cmd.?);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-X", "echo {}", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqualStrings("echo {}", o.exec_cmd.?);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--exec" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    // Every spelling rejects a missing program before any search can start.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--exec=", "pat" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--execute= \t", "pat" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--exec", " \t", "pat" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-X", "", "pat" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-X{}", "pat" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
}

test "parseArgs: -S, -t/-T/--type-list, --binary-files, --exclude-from, --max-depth, --max-filesize, -b" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-S", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.smart_case);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--smart-case", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.smart_case);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-t", "py", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 1), o.type_include_count);
        try std.testing.expectEqualStrings("py", o.type_include[0].name);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-tpy", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 1), o.type_include_count);
        try std.testing.expectEqualStrings("py", o.type_include[0].name);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--type=md", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 1), o.type_include_count);
        try std.testing.expectEqualStrings("md", o.type_include[0].name);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--type-not=py", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 1), o.type_exclude_count);
        try std.testing.expectEqualStrings("py", o.type_exclude[0].name);
    }
    // un tipo desconocido es error de uso, no un silencio
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-t", "cobol", "pat" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
        const f = o.fail orelse return error.TestExpectedEqual;
        try std.testing.expectEqualStrings("unknown type name (see --type-list)", f.what);
    }
    // --type-list es una respuesta: corta el parseo como --help
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--type-list" };
        const r = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.print_type_list);
        try std.testing.expectEqual(@as(usize, 0), r.operands.len);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--max-filesize", "2M", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 2 * 1024 * 1024), o.max_filesize);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--max-filesize=512k", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 512 * 1024), o.max_filesize);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--max-filesize=1G", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 1024 * 1024 * 1024), o.max_filesize);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--max-filesize=+10K", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 10 * 1024), o.max_filesize);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--max-filesize=nope", "pat" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    {
        var o: Options = .{};
        try std.testing.expect(o.max_depth == null);
        const a = [_][:0]const u8{ "zgrep", "--max-depth=0", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.max_depth == 0);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--max-depth=3", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 3), o.max_depth);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--max-depth", "2", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 2), o.max_depth);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-b", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.byte_offset);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--binary-files=text", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(BinaryFiles.text, o.binary_files);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-a", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.binary);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--text", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.binary);
    }
    {
        var o: Options = .{};
        // Accepted since 2026-11-12: reports "binary file matches", never content.
        const a = [_][:0]const u8{ "zgrep", "--binary-files=binary", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(BinaryFiles.binary, o.binary_files);
        try std.testing.expectEqual(scan.BinaryReport.matches, binaryReport(o.binary_files));
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--binary-files=note", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(scan.BinaryReport.note, binaryReport(o.binary_files));
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--binary-files=raro", "pat" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--exclude-from=globs.txt", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 1), o.exclude_from_count);
        try std.testing.expectEqualStrings("globs.txt", o.globs[0].exclude_from);
    }
}

test "parseArgs: -U, --multiline, --multiline-dotall, --stop-on-nonmatch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-U", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.multiline);
        try std.testing.expect(!o.multiline_dotall);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--multiline", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.multiline);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--multiline-dotall", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.multiline);
        try std.testing.expect(o.multiline_dotall);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--no-multiline", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(!o.multiline);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--stop-on-nonmatch", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.stop_on_nonmatch);
    }
}

test "parseArgs: --column implica -n (rg) salvo --no-line-number en cualquier orden" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--column", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.show_line_no);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--column", "--no-line-number", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(!o.show_line_no);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--no-line-number", "--column", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(!o.show_line_no);
    }
}

test "parseArgs: --json con --exec es error de uso (stdout solo lleva eventos)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o: Options = .{};
    const a = [_][:0]const u8{ "zgrep", "--json", "--exec", "echo", "pat", "f.txt" };
    try std.testing.expectError(error.Usage, parseArgs(arena.allocator(), &a, &o));
}

test "patternHasUpper (-S): UTF-8, no bytes sueltos como Latin-1" {
    try std.testing.expect(!patternHasUpper("abc"));
    try std.testing.expect(patternHasUpper("aBc"));
    // Lowercase accented letters: lead byte 0xC3, second byte >= 0xA0.
    try std.testing.expect(!patternHasUpper("ñandú"));
    try std.testing.expect(!patternHasUpper("über"));
    // Uppercase Latin-1: Ñ = C3 91, Ú = C3 9A, À = C3 80, Þ = C3 9E.
    try std.testing.expect(patternHasUpper("ÑANDÚ"));
    try std.testing.expect(patternHasUpper("\xC3\x80"));
    try std.testing.expect(patternHasUpper("\xC3\x9E"));
    // × (C3 97) is not a letter.
    try std.testing.expect(!patternHasUpper("a\xC3\x97b"));
    // A trailing lone 0xC3 is not uppercase.
    try std.testing.expect(!patternHasUpper("a\xC3"));
}

test "parseArgs: --max-columns (M9), valor y errores de uso" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--json", "--max-columns=400", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(?usize, 400), o.max_columns);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--json=compact", "--max-columns", "40", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(?usize, 40), o.max_columns);
    }
    // Por defecto no está: la salida es la de antes, byte a byte.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--json", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.max_columns == null);
    }
    // Sin --json la ventana no tiene dónde viajar.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--max-columns", "40", "pat", "f.txt" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    // 0 bytes no es una ventana: borraría líneas sin decirlo.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--json", "--max-columns=0", "pat", "f.txt" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    // Valor no numérico y argumento que falta.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--json", "--max-columns=muchos", "pat", "f.txt" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--json", "--max-columns" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    // En lote es de la llamada: una consulta no puede pedirla en "flags".
    // (El argv de una consulta es el de la llamada + "-e PATTERN" + "--" rutas.)
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--json", "--sort", "--max-columns=40", "-e", "pat", "--", "f.txt" };
        _ = try parseArgs(alloc, &a, &o);
        var go: Options = .{};
        const ga = [_][:0]const u8{ "zgrep", "--json", "pat" };
        _ = try parseArgs(alloc, &ga, &go);
        try std.testing.expect(batchQueryProblem(&o, &go) != null);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--json", "--sort", "-e", "pat", "--", "f.txt" };
        _ = try parseArgs(alloc, &a, &o);
        var go: Options = .{};
        const ga = [_][:0]const u8{ "zgrep", "--json", "pat" };
        _ = try parseArgs(alloc, &ga, &go);
        try std.testing.expect(batchQueryProblem(&o, &go) == null);
    }
}

test "parseArgs: la numeracion arranca APAGADA (0.4.0) y -n la enciende" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var o: Options = .{};
    const a = [_][:0]const u8{ "zgrep", "pat", "f.txt" };
    _ = try parseArgs(alloc, &a, &o);
    // Default nuevo, medido contra grep y contra rg-en-pipe: ninguno numera
    // salvo que se pida. La premisa del corpus ("rg numera por defecto") era
    // falsa en el caso que importa (ver evidence/agent-native/contract.md).
    try std.testing.expect(!o.show_line_no);
    // -n y --line-number la encienden
    {
        var o2: Options = .{};
        const a2 = [_][:0]const u8{ "zgrep", "-n", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a2, &o2);
        try std.testing.expect(o2.show_line_no);
    }
    {
        var o3: Options = .{};
        const a3 = [_][:0]const u8{ "zgrep", "--line-number", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a3, &o3);
        try std.testing.expect(o3.show_line_no);
    }
    // --pretty la enciende tambien (es alias de --color=always --heading
    // --line-number; con el default apagado por fin tiene sentido)
    {
        var o4: Options = .{};
        const a4 = [_][:0]const u8{ "zgrep", "--pretty", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a4, &o4);
        try std.testing.expect(o4.show_line_no);
        try std.testing.expectEqual(ColorMode.always, o4.color);
        try std.testing.expect(o4.heading);
    }
    // --json NO implica numeracion: los campos la llevan
    {
        var o5: Options = .{};
        const a5 = [_][:0]const u8{ "zgrep", "--json", "pat", "f.txt" };
        _ = try parseArgs(alloc, &a5, &o5);
        try std.testing.expect(!o5.show_line_no);
        try std.testing.expect(o5.json);
    }
}

test "parseArgs: raw output is explicit opt-in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var safe: Options = .{};
    const normal = [_][:0]const u8{ "zgrep", "pat", "f.txt" };
    _ = try parseArgs(alloc, &normal, &safe);
    try std.testing.expect(!safe.raw_output);

    var raw: Options = .{};
    const opted_in = [_][:0]const u8{ "zgrep", "--raw-output", "pat", "f.txt" };
    _ = try parseArgs(alloc, &opted_in, &raw);
    try std.testing.expect(raw.raw_output);
}

test "parseArgs: -x, -f, -s, --no-line-number, -Z/-0, -A/-B/-C" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-x", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.line_regexp);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--line-regexp", "cat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.line_regexp);
    }
    // -f consumes no positional: the pattern comes from the file.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-f", "pats.txt", "dir" };
        const r = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 1), o.pattern_files_count);
        try std.testing.expectEqualStrings("pats.txt", o.pattern_files[0]);
        try std.testing.expectEqual(@as(usize, 0), o.patterns_count);
        try std.testing.expectEqual(@as(usize, 1), r.operands.len);
        try std.testing.expectEqualStrings("dir", r.operands[0]);
    }
    // -e together with -f: both, and every positional is a path.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-e", "one", "-f", "pats.txt", "f1", "f2" };
        const r = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 1), o.patterns_count);
        try std.testing.expectEqual(@as(usize, 1), o.pattern_files_count);
        try std.testing.expectEqual(@as(usize, 2), r.operands.len);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-s", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.no_messages);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--no-messages", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.no_messages);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--no-line-number", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(!o.show_line_no);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-Z", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.null_filename);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-0", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.null_filename);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--null", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.null_filename);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-A3", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 3), o.after_context);
        try std.testing.expectEqual(@as(usize, 0), o.before_context);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-B", "2", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 2), o.before_context);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-C4", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 4), o.before_context);
        try std.testing.expectEqual(@as(usize, 4), o.after_context);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--context=5", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 5), o.before_context);
        try std.testing.expectEqual(@as(usize, 5), o.after_context);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--after-context", "2", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 2), o.after_context);
    }
    // clustered with the new flags
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-nxA2", "pat" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.line_regexp);
        try std.testing.expect(o.show_line_no);
        try std.testing.expectEqual(@as(usize, 2), o.after_context);
    }
    // a non-numeric context is a usage error, not a silent zero
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--context=x", "pat" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-A" };
        try std.testing.expectError(error.Usage, parseArgs(alloc, &a, &o));
    }
}

test "parseArgs: --force-swarm opts out of the zero-thread micro-tree path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--force-swarm", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.force_swarm);
        try std.testing.expect(o.kamikaze); // the swarm stays the engine
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--swarm", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.force_swarm);
    }
    {
        // The micro-tree fast path is the default: no flag means no swarm.
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "pat", "dir" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(!o.force_swarm);
    }
}

test "parseArgs: -i -w -e collect patterns and keep every positional as a path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = [_][:0]const u8{ "zgrep", "-iw", "-e", "foo", "-ebar", "dir1", "dir2" };
    var o: Options = .{};
    const p = try parseArgs(arena.allocator(), &a, &o);
    try std.testing.expect(o.ignore_case and o.word and !o.fixed);
    try std.testing.expectEqual(@as(usize, 2), o.patterns_count);
    try std.testing.expectEqualStrings("foo", o.patterns[0]);
    try std.testing.expectEqualStrings("bar", o.patterns[1]);
    try std.testing.expectEqual(@as(usize, 2), p.operands.len);
    try std.testing.expectEqualStrings("dir1", p.operands[0]);
}

test "parseArgs: -v, -L, -m NUM, --max-count=NUM" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    {
        const a = [_][:0]const u8{ "zgrep", "-v", "foo", "dir" };
        var o: Options = .{};
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.invert_match);
    }
    {
        const a = [_][:0]const u8{ "zgrep", "--invert-match", "foo", "dir" };
        var o: Options = .{};
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.invert_match);
    }
    {
        const a = [_][:0]const u8{ "zgrep", "-L", "foo", "dir" };
        var o: Options = .{};
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(Mode.files_without_match, o.mode);
    }
    {
        const a = [_][:0]const u8{ "zgrep", "--files-without-match", "foo", "dir" };
        var o: Options = .{};
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(Mode.files_without_match, o.mode);
    }
    {
        const a = [_][:0]const u8{ "zgrep", "-m", "5", "foo", "dir" };
        var o: Options = .{};
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(?usize, 5), o.max_count);
        try std.testing.expectEqual(@as(usize, 0), o.nav_plan.len);
    }
    {
        const a = [_][:0]const u8{ "zgrep", "--max-count=42", "foo", "dir" };
        var o: Options = .{};
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(?usize, 42), o.max_count);
    }
    {
        const a = [_][:0]const u8{ "zgrep", "-N", "v^", "foo", "dir" };
        var o: Options = .{};
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expectEqual(@as(usize, 2), o.nav_plan.len);
        try std.testing.expectEqual(nav.NavOp.down, o.nav_plan.ops[0]);
        try std.testing.expectEqual(nav.NavOp.up, o.nav_plan.ops[1]);
    }
}

test "parseArgs: options after pattern and mixed include globs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var o: Options = .{};
    const a = [_][:0]const u8{
        "zgrep",
        "-ril",
        "webgpu\\|wgpu\\|dawn",
        "--include=*.md",
        "--include=*.zig",
        "dir1",
        "dir2",
    };
    const p = try parseArgs(arena.allocator(), &a, &o);
    try std.testing.expectEqualStrings("webgpu\\|wgpu\\|dawn", p.pattern);
    try std.testing.expectEqual(Mode.files, o.mode);
    try std.testing.expect(o.ignore_case);
    try std.testing.expectEqual(@as(usize, 2), o.glob_count);
    try std.testing.expectEqualStrings("*.md", o.globs[0].include);
    try std.testing.expectEqualStrings("*.zig", o.globs[1].include);
    try std.testing.expectEqual(@as(usize, 2), p.operands.len);
    try std.testing.expectEqualStrings("dir1", p.operands[0]);
    try std.testing.expectEqualStrings("dir2", p.operands[1]);
}

test "glob flags support clusters, separate values and later file overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var opts: Options = .{};
    const args = [_][:0]const u8{
        "zgrep", "-ig*.zig", "-g", "!build/", "HIT", "--glob=!skip.zig",
        "--glob", "skip.zig", "--exclude=omit.zig",
    };
    const parsed = try parseArgs(a, &args, &opts);
    try std.testing.expectEqualStrings("HIT", parsed.pattern);
    try std.testing.expect(opts.ignore_case);
    var engine = filter.FilterEngine.init(std.testing.allocator);
    defer engine.deinit();
    try applyGlobs(std.testing.io, a, &engine, &opts);
    try std.testing.expect(engine.isDirExcluded("build"));
    try std.testing.expect(!engine.isDirExcluded("src"));
    try std.testing.expect(!engine.isFileExcluded("skip.zig"));
    try std.testing.expect(engine.isFileExcluded("omit.zig"));
    try std.testing.expect(engine.isFileExcluded("other.txt"));
    for ([_][:0]const u8{ "-g", "--glob" }) |flag| {
        var missing: Options = .{};
        try std.testing.expectError(error.Usage, parseArgs(a, &.{ "zgrep", "HIT", flag }, &missing));
    }
}

test "include and exclude preserve argv order for names and paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var opts: Options = .{};
    const args = [_][:0]const u8{
        "zgrep", "--exclude", "keep.zig", "HIT", "--include=*.zig",
        "--exclude=nested/**", "--include", "nested/keep.zig",
    };
    _ = try parseArgs(arena.allocator(), &args, &opts);
    var engine = filter.FilterEngine.init(std.testing.allocator);
    defer engine.deinit();
    engine.roots = &.{"repo"};
    try applyGlobs(std.testing.io, arena.allocator(), &engine, &opts);
    try std.testing.expect(!engine.isFileExcludedIn("repo", "keep.zig"));
    try std.testing.expect(engine.isFileExcludedIn("repo", "other.txt"));
    try std.testing.expect(engine.isFileExcludedIn("repo/nested", "other.zig"));
    try std.testing.expect(!engine.isFileExcludedIn("repo/nested", "keep.zig"));
    try engine.addExcludedExts("zig");
    try std.testing.expect(engine.isFileExcludedIn("repo/nested", "keep.zig"));
}

test "parseArgs: glob values, quoting, end of options, and limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var opts: Options = .{};
    const args = [_][:0]const u8{
        "zgrep", "HIT", "-g'*.zig'", "--glob=\"src/**/*.zig\"",
        "--include", "'keep file.zig'", "--include=\"another file.zig\"",
        "--exclude='skip file.zig'", "--exclude", "\"nested/**\"",
        "--exclude-from=one.txt", "--exclude-from", "two rules.txt",
        "--", "--include=after-end.zig", "repo",
    };
    const parsed = try parseArgs(alloc, &args, &opts);
    try std.testing.expectEqualStrings("HIT", parsed.pattern);
    try std.testing.expectEqual(@as(usize, 2), parsed.operands.len);
    try std.testing.expectEqualStrings("--include=after-end.zig", parsed.operands[0]);
    try std.testing.expectEqualStrings("repo", parsed.operands[1]);
    try std.testing.expectEqual(@as(usize, 8), opts.glob_count);
    try std.testing.expectEqualStrings("*.zig", opts.globs[0].glob);
    try std.testing.expectEqualStrings("src/**/*.zig", opts.globs[1].glob);
    try std.testing.expectEqualStrings("keep file.zig", opts.globs[2].include);
    try std.testing.expectEqualStrings("another file.zig", opts.globs[3].include);
    try std.testing.expectEqualStrings("skip file.zig", opts.globs[4].exclude);
    try std.testing.expectEqualStrings("nested/**", opts.globs[5].exclude);
    try std.testing.expectEqualStrings("one.txt", opts.globs[6].exclude_from);
    try std.testing.expectEqualStrings("two rules.txt", opts.globs[7].exclude_from);

    var many_args: std.ArrayList([:0]const u8) = .empty;
    try many_args.append(alloc, "zgrep");
    try many_args.append(alloc, "HIT");
    for (0..136) |_| try many_args.append(alloc, "--include=*.zig");
    var max_opts: Options = .{};
    _ = try parseArgs(alloc, many_args.items, &max_opts);
    try std.testing.expectEqual(@as(usize, 136), max_opts.glob_count);
    try many_args.append(alloc, "--include=*.md");
    var too_many_opts: Options = .{};
    try std.testing.expectError(error.Usage, parseArgs(alloc, many_args.items, &too_many_opts));

    var exclude_files: std.ArrayList([:0]const u8) = .empty;
    try exclude_files.append(alloc, "zgrep");
    try exclude_files.append(alloc, "HIT");
    for (0..8) |_| try exclude_files.append(alloc, "--exclude-from=rules.txt");
    var max_exclude_files: Options = .{};
    _ = try parseArgs(alloc, exclude_files.items, &max_exclude_files);
    try std.testing.expectEqual(@as(usize, 8), max_exclude_files.exclude_from_count);
    try exclude_files.append(alloc, "--exclude-from=extra.txt");
    var too_many_exclude_files: Options = .{};
    try std.testing.expectError(error.Usage, parseArgs(alloc, exclude_files.items, &too_many_exclude_files));
}

test "applyGlobs: CRLF --exclude-from matches equivalent CLI excludes" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "rules file.txt",
        .data = "skip.zig\r\nnested/**\r\n",
    });
    const relative_path = try std.fmt.allocPrint(alloc, ".zig-cache/tmp/{s}/rules file.txt", .{tmp.sub_path[0..]});
    const rules_path = try alloc.dupeZ(u8, relative_path);

    var file_opts: Options = .{};
    const file_args = [_][:0]const u8{ "zgrep", "HIT", "--exclude-from", rules_path, "repo" };
    const file_parsed = try parseArgs(alloc, &file_args, &file_opts);
    try std.testing.expectEqualStrings("HIT", file_parsed.pattern);
    try std.testing.expectEqual(@as(usize, 1), file_parsed.operands.len);
    var file_engine = filter.FilterEngine.init(std.testing.allocator);
    defer file_engine.deinit();
    file_engine.roots = &.{"repo"};
    try applyGlobs(io, alloc, &file_engine, &file_opts);

    var cli_opts: Options = .{};
    const cli_args = [_][:0]const u8{
        "zgrep", "HIT", "--exclude=skip.zig", "--exclude", "nested/**", "repo",
    };
    _ = try parseArgs(alloc, &cli_args, &cli_opts);
    var cli_engine = filter.FilterEngine.init(std.testing.allocator);
    defer cli_engine.deinit();
    cli_engine.roots = &.{"repo"};
    try applyGlobs(io, alloc, &cli_engine, &cli_opts);

    const paths = [_][2][]const u8{
        .{"repo", "skip.zig"},
        .{"repo", "keep.zig"},
        .{"repo/nested", "child.zig"},
        .{"repo/nestedish", "child.zig"},
    };
    const expected = [_]bool{ true, false, true, false };
    for (paths, expected) |path, excluded| {
        try std.testing.expectEqual(excluded, file_engine.isFileExcludedIn(path[0], path[1]));
        try std.testing.expectEqual(
            excluded,
            cli_engine.isFileExcludedIn(path[0], path[1]),
        );
    }
}

test "headingOn follows show_path, not the operand count" {
    // `--heading` turns the per-line path prefix into a header line. It only
    // makes sense where a prefix WOULD be printed, so it is `heading and
    // show_path` and nothing else.
    //
    // The regression this pins: the rule used to be `valid_operands.len > 1`.
    // One directory operand recurses into many files, so rg/zigrep must print
    // headers; with the operand count it printed none. The opposite case (a
    // single `-H` file) has show_path = true and must print a header.
    try std.testing.expect(headingOn(true, true));
    // One explicit file, no -H: no prefix, so a header would be noise (rg
    // behaves the same way).
    try std.testing.expect(!headingOn(true, false));
    // No --heading: show_path only controls the per-line prefix.
    try std.testing.expect(!headingOn(false, true));
    try std.testing.expect(!headingOn(false, false));

    // The three shapes main() derives show_path from, spelled out so the
    // coupling is explicit rather than implied by a comment.
    try std.testing.expect(headingOn(true, true)); // one DIRECTORY operand
    try std.testing.expect(headingOn(true, true)); // -H with one file
    try std.testing.expect(!headingOn(true, false)); // one file, no -H
}

test "pickHome: HOME wins, USERPROFILE is the Windows fallback" {
    // A POSIX shell (or Git Bash on Windows) sets HOME.
    try std.testing.expectEqualStrings(
        "/home/danny",
        pickHome("/home/danny", "C:\\Users\\danny").?,
    );
    // A plain PowerShell or cmd session sets only USERPROFILE. Without this
    // fallback every path built from the home landed in the CURRENT
    // DIRECTORY: --cache offered to delete <cwd>/.cache/zig thinking it was
    // the global Zig cache, and --spill wrote into <cwd>/.cache/zgrep/spill.
    try std.testing.expectEqualStrings(
        "C:\\Users\\danny",
        pickHome(null, "C:\\Users\\danny").?,
    );
    // An empty HOME is not a home: fall through to USERPROFILE.
    try std.testing.expectEqualStrings(
        "C:\\Users\\danny",
        pickHome("", "C:\\Users\\danny").?,
    );
    // Neither set: the caller decides (it reports the error, it does not
    // silently use ".").
    try std.testing.expect(pickHome(null, null) == null);
    try std.testing.expect(pickHome("", "") == null);
}

test "preApplies: without --pre-glob every file goes through --pre" {
    // No --pre-glob at all: every file is pre-processed.
    try std.testing.expect(preApplies(null, "a.txt"));
    // An explicitly empty --pre-glob means the same thing (and NOT "nothing
    // matches": `globMatch(text, "")` is false, and that made --pre dead code
    // on every platform).
    try std.testing.expect(preApplies("", "a.txt"));
    // With a glob, only the matching files are pre-processed.
    try std.testing.expect(preApplies("*.txt", "a.txt"));
    try std.testing.expect(!preApplies("*.md", "a.txt"));
    try std.testing.expect(!preApplies("*.md", "dir/a.txt"));
}

test "parseArgs: -q wins over -c / -l / -L in any order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // GNU grep and ripgrep print NOTHING with `-q -c`; zgrep used to keep the
    // last mode, so the answer depended on the order of the flags.
    {
        var opts: Options = .{};
        const args = [_][:0]const u8{ "zgrep", "-q", "-c", "pat", "f" };
        _ = try parseArgs(alloc, &args, &opts);
        try std.testing.expectEqual(Mode.quiet, opts.mode);
    }
    {
        var opts: Options = .{};
        const args = [_][:0]const u8{ "zgrep", "-c", "-q", "pat", "f" };
        _ = try parseArgs(alloc, &args, &opts);
        try std.testing.expectEqual(Mode.quiet, opts.mode);
    }
    {
        var opts: Options = .{};
        const args = [_][:0]const u8{ "zgrep", "-q", "-l", "pat", "f" };
        _ = try parseArgs(alloc, &args, &opts);
        try std.testing.expectEqual(Mode.quiet, opts.mode);
    }
    {
        var opts: Options = .{};
        const args = [_][:0]const u8{ "zgrep", "-L", "--quiet", "pat", "f" };
        _ = try parseArgs(alloc, &args, &opts);
        try std.testing.expectEqual(Mode.quiet, opts.mode);
    }
    // Without -q the counting mode is untouched.
    {
        var opts: Options = .{};
        const args = [_][:0]const u8{ "zgrep", "-c", "pat", "f" };
        _ = try parseArgs(alloc, &args, &opts);
        try std.testing.expectEqual(Mode.count, opts.mode);
    }
}

test "parseArgs: --force / --dry-run sin --cache ni --setup son error de uso (no borran nada)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // A search with a stray --force used to imply --cache and delete every
    // Zig cache under $HOME without a prompt. Now it is refused before
    // anything runs, in any position and with any other flags.
    const refused = [_][]const [:0]const u8{
        &.{ "zgrep", "--force", "-n", "needle", "." },
        &.{ "zgrep", "-n", "needle", ".", "--force" },
        &.{ "zgrep", "--dry-run", "needle", "." },
        &.{ "zgrep", "--force" },
        &.{ "zgrep", "--dry-run" },
        &.{ "zgrep", "--force", "-e", "needle", "." },
        &.{ "zgrep", "--force", "--cache-root", "/tmp/x" },
        &.{ "zgrep", "--dry-run", "--cache-no-global" },
        &.{ "zgrep", "--force", "--queries-file", "q.jsonl", "." },
    };
    for (refused) |a| {
        var o: Options = .{};
        try std.testing.expectError(error.Usage, parseArgs(alloc, a, &o));
        try std.testing.expect(o.fail != null);
    }

    // With --cache they are its modifiers.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--cache", "--force", "--cache-root", "/tmp/x" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.cache and o.cache_force and !o.cache_dry_run);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--dry-run", "--cache" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.cache and o.cache_dry_run);
    }
    // With --setup they belong to --setup, and --cache stays off.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--setup", "--force" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.setup and o.cache_force and !o.cache);
    }
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "--dry-run", "--setup=claude" };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(o.setup and o.cache_dry_run and !o.cache);
    }
    // A plain search never turns into a cache action.
    {
        var o: Options = .{};
        const a = [_][:0]const u8{ "zgrep", "-n", "needle", "." };
        _ = try parseArgs(alloc, &a, &o);
        try std.testing.expect(!o.cache and !o.cache_force and !o.cache_dry_run);
    }
}

test "batchFlagNotAllowed: un lote solo acepta banderas de coincidencia y salida por consulta" {
    // Refused: actions, commands and per-call options, in any spelling, alone
    // or after an allowed flag. `--pre` from a queries file used to run a
    // command per file.
    const refused = [_][]const []const u8{
        &.{ "--pre", "touch X" },
        &.{"--pre=touch X"},
        &.{ "-i", "--pre", "cat" },
        &.{ "--pre-glob", "*" },
        &.{"--pre-glob=*"},
        &.{"--setup"},
        &.{"--setup=claude"},
        &.{ "--setup", "--undo" },
        &.{ "--exec", "echo" },
        &.{"--exec=echo {}"},
        &.{ "--execute", "echo" },
        &.{ "-X", "echo" },
        &.{"-iXecho"},
        &.{"--cache"},
        &.{"--force"},
        &.{"--dry-run"},
        &.{ "--cache-root", "/tmp" },
        &.{"--cache-no-global"},
        &.{ "--queries-file", "q.jsonl" },
        &.{"--spill"},
        &.{ "--max-results", "1" },
        &.{"--max-columns=10"},
        &.{ "-e", "x" },
        &.{ "-f", "pats.txt" },
        &.{ "--exclude-from", "list.txt" },
        &.{ "-j", "4" },
        &.{"-k"},
        &.{"--threads=99"},
        &.{"--help"},
        &.{"-V"},
        &.{"--type-list"},
        &.{"--"},
        &.{"src"},
        &.{"-A"}, // value missing: it would swallow the batch's own -e
        &.{"--include"},
        &.{"--glob"},
        &.{"-ig"},
    };
    for (refused) |flags| {
        try std.testing.expect(batchFlagNotAllowed(flags) != null);
    }
    // The refused token is the one reported.
    try std.testing.expectEqualStrings("--pre", batchFlagNotAllowed(&.{ "-i", "--pre", "cat" }).?);

    // Accepted: what changes what matches and how it is reported.
    const accepted = [_][]const []const u8{
        &.{},
        &.{"-i"},
        &.{"-iw"},
        &.{ "-n", "-o", "-c" },
        &.{ "-C", "2" },
        &.{"-C2"},
        &.{ "-A", "1", "-B", "1" },
        &.{ "-m", "3" },
        &.{"-im3"},
        &.{ "-t", "zig" },
        &.{"--type-not=md"},
        &.{ "--include", "*.zig" },
        &.{ "-g", "!build/" },
        &.{"-ig*.zig"},
        &.{ "--glob", "*.zig" },
        &.{"--exclude=*.md"},
        &.{ "--max-depth", "2" },
        &.{"-S"},
        &.{ "-U", "--multiline-dotall" },
        &.{"--count-matches"},
        &.{"--passthru"},
        &.{ "-F", "-x", "-v", "-l", "-L" },
        &.{"--json"},
        &.{"--json=compact"},
        &.{"--provenance"},
        &.{"--binary-files=text"},
        &.{ "--replace", "X" },
        // A value is data, even when it looks like a flag.
        &.{ "--include", "--pre" },
    };
    for (accepted) |flags| {
        if (batchFlagNotAllowed(flags)) |bad| {
            std.debug.print("unexpectedly refused: {s}\n", .{bad});
            return error.TestUnexpectedResult;
        }
    }
}

test "batchFlagError: el token del fichero sale recortado y sin bytes de control" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const msg = try batchFlagError(arena.allocator(), "--pre\x1b[31m");
    try std.testing.expect(std.mem.indexOfScalar(u8, msg, 0x1b) == null);
    try std.testing.expect(std.mem.startsWith(u8, msg, "'--pre?[31m' is not allowed"));
}

test "batchQueryProblem: --setup global no corre por consulta" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const g: Options = .{ .json = true };
    var vo: Options = .{};
    const a = [_][:0]const u8{ "zgrep", "--json", "--sort", "--setup", "-e", "x", "--", "f" };
    _ = try parseArgs(arena.allocator(), &a, &vo);
    try std.testing.expect(batchQueryProblem(&vo, &g) != null);
    var ok: Options = .{};
    const b = [_][:0]const u8{ "zgrep", "--json", "--sort", "-i", "-e", "x", "--", "f" };
    _ = try parseArgs(arena.allocator(), &b, &ok);
    try std.testing.expect(batchQueryProblem(&ok, &g) == null);
}

test "PCRE2 CLI aliases, clustered flags and conflicting dialects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][:0]const u8{ "-Poi", "--pcre2", "--perl-regexp" }) |flag| {
        var o: Options = .{};
        _ = try parseArgs(arena.allocator(), &.{ "zigrep", flag, "(a)\\1" }, &o);
        try std.testing.expect(o.pcre2);
    }
    for ([_][:0]const u8{ "-PF", "-GP" }) |flag| {
        var o: Options = .{};
        try std.testing.expectError(error.Usage, parseArgs(arena.allocator(), &.{ "zigrep", flag, "a" }, &o));
    }
}

test "PCRE2 lookaround, independent references, Unicode and empty alternatives" {
    if (!have_pcre2) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var program = try PcreProgram.compile(a, &.{ "(?<=:)(\\w+) \\1(?=!)", "(ab)\\1", "(?=é)|é" }, .{ .icase = true });
    defer program.deinit();
    const engine = program.searcher(.{});
    const hay = ":Σ ς! abab é";
    var it = try engine.spanIterator(a, hay, 0);
    defer it.deinit();
    for ([_][]const u8{ "Σ ς", "abab", "", "é" }) |expected| {
        try std.testing.expectEqualStrings(expected, it.next().?.slice(hay));
    }
    try std.testing.expect(it.next() == null);
    try std.testing.expect(engine.find("a:Σ ς?\n:Σ\nς!\n", 0) == null);
    try std.testing.expect(!program.failed());
}
