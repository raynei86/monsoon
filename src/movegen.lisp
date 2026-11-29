;;;; Move generation, legality classification, and perft.

(in-package #:monsoon)

(declaim (optimize (speed 3) (safety 1)))

;;; Move generation appends packed moves into reusable per-ply buffers
;;; (MOVEGEN-STATE) instead of allocating lists.  Perft and future searches
;;; own one state per ply, so the hot path conses nothing per node; the
;;; list-returning GENERATE-MOVES and GENERATE-LEGAL-MOVES stay as thin
;;; boundary wrappers over the same generators.

(defun checkers (pos color)
  "Return a bitboard of the squares of enemy pieces giving check to COLOR's king."
  (declare (type position pos) (type color color))
  (let* ((king-bb  (aref (pos-boards pos) (colored-piece-index :king color)))
         (king-sq  (lsb king-bb))
         (opp      (opponent color))
         (occupied (pos-occupied-squares pos))
         (opp-pawns   (aref (pos-boards pos) (colored-piece-index :pawn   opp)))
         (opp-knights (aref (pos-boards pos) (colored-piece-index :knight opp)))
         (opp-bishops (aref (pos-boards pos) (colored-piece-index :bishop opp)))
         (opp-rooks   (aref (pos-boards pos) (colored-piece-index :rook   opp)))
         (opp-queens  (aref (pos-boards pos) (colored-piece-index :queen  opp)))
         (opp-king    (aref (pos-boards pos) (colored-piece-index :king   opp)))
         ;; King-shift trick: an enemy pawn attacks the king from exactly the
         ;; squares the defender's own pawns would capture, so shift the king
         ;; by the defender's capture shifts.
         (params (side-params color))
         (pawn-cap-e (side-cap-e-shift params))
         (pawn-cap-w (side-cap-w-shift params)))
    (logior
     (logand (ash (logand king-bb +not-file-h+) pawn-cap-e) opp-pawns)
     (logand (ash (logand king-bb +not-file-a+) pawn-cap-w) opp-pawns)
     (logand (aref +knight-attacks+ king-sq) opp-knights)
     (logand (bishop-attack-mask king-sq occupied)
             (logior opp-bishops opp-queens))
     (logand (rook-attack-mask king-sq occupied)
             (logior opp-rooks opp-queens))
     (logand (aref +king-attacks+ king-sq) opp-king))))

(defun king-in-check-p (pos color)
  "Return true if COLOR's king is in check in POS."
  (not (zerop (checkers pos color))))

(defstruct (legality-context (:constructor %make-legality-context)
                             (:conc-name legality-context-))
  "Precomputed invariants used to classify move legality without making the
move or scanning for checks on every candidate."
(side :white :type color)
  (king-sq 0 :type square)
  (in-check-p nil)
  (king-danger 0 :type bitboard)
  (pinned 0 :type bitboard)
  (pin-lines nil :type (or null (simple-array bitboard (64))))
  (evasion-mask 0 :type bitboard))

(defun evasion-mask (pos side)
  "Return the target squares a non-king move must reach to resolve a check on
SIDE. Returns +FULL-BOARD+ when SIDE is not in check and 0 for double check."
  (let* ((checkers-bb (checkers pos side))
         (n (logcount checkers-bb)))
    (cond
      ((zerop n) +full-board+)
      ((> n 1) 0)
      (t (let* ((king-sq    (lsb (aref (pos-boards pos) (colored-piece-index :king side))))
                (checker-sq (lsb checkers-bb)))
           (logior (ash 1 checker-sq)
                   (aref +between+ king-sq checker-sq)))))))

(defun evasion-move-p (ctx move)
  "Return true if MOVE resolves the check recorded in context CTX.
Only called for non-king moves while the side to move is in check."
  (with-move (from to promotion flags) move
    (declare (ignore promotion flags))
    (and (logtest (ash 1 to) (legality-context-evasion-mask ctx))
         (or (not (logbitp from (legality-context-pinned ctx)))
             (logtest (ash 1 to) (aref (legality-context-pin-lines ctx) from))))))

;;; Reusable per-ply move-generation state.

(defstruct (movegen-state (:constructor %make-movegen-state)
                          (:conc-name mgs-))
  "Per-ply scratch state for move generation: a move buffer, its fill index,
and a legality context whose pin-line array is the state's own."
  (buffer (make-array 256 :element-type 'move :initial-element 0)
   :type (simple-array move (256)))
  (fill 0 :type (integer 0 256))
  (pin-lines (make-array 64 :element-type 'bitboard :initial-element 0)
   :type (simple-array bitboard (64)))
  (context (%make-legality-context)
   :type legality-context))

(defun make-movegen-state ()
  "Build a MOVEGEN-STATE with the context's pin-line array wired to the
state's own."
  (let ((state (%make-movegen-state)))
    (setf (legality-context-pin-lines (mgs-context state))
          (mgs-pin-lines state))
    state))

(defparameter *movegen-states*
  (make-array 128 :initial-element nil)
  "Per-ply reusable MOVEGEN-STATEs, indexed by ply.  Index 127 is the
scratch state used by the list-returning API wrappers; perft and search
own plies 0 onward.  One state is about 1.7 KB.")

(declaim (type simple-vector *movegen-states*))

(declaim (inline movegen-state))

(defun movegen-state (ply)
  "The reusable move-generation state for PLY, created on first use."
  (declare (type (integer 0 127) ply))
  (or (aref *movegen-states* ply)
      (setf (aref *movegen-states* ply) (make-movegen-state))))

;;; Emitters: append packed moves to a state's buffer.

(defmacro emit-moves (state from targets-bb &optional (flags 0))
  "Append one move per set bit of TARGETS-BB to STATE's buffer, with origin
FROM (spliced and evaluated per target; pass a simple expression)."
  `(let ((buf (mgs-buffer ,state))
         (fill (mgs-fill ,state)))
     (declare (type (simple-array move (256)) buf)
              (type (integer 0 256) fill))
     (do-bitboard (target ,targets-bb)
       (setf (aref buf fill) (make-move ,from target nil ,flags))
       (incf fill))
     (setf (mgs-fill ,state) fill)))

(defmacro emit-pawn-moves (state targets shift &optional (flags 0))
  "Append one move per set bit of TARGETS to STATE's buffer, deriving the
source square as (target - SHIFT)."
  `(let ((buf (mgs-buffer ,state))
         (fill (mgs-fill ,state)))
     (declare (type (simple-array move (256)) buf)
              (type (integer 0 256) fill))
     (do-bitboard (target ,targets)
       (setf (aref buf fill) (make-move (- target ,shift) target nil ,flags))
       (incf fill))
     (setf (mgs-fill ,state) fill)))

(defmacro emit-pawn-promos (state targets shift &optional (flags 0))
  "Append all four promotion moves per set bit of TARGETS to STATE's buffer."
  `(let ((buf (mgs-buffer ,state))
         (fill (mgs-fill ,state)))
     (declare (type (simple-array move (256)) buf)
              (type (integer 0 256) fill))
     (do-bitboard (target ,targets)
       (let ((src (- target ,shift)))
         (dolist (promo '(:queen :rook :bishop :knight))
           (setf (aref buf fill) (make-move src target promo ,flags))
           (incf fill))))
     (setf (mgs-fill ,state) fill)))

(defmacro emit-major-piece-moves (state pieces-bb attack-expr friendly enemy)
  "Append pseudo-legal moves for the non-pawn pieces in PIECES-BB to STATE's
buffer.  ATTACK-EXPR is spliced with FROM bound to each piece square; pass
e.g. (rook-attack-mask from occupied)."
  `(do-bitboard (from ,pieces-bb)
     (let* ((attacks (logandc2 ,attack-expr ,friendly))
            (captures (logand attacks ,enemy))
            (quiets (logandc2 attacks ,enemy)))
       (emit-moves ,state from captures +move-flag-capture+)
       (emit-moves ,state from quiets 0))))

(declaim (inline shift-board))

(defun shift-board (bb shift)
  "Shift BB by SHIFT squares, discarding bits pushed off the board."
  (declare (type bitboard bb) (type fixnum shift))
  (logand (ash bb shift) +full-board+))

;;; Per-piece generators.

(defun generate-knight-moves-into (position state)
  "Append pseudo-legal knight moves for the side to move to STATE."
  (with-position (side occupied friendly enemy) position
    (emit-major-piece-moves state
      (aref (pos-boards position) (colored-piece-index :knight side))
      (aref +knight-attacks+ from)
      friendly enemy)))

(defun generate-king-moves-into (position state)
  "Append pseudo-legal king moves for the side to move to STATE."
  (with-position (side occupied friendly enemy) position
    (emit-major-piece-moves state
      (aref (pos-boards position) (colored-piece-index :king side))
      (aref +king-attacks+ from)
      friendly enemy)))

(defun generate-rook-moves-into (position state)
  "Append pseudo-legal rook moves for the side to move to STATE."
  (with-position (side occupied friendly enemy) position
    (emit-major-piece-moves state
      (aref (pos-boards position) (colored-piece-index :rook side))
      (rook-attack-mask from occupied)
      friendly enemy)))

(defun generate-bishop-moves-into (position state)
  "Append pseudo-legal bishop moves for the side to move to STATE."
  (with-position (side occupied friendly enemy) position
    (emit-major-piece-moves state
      (aref (pos-boards position) (colored-piece-index :bishop side))
      (bishop-attack-mask from occupied)
      friendly enemy)))

(defun generate-queen-moves-into (position state)
  "Append pseudo-legal queen moves for the side to move to STATE."
  (with-position (side occupied friendly enemy) position
    (emit-major-piece-moves state
      (aref (pos-boards position) (colored-piece-index :queen side))
      (queen-attack-mask from occupied)
      friendly enemy)))

(defun generate-pawn-moves-into (position state)
  "Append pseudo-legal pawn moves for the side to move to STATE.
Pawn moves use shifted masks for pushes and captures."
  (with-position (side occupied friendly enemy) position
    (let* ((params (side-params side))
           (push-shift (side-push-shift params))
           (cap-e-shift (side-cap-e-shift params))
           (cap-w-shift (side-cap-w-shift params))
           (start-rank (side-start-rank params))
           (promo-rank (side-promo-rank params))
           (pawns (aref (pos-boards position) (colored-piece-index :pawn side)))
           (empty (logand (lognot occupied) +full-board+))

           ;; Pushes
           (push1 (logand (shift-board pawns push-shift) empty))
           (push2 (logand (shift-board (logand (shift-board (logand pawns start-rank)
                                                            push-shift)
                                                   empty)
                                      push-shift)
                          empty))

           ;; Captures
           (cap-e (logand (ash (logand pawns +not-file-h+) cap-e-shift) enemy))
           (cap-w (logand (ash (logand pawns +not-file-a+) cap-w-shift) enemy))

           ;; Split promotions from regular moves
           (push1-promo (logand    push1 promo-rank))
           (push1-quiet (logandc2  push1 promo-rank))
           (cap-e-promo (logand    cap-e promo-rank))
           (cap-e-quiet (logandc2  cap-e promo-rank))
           (cap-w-promo (logand    cap-w promo-rank))
           (cap-w-quiet (logandc2  cap-w promo-rank)))
      (emit-pawn-moves state push1-quiet push-shift)
      (emit-pawn-moves state push2 (* 2 push-shift) +move-flag-double+)
      (emit-pawn-moves state cap-e-quiet cap-e-shift +move-flag-capture+)
      (emit-pawn-moves state cap-w-quiet cap-w-shift +move-flag-capture+)
      (emit-pawn-promos state push1-promo push-shift)
      (emit-pawn-promos state cap-e-promo cap-e-shift +move-flag-capture+)
      (emit-pawn-promos state cap-w-promo cap-w-shift +move-flag-capture+)
      ;; En passant uses capture logic against the ep square.
      (when (pos-ep-square position)
        (let* ((ep-bb    (ash 1 (pos-ep-square position)))
               (ep-cap-e (logand (ash (logand pawns +not-file-h+) cap-e-shift) ep-bb))
               (ep-cap-w (logand (ash (logand pawns +not-file-a+) cap-w-shift) ep-bb))
               (ep-flags (logior +move-flag-capture+ +move-flag-ep+)))
          (emit-pawn-moves state ep-cap-e cap-e-shift ep-flags)
          (emit-pawn-moves state ep-cap-w cap-w-shift ep-flags))))))

(defun generate-castling-moves-into (position state)
  "Append pseudo-legal castling moves for the side to move to STATE."
  (with-position (side occupied friendly enemy) position
    (let ((params (side-params side))
          (rights (pos-castling position)))
      (when (and (logtest rights (side-kingside-right params))
                 (not (logtest occupied (side-kingside-empty params))))
        (emit-moves state (side-king-sq params)
                    (ash 1 (side-kingside-sq params))
                    +move-flag-kingside+))
      (when (and (logtest rights (side-queenside-right params))
                 (not (logtest occupied (side-queenside-empty params))))
        (emit-moves state (side-king-sq params)
                    (ash 1 (side-queenside-sq params))
                    +move-flag-queenside+)))))

(defun fill-moves (position state)
  "Generate all pseudo-legal moves for the side to move in POSITION into
STATE's buffer and return the number of moves generated."
  (declare (type position position) (type movegen-state state))
  (setf (mgs-fill state) 0)
  (generate-pawn-moves-into position state)
  (generate-knight-moves-into position state)
  (generate-bishop-moves-into position state)
  (generate-rook-moves-into position state)
  (generate-queen-moves-into position state)
  (generate-king-moves-into position state)
  (generate-castling-moves-into position state)
  (mgs-fill state))

;;; Legality classification.

(defun legality-context-fill (ctx pos)
  "Fill the legality context CTX with the invariants for POS's side to move.
Pin lines are written into CTX's PIN-LINES array only where pins exist."
  (declare (type legality-context ctx) (type position pos))
  (let* ((side (pos-side-to-move pos))
         (king-bb (aref (pos-boards pos) (colored-piece-index :king side)))
         (king-sq (lsb king-bb))
         (king-danger (attacked-by-kingless pos side))
         (in-check-p (logbitp king-sq king-danger)))
    (setf (legality-context-side ctx) side
          (legality-context-king-sq ctx) king-sq
          (legality-context-in-check-p ctx) in-check-p
          (legality-context-king-danger ctx) king-danger
          (legality-context-pinned ctx)
          (pinned-pieces-into pos side (legality-context-pin-lines ctx))
          (legality-context-evasion-mask ctx)
          (if in-check-p (evasion-mask pos side) +full-board+)))
  ctx)

(defun make-legality-context (pos)
  "Build a freshly allocated legality context for POS's side to move."
  (legality-context-fill
    (%make-legality-context
      :pin-lines (make-array 64 :element-type 'bitboard :initial-element 0))
    pos))

(defun move-legal-p (ctx pos move)
  "Return true if MOVE is legal in POS, using the precomputed context CTX."
  (let ((side (legality-context-side ctx))
        (king-sq (legality-context-king-sq ctx)))
    (with-move (from to promotion flags) move
      (declare (ignore promotion))
      (cond
        ;; Castling: illegal out of, through, or into check.
        ((logtest flags (logior +move-flag-kingside+ +move-flag-queenside+))
         (let ((params (side-params side)))
           (and (not (legality-context-in-check-p ctx))
                (not (logtest (attacked-by pos (opponent side))
                              (if (logtest flags +move-flag-kingside+)
                                  (side-kingside-safe params)
                                  (side-queenside-safe params)))))))
        ;; King moves: destination must not be attacked.  Enemy attacks were
        ;; computed with our king removed, so retreats onto a vacated line
        ;; (which the moving king would otherwise block) are caught.
        ((= from king-sq)
         (not (logbitp to (legality-context-king-danger ctx))))
        ;; En passant removes two pawns, which can expose a rank attack.
        ((logtest flags +move-flag-ep+)
         (not (king-in-check-p (do-move pos move) side)))
        ;; In check: only capturing the checker or blocking its line helps.
        ((legality-context-in-check-p ctx)
         (evasion-move-p ctx move))
        ;; Pinned pieces must stay on their pin line.
        ((logbitp from (legality-context-pinned ctx))
         (logtest (ash 1 to) (aref (legality-context-pin-lines ctx) from)))
        ;; Everything else is legal.
        (t t)))))

(defun legal-move-p (pos move)
  "Return true if MOVE is legal in POS."
  (move-legal-p (make-legality-context pos) pos move))

;;; Drivers: fill a state, then iterate its buffer.

(defmacro do-pseudo-moves ((move position state) &body body)
  "Fill STATE with the pseudo-legal moves of POSITION, then run BODY once
per move with MOVE bound to each.  Nesting requires a different state
(a different ply index)."
  (let ((pos (gensym "POS-"))
        (st (gensym "STATE-"))
        (n (gensym "N-"))
        (i (gensym "I-")))
    `(let* ((,pos ,position)
            (,st ,state)
            (,n (fill-moves ,pos ,st)))
       (loop for ,i below (the (integer 0 256) ,n)
             for ,move = (aref (mgs-buffer ,st) ,i)
             do (progn ,@body)))))

(defmacro do-legal-moves ((move position state) &body body)
  "Fill STATE with the pseudo-legal moves of POSITION, fill STATE's legality
context, then run BODY once per LEGAL move with MOVE bound to each."
  (let ((pos (gensym "POS-"))
        (st (gensym "STATE-"))
        (ctx (gensym "CTX-"))
        (n (gensym "N-"))
        (i (gensym "I-")))
    `(let* ((,pos ,position)
            (,st ,state)
            (,ctx (legality-context-fill (mgs-context ,st) ,pos))
            (,n (fill-moves ,pos ,st)))
       (declare (type legality-context ,ctx))
       (loop for ,i below (the (integer 0 256) ,n)
             for ,move = (aref (mgs-buffer ,st) ,i)
             when (move-legal-p ,ctx ,pos ,move)
               do (progn ,@body)))))

;;; Public list API, as thin boundary wrappers over the drivers.

(defun generate-moves (position)
  "Generate all pseudo-legal moves for the side to move."
  (let ((moves '()))
    (do-pseudo-moves (move position (movegen-state 127))
      (push move moves))
    (nreverse moves)))

(defun generate-legal-moves (pos)
  "Generate the legal moves for the side to move in POS."
  (let ((moves '()))
    (do-legal-moves (move pos (movegen-state 127))
      (push move moves))
    (nreverse moves)))

(defun perft (pos depth &optional (ply 0))
  "Count leaf nodes by enumerating legal moves to DEPTH.
Uses the per-ply move-generation state at index PLY, so nothing is
consed per node."
  (declare (type (and fixnum (integer 0 *)) depth)
           (type (integer 0 127) ply)
           (values fixnum))
  (if (zerop depth)
      1
      (let ((total 0))
        (declare (type fixnum total))
        (do-legal-moves (move pos (movegen-state ply))
          (with-move-applied (pos move)
            (incf (the fixnum total)
                  (the fixnum (perft pos (1- depth) (1+ ply))))))
        (the fixnum total))))
