# Monsoon performance findings

Performance shortcomings found by profiling and code inspection on
2026-11-30. The working tree is at `8ee9a5a` (src identical to `a82c23d`;
`8ee9a5a` only updates the README). Measurements follow the protocol of
`performance-history.md`: correctness gate first, one warm-up, full GC before
every run, minimum of N timed runs.

## Environment

- SBCL 2.6.10 (the Autolith worker image; the host `/usr/bin/sbcl` is
  2.6.10-1.fc45, Roswell's managed SBCL is 2.6.5), `(speed 3) (safety 1)`
  from the per-file declaims, compiled from this tree the same day.
- Correctness gate before any timing: startpos perft 1-4 = `20/400/8902/197281`,
  Kiwipete depth 1 = `48`. Both pass.

## Baseline

| Benchmark | Min time | Throughput | Bytes consed | GC time |
|---|---|---|---|---|
| startpos perft 4 (197,281 nodes), min of 5 | 0.014 s | 14.1M n/s | 294,864 B (1.5 B/node) | 0 |
| startpos perft 5 (4,865,609 nodes), min of 2 | 0.356 s | 13.7M n/s | 9,828,320 B (2.0 B/node) | 0 |
| startpos perft 6 (119,060,324 nodes), min of 2 | 8.949 s | 13.3M n/s | 166,845,776 B (1.4 B/node) | 0.006 s |
| Roswell SBCL 2.6.5, startpos perft 4, min of 5 | 0.013 s | 15.2M n/s | 294,864 B (1.5 B/node) | 0 |

Component micro-benchmarks (per call, 200k-1M iterations after a full GC;
startpos unless noted):

| Operation | Time | Allocation |
|---|---|---|
| fill-moves (pseudo-legal gen, 20 moves) | 0.139 µs | 0 |
| legality-context-fill (per node) | 0.148 µs | ~48 B |
| attacked-by-kingless | 0.091 µs | ~48 B |
| pinned-pieces-into | 0.061 µs | 0 |
| generate-pawn-moves-into (white) | 0.070 µs | 0 |
| generate-pawn-moves-into (black) | 0.070 µs | 0 |
| generate-knight-moves-into | 0.025 µs | 0 |
| with-move-applied (make + unmake) | 0.051 µs | 0 |
| do-legal-moves driver (full node) | 0.518 µs | ~48 B |
| move-legal-p (quiet king move) | 0.010 µs | 0 |
| move-legal-p (en passant candidate) | 0.303 µs | ~224 B |
| move-legal-p (castling candidate, lone enemy king) | 0.038 µs | 0 |
| generate-legal-moves (list API) | 0.670 µs | ~368 B |

Startpos generates only pawn and knight moves (16 pawn + 4 knight): the
white king is boxed in by its own pieces and the castling squares are
occupied, so slider and king generator costs come from the profile shares
below rather than these per-call numbers.

Reading the budget: at depth 4 there are 197,281 leaves and 9,323 internal
nodes (plies 0-3). Leaves pay make/unmake (~0.05 µs) plus a depth-0 call;
internal nodes pay the full driver (~0.52 µs). The depth-6 CPU profile
confirms the split from the other side: make/unmake plus its
unwind-protect cleanup is ~52% of runtime, the perft driver loop itself
~20%, and all node-side work (generation, legality context, per-move
classification) ~28%.

## Implementation notes

Hot-path notes taken while reading the code, with line references as of
`8ee9a5a`.

### Position (src/position.lisp)

- Triple-redundant bitboards: `pos-boards` (12), `pos-by-color` (2),
  `pos-occupied-squares`. All mutation goes through `place-piece!` and
  `remove-piece!`, which keep the three views in sync (lines 80-100).
- `do-move!` (131-192) finds the moving and captured colored-piece codes with
  `piece-at` (a scan of up to 6 boards, `position.lisp:48-59`), applies the
  move, and returns 6 undo values; `undo-move!` (194-228) restores.
  `with-move-applied` (230-245) wraps apply/body/undo with unwind-protect.
- `do-move` (247-251) is the copying variant used by the list API and by the
  en-passant legality branch in `movegen.lisp`.

### Move generation (src/movegen.lisp)

- Per-ply `movegen-state` (82-116): a 256-entry move buffer with a fill index,
  a 64-entry pin-line array, and a legality context wired to that array.
  `fill-moves` (281-293) resets the fill index and runs the seven generators;
  each generator re-derives `side`/`occupied`/`friendly`/`enemy` through
  `with-position`.
- `legality-context-fill` (297-314) runs once per node: it computes the full
  enemy attack map with the own king removed via `attacked-by-kingless`, the
  pinned set and pin lines via `pinned-pieces-into`, and an evasion mask via
  `evasion-mask` when in check.
- `move-legal-p` (323-353) classifies each buffered move with O(1) bit tests:
  castling re-runs `attacked-by` on the safe squares (331-337), king moves test
  the precomputed danger map, en passant applies the copying `do-move` and a
  fresh `king-in-check-p` (344-345), and pins/evasions use the pin-line array.
- `perft` (410-425) drives `do-legal-moves` at each ply and `with-move-applied`
  at every leaf, including the depth-1-to-0 boundary.

### Attacks (src/attacks.lisp)

- Magic bitboards (161-334): dense tables (2 MB rook, 256 KB bishop) built at
  load from the ray reference; the hot-path masks splice `(square occupied)`
  directly to avoid a function boundary (comment at 112-116).
- `attacked-by` (345-368) unions pawn shifts, knight and king table lookups,
  and one magic lookup per enemy slider square. `attacked-by-kingless`
  (370-377) masks the king out of occupancy and calls it.
- `pinned-pieces-into` (404-439) walks all 8 directions from the king every
  node, finding near/far blockers per ray.
- Cross-file ftype declarations (441-456) keep returned bitboards typed for
  callers in other files; two of them mismatch the derived types at load time
  (style-warnings), which is cosmetic but signals the ordering problem behind
  finding 2.

### Types (src/types.lisp)

- Packed 20-bit move (127-193). `side-parameters` (211-231) holds per-color
  geometry and castling masks; six mask slots are typed `bitboard`, so SBCL
  stores them as raw words and every accessor read converts word to tagged
  integer (cost-20 compiler notes on `side-start-rank`, `side-promo-rank`,
  `side-kingside-empty`, `side-queenside-empty`, `side-kingside-safe`,
  `side-queenside-safe`). Measured allocation in pawn generation is 0 under
  SBCL 2.6.10, so these are small instruction-sequence costs, not consing.
  White `promo-rank` (+rank-8+) genuinely exceeds fixnum range, so re-typing
  that one slot is not an option without changing what it stores.

## Findings

Ranked by expected impact on perft. Each names the evidence, the fix sketch,
and the relation to `optimization-plan.md` where one exists.

### 1. Leaf make/unmake dominates perft (plan phase 3.3)

Every leaf of a depth-N run pays a full `do-move!`/`undo-move!` pair just so
`perft` can recurse to depth 0 and add 1 (movegen.lisp:410-425). The
depth-6 profile puts make/unmake plus its unwind-protect cleanup at ~52%
of runtime (`DO-MOVE!` 30.3%, `UNDO-MOVE!` 18.3%, cleanup FLET 3.4%), and
the leaf share grows with depth (24 leaves per depth-1 node at depth 6).

Two independent levers:
- At depth 1, return the legal-move count without applying moves. This is
  `optimization-plan.md` phase 3.3; its own estimate is "roughly doubles
  depth-6 throughput", and a 52% leaf share is consistent with that. It
  changes what perft measures (no make/unmake at leaves), so it should stay
  a deliberate decision point as the plan says.
- The `with-move-applied` unwind-protect cleanup costs 3.4% on its own.
  Perft's leaf loop cannot throw, so a plain apply/undo pair there (or a
  documented no-unwind variant of the macro for hot loops) is safe, while
  the protected form stays the default for callers that can non-local-exit.

### 2. attacked-by-kingless conses ~48 B per node and runs unconditionally

`legality-context-fill` computes the full enemy attack map at every node via
`attacked-by-kingless`, which calls `attacked-by` across a function boundary
(attacks.lisp:370-377). The call and return convert raw words to tagged
integers, and both the kingless occupancy and the danger map exceed fixnum
range whenever g8/h8 squares are involved, so each call allocates bignums:
~48 B measured at startpos, and the allocation profile attributes 99% of
all perft consing to exactly two ALLOC-UNSIGNED-BIGNUM sites reached through
`legality-context-fill`. CPU-wise it is 3.6% of depth-6 runtime
(`ATTACKED-BY` 3.4% + the kingless wrapper 0.2%); the only other hot-path
allocation is the en-passant branch of finding 6.

The ftype declarations at the end of attacks.lisp (441-456) protect callers
in other files, but they execute after the defuns in the same file, so the
intra-file call from `attacked-by-kingless` to `attacked-by` was compiled
against an unknown signature and bakes the boxing in. The load-time
style-warnings about mismatched ftype proclamations are the visible symptom.

Fixes, in increasing order of effort:
- Move the ftype declarations before the defuns they describe (or into a
  prelude) so intra-file callers compile against the declared types.
- Splice the attack computation with the same macro technique the file
  already uses for attack masks, removing the boundary entirely.
- Compute king-danger lazily, only when the king has candidate destinations
  or castling is possible (plan phase 3.2). At startpos the king has no
  moves at all (boxed in), so the map is pure waste there; after any pawn
  move it usually does have moves, so measure the real mix before assuming
  this one pays.

### 3. move-legal-p pays a full call per candidate

The driver classifies 20-35 buffered moves per node with one `move-legal-p`
call each; the residual `0.518 - 0.139 - 0.148 = 0.23 µs` of the driver is
that loop: 9.9 ns measured for a quiet king move, ~11 ns amortized over a
startpos node, buying four ldb extractions plus bit tests. It is 5.0% of
depth-6 self time. Declaring `move-legal-p` inline (or splicing the
classification into the driver loop) removes the call overhead and lets SBCL
keep the unpacked move in registers.

### 4. Seven generators re-derive the same position bindings

`fill-moves` calls seven generators and each re-runs `with-position` (seven
redundant reads of side/color/occupied/friendly/enemy per node). Hoisting the
bindings into `fill-moves` once, or a `with-position` wrapper around the
sequence, is a small clean win consistent with the side-parameters design.

### 5. pinned-pieces-into walks 8 rays with no early exit

When the enemy has no sliders the walk is pure overhead; when it has only
orthogonal sliders the four diagonal rays are too. Guard the `dolist` on the
slider bitboards that exist (attacks.lisp:404-439). Cheap and zero-cost.

### 6. En passant legality uses the copying do-move

`move-legal-p`'s EP branch applies the copying `do-move` (fresh boards
arrays) and runs `king-in-check-p` on the copy (movegen.lisp:344-345).
Measured: 0.30 µs and ~224 B per EP candidate, about 30x a quiet
classification (9.9 ns), and the only hot-path allocation besides finding 2
(the `MOVE-LEGAL-P` -> `DO-MOVE` -> `MAKE-POSITION` chain is visible in the
allocation profile). EP moves are rare, so today's total share is small, but
the fix is trivial: `with-move-applied` plus `king-in-check-p` on the
in-place position gives the same answer without the copy.

### 7. Castling legality recomputes a full attack map

The castling branch calls `attacked-by` (default occupancy) to test two
transit squares (movegen.lisp:331-337). Measured 38 ns against a lone enemy
king, but the cost is a full enemy attack map, so it scales with the enemy
army (~0.09 µs at startpos). A targeted single-square attack test per
transit square, or reusing the already-computed danger map where the
semantics allow, avoids a second full-map computation per castling move.

### 8. evasion-mask recomputes checkers on check nodes

`evasion-mask` calls `checkers` (movegen.lisp:58-69) after
`legality-context-fill` already paid for `attacked-by-kingless`; check nodes
therefore pay two enemy-attack computations. Reusing the single checker
square from the danger computation (the king square is set in the danger map)
collapses this to a ray lookup plus the +between+ entry.

### 9. Compile-time notes worth cleaning

Collected by force-recompiling the system with notes captured (full list
in the appendix): about 50 note occurrences, mostly cost-20
word-to-integer coercions at raw-word struct accessors (`side-parameters`,
`legality-context`, position), plus generic-arithmetic notes in the
load-time table builders and the cold FEN parser. None of them cons in
the measured hot path, so they are instruction-level polish, not urgent.

### 10. The documented baseline does not reproduce today

`performance-history.md` records HEAD at 7.89M n/s and 26.4 B/node (depth
4). This session measures 14.1M n/s and 1.5 B/node on the same tree and
machine, and an A/B under the sweep's own Roswell toolchain (SBCL 2.6.5)
matches the worker: perft 4 min 0.013 s (15.2M n/s) with exactly the same
294,864 B consed per run. Neither current SBCL reproduces the documented
numbers, so the history baseline was recorded under different conditions:
an older SBCL when the sweep ran (AGENTS.md's target was 2.4.x; both
installed Lisps are now 2.6.x), or different machine state. Consequences:
- Relative findings (runtime shares, allocation sources) hold regardless
  of the absolute numbers.
- The history table needs a re-baseline entry on today's toolchain, and
  future sweeps should record the SBCL version next to the machine.
- The optimization plan's phase targets (+10-25% etc.) were sized against
  the old baseline; re-measure before choosing what to do first.

### 11. Zobrist hashing landed; the transposition consumer did not

`pos-hash` is maintained incrementally on every mutation (seeded key table in
`src/hash.lisp`; `place-piece!`/`remove-piece!` XOR piece keys, `do-move!` adds
the side, castling, and ep keys). The paired A/B against the pre-hashing
parent measured the maintenance cost as noise-to-positive: perft-4 min
23.0→20.0 / 18.0→16.0 ms across two order-swapped pairs and depth-6
11.695→10.651 s, with allocation byte-identical on both sides (294,864 B at
depth 4, 166,845,776 B at depth 6, 1.4-1.5 B/node). Nothing reads the hash
yet, so perft still re-counts transpositions; a transposition table or
repetition detector is the remaining consumer work.

### 12. The UCI loop is synchronous

`uci-go` blocks the I/O loop, so a single-threaded engine cannot see `uci-stop`
mid-search (documented in developer-guide.md). Not a perft issue; it matters
the moment a search is implemented on top.

## Profile evidence

CPU profile of startpos perft 6 under `sb-sprof` (2 ms interval, 3,833
samples, 7.67 s of sampling; self-time shares):

| Function | Self share |
|---|---|
| `DO-MOVE!` | 30.3% |
| `PERFT` (driver loop, recursion, leaf setup) | 20.1% |
| `UNDO-MOVE!` | 18.3% |
| `GENERATE-PAWN-MOVES-INTO` | 5.1% |
| `PINNED-PIECES-INTO` | 5.0% |
| `MOVE-LEGAL-P` | 5.0% |
| `ATTACKED-BY` | 3.4% |
| unwind-protect cleanup FLET | 3.4% |
| knight + bishop + rook + queen + king + castling generators | 7.6% |
| `FILL-MOVES` + `LEGALITY-CONTEXT-FILL` self | 1.3% |

Grouped: make/unmake plus cleanup ~52%, driver self ~20%, node-side work
~28%. `CHECKERS`, `EVASION-MASK`, and `DO-MOVE` are each 0.1% or less at
this mix (check nodes and EP nodes are rare from startpos).

Allocation profile of startpos perft 5 (`sb-sprof` alloc mode, 301 samples
~= 9.6 MB): 99% of all consing is the two `ALLOC-UNSIGNED-BIGNUM` sites
reached through `legality-context-fill` (finding 2); the remainder is the
en-passant branch's position copy (finding 6).

## Appendix: compiler notes

Force-recompile of all seven files under SBCL 2.6.10, notes deduplicated
per file, occurrence count in parentheses:

- src/types.lisp: `doing unsigned word to integer coercion (cost 20) to
  "<return value>"` (6), one per bitboard-typed `side-parameters` accessor;
  `unable to open code` in `sq` (CHAR-DOWNCASE on CHARACTER vs BASE-CHAR).
- src/position.lisp: word-to-integer coercions (4); `forced to do
  LOGAND-WORD-MASK (cost 9)` (3).
- src/attacks.lisp: word-to-integer coercions (8); `forced to do GENERIC-+`
  (2) and one forced full call, all in the magic-table builder (load-time
  only).
- src/movegen.lisp: word-to-integer coercions to return values (6), the
  `legality-context` raw-word slots read during classification.
- src/fen.lisp: forced GENERIC-+/GENERIC-- arithmetic and runtime array
  element-type dispatch; cold parse path, harmless.
- Load time: two STYLE-WARNINGs that the ftype proclamations for
  `attacked-by-kingless` and `pinned-pieces-into` do not match their derived
  types (see finding 2 for why that matters).

None of these cons in the measured hot path: the coercion sites are
instruction-sequence costs, and the load-time ones are paid once.

## Reproduction

```lisp
;; in a fresh SBCL with the system registered:
(asdf:load-system :monsoon)
(let ((pos (monsoon::position-from-fen
            "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1")))
  (monsoon::perft pos 4)                  ; warm-up
  (loop repeat 5
        do (sb-ext:gc :full t)
           (let ((t0 (get-internal-real-time))
                 (b0 (sb-ext:get-bytes-consed)))
             (monsoon::perft pos 4)
             (format t "~,3f s, ~d B~%"
                     (/ (- (get-internal-real-time) t0)
                        internal-time-units-per-second)
                     (- (sb-ext:get-bytes-consed) b0)))))
```
