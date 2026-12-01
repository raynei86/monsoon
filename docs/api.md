# Public API reference

All public symbols are exported from the `:monsoon` package in
`src/package.lisp`. This section documents those exported symbols and how to
use them.

## Types and constants

- `square` — type for a board square as an integer `[0, 63]`.
- `bitboard` — 64-bit integer bitboard representation.
- `file` — integer `[0, 7]` for file.
- `rank` — integer `[0, 7]` for rank.

## Square helpers

- `sq` — inline function mapping a keyword like `:e4` to its square index.
- `file-of` — returns the file index for a square.
- `rank-of` — returns the rank index for a square.

## Piece indexing

- `colored-piece-index` — returns an index `[0, 11]` for a piece/color pair,
  where `piece` and `color` are keywords such as `:pawn` and `:white`.

Internally, the index is computed as
`(+ (* (piece-index piece) 2) (color-index color))`, so all black
pieces are odd, and white pieces are even. The specific values can be
seen in `src/types.lisp`.

## Position representation

- `position` — struct representing a chess position.
- `with-position` — macro binding common position state:
  `side`, `occupied`, `friendly`, `enemy`.
- `pos-boards` — bitboards for each colored piece (12 entries).
- `pos-by-color` — bitboards for each color (2 entries).
- `pos-occupied-squares` — bitboard for all occupied squares
- `pos-side-to-move` — `:white` or `:black`.
- `pos-castling` — castling rights bitmask.
- `pos-ep-square` — en passant square or `NIL`.
- `pos-hash` — the Zobrist hash of the position, maintained incrementally by
  `place-piece!`/`remove-piece!` and `do-move!` (which returns the previous
  hash as a seventh value for `undo-move!` to restore); `position-from-fen`
  sets it from `compute-position-hash`. Equal positions hash equal, and
  positions differing only in an en-passant square that cannot be captured
  hash identically. `copy-position` carries the hash.

## Position queries

- `occupied-p` — returns true if a square is occupied.
- `color-at` — returns the occupant color (assumes occupied).
- `piece-at` — returns the occupant piece type (assumes occupied).
- `occupant-at` — returns `(values piece color)` or `(values NIL NIL)` if empty.
- `with-square` — macro binding `piece` and `color` at a square.
- `opponent` — returns the opposite color.

## Moves

- `move` — a packed fixnum encoding `from`, `to`, `promotion`, `flags`.
- `with-move` — macro binding `from`, `to`, `promotion`, `flags`.
- `do-move` — returns a new position after applying a move (does not mutate its input).
- `generate-moves` — returns pseudo-legal moves for the side to move.
- `king-in-check-p` — tests if a color is in check.
- `legal-move-p` — true if a move does not leave the mover in check.

## FEN

- `position-from-fen` — constructs a `position` from a FEN string.

## UCI protocol

- `uci-engine` — the engine class. Build one with `make-instance` and
  initargs; no subclassing needed: `:name` and `:author` (the id lines),
  `:options` (a list of `uci-option`), `:search-function`, `:synchronous`
  (t runs `go` inline; the default nil launches a bordeaux-threads worker),
  and `:ponder-capable` (advertises the Ponder option). Subclasses may
  still override any `uci-*` generic.
- `+uci-startpos-fen+` — FEN string for the standard starting position.
- `uci-run` — the blocking UCI loop reading an input stream and writing
  responses to an output stream.
- `uci-handle-line` — parse and dispatch a single UCI command line.
- `uci-go-parameters` — struct holding parsed `go` settings, accessible via
  `uci-go-param-depth`, `uci-go-param-wtime`, `uci-go-param-searchmoves`,
  etc.
- `uci-option` — an option declaration (name, type, default, min, max,
  vars, on-press). `uci-option-value` returns the typed current value,
  coerced by the declared type with the default as fallback; button options
  take an `:on-press` callback fired on `setoption`.
- `uci-parse-move` — parse and validate a UCI move string in a given position.
- `uci-move-string` — format a move (or `NIL`) into a UCI move string.
- `uci-send-info` — send one info line (depth, score, pv, ...) through the
  engine's output; call it from a search to report progress.
- `uci-stop-requested-p` — true after the GUI sends stop or quit; a running
  search should poll it and return promptly.
- `uci-ponder-hit-p` — true after ponderhit; a pondering search should poll
  it and switch to its timed logic.
- `uci-movetime-budget` — a suggested per-move budget in ms from the go
  clock parameters; returns nil when no clock was given.

### UCI quickstart

Provide a search function; the framework owns the wire protocol:

```lisp
(monsoon:uci-run
 (make-instance 'monsoon:uci-engine
                :name "My Engine"
                :author "Me"
                :search-function
                (lambda (engine position params)
                  ;; Your search here. Poll
                  ;; (monsoon:uci-stop-requested-p engine) and return
                  ;; promptly once it holds.
                  (let ((moves (monsoon:generate-legal-moves position)))
                    (values (first moves)      ; best move
                            (second moves)     ; optional ponder move
                            '(:depth 1)))))   ; final info before bestmove
```

The search is called as `(search engine position params)` and returns
`(values bestmove ponder info)`: the best move (a move object, a UCI
string, or nil to send 0000), an optional ponder move, and an optional
plist of `uci-send-info` fields the framework formats as the final info
line before bestmove.

While searching, poll `uci-stop-requested-p` and return promptly when it
holds. In a ponder search (the params carry the ponder flag) do not exit
on time or mate: poll `uci-ponder-hit-p`, and when it holds switch to your
timed logic, using `uci-movetime-budget` if you do not manage time
yourself.

## Example usage

```lisp
(defparameter *start*
  (monsoon:position-from-fen
   "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"))

(defparameter *moves* (monsoon:generate-moves *start*))

;; Pick the first legal move and apply it.
(defparameter *first-legal*
  (find-if (lambda (mv) (monsoon:legal-move-p *start* mv)) *moves*))

(defparameter *next* (monsoon:do-move *start* *first-legal*))

;; Inspect a square.
(monsoon:with-square (piece color) *next* (monsoon:sq :e4)
  (list piece color))
```
