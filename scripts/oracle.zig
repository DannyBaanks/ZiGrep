//! Oracle test suite in pure Zig: differential testing of zigrep vs GNU grep and ripgrep.
//!
//! Verifies:
//!   - Fixed-string literals (-F and auto-detection)
//!   - ASCII case-folding (-i)
//!   - Whole-word matching (-w)
//!   - Combined flags (-i -w)
//!   - Multi-pattern search (-e)
//!   - Linear regex engine (\d, \w, +, *, ?, |, ^, $)
//!   - Per-file line count (-c)
//!   - File listing (-l)
//!   - Quiet early-exit (-q) with exit 0 and exit 1
//!   - Name and path globs (-g, --glob) and ordered include/exclude rules
//!   - Kamikaze concurrent swarm (-k) order-independent line equivalence
//!
//! Usage:
//!   zig run scripts/oracle.zig -- [--zigrep PATH]
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;

const TestCase = struct {
    name: []const u8,
    zigrep_args: []const []const u8,
    /// `null` = GNU grep cannot express this check here. The baseline on this
    /// host is grep 3.0 (the one Git for Windows ships), which has no
    /// --count-matches and no --replace. Such a case must still carry
    /// `rg_args`, or it would only be checking that zigrep exits.
    grep_args: ?[]const []const u8 = null,
    rg_args: ?[]const []const u8 = null,
    expected_exit: u8 = 0,
    check_output: bool = true,
};

const cases = [_]TestCase{
    .{
        .name = "depth zero skips directory roots",
        .zigrep_args = &.{ "--max-depth=0", "Searcher", "src" },
        .rg_args = &.{ "--max-depth=0", "Searcher", "src" },
        .expected_exit = 1,
    },
    .{
        .name = "sorted depth zero skips directory roots",
        .zigrep_args = &.{ "--sort", "--max-depth", "0", "Searcher", "src" },
        .rg_args = &.{ "--sort", "path", "--max-depth", "0", "Searcher", "src" },
        .expected_exit = 1,
    },
    .{
        .name = "literal 'Searcher' (-n)",
        .zigrep_args = &.{ "-n", "Searcher", "src" },
        .grep_args = &.{ "-rnIF", "Searcher", "src" },
        .rg_args = &.{ "-n", "-F", "Searcher", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "case-insensitive -i 'searcher'",
        .zigrep_args = &.{ "-n", "-i", "searcher", "src" },
        .grep_args = &.{ "-rnIF", "-i", "searcher", "src" },
        .rg_args = &.{ "-n", "-F", "-i", "searcher", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "whole-word -w 'Searcher'",
        .zigrep_args = &.{ "-n", "-w", "Searcher", "src" },
        .grep_args = &.{ "-rnIF", "-w", "Searcher", "src" },
        .rg_args = &.{ "-n", "-F", "-w", "Searcher", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "combined -i -w 'searcher'",
        .zigrep_args = &.{ "-n", "-i", "-w", "searcher", "src" },
        .grep_args = &.{ "-rnIF", "-i", "-w", "searcher", "src" },
        .rg_args = &.{ "-n", "-F", "-i", "-w", "searcher", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "multi-pattern -e 'const' -e 'pub'",
        .zigrep_args = &.{ "-n", "-e", "const", "-e", "pub", "src" },
        .grep_args = &.{ "-rnIF", "-e", "const", "-e", "pub", "src" },
        .rg_args = &.{ "-n", "-F", "-e", "const", "-e", "pub", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "regex 'pub\\s+fn\\s+'",
        .zigrep_args = &.{ "-n", "pub\\s+fn\\s+", "src" },
        .grep_args = &.{ "-rnIE", "pub[[:space:]]+fn[[:space:]]+", "src" },
        .rg_args = &.{ "-n", "pub\\s+fn\\s+", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "regex alternation 'searcher|filter'",
        .zigrep_args = &.{ "-n", "-i", "searcher|filter", "src" },
        .grep_args = &.{ "-rnIE", "-i", "searcher|filter", "src" },
        .rg_args = &.{ "-n", "-i", "searcher|filter", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "regex digits '[0-9]{2,}'",
        .zigrep_args = &.{ "-n", "[0-9]{2,}", "src" },
        // Git for Windows' GNU grep 3.0 misparses this interval expression.
        // The equivalent ERE below keeps the differential check meaningful.
        .grep_args = &.{ "-rnIE", "[0-9][0-9]+", "src" },
        .rg_args = &.{ "-n", "[0-9]{2,}", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "regex anchor '^const'",
        .zigrep_args = &.{ "-n", "^const ", "src" },
        .grep_args = &.{ "-rnIE", "^const ", "src" },
        .rg_args = &.{ "-n", "^const ", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "count mode -c",
        .zigrep_args = &.{ "-c", "Searcher", "src" },
        .grep_args = &.{ "-rIFc", "Searcher", "src" },
        .rg_args = null, // ripgrep omits 0-count files in -c mode
        .expected_exit = 0,
    },
    .{
        .name = "files mode -l",
        .zigrep_args = &.{ "-l", "Searcher", "src" },
        .grep_args = &.{ "-rIFl", "Searcher", "src" },
        .rg_args = &.{ "-F", "-l", "Searcher", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "quiet mode -q present (exit 0)",
        .zigrep_args = &.{ "-q", "Searcher", "src" },
        .grep_args = &.{ "-rIFq", "Searcher", "src" },
        .rg_args = &.{ "-F", "-q", "Searcher", "src" },
        .expected_exit = 0,
        .check_output = false,
    },
    .{
        .name = "quiet mode -q absent (exit 1)",
        .zigrep_args = &.{ "-q", "zzz_non_existent_token_xyz", "src" },
        .grep_args = &.{ "-rIFq", "zzz_non_existent_token_xyz", "src" },
        .rg_args = &.{ "-F", "-q", "zzz_non_existent_token_xyz", "src" },
        .expected_exit = 1,
        .check_output = false,
    },
    .{
        .name = "kamikaze swarm -k 'Searcher'",
        .zigrep_args = &.{ "-n", "-k", "Searcher", "src" },
        .grep_args = &.{ "-rnIF", "Searcher", "src" },
        .rg_args = &.{ "-n", "-F", "Searcher", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "kamikaze swarm -k -q present (exit 0)",
        .zigrep_args = &.{ "-k", "-q", "Searcher", "src" },
        .grep_args = &.{ "-rIFq", "Searcher", "src" },
        .rg_args = &.{ "-F", "-q", "Searcher", "src" },
        .expected_exit = 0,
        .check_output = false,
    },
    .{
        .name = "io_uring async batch --uring 'Searcher'",
        .zigrep_args = &.{ "-n", "--uring", "Searcher", "src" },
        .grep_args = &.{ "-rnIF", "Searcher", "src" },
        .rg_args = &.{ "-n", "-F", "Searcher", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "deterministic sorted mode --sort",
        .zigrep_args = &.{ "-n", "--sort", "Searcher", "src" },
        .grep_args = &.{ "-rnIF", "Searcher", "src" },
        .rg_args = &.{ "-n", "-F", "--sort", "path", "Searcher", "src" },
        .expected_exit = 0,
        .check_output = true,
    },
    .{
        .name = "nav depth ceiling -m 'v^' (scan root only)",
        .zigrep_args = &.{ "-n", "-m", "v^", "Searcher", "src" },
        .grep_args = &.{ "-rnIF", "Searcher", "src" },
        .rg_args = &.{ "-n", "-F", "Searcher", "src" },
        .expected_exit = 0,
        .check_output = true,
    },
    .{
        .name = "nav trampoline -m '^v' (dive into subdirs)",
        .zigrep_args = &.{ "-n", "-m", "^v", "name", ".github" },
        .grep_args = &.{ "-rnIF", "name", ".github" },
        .rg_args = &.{ "-n", "-F", "name", ".github" },
        .expected_exit = 0,
        .check_output = true,
    },
    .{
        .name = "absent needle (exit 1)",
        .zigrep_args = &.{ "-n", "zzz_non_existent_token_xyz", "src" },
        .grep_args = &.{ "-rnIF", "zzz_non_existent_token_xyz", "src" },
        .rg_args = &.{ "-n", "-F", "zzz_non_existent_token_xyz", "src" },
        .expected_exit = 1,
        .check_output = true,
    },
    .{
        .name = "invert-match -v 'const'",
        .zigrep_args = &.{ "-n", "-v", "const", "src/root.zig" },
        .grep_args = &.{ "-rnIF", "-v", "const", "src/root.zig" },
        .rg_args = &.{ "-n", "-F", "-v", "const", "src/root.zig" },
        .expected_exit = 0,
        .check_output = true,
    },
    .{
        .name = "files-without-match -L 'Searcher'",
        .zigrep_args = &.{ "-L", "Searcher", "src" },
        .grep_args = &.{ "-rIFL", "Searcher", "src" },
        .rg_args = &.{ "--files-without-match", "-F", "Searcher", "src" },
        .expected_exit = 0,
        .check_output = true,
    },
    .{
        .name = "max-count -m 1 'Searcher'",
        .zigrep_args = &.{ "-n", "-m", "1", "Searcher", "src/search.zig" },
        .grep_args = &.{ "-rnIF", "-m", "1", "Searcher", "src/search.zig" },
        .rg_args = &.{ "-n", "-F", "-m", "1", "Searcher", "src/search.zig" },
        .expected_exit = 0,
        .check_output = true,
    },
    .{
        .name = "max-count --max-count=2 'Searcher'",
        .zigrep_args = &.{ "-n", "--max-count=2", "Searcher", "src/search.zig" },
        .grep_args = &.{ "-rnIF", "--max-count=2", "Searcher", "src/search.zig" },
        .rg_args = &.{ "-n", "-F", "--max-count=2", "Searcher", "src/search.zig" },
        .expected_exit = 0,
        .check_output = true,
    },
    .{
        .name = "invert-match with max-count -v -m 2",
        .zigrep_args = &.{ "-n", "-v", "-m", "2", "pub", "src/root.zig" },
        .grep_args = &.{ "-rnIF", "-v", "-m", "2", "pub", "src/root.zig" },
        .rg_args = &.{ "-n", "-F", "-v", "-m", "2", "pub", "src/root.zig" },
        .expected_exit = 0,
        .check_output = true,
    },
    .{
        // Several explicit FILE operands: output in argument order, like GNU
        // grep. The streaming path used to answer them LIFO (last file first).
        .name = "operand order: several files, argument order",
        .zigrep_args = &.{ "-F", "Searcher", "src/search.zig", "src/main.zig", "src/scan.zig" },
        .grep_args = &.{ "-IF", "Searcher", "src/search.zig", "src/main.zig", "src/scan.zig" },
        .rg_args = null,
        .expected_exit = 0,
        .check_output = true,
    },
    .{
        // POSIX: with -q a match wins over an unreadable operand (rc 0, not 2).
        .name = "quiet -q: match + missing operand is 0",
        .zigrep_args = &.{ "-q", "-F", "Searcher", "src/search.zig", "zz_missing_operand" },
        .grep_args = &.{ "-q", "-F", "Searcher", "src/search.zig", "zz_missing_operand" },
        .rg_args = &.{ "-q", "-F", "Searcher", "src/search.zig", "zz_missing_operand" },
        .expected_exit = 0,
    },
    // Features added after the first Windows port. Each one had a real bug at
    // some point, so each one gets a differential case against the reference
    // implementation that can express it.
    .{
        .name = "count-matches --count-matches",
        .zigrep_args = &.{ "--count-matches", "Searcher", "src/search.zig" },
        .grep_args = null, // grep 3.0 has no --count-matches
        .rg_args = &.{ "--count-matches", "-F", "Searcher", "src/search.zig" },
        .expected_exit = 0,
    },
    .{
        .name = "replace --replace ZZ (rest of line)",
        .zigrep_args = &.{ "-n", "--replace", "ZZ", "-F", "Searcher", "src/search.zig" },
        .grep_args = null, // grep 3.0 has no --replace
        .rg_args = &.{ "-n", "--replace", "ZZ", "-F", "Searcher", "src/search.zig" },
        .expected_exit = 0,
    },
    .{
        .name = "column --column 'Searcher'",
        .zigrep_args = &.{ "--column", "-F", "Searcher", "src/search.zig" }, // --column implies -n, like rg: no -n on purpose
        .grep_args = null, // grep has no --column
        .rg_args = &.{ "--column", "-F", "Searcher", "src/search.zig" },
        .expected_exit = 0,
    },
    .{
        .name = "exclude-from drops search.zig",
        .zigrep_args = &.{ "-n", "--exclude-from=scripts/fixtures/exclude.txt", "-F", "Searcher", "src" },
        .grep_args = &.{ "-rnIF", "--exclude-from=scripts/fixtures/exclude.txt", "Searcher", "src" },
        .rg_args = &.{ "-n", "-F", "--ignore-file=scripts/fixtures/exclude.txt", "Searcher", "src" },
        .expected_exit = 0,
    },
    // ZiGrep evaluates globs per operand. Only the outer operand can
    // select the known fixture. Use its contents as the reference once,
    // independent of ripgrep's choice of base for multiple operands.
    .{
        .name = "nested roots keep the outer glob base",
        .zigrep_args = &.{ "-hF", "-g", "fixtures/*.txt", "search.zig", "scripts", "scripts/fixtures" },
        .rg_args = &.{ "--no-filename", "-F", "search.zig", "scripts/fixtures/exclude.txt" },
    },
    .{
        .name = "sorted nested roots keep the outer glob base",
        .zigrep_args = &.{ "--sort", "-hF", "-g", "fixtures/*.txt", "search.zig", "scripts/fixtures", "scripts" },
        .rg_args = &.{ "--no-filename", "-F", "search.zig", "scripts/fixtures/exclude.txt" },
    },
    .{
        .name = "short -g name glob '*.zig'",
        .zigrep_args = &.{ "-l", "-g", "*.zig", "-F", "pub const FilterEngine = struct", "src" },
        .grep_args = &.{ "-rlIF", "--include=*.zig", "pub const FilterEngine = struct", "src" },
        .rg_args = &.{ "-l", "--glob=*.zig", "-F", "pub const FilterEngine = struct", "src" },
        .expected_exit = 0,
    },
    .{
        .name = "long --glob path pattern src/**/*.zig",
        .zigrep_args = &.{ "-q", "--glob", "src/**/*.zig", "-F", "pub const FilterEngine = struct", "." },
        .rg_args = &.{ "-q", "--glob=src/**/*.zig", "-F", "pub const FilterEngine = struct", "." },
        .expected_exit = 0,
        .check_output = false,
    },
    .{
        .name = "include name then exclude path: last rule excludes",
        .zigrep_args = &.{ "--include=*.zig", "--exclude=**/filter.zig", "-F", "pub const FilterEngine = struct", "src" },
        .rg_args = &.{ "--glob=*.zig", "--glob=!**/filter.zig", "-F", "pub const FilterEngine = struct", "src" },
        .expected_exit = 1,
    },
    .{
        .name = "exclude path then include name: last rule includes",
        .zigrep_args = &.{ "--exclude=**/filter.zig", "--include=*.zig", "-F", "pub const FilterEngine = struct", "src" },
        .rg_args = &.{ "--glob=!**/filter.zig", "--glob=*.zig", "-F", "pub const FilterEngine = struct", "src" },
        .expected_exit = 0,
    },
};

// These records are created from this source so the differential suite never
// depends on files under src/ (which change as ZiGrep evolves).
const stable_fixture_path = "zig-out/oracle/fixture.txt";
const bre_interval = "a\\{2\\}";
const bre_interval_path = "zig-out/oracle/interval.bre";
const stable_fixture =
    "alpha beta alpha\n" ++
    "beta\n" ++
    "red blue red\n" ++
    "blue red\n" ++
    "red\n" ++
    "skip this\n" ++
    "a.*b literal\n" ++
    "aaa\n" ++
    "plain\n";

const StableCase = struct {
    name: []const u8,
    zigrep_args: []const []const u8,
    grep_args: ?[]const []const u8 = null,
    rg_args: ?[]const []const u8 = null,
    expected_exit: u8 = 0,
};

const stable_cases = [_]StableCase{
    .{ .name = "depth zero keeps an explicit file", .zigrep_args = &.{ "--max-depth=0", "alpha" }, .rg_args = &.{ "--max-depth=0", "alpha" } },
    .{ .name = "patterns loaded from a nonempty file", .zigrep_args = &.{ "-F", "-f", stable_fixture_path }, .grep_args = &.{ "-F", "-f", stable_fixture_path }, .rg_args = &.{ "-F", "-f", stable_fixture_path } },
    .{ .name = "ERE anchor and repetition", .zigrep_args = &.{ "-n", "^a.*a$" }, .grep_args = &.{ "-nE", "^a.*a$" }, .rg_args = &.{ "-n", "^a.*a$" } },
    .{
        .name = "basic regex -G interval",
        .zigrep_args = &.{ "-n", "-G", bre_interval },
        // Git for Windows grep can reinterpret the braces on the command
        // line. Feed it the same BRE bytes via -f, keeping ZiGrep on argv.
        .grep_args = if (builtin.os.tag == .windows)
            &.{ "-nG", "-f", bre_interval_path }
        else
            &.{ "-nG", bre_interval },
        .rg_args = &.{ "-n", "a{2}" },
    },
    .{
        .name = "BRE repeated stars quantify the preceding atom",
        .zigrep_args = &.{ "-n", "-G", "^a**$" },
        .grep_args = &.{ "-nG", "^a**$" },
        .rg_args = &.{ "-n", "^a*$" },
    },
    .{ .name = "BRE treats backslash d as d", .zigrep_args = &.{ "-n", "-G", "\\d" }, .grep_args = &.{ "-nG", "\\d" }, .rg_args = &.{ "-n", "-F", "d" } },
    .{ .name = "BRE treats backslash D as D", .zigrep_args = &.{ "-n", "-G", "-i", "\\D" }, .grep_args = &.{ "-nGi", "\\D" }, .rg_args = &.{ "-n", "-i", "-F", "D" } },
    .{ .name = "fixed string -F metacharacters", .zigrep_args = &.{ "-n", "-F", "a.*b" }, .grep_args = &.{ "-nF", "a.*b" }, .rg_args = &.{ "-n", "-F", "a.*b" } },
    .{ .name = "whole line -x -F", .zigrep_args = &.{ "-n", "-x", "-F", "red" }, .grep_args = &.{ "-nxF", "red" }, .rg_args = &.{ "-n", "-x", "-F", "red" } },
    .{ .name = "only matches -o", .zigrep_args = &.{ "-n", "-o", "red|blue" }, .grep_args = &.{ "-nEo", "red|blue" }, .rg_args = &.{ "-n", "-o", "red|blue" } },
    .{ .name = "invert match -v", .zigrep_args = &.{ "-n", "-v", "-F", "skip" }, .grep_args = &.{ "-nvF", "skip" }, .rg_args = &.{ "-n", "-v", "-F", "skip" } },
    .{ .name = "after context -A 1", .zigrep_args = &.{ "-n", "-A", "1", "-F", "beta" }, .grep_args = &.{ "-n", "-A", "1", "-F", "beta" }, .rg_args = &.{ "-n", "-A", "1", "-F", "beta" } },
    .{ .name = "before context -B 1", .zigrep_args = &.{ "-n", "-B", "1", "-F", "skip" }, .grep_args = &.{ "-n", "-B", "1", "-F", "skip" }, .rg_args = &.{ "-n", "-B", "1", "-F", "skip" } },
    .{ .name = "combined context -C 1", .zigrep_args = &.{ "-n", "-C", "1", "-F", "red" }, .grep_args = &.{ "-n", "-C", "1", "-F", "red" }, .rg_args = &.{ "-n", "-C", "1", "-F", "red" } },
    .{ .name = "multiple fixed patterns", .zigrep_args = &.{ "-n", "-F", "-e", "red", "-e", "blue" }, .grep_args = &.{ "-nF", "-e", "red", "-e", "blue" }, .rg_args = &.{ "-n", "-F", "-e", "red", "-e", "blue" } },
    .{ .name = "-o emits repeated matches", .zigrep_args = &.{ "-n", "-o", "-F", "red" }, .grep_args = &.{ "-n", "-o", "-F", "red" }, .rg_args = &.{ "-n", "-o", "-F", "red" } },
    .{ .name = "combined -x -v", .zigrep_args = &.{ "-n", "-x", "-v", "-F", "red" }, .grep_args = &.{ "-nxvF", "red" }, .rg_args = &.{ "-n", "-x", "-v", "-F", "red" } },
    .{ .name = "multiple patterns with whole line", .zigrep_args = &.{ "-n", "-x", "-F", "-e", "red", "-e", "blue" }, .grep_args = &.{ "-nxF", "-e", "red", "-e", "blue" }, .rg_args = &.{ "-n", "-x", "-F", "-e", "red", "-e", "blue" } },
    .{ .name = "no match exit 1", .zigrep_args = &.{ "-n", "-F", "missing-token" }, .grep_args = &.{ "-nF", "missing-token" }, .rg_args = &.{ "-n", "-F", "missing-token" }, .expected_exit = 1 },
};

fn appendHex(list: *std.ArrayList(u8), allocator: Allocator, bytes: []const u8) !void {
    for (bytes) |byte| {
        const pair = try std.fmt.allocPrint(allocator, "{x:0>2}", .{byte});
        try list.appendSlice(allocator, pair);
    }
}

fn appendArgv(list: *std.ArrayList(u8), allocator: Allocator, argv: []const []const u8) !void {
    for (argv, 0..) |arg, index| {
        if (index != 0) try list.append(allocator, ' ');
        try list.append(allocator, '"');
        try list.appendSlice(allocator, arg);
        try list.append(allocator, '"');
    }
}

const CmdResult = struct { code: u8, stdout: []const u8, stderr: []const u8 };

fn appendResultEvidence(
    evidence: *std.ArrayList(u8),
    allocator: Allocator,
    label: []const u8,
    argv: []const []const u8,
    result: CmdResult,
) !void {
    try evidence.appendSlice(allocator, label);
    try evidence.appendSlice(allocator, " argv=");
    try appendArgv(evidence, allocator, argv);
    const status = try std.fmt.allocPrint(allocator, "\n  exit={d} stdout_len={d} stdout_hex=", .{ result.code, result.stdout.len });
    try evidence.appendSlice(allocator, status);
    try appendHex(evidence, allocator, result.stdout);
    const err_status = try std.fmt.allocPrint(allocator, "\n  stderr_len={d} stderr_hex=", .{result.stderr.len});
    try evidence.appendSlice(allocator, err_status);
    try appendHex(evidence, allocator, result.stderr);
    try evidence.append(allocator, '\n');
}

fn runCmd(arena: Allocator, io: anytype, argv: []const []const u8) !CmdResult {
    const limit = std.Io.Limit.limited(16 << 20);
    const r = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = limit,
        .stderr_limit = limit,
    }) catch |err| {
        std.debug.print("Failed to run cmd {s}: {s}\n", .{ argv[0], @errorName(err) });
        return err;
    };
    return .{
        .code = common.termCode(r.term),
        .stdout = r.stdout,
        .stderr = r.stderr,
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    // The build knows the actual install path, including a custom --prefix.
    // Only a standalone invocation should discover a binary in zig-out.
    const exe: []const u8 = if (args.len > 1 and std.mem.eql(u8, args[1], "--zigrep")) blk: {
        if (args.len != 3) return error.ExpectedZigrepPath;
        try std.Io.Dir.cwd().access(init.io, args[2], .{});
        break :blk args[2];
    } else blk: {
        const zigrep = if (builtin.os.tag == .windows) "zig-out/bin/zigrep.exe" else "zig-out/bin/zigrep";
        const zgrep = if (builtin.os.tag == .windows) "zig-out/bin/zgrep.exe" else "zig-out/bin/zgrep";
        if (std.Io.Dir.cwd().access(init.io, zigrep, .{})) |_| break :blk zigrep else |_| {}
        if (std.Io.Dir.cwd().access(init.io, zgrep, .{})) |_| break :blk zgrep else |_| {}
        std.debug.print("Error: zig-out/bin/zigrep not found. Run 'zig build' first.\n", .{});
        std.process.exit(2);
    };

    common.printOut(init.io, "===============================================================================\n", .{});
    common.printOut(init.io, "  zigrep Differential Oracle Suite (pure Zig runner)\n", .{});
    common.printOut(init.io, "  Testing {s} against GNU grep and ripgrep\n", .{exe});
    common.printOut(init.io, "===============================================================================\n\n", .{});

    var passed: usize = 0;
    var failed: usize = 0;

    for (cases) |c| {
        // 1. Build zigrep argv
        var z_argv: std.ArrayList([]const u8) = .empty;
        try z_argv.append(arena, exe);
        try z_argv.appendSlice(arena, c.zigrep_args);

        // Run zigrep
        const z_res = runCmd(arena, init.io, z_argv.items) catch |err| {
            common.printOut(init.io, "  [FAIL] {s:<42} failed to run zigrep: {s}\n", .{ c.name, @errorName(err) });
            failed += 1;
            continue;
        };

        // 2. Run GNU grep, unless this case cannot be expressed with it.
        const g_res: ?@TypeOf(z_res) = if (c.grep_args) |ga| blk: {
            var g_argv: std.ArrayList([]const u8) = .empty;
            try g_argv.append(arena, "grep");
            try g_argv.appendSlice(arena, ga);
            break :blk runCmd(arena, init.io, g_argv.items) catch |err| {
                common.printOut(init.io, "  [FAIL] {s:<42} failed to run grep: {s}\n", .{ c.name, @errorName(err) });
                failed += 1;
                continue;
            };
        } else null;

        // Check exit codes: against the frozen expectation always, and against
        // grep only when grep can express the case.
        var ok = z_res.code == c.expected_exit;
        var reason: []const u8 = if (ok) "OK" else "EXIT_CODE_MISMATCH";

        if (ok) {
            if (g_res) |g| {
                if (z_res.code != g.code) {
                    ok = false;
                    reason = "EXIT_CODE_MISMATCH";
                }
            }
        }

        if (ok and c.check_output) {
            if (g_res) |g| {
                const z_lines = try common.sortLines(arena, z_res.stdout);
                const g_lines = try common.sortLines(arena, g.stdout);

                if (z_lines.len != g_lines.len) {
                    ok = false;
                    reason = "LINE_COUNT_MISMATCH";
                } else {
                    for (z_lines, g_lines) |zl, gl| {
                        if (!std.mem.eql(u8, zl, gl)) {
                            ok = false;
                            reason = "CONTENT_MISMATCH";
                            break;
                        }
                    }
                }
            }
        }

        // Check against ripgrep if specified
        if (ok and c.rg_args != null) {
            var r_argv: std.ArrayList([]const u8) = .empty;
            try r_argv.append(arena, "rg");
            try r_argv.appendSlice(arena, c.rg_args.?);

            const r_res = runCmd(arena, init.io, r_argv.items) catch |err| {
                common.printOut(init.io, "  [FAIL] {s:<42} failed to run rg: {s}\n", .{ c.name, @errorName(err) });
                failed += 1;
                continue;
            };
            if (r_res.code != c.expected_exit) {
                ok = false;
                reason = "RG_EXIT_MISMATCH";
            } else if (c.check_output) {
                const z_lines = try common.sortLines(arena, z_res.stdout);
                const r_lines = try common.sortLines(arena, r_res.stdout);
                if (z_lines.len != r_lines.len) {
                    ok = false;
                    reason = "RG_LINE_COUNT_MISMATCH";
                } else {
                    for (z_lines, r_lines) |zl, rl| {
                        if (!std.mem.eql(u8, zl, rl)) {
                            ok = false;
                            reason = "RG_CONTENT_MISMATCH";
                            break;
                        }
                    }
                }
            }
        }

        if (ok) {
            passed += 1;
            common.printOut(init.io, "  [PASS] {s:<42} (exit {d}, lines {d})\n", .{
                c.name,
                z_res.code,
                common.countNewlines(z_res.stdout),
            });
        } else {
            failed += 1;
            if (g_res) |g| {
                common.printOut(init.io, "  [FAIL] {s:<42} reason={s} (zigrep code={d}, grep code={d})\n", .{
                    c.name,
                    reason,
                    z_res.code,
                    g.code,
                });
                if (g.stderr.len > 0) common.printOut(init.io, "         grep stderr: {s}", .{g.stderr});
            } else {
                common.printOut(init.io, "  [FAIL] {s:<42} reason={s} (zigrep code={d}, grep n/a)\n", .{
                    c.name,
                    reason,
                    z_res.code,
                });
            }
            if (z_res.stderr.len > 0) common.printOut(init.io, "         zigrep stderr: {s}", .{z_res.stderr});
        }
    }

    // Stable byte-exact cases use a generated fixture in zig-out/oracle.
    // Unlike the legacy source-tree checks above, output order is significant.
    var total_tests = cases.len;
    try std.Io.Dir.cwd().createDirPath(init.io, "zig-out/oracle");
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = stable_fixture_path,
        .data = stable_fixture,
    });
    if (builtin.os.tag == .windows) {
        try std.Io.Dir.cwd().writeFile(init.io, .{
            .sub_path = bre_interval_path,
            .data = bre_interval ++ "\n",
        });
    }
    const grep_exe = "grep";
    const rg_exe = "rg";
    var evidence: std.ArrayList(u8) = .empty;
    try evidence.appendSlice(arena, "ZiGrep stable differential cases; output is stored as hexadecimal bytes.\n");
    try evidence.appendSlice(arena, "fixture_path=");
    try evidence.appendSlice(arena, stable_fixture_path);
    try evidence.appendSlice(arena, "\nfixture_hex=");
    try appendHex(&evidence, arena, stable_fixture);
    try evidence.append(arena, '\n');

    for (stable_cases) |c| {
        total_tests += 1;
        var z_argv: std.ArrayList([]const u8) = .empty;
        try z_argv.append(arena, exe);
        try z_argv.appendSlice(arena, c.zigrep_args);
        try z_argv.append(arena, stable_fixture_path);
        const z_res = runCmd(arena, init.io, z_argv.items) catch |err| {
            const failure = try std.fmt.allocPrint(arena, "case={s}\nERROR zigrep unavailable: {s}\n", .{ c.name, @errorName(err) });
            try evidence.appendSlice(arena, failure);
            common.printOut(init.io, "  [FAIL] {s:<42} failed to run zigrep: {s}\n", .{ c.name, @errorName(err) });
            failed += 1;
            continue;
        };

        try evidence.appendSlice(arena, "\ncase=");
        try evidence.appendSlice(arena, c.name);
        try evidence.append(arena, '\n');
        try appendResultEvidence(&evidence, arena, "zigrep", z_argv.items, z_res);

        var ok = z_res.code == c.expected_exit;
        var reason: []const u8 = if (ok) "OK" else "EXPECTED_EXIT_MISMATCH";
        const refs = [_]struct { label: []const u8, exe_path: []const u8, args: ?[]const []const u8 }{
            .{ .label = "grep", .exe_path = grep_exe, .args = c.grep_args },
            .{ .label = "rg", .exe_path = rg_exe, .args = c.rg_args },
        };
        for (refs) |ref| {
            const ref_args = ref.args orelse continue;
            var ref_argv: std.ArrayList([]const u8) = .empty;
            try ref_argv.append(arena, ref.exe_path);
            try ref_argv.appendSlice(arena, ref_args);
            try ref_argv.append(arena, stable_fixture_path);
            const ref_res = runCmd(arena, init.io, ref_argv.items) catch |err| {
                const failure = try std.fmt.allocPrint(arena, "{s} unavailable: {s}\n", .{ ref.label, @errorName(err) });
                try evidence.appendSlice(arena, failure);
                ok = false;
                reason = "REFERENCE_UNAVAILABLE";
                continue;
            };
            try appendResultEvidence(&evidence, arena, ref.label, ref_argv.items, ref_res);
            if (z_res.code != ref_res.code) {
                ok = false;
                reason = "EXIT_CODE_MISMATCH";
            } else if (!std.mem.eql(u8, z_res.stdout, ref_res.stdout)) {
                ok = false;
                reason = "OUTPUT_BYTES_MISMATCH";
                const diff = try std.fmt.allocPrint(arena, "DIFF {s}_stdout_hex=", .{ref.label});
                try evidence.appendSlice(arena, diff);
                try appendHex(&evidence, arena, z_res.stdout);
                try evidence.appendSlice(arena, " reference_hex=");
                try appendHex(&evidence, arena, ref_res.stdout);
                try evidence.append(arena, '\n');
            }
        }
        if (ok) {
            passed += 1;
            common.printOut(init.io, "  [PASS] {s:<42} (exit {d}, bytes {d})\n", .{ c.name, z_res.code, z_res.stdout.len });
        } else {
            failed += 1;
            const failure = try std.fmt.allocPrint(arena, "FAIL reason={s}\n", .{reason});
            try evidence.appendSlice(arena, failure);
            common.printOut(init.io, "  [FAIL] {s:<42} reason={s} (zigrep code={d})\n", .{ c.name, reason, z_res.code });
        }
    }
    try std.Io.Dir.cwd().writeFile(init.io, .{
        .sub_path = "zig-out/oracle/results.txt",
        .data = evidence.items,
    });

    // Stdin pipeline differential test (pipe -> zigrep vs pipe -> grep -n).
    // POSIX-only: it relies on `sh -c` and `printf`, which the native Windows
    // build cannot assume on PATH, so it is skipped there explicitly.
    if (builtin.os.tag != .windows) {
        // Each case: the same printf input piped into zigrep and into grep,
        // compared on exit code AND stdout bytes. `printf '\000'` writes a NUL.
        // `second_write` inserts a one-second gap so the pipe reader sees a
        // reproducible record/chunk boundary between the two writes.
        const StdinCase = struct {
            name: []const u8,
            input: []const u8,
            second_write: ?[]const u8 = null,
            z_args: []const u8,
            g_args: []const u8,
        };
        const stdin_cases = [_]StdinCase{
            .{ .name = "stdin pipeline (pipe -> zigrep)", .input = "alpha\\nbeta\\ngamma\\n", .z_args = "-n 'beta'", .g_args = "-n 'beta'" },
            // M11 R24: binary stdin without the pattern used to print "Binary
            // file (standard input) matches" and exit 0 without searching.
            .{ .name = "stdin binary, no match -> rc 1, no output", .input = "abc\\000def\\n", .z_args = "'zzz'", .g_args = "'zzz'" },
            // -z on stdin: NUL is the record separator, not a binary marker,
            // and the output records are NUL-terminated (was '\\n').
            .{ .name = "stdin -z: NUL records, NUL output", .input = "abc\\000def\\000", .z_args = "-z 'def'", .g_args = "-z 'def'" },
            // Split writes pin down stdin's early -q checks. The first case
            // is a positive control for ^/$ at the end of a record; the
            // second must not treat a write boundary inside "foobar" as a
            // new line. The third is a positive control for a real LF.
            .{
                .name = "stdin -q anchors: foobar then LF (positive)",
                .input = "foobar",
                .second_write = "\\n",
                .z_args = "-q '^foobar$'",
                .g_args = "-q '^foobar$'",
            },
            .{
                .name = "stdin -q match cut inside foobar (positive)",
                .input = "foo",
                .second_write = "bar\\n",
                .z_args = "-q 'foobar'",
                .g_args = "-q 'foobar'",
            },
            .{
                .name = "stdin -q anchor: cut inside match (negative)",
                .input = "foo",
                .second_write = "bar\\n",
                .z_args = "-q '^bar'",
                .g_args = "-q '^bar'",
            },
            .{
                .name = "stdin -q anchor: LF before cut (positive)",
                .input = "\\n",
                .second_write = "bar\\n",
                .z_args = "-q '^bar'",
                .g_args = "-q '^bar'",
            },
            // stdin's default binary rule skips a stream containing an early
            // NUL. -q must not report a match found in a later write.
            .{
                .name = "stdin -q NUL before match (binary skip)",
                .input = "\\000",
                .second_write = "foobar\\n",
                .z_args = "-q 'foobar'",
                .g_args = "-q -I 'foobar'",
            },
        };
        for (stdin_cases) |sc| {
            total_tests += 1;
            const input_cmd = if (sc.second_write) |second|
                try std.fmt.allocPrint(arena, "{{ printf '{s}'; sleep 1; printf '{s}'; }} 2>/dev/null", .{ sc.input, second })
            else
                try std.fmt.allocPrint(arena, "printf '{s}'", .{sc.input});
            // Keep arbitrary install paths out of the shell program.
            const cmd_z = try std.fmt.allocPrint(arena, "{s} | \"$1\" {s}", .{ input_cmd, sc.z_args });
            const cmd_g = try std.fmt.allocPrint(arena, "{s} | grep {s}", .{ input_cmd, sc.g_args });
            const z_res = runCmd(arena, init.io, &.{ "sh", "-c", cmd_z, "oracle", exe }) catch null;
            const g_res = runCmd(arena, init.io, &.{ "sh", "-c", cmd_g }) catch null;
            if (z_res != null and g_res != null and z_res.?.code == g_res.?.code and std.mem.eql(u8, z_res.?.stdout, g_res.?.stdout)) {
                passed += 1;
                common.printOut(init.io, "  [PASS] {s:<42} (exit {d})\n", .{ sc.name, z_res.?.code });
            } else {
                failed += 1;
                common.printOut(init.io, "  [FAIL] {s:<42} reason=STDIN_MISMATCH (zigrep {d}, grep {d})\n", .{ sc.name, if (z_res) |z| z.code else 255, if (g_res) |g| g.code else 255 });
            }
        }
    }

    common.printOut(init.io, "\n-------------------------------------------------------------------------------\n", .{});
    common.printOut(init.io, "Results: {d} PASSED, {d} FAILED (total {d})\n", .{ passed, failed, total_tests });
    common.printOut(init.io, "-------------------------------------------------------------------------------\n", .{});

    if (failed > 0) {
        std.process.exit(1);
    }
}
