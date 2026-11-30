# DFA line scanner with cached fast tables (2026-11-30)

Follow-up of `evidence/three-pending`. Same corpus (`big.txt`, 254 MB,
4 000 000 lines, generator in `evidence/multi-exact/README.md`; counts
`kamikaze` 1 803 090 and `HIT kamikaze` 20 000 agree with rg 14.1.0 and
GNU grep 3.11). Machine: 4 cores, 15 GB, warm page cache. Timings from
`timing.py`: 2 warm-ups, then 7-10 runs with stdout read through a pipe
(never `/dev/null`: GNU grep stops at the first match there). Baseline is
`main` at d7fffbc (it already has 04632b9, the NUL check fused in the DFA).

## What was slow

`callgrind` on 20 MB, `-c -E '[Hh][Ii][Tt] [Kk]'`: **76 instructions per
byte** in `Dfa.firstMatchingLineImpl`. Per byte it called `acceptWord` (not
inlined, returns `false` at once without `\b`), ran `isWordByte` twice and
re-read `self.trans.items` and `self.prog.has_wb` through `self`.

With `\b` it was worse: `step` (an NFA walk plus interning) ran on **every
byte**, because `trans` keys on (state, byte) and `\b` also depends on the
previous byte. `-c -E '\bfunc[a-z]*\b'` took 4.0 s against 0.32 s in rg.

The NUL check of 04632b9 itself is neutral: within +-3 % of 2dd1fc1 on all
four no-literal cases.

## Change (`src/regex.zig`)

`trans_fast`: a second transition table, filled lazily by the line scanner.
An entry is set only when the target is known and does not accept, no `\b`
ends a match before the byte, and the byte is none of `\n`, `\r`, NUL
(each is special in some mode, and one per-thread `Dfa` serves all
modes). Everything else stays `unknown`, so the inner loop is

    t = fast[key(s, byte)]; if (t == unknown) break; s = t;

and the outer loop handles the byte exactly as before, then caches it.
Without `\b` the key is (state, byte), 256 entries per state. With `\b`
it is (state, previous byte is a word byte, byte), 512 per state: `step`
and `acceptWord` are pure in those three while the cache is not flushed.
After a flush nothing is cached under the dead state id.

Now **12 instructions per byte** (the loop is bound by the dependent load).
The old loop stays as `firstMatchingLineGeneral`, the reference of the
new differential unit test.

## Results (median ms)

| case | main d7fffbc | new | rg | grep |
|---|---|---|---|---|
| `-c -E '\bfunc[a-z]*\b'` | 4005 | **417** | 320 | 543 |
| `-c -E '\bthe\b'` | 3528 | **478** | 380 | 706 |
| `-c -E 'e\b'` | 4011 | **447** | 607 | 463 |
| `-c -E 'e[a-z]$'` | 1429 | **790** | 1137 | 988 |
| `-c -E '[Hh][Ii][Tt] [Kk]'` | 1318 | **753** | 73 | 495 |
| `-c -E '^[a-z]{3} [a-z]'` | 1275 | **713** | 188 | 372 |
| `-c -E '[xyz]'` | 732 | **451** | 316 | 258 |
| `-c -E 'HIT k[a-z]+'` (literal) | 60 | 58 | 50 | 304 |
| `-c -F kamikaze` (literal) | 189 | 179 | - | - |

Raw runs: `final.json`, `wb.json`. Literal paths do not change.

The remaining gap on `[Hh][Ii][Tt] [Kk]`, `^[a-z]{3} [a-z]` and `[xyz]` is
not the DFA: rg turns small classes into a literal set (8 case variants
of `hit k`) or a byte set and runs a SIMD prefilter. ZiGrep's required
literal extraction only finds single literals. That is the next step.

## `-n` with 1.8 M matching lines

| case | zgrep | rg | grep |
|---|---|---|---|
| `-n -F kamikaze` | **481** | 692 | 921 |
| `-F kamikaze` (no `-n`) | 411 | 457 | - |
| `-c -F kamikaze` | 174 | - | - |

`-n` adds 70 ms over plain output (the line count, `countScalar`, which
`-n` needs); writing 113 MB of output is the other 240 ms over `-c`.
Formatting (`emitLine`, `Writer`, `fmt`) is ~18 % of the instructions.
Nothing safe left to cut: no change. Raw runs: `line_numbers.json`.

## Verification

- `zig build test`: 172 pass, 1 skipped. New tests: `firstMatchingLineOrNul`
  cases (NUL before/after the match, no NUL, empty lines, CRLF); cache
  flushes past `max_states`; one `Dfa` across plain/NUL/`--crlf` scans; the
  cached scanners against `firstMatchingLineGeneral` on random text with
  NUL and CR, 14 patterns with and without `\b`.
- Negative controls, each fails as it must: no NUL stop; no flush guard;
  caching NUL/CR transitions; `\b` table keyed without the previous byte.
- `zig build oracle`: 34/34. `zig build diff-fuzz`: 1 000 000 cases, 0
  divergences.
- Random differential against main (`randnul4.py`, `ZGREP_OLD`): 3 000 runs
  of the final binary with NUL at random offsets and CRLF, 35 patterns
  (no-literal regexes, `\b`, `\<`, `-w`, `--crlf`, literals), modes
  `-c -n -b --count-matches -m5`: 0 differences (plus 5 000 runs, also 0,
  of the intermediate version without the `\b` table).
- `-n` output identical (md5) to rg and GNU grep for 8 no-literal and `\b`
  patterns on `big.txt`.
- Conformance: batch 41/41, compact 53/53, m9 446/446. provenance 59/71
  and spill 42/44 fail the same checks on main in this sandbox
  (`bench-corpus/` not generated here; running as root makes the
  "unwritable directory" check moot).
