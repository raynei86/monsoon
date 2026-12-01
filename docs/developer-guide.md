# Developer guide

This guide covers the internal architecture, data representations, and algorithms used by Monsoon. It assumes familiarity with Common Lisp but not with chess engine internals.

## Codebase layout

```
monsoon.asd          — ASDF system definition (main + test systems)
src/
  package.lisp       — single package :monsoon with all exports
  types.lisp         — squares, bitboards, pieces, colors, castling rights and
                       geometry, per-side parameters, packed move type
  hash.lisp          — Zobrist key table and the from-scratch hash fold
  position.lisp      — position struct, board mutation, make/unmake, position macros
  utils.lisp         — bitboard helpers (lsb, msb) and the do-bitboard macro
  attacks.lisp       — attack tables, ray math, magic bitboards, attacked squares, checks, pins
  movegen.lisp       — move generation, legality classification, perft
  fen.lisp           — FEN string parsing → position
  uci.lisp           — UCI protocol engine base class and I/O loop
tests/
  main.lisp          — rove test suite
docs/
  api.md                 — public API reference
  developer-guide.md     — this file
  performance-history.md — measured perft history across the git timeline
```

## Type system

All fundamental types are defined as `deftype` aliases over CL integer types, keeping the codebase type-annotated without struct overhead.

| Type | Underlying type | Meaning |
|---|---|---|
| `square` | `(unsigned-byte 6)` | Board index 0–63, computed as `rank * 8 + file` |
| `bitboard` | `(unsigned-byte 64)` | One bit per square |
| `castling-rights` | `(unsigned-byte 4)` | One bit each for WK, WQ, BK, BQ |
| `color` | `(member :white :black)` | Side |
| `piece` | `(member :pawn … :king)` | Piece kind |
| `colored-piece-code` | `(unsigned-byte 4)` | Combined piece+color index |
| `move` | `(unsigned-byte 20)` | Packed from/to/promotion/flags |

- 12 colored-piece bitboards (`pos-boards`): one per piece kind and color.
- 2 color bitboards (`pos-by-color`): aggregate by color.
- An occupancy bitboard that is always kept in sync.
- Side to move, castling rights, en passant square, and clocks.

The `sq` function converts symbolic square names (`:e4`, `:h1`, etc.) to their integer index. It is declared `inline`, so constant calls inside `defconst` and other load-time forms fold to a single integer at compile time; it also accepts runtime values.

`colored-piece-index` maps a `(piece, color)` pair to an integer in `[0, 11]` by interleaving colors: white pawn → 0, black pawn → 1, white knight → 2, and so on up to black king → 11. This index is the key into every `pos-boards` array slot. `color-index` and `piece-index` compute the components separately when needed.

All constants use `defconst` (imported from `serapeum`) rather than `defconstant`. SBCL treats `defconstant` redefinition as an error during interactive development; `defconst` avoids this while still communicating the intent.

Per-color movement and castling knowledge is collected in the `side-parameters` table (see "Move generation"), so no code branches on `:white`/`:black` to decide a shift direction or a rook square. Each record carries the pawn shifts and rank masks plus the castling squares, rights bits, and empty/safe masks.

## Board representation

Monsoon uses a triple-redundant bitboard representation. A `position` struct holds three overlapping views of the same board state:

- **`pos-boards`** — 12-element array indexed by `colored-piece-index`, one bitboard per colored piece.
- **`pos-by-color`** — 2-element array, the aggregate occupancy for each color.
- **`pos-occupied-squares`** — the union of the two color boards.

The redundancy is intentional: different parts of move generation need different views, and keeping all of them in sync avoids repeated union operations in tight loops.

All mutations go through `place-piece!` and `remove-piece!`, which update all three views atomically. `do-move` copies the position via `copy-position` before mutating it, so the input position is never modified. For hot paths, `do-move!` applies a move destructively and returns the values `undo-move!` needs to restore it; the `with-move-applied` macro wraps apply/body/undo so a single position can be reused instead of copied per move.

## Move generation

Move generation is split into two stages: pseudo-legal generation followed by legal filtering. The packed `move` representation lives in `types.lisp`, together with the two-entry `side-parameters` table that holds every per-color value; attack tables and queries live in `attacks.lisp`, and the generators and legality layer in `movegen.lisp`.

### Pseudo-legal generation

The seven per-piece generators (`generate-pawn-moves-into` through `generate-castling-moves-into`) append packed `move` integers into a reusable per-ply buffer owned by a `movegen-state`: a 256-entry `(simple-array move (256))` with a fill index, a 64-entry pin-line array, and a legality context wired to that array (218 is the known maximum legal move count, so 256 covers pseudo-legal generation too). States are created lazily in `*movegen-states*`, one per ply; index 127 is the scratch state used by the list API wrappers, and `perft` owns plies 0 onward, so the hot path allocates nothing per node. Each generator binds `side`, `occupied`, `friendly`, and `enemy` with `with-position`; the `emit-moves`, `emit-pawn-moves`, and `emit-pawn-promos` macros append one move per set bit of a target bitboard, deriving the source square from the shift where the pawn math allows it.

`fill-moves` runs the seven generators into a state and returns the count. The `do-pseudo-moves` and `do-legal-moves` driver macros fill a state and then run their body once per move — the legal driver tests `move-legal-p` inline and skips illegal entries — and nesting them requires a different ply index per level. `generate-moves` and `generate-legal-moves` remain as thin boundary wrappers that collect a driver pass into a list, so callers that want lists are unaffected.

**King and knight** moves are handled identically: a precomputed attack table (`+king-attacks+` and `+knight-attacks+`) is indexed by the piece's square, and the result is masked against friendly squares to exclude self-captures. The `emit-major-piece-moves` macro factors out this common pattern.

**Sliding pieces** use magic bitboards. Each of `rook-attack-mask`, `bishop-attack-mask`, and `queen-attack-mask` expands to one relevant-occupancy mask, one 64-bit multiply by the square's Kannan magic, one right shift, and a single lookup into a dense per-square table (2^12 entries per rook square, 2^9 per bishop square). The tables are built at load time from the ray forms: `slow-rook-attacks` and `slow-bishop-attacks` attack every relevant-occupancy subset of every square, and each result is stored at the index its magic hash produces. The ray tables (`+rays+`, `ray-attacks+`, `ray-attacks-`) stay as the table builder and the reference implementation for the equivalence tests.

The attack-mask forms (`rook-attack-mask`, `bishop-attack-mask`, `queen-attack-mask`) take `(square occupied)` as explicit arguments and splice them into the expansion; they have no anaphoric bindings. They are deliberately macros rather than functions: a function boundary forces an extra 64-bit representation conversion per slider call (measured — see `docs/performance-history.md`). Their arguments are spliced directly, so pass simple expressions; all current call sites pass variables.

`union-attacks` uses the same explicit-binding convention as `do-bitboard`: write `(union-attacks (sq bb) expr)` and `sq` is bound to each set bit of `bb`.

**Pawns** are handled entirely with bitboard shifts and masks, with no per-pawn iteration. Single pushes, double pushes, east captures, and west captures are each computed as a bitboard operation on all pawns at once. Target bitboards are then split against the promotion-rank mask to separate promotion moves from quiet moves before emitting packed `move` integers. En passant is handled by masking captures against a single-bit bitboard for the en passant square. The shift amounts, start rank, and promotion rank come from `side-params`, so one code path serves both colors.

**Castling** checks the relevant rights bits and empty-path masks, then emits a king move tagged with `+move-flag-kingside+` or `+move-flag-queenside+`. The rook relocation is handled inside `do-move!` when those flags are present, rather than in the generator itself; the squares come from the castling fields of `side-params`.

### Legal filtering

Legality is classified without making each move. `legality-context-fill` computes the per-position invariants into a reused `legality-context`: `king-danger` (enemy attacks with the moving king removed, which both detects check and validates king destinations), the set of own pieces pinned to the king with the line each is restricted to (written by `pinned-pieces-into` directly into the state's own pin-line array, so no per-node array is allocated), and an evasion mask when in check (capture the checker or block its ray). `move-legal-p` then classifies each buffer entry with O(1) bit tests — castling must not be out of/through/into check (the transit and destination squares come from the wing's `side-kingside-safe`/`side-queenside-safe` mask), king moves must not land on an attacked square, pinned pieces must stay on their pin line, and in-check moves must reach the evasion mask. Everything else is legal. The `do-legal-moves` driver applies these tests inline while iterating the buffer; `generate-legal-moves` and the fresh-context `make-legality-context` remain for callers that want lists or a one-off context. Pseudo-legal generation emits captures of any enemy piece, including the king, so `move-legal-p` assumes a legal position; a position where the side to move can capture the enemy king (canonical CPW position 3, whose black king is already attacked with white to move) is outside the supported domain, as it was before the streaming refactor.

## FEN parsing

`position-from-fen` is the primary constructor for positions. The `with-fen-fields` macro destructures the six space-separated FEN fields from the input string using `tokens`. Each field is then parsed by a dedicated helper: `parse-placement` walks the piece-placement string and calls `place-piece!` for each piece character it encounters; `parse-castling` accumulates the rights bits; `parse-ep-square` converts the algebraic square string to an index by interning it as a keyword and passing it through `sq`.

FEN parsing does not validate the resulting position. It trusts well-formed input.

## UCI engine layer

`uci-engine` is a CLOS class that handles the full UCI wire protocol,
leaving the search to a caller-provided function. The I/O loop (`uci-run`)
reads lines, dispatches via `uci-handle-line`, and writes responses through
the engine's output lock so the reader and a running search never interleave
lines.

Customization is by initargs first: `:name`, `:author`, `:options`,
`:search-function`, `:synchronous` and `:ponder-capable`. Every generic
below has a default that reads the slot or does nothing, so subclasses
override only what differs:

| Generic | Default behaviour |
|---|---|
| `uci-engine-name` / `uci-engine-author` | Reads the `:name` / `:author` initarg |
| `uci-engine-options` | Reads the `:options` initarg, plus the Ponder option when `:ponder-capable` |
| `uci-new-game`, `uci-ready`, `uci-position-updated` | No-op hooks |
| `uci-set-option` | Fires button `:on-press`; stores other values typed by their declared option type |
| `uci-go` | Calls the `:search-function` as `(search engine position params)` |
| `uci-stop` | Sets the stop flag; searches poll `uci-stop-requested-p` |
| `uci-ponderhit` | Sets the ponder-hit flag; pondering searches poll `uci-ponder-hit-p` |
| `uci-quit` | Requests a stop so a running search worker exits |

`go` runs the search on a bordeaux-threads worker and returns immediately,
so the reader loop stays live: `isready` is answered during a search and
`stop` interrupts it. The worker sends the final info line and bestmove
itself, and a search that errors still answers `bestmove 0000`. A second
`go` while a live search runs is refused with an info string; if that
search is already winding down after a superseded position (a ponder
miss), the launch waits briefly for it. Pass `:synchronous t` for the
inline mode the tests use.

The search returns `(values bestmove ponder info)`: a move object, a UCI
string or nil for 0000; an optional ponder move; and an optional plist of
`uci-send-info` fields the framework formats as the final info line before
bestmove.

## Zobrist hashing

`src/hash.lisp` builds the 793-key table at load time: 768 piece keys addressed as `cpc*64 + square`, a side key, 16 castling-rights keys, and 8 ep-file keys. A xoshiro256** generator seeded through splitmix64 from the fixed constant `+zobrist-seed+` (#x6D6F6E736F6F6E21) fills it, so every image derives the identical keys and the implementation's random state is never touched. Keys are masked to 62 bits, keeping every XOR chain a positive fixnum so hash maintenance never conses. Golden tests pin the seed state, the first generator outputs, spread table entries, and the full rederivation order, so any rekeying breaks loudly.

`pos-hash` equals the fold of every piece key, the side key when Black is to move, the castling-rights key, and the ep-file key when an en-passant capture is actually possible. `compute-position-hash` performs that fold from scratch, and `position-from-fen` ends with it. Incrementally, `place-piece!` and `remove-piece!` XOR the piece keys in and out — they already cover every board mutation — and `do-move!` XORs the side key, swaps the castling keys when rights change, takes the old ep key out and folds the new one in, and returns the previous hash as a seventh value that `undo-move!` restores. `with-move-applied` threads that value with the other undo values, and `copy-position` carries it.

The ep file is hashed only while a pawn of the side to move could actually capture it: `ep-capture-possible-p` shifts the side-to-move pawn board by the side's own capture shifts under the movegen file guards. Positions that differ only in an un-capturable ep square therefore hash identically, which is what repetition detection and transposition tables want. No consumer reads `pos-hash` yet; the maintained hash is the primitive for both.

## Extending the library

**Adding a new move flag:** the `flags` slot of `move` is `(unsigned-byte 5)`, so five bits are available. Define a new `+move-flag-*` constant in `types.lisp`, handle it in `do-move`, and emit it from the appropriate generator.

**Implementing a search engine:** subclass `uci-engine` and override `uci-go`. `generate-legal-moves` is the starting point for enumerating candidates. Keep all engine-specific state in the subclass slots.

## Dependencies

| Library | Role |
|---|---|
| `serapeum` | `defconst`, `tokens` |
| `rove` | Test framework (test system only) |

The package uses only `:cl`; `do-bitboard` and plain `loop` are the iteration idioms within `:monsoon`.
