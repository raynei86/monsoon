# Performance optimization plan

Planned next performance campaign. The method, correctness gates, and
measurement discipline follow [performance-history.md](performance-history.md);
every phase lands as its own commit only after its gates and a paired depth-6
A/B pass.

Two structural changes lead the plan, both mirroring the Nim reimplementation
[nimsoon](https://github.com/raynei86/nimsoon):

1. **Magic bitboards**: replace the four-ray slider attack computation with
   Kannan-magic table lookups.
2. **Streaming move generation**: stop building per-node move lists; produce
   and consume moves one at a time, the way nimsoon's inline iterators do.

They attack the hot path from two sides. Magic bitboards make every slider
attack and the per-node legality context cheaper. Streaming removes the list
machinery (`push`/`nreverse`, `nconc`, `remove-if-not`) that the root-cause
investigation measured at roughly 5% of runtime.

## Baseline

HEAD includes the side-parameters table and the macro hygiene work (`dc38b92`,
`1b9c777`), which measured **13.96-14.23 s at depth 6** (about 8.4-8.5M
nodes/s) and **26.4 B/node** against the Phase 1 state. Phase 0 re-measures
HEAD in a fresh image with the protocol below and records the component
benchmarks (`generate-moves`, `generate-legal-moves`, `make-legality-context`,
apply+undo) as same-image references.

Anatomy of one perft node today:

1. `make-legality-context`: `attacked-by-kingless` computes the full enemy
   attack map (one slider mask per enemy slider), `pinned-pieces` walks eight
   rays from the king, and an evasion mask is built when in check. A 64-entry
   pin-line array is allocated when pins exist.
2. `generate-moves`: seven list-returning generators; every emitter builds
   with `push` + `nreverse`, and the per-piece results are stitched with
   `nconc`.
3. `move-legal-p` per candidate: O(1) bit tests against the context.
4. `do-move!`/`undo-move!`: two `piece-at` scans (up to twelve `logbitp` each)
   plus board updates.

The 26.4 B/node goes almost entirely to internal-node move lists and pin-line
arrays: roughly one internal node per 24 counted leaves conses a ~35-move
list. Leaves only pay make/unmake. Allocation is low, but the list machinery
still costs time: `LIST-NREVERSE` is 3.1% of runtime, `NCONC` 1.8%, and
`generate-legal-moves` adds a `remove-if-not` copy.

## Phase 1: magic bitboards

**Design.**

- New `src/magic.lisp`, loaded after `attacks.lisp`, carrying the 64 Kannan
  rook and bishop masks, magics, and shifts (the same constants nimsoon uses;
  proven, so no build-time magic search) plus load-time table construction.
- The tables are built from the existing ray code, which becomes the slow
  reference: for each square, enumerate every relevant-occupancy subset of the
  mask (carry-rippler subset enumeration) and store the ray attack at the index
  computed from the product `subset * magic` shifted right by the square's
  shift. Dense tables: rook 64 x 4096 entries (2 MB), bishop 64 x 512
  (256 KB), one static allocation each.
- `rook-attack-mask`, `bishop-attack-mask`, `queen-attack-mask` keep their
  names, splice convention, and argument discipline, but expand to mask,
  multiply, shift, and a single `aref`. The ray macros stay as the table
  builder and the test reference.

**The one boxing risk** is the 64-bit multiply. Both operands are declared
`(unsigned-byte 64)` and the product is consumed by `(ldb (byte 64 0) ...)`,
so SBCL should emit a single wrap-around `mulq` with no bignum traffic. The
Phase 3 macro/function table in performance-history.md is the precedent for
keeping the splice convention: verify with the rook-gen component benchmark
that allocation stays flat (3.18 MB per 100k calls today) rather than rising.

**Why first.** One new file plus three macro redefinitions; move generation,
`attacked-by`, `checkers`, and the pin scan's consumers all get faster at
once, and the change is independent of anything in Phase 2. Slider-heavy
positions (Kiwipete) benefit most.

**Verification.** The build is exhaustive by construction (every relevant
occupancy of every square). Rove adds a randomized equivalence test (random
full occupancies, all 64 squares, magic vs ray for all three masks), then the
full gate. Paired A/B at depth 6 plus allocation and component benches.

**Expected.** +10-25% at depth 6, allocation unchanged. Estimate; the A/B
is the authority.

## Phase 2: streaming move generation

**Design.** Port nimsoon's streaming structure while keeping monsoon's
legality-context classification, which is stronger than nimsoon's
make-and-test legality. Nothing conses per node:

- **Buffer + driver (primary mechanism).** Per-piece emitters append packed
  moves into a caller-supplied `(simple-array move (256))` with a fill index
  (218 is the known maximum legal move count, so 256 covers pseudo-legal
  generation too). A `with-legal-moves`-style driver macro owns one buffer
  per ply for the whole run, fills it via the emitters, then iterates the
  filled slice, testing `move-legal-p` inline and skipping illegal moves.
  This realizes the "planned resolution" already recorded in
  performance-history.md.
- **Macro-spliced `do-moves` (alternative to A/B).** `(do-moves (move pos)
  ...)` splices its body at every emission point, the direct analog of Nim's
  inline iterators: zero buffer traffic, with the body duplicated per yield
  site (about 10 sites, acceptable for perft-sized bodies). Both mechanisms
  share the same emission core, so building both is cheap and the measurement
  picks the winner.

Per-node allocations removed alongside the lists: the pin-line array becomes
a per-ply buffer owned by the driver (same lifetime as the move buffer), and
the `legality-context` struct is reused per ply instead of allocated per
node. Target: **0 B/node and zero GC time at depth 6**, matching the
make/unmake era result.

**API compatibility.** `generate-moves` and `generate-legal-moves` keep their
signatures and list results as thin wrappers that run the driver and collect
at the boundary; tests, `uci.lisp`, and external users are unaffected.
`perft` (and any later search) consumes the driver directly.

**Verification.** Full gate; identical counts (move order may differ; the
tests are order-insensitive); paired A/B at depth 6; component benchmarks
measured on the driver path, not the wrapper.

**Expected.** +10-20% at depth 6: recovers the measured ~5% list overhead
plus list traversal and the `remove-if-not` copy; allocation 26.4 -> ~0 B/node.

## Phase 3: secondary optimizations

Each optional and individually measured:

1. **Piece-in-move encoding.** Pack the moving piece (3 bits) and the
   captured colored piece (4 bits) into the move: 6+6+3+5+3+4 = 27 bits,
   still a fixnum. `do-move!` drops both `piece-at` scans, and the undo path
   no longer passes codes back through values. Generators know both values
   at emission time. Expected +3-8%, mostly at leaves, where one make/unmake
   pair per counted node dominates.
2. **Lazy king-danger.** Reassess after Phase 1: `attacked-by-kingless`
   computes the full enemy attack map every node, and magic bitboards make it
   cheaper still. If it stays hot, compute it only when the king has candidate
   moves or castling is possible.
3. **Perft leaf bulk counting (decision point).** At depth 1, return the
   legal-move count without applying moves. Standard engine practice, roughly
   doubles depth-6 throughput, but it changes what perft measures (no
   make/unmake at the leaves). Include only if the goal is perft throughput
   rather than search-representative cost.

## Measurement protocol

Per performance-history.md: fresh image per commit, force recompile,
correctness gate first (13/13 rove, startpos `20/400/8902/197281/4865609/
119060324`, Kiwipete `48/2039/97862/4085603`, the extended battery and
castling probes, make/unmake round-trip), warm-up run, min of five timed runs
with full GC before each, allocation per node, and the paired parent/child
depth-6 A/B as the authoritative number. Deltas within +-5% are noise.

## Expected outcomes

| Phase | Depth-6 effect (estimate) | B/node |
|---|---|---|
| Baseline (Phase 0 confirms) | ~14.0-14.2 s, ~8.5M n/s | 26.4 |
| 1: magic bitboards | +10-25% | unchanged |
| 2: streaming movegen | +10-20% | ~0, zero GC |
| 3: piece-in-move | +3-8% | unchanged |
| Combined | ~1.35-1.5x, ~11-13M n/s | ~0 |

Estimates only; each phase's paired A/B is the authority. For calibration: the
queen.lisp comparison notes a ~4x gap to a C-era engine; phases 1-3 target the
movegen and attack share of that gap, with the rest being SBCL codegen at
`(safety 1)`.

## Landing

Commit per phase with its A/B numbers appended to performance-history.md;
update developer-guide.md after Phase 1 (attacks) and Phase 2 (movegen);
reconcile the README's depth-6 claim (about 8 s) with the measured history
(peak 14.25 s in August, ~14.0-14.2 s now) once the campaign lands; and delete
the stale FASLs of removed modules (`board.fasl`, `moves.fasl`, `main.fasl`)
from `src/` (gitignored, but they clutter the tree).
