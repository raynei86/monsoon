;;;; Attack tables, ray math, magic bitboards, attacked squares, checks, and pins.

(in-package #:monsoon)

(declaim (optimize (speed 3) (safety 1)))

;; Attack tables
;; Precompute king and knight attacks for every square.
(defmacro direction->offset (direction)
  "Map a compass keyword (:n, :ne, ..., :nnw) to a rank/file offset."
  `(case ,direction
    (:n 8)   (:s -8)  (:e 1)   (:w -1)
    (:ne 9)  (:nw 7)  (:se -7) (:sw -9)

    ;; Knight specific moves defined as combinations
    (:nne 17) (:nee 10) (:see -6) (:sse -15)
    (:ssw -17) (:sww -10) (:nww 6) (:nnw 15)))

(defmacro offsets (&rest dirs)
  "Translates compass keywords to a list of integer offsets.
   DIRS may arrive as a quoted literal list when spliced in by
   GENERATE-ATTACK-TABLE, so unwrap a leading QUOTE."
  (let ((dirs (if (and (consp dirs) (eq (first dirs) 'quote))
                  (second dirs)
                  dirs)))
    `(list ,@(mapcar (lambda (dir) (direction->offset dir)) dirs))))

(defmacro generate-attack-table (directions &body check-logic)
  "Build a 64-entry table of attack bitboards for DIRECTIONS.
   CHECK-LOGIC runs with FROM and TO bound to a square and one of its
   candidate neighbors; the neighbor is kept when it returns true."
  `(let ((table (make-array 64 :element-type 'bitboard :initial-element 0)))
     (dotimes (sq 64 table)
       (setf (aref table sq)
             (loop for offset in (offsets ,@directions)
                   for to = (+ sq offset)
                   when (and (<= 0 to 63)
                             (let ((from sq) (to to)) ,@check-logic))
                     sum (ash 1 to) of-type bitboard)))))

(defconst +king-attacks+
  (generate-attack-table '(:n :s :e :w :ne :nw :se :sw)
    (<= (abs (- (file-of from) (file-of to))) 1))) 

(defconst +knight-attacks+
  (generate-attack-table '(:nne :nee :see :sse :ssw :sww :nww :nnw)
    (let ((df (abs (- (file-of from) (file-of to))))
	  (dr (abs (- (rank-of from) (rank-of to)))))
      (or (and (= df 1) (= dr 2))
	  (and (= dr 1) (= df 2))))))


;; Rays and sliding pieces

(defmacro generate-ray-table (direction)
  "Creates an attack table for rays going in that direction, ignoring attackers"
  (let ((offset (direction->offset direction)))
    `(let ((table (make-array 64 :element-type 'bitboard :initial-element 0)))
       (dotimes (sq 64 table)
         (setf (aref table sq)
               (loop for current = sq then next
                     for next = (+ current ,offset)
                     while (and (<= 0 next 63)
                                (<= (abs (- (file-of next) (file-of current))) 1))
                     sum (ash 1 next) of-type bitboard))))))

(deftype ray-table () '(simple-array bitboard (64)))
(deftype ray-set   () '(simple-array ray-table (8)))

(defconst +rays+
  (the ray-set
       (make-array 8 :element-type 'ray-table
		     :initial-contents
		   (list (generate-ray-table :n) (generate-ray-table :ne)
			 (generate-ray-table :e) (generate-ray-table :se)
			 (generate-ray-table :s) (generate-ray-table :sw)
			 (generate-ray-table :w) (generate-ray-table :nw)))))

(defmacro ray (direction square)
  "Look up the precomputed ray mask for direction at a square"
  `(let ((dir-index (ecase ,direction
		      (:n 0) (:ne 1) (:e 2) (:se 3)
		      (:s 4) (:sw 5) (:w 6) (:nw 7))))
   (the bitboard
	 (aref (the ray-table (aref (the ray-set +rays+) dir-index)) ,square))))

(defmacro ray-attacks (square direction occupied blocker-func)
  "Takes a square, direction of the ray, and a bitboard of occupied squares.
   Then returns a ray that factors in obstacles."
  `(let* ((ray (ray ,direction ,square))
	  (blockers (logand ray ,occupied))) ; All occupied squares on ray path
     (if (zerop blockers)
	 ray
	 ;; When there is a blocker, cut off the ray by xoring it with
	 ;; another ray at the obstacle
	 (logxor ray (ray ,direction (,blocker-func blockers))))))

(defun ray-attacks+ (square direction occupied)
  "Attacks along a positive ray from square, cut off at first obstacle"
  (declare (type square square)
	   (type keyword direction)
	   (type bitboard occupied))
  (ray-attacks square direction occupied lsb))

(defun ray-attacks- (square direction occupied)
  "Attacks along a negative ray from square, cut off at first obstacle"
  (declare (type square square)
	   (type keyword direction)
	   (type bitboard occupied))
  (ray-attacks square direction occupied msb))

;; Slider attack forms are macros so the expansion splices into the caller.
;; SQUARE and OCCUPIED are explicit arguments; they are spliced directly, so
;; pass simple expressions (all current call sites pass variables). Function
;; forms were measured to cost one extra bignum per slider call -- see
;; docs/performance-history.md.

;; The ray-based forms are the reference implementation: they build the
;; magic tables below at load time and verify them in the test suite.  The
;; hot-path masks at the end of this section are magic lookups.
(defmacro ray-rook-attacks (square occupied)
  "Rook attacks from SQUARE given OCCUPIED squares, by ray tables."
  `(logior (ray-attacks+ ,square :n ,occupied)
           (ray-attacks+ ,square :e ,occupied)
           (ray-attacks- ,square :s ,occupied)
           (ray-attacks- ,square :w ,occupied)))

(defmacro ray-bishop-attacks (square occupied)
  "Bishop attacks from SQUARE given OCCUPIED squares, by ray tables."
  `(logior (ray-attacks+ ,square :ne ,occupied)
           (ray-attacks+ ,square :nw ,occupied)
           (ray-attacks- ,square :se ,occupied)
           (ray-attacks- ,square :sw ,occupied)))

(defmacro ray-queen-attacks (square occupied)
  "Queen attacks from SQUARE given OCCUPIED squares, by ray tables."
  `(logior (ray-rook-attacks ,square ,occupied)
           (ray-bishop-attacks ,square ,occupied)))

(defun slow-rook-attacks (square occupied)
  "Rook attacks by ray tables; reference for the magic table build and tests."
  (declare (type square square) (type bitboard occupied))
  (ray-rook-attacks square occupied))

(defun slow-bishop-attacks (square occupied)
  "Bishop attacks by ray tables; reference for the magic table build/tests."
  (declare (type square square) (type bitboard occupied))
  (ray-bishop-attacks square occupied))

;;; Magic bitboards
;;;
;;; Sliding-piece attacks come from dense per-square lookup tables indexed
;;; by a hash of the relevant occupancy.  Masks, magic multipliers, and
;;; shifts are Pradyumna Kannan's (proven collision-free, so the tables
;;; fill directly with no build-time magic search).  Every square gets a
;;; 2^12-entry (rook) or 2^9-entry (bishop) slice; the magic index uses at
;;; most 64-shift bits, which Kannan's shifts keep within the slice size.
;;; Entries are computed by the ray forms above, which remain the
;;; reference implementation for the equivalence tests.

(defconst +rook-magic-masks+
  (make-array 64 :element-type 'bitboard :initial-contents
    '(#x000101010101017E #x000202020202027C #x000404040404047A #x0008080808080876
      #x001010101010106E #x002020202020205E #x004040404040403E #x008080808080807E
      #x0001010101017E00 #x0002020202027C00 #x0004040404047A00 #x0008080808087600
      #x0010101010106E00 #x0020202020205E00 #x0040404040403E00 #x0080808080807E00
      #x00010101017E0100 #x00020202027C0200 #x00040404047A0400 #x0008080808760800
      #x00101010106E1000 #x00202020205E2000 #x00404040403E4000 #x00808080807E8000
      #x000101017E010100 #x000202027C020200 #x000404047A040400 #x0008080876080800
      #x001010106E101000 #x002020205E202000 #x004040403E404000 #x008080807E808000
      #x0001017E01010100 #x0002027C02020200 #x0004047A04040400 #x0008087608080800
      #x0010106E10101000 #x0020205E20202000 #x0040403E40404000 #x0080807E80808000
      #x00017E0101010100 #x00027C0202020200 #x00047A0404040400 #x0008760808080800
      #x00106E1010101000 #x00205E2020202000 #x00403E4040404000 #x00807E8080808000
      #x007E010101010100 #x007C020202020200 #x007A040404040400 #x0076080808080800
      #x006E101010101000 #x005E202020202000 #x003E404040404000 #x007E808080808000
      #x7E01010101010100 #x7C02020202020200 #x7A04040404040400 #x7608080808080800
      #x6E10101010101000 #x5E20202020202000 #x3E40404040404000 #x7E80808080808000)))

(defconst +rook-magic-numbers+
  (make-array 64 :element-type 'bitboard :initial-contents
    '(#x0080001020400080 #x0040001000200040 #x0080081000200080 #x0080040800100080
      #x0080020400080080 #x0080010200040080 #x0080008001000200 #x0080002040800100
      #x0000800020400080 #x0000400020005000 #x0000801000200080 #x0000800800100080
      #x0000800400080080 #x0000800200040080 #x0000800100020080 #x0000800040800100
      #x0000208000400080 #x0000404000201000 #x0000808010002000 #x0000808008001000
      #x0000808004000800 #x0000808002000400 #x0000010100020004 #x0000020000408104
      #x0000208080004000 #x0000200040005000 #x0000100080200080 #x0000080080100080
      #x0000040080080080 #x0000020080040080 #x0000010080800200 #x0000800080004100
      #x0000204000800080 #x0000200040401000 #x0000100080802000 #x0000080080801000
      #x0000040080800800 #x0000020080800400 #x0000020001010004 #x0000800040800100
      #x0000204000808000 #x0000200040008080 #x0000100020008080 #x0000080010008080
      #x0000040008008080 #x0000020004008080 #x0000010002008080 #x0000004081020004
      #x0000204000800080 #x0000200040008080 #x0000100020008080 #x0000080010008080
      #x0000040008008080 #x0000020004008080 #x0000800100020080 #x0000800041000080
      #x00FFFCDDFCED714A #x007FFCDDFCED714A #x003FFFCDFFD88096 #x0000040810002101
      #x0001000204080011 #x0001000204000801 #x0001000082000401 #x0001FFFAABFAD1A2)))

(defconst +rook-magic-shifts+
  (make-array 64 :element-type '(unsigned-byte 7) :initial-contents
    '(52 53 53 53 53 53 53 52
      53 54 54 54 54 54 54 53
      53 54 54 54 54 54 54 53
      53 54 54 54 54 54 54 53
      53 54 54 54 54 54 54 53
      53 54 54 54 54 54 54 53
      53 54 54 54 54 54 54 53
      53 54 54 53 53 53 53 53)))

(defconst +bishop-magic-masks+
  (make-array 64 :element-type 'bitboard :initial-contents
    '(#x0040201008040200 #x0000402010080400 #x0000004020100A00 #x0000000040221400
      #x0000000002442800 #x0000000204085000 #x0000020408102000 #x0002040810204000
      #x0020100804020000 #x0040201008040000 #x00004020100A0000 #x0000004022140000
      #x0000000244280000 #x0000020408500000 #x0002040810200000 #x0004081020400000
      #x0010080402000200 #x0020100804000400 #x004020100A000A00 #x0000402214001400
      #x0000024428002800 #x0002040850005000 #x0004081020002000 #x0008102040004000
      #x0008040200020400 #x0010080400040800 #x0020100A000A1000 #x0040221400142200
      #x0002442800284400 #x0004085000500800 #x0008102000201000 #x0010204000402000
      #x0004020002040800 #x0008040004081000 #x00100A000A102000 #x0022140014224000
      #x0044280028440200 #x0008500050080400 #x0010200020100800 #x0020400040201000
      #x0002000204081000 #x0004000408102000 #x000A000A10204000 #x0014001422400000
      #x0028002844020000 #x0050005008040200 #x0020002010080400 #x0040004020100800
      #x0000020408102000 #x0000040810204000 #x00000A1020400000 #x0000142240000000
      #x0000284402000000 #x0000500804020000 #x0000201008040200 #x0000402010080400
      #x0002040810204000 #x0004081020400000 #x000A102040000000 #x0014224000000000
      #x0028440200000000 #x0050080402000000 #x0020100804020000 #x0040201008040200)))

(defconst +bishop-magic-numbers+
  (make-array 64 :element-type 'bitboard :initial-contents
    '(#x0002020202020200 #x0002020202020000 #x0004010202000000 #x0004040080000000
      #x0001104000000000 #x0000821040000000 #x0000410410400000 #x0000104104104000
      #x0000040404040400 #x0000020202020200 #x0000040102020000 #x0000040400800000
      #x0000011040000000 #x0000008210400000 #x0000004104104000 #x0000002082082000
      #x0004000808080800 #x0002000404040400 #x0001000202020200 #x0000800802004000
      #x0000800400A00000 #x0000200100884000 #x0000400082082000 #x0000200041041000
      #x0002080010101000 #x0001040008080800 #x0000208004010400 #x0000404004010200
      #x0000840000802000 #x0000404002011000 #x0000808001041000 #x0000404000820800
      #x0001041000202000 #x0000820800101000 #x0000104400080800 #x0000020080080080
      #x0000404040040100 #x0000808100020100 #x0001010100020800 #x0000808080010400
      #x0000820820004000 #x0000410410002000 #x0000082088001000 #x0000002011000800
      #x0000080100400400 #x0001010101000200 #x0002020202000400 #x0001010101000200
      #x0000410410400000 #x0000208208200000 #x0000002084100000 #x0000000020880000
      #x0000001002020000 #x0000040408020000 #x0004040404040000 #x0002020202020000
      #x0000104104104000 #x0000002082082000 #x0000000020841000 #x0000000000208800
      #x0000000010020200 #x0000000404080200 #x0000040404040400 #x0002020202020200)))

(defconst +bishop-magic-shifts+
  (make-array 64 :element-type '(unsigned-byte 7) :initial-contents
    '(58 59 59 59 59 59 59 58
      59 59 59 59 59 59 59 59
      59 59 57 57 57 57 59 59
      59 59 57 55 55 57 59 59
      59 59 57 55 55 57 59 59
      59 59 57 57 57 57 59 59
      59 59 59 59 59 59 59 59
      58 59 59 59 59 59 59 58)))

(defun build-magic-table (masks magics shifts bits slow-attacks)
  "Build a dense magic lookup table.  For every square, every subset of the
square's relevant-occupancy mask is attacked with SLOW-ATTACKS and stored at
the index the magic hash of that subset produces."
  (declare (type (simple-array bitboard (64)) masks magics)
           (type (simple-array (unsigned-byte 7) (64)) shifts)
           (type (integer 1 12) bits)
           (type (function (square bitboard) bitboard) slow-attacks))
  (let ((table (make-array (ash 64 bits) :element-type 'bitboard
                           :initial-element 0)))
    (dotimes (sq 64)
      (let ((mask  (aref masks sq))
            (magic (aref magics sq))
            (shift (aref shifts sq))
            (base  (ash sq bits)))
        (let ((subset 0))
          (loop
            (setf (aref table
                        (logior base
                                (ash (logand (* subset magic) +full-board+)
                                     (- shift))))
                  (the bitboard (funcall slow-attacks sq subset)))
            (let ((next (logand (- subset mask) mask)))
              (when (zerop next)
                (return))
              (setf subset next))))))
    table))

(defparameter +rook-magic-attacks+
  (build-magic-table +rook-magic-masks+ +rook-magic-numbers+
                     +rook-magic-shifts+ 12 #'slow-rook-attacks)
  "Dense magic lookup table for rook attacks: 4096 entries per square,
indexed by the magic hash of the relevant occupancy.  A DEFPARAMETER, not a
DEFCONST: its initializer calls SLOW-ROOK-ATTACKS, which is not available
while this file is still compiling.")

(defparameter +bishop-magic-attacks+
  (build-magic-table +bishop-magic-masks+ +bishop-magic-numbers+
                     +bishop-magic-shifts+ 9 #'slow-bishop-attacks)
  "Dense magic lookup table for bishop attacks: 512 entries per square,
indexed by the magic hash of the relevant occupancy.")

(declaim (type (simple-array bitboard (64))
               +rook-magic-masks+ +rook-magic-numbers+
               +bishop-magic-masks+ +bishop-magic-numbers+))
(declaim (type (simple-array (unsigned-byte 7) (64))
               +rook-magic-shifts+ +bishop-magic-shifts+))
(declaim (type (simple-array bitboard (262144)) +rook-magic-attacks+))
(declaim (type (simple-array bitboard (32768)) +bishop-magic-attacks+))

;; Hot-path slider masks: one mask, one multiply, one shift, one lookup.
;; Same splice convention and argument discipline as the ray forms above.
(defmacro rook-attack-mask (square occupied)
  "Rook attacks from SQUARE given OCCUPIED squares (magic table lookup)."
  `(aref +rook-magic-attacks+
         (logior (ash ,square 12)
                 (ash (logand (* (logand ,occupied
                                         (aref +rook-magic-masks+ ,square))
                                    (aref +rook-magic-numbers+ ,square))
                              +full-board+)
                      (- (aref +rook-magic-shifts+ ,square))))))

(defmacro bishop-attack-mask (square occupied)
  "Bishop attacks from SQUARE given OCCUPIED squares (magic table lookup)."
  `(aref +bishop-magic-attacks+
         (logior (ash ,square 9)
                 (ash (logand (* (logand ,occupied
                                         (aref +bishop-magic-masks+ ,square))
                                    (aref +bishop-magic-numbers+ ,square))
                              +full-board+)
                      (- (aref +bishop-magic-shifts+ ,square))))))

(defmacro queen-attack-mask (square occupied)
  "Queen attacks from SQUARE given OCCUPIED squares (magic table lookup)."
  `(logior (rook-attack-mask ,square ,occupied)
           (bishop-attack-mask ,square ,occupied)))

(defmacro union-attacks ((sq bb) expr)
  "OR together EXPR evaluated with SQ bound to each set bit of BB."
  (let ((acc (gensym "ACC-"))
        (bits (gensym "BITS-")))
    `(let ((,acc (the bitboard 0))
           (,bits ,bb))
       (do-bitboard (,sq ,bits ,acc)
         (setf ,acc (logior ,acc (the bitboard ,expr)))))))

(defun attacked-by (pos color &key (occupied (pos-occupied-squares pos)))
  "Return a bitboard of every square attacked by COLOR's pieces in POS.
   OCCUPIED selects the occupancy used for slider rays; pass a copy with
   the relevant king removed to test king-move safety."
  (declare (type position pos)
           (type color color)
           (type bitboard occupied))
  (let* ((boards (pos-boards pos))
         (pawns   (aref boards (colored-piece-index :pawn   color)))
         (knights (aref boards (colored-piece-index :knight color)))
         (bishops (aref boards (colored-piece-index :bishop color)))
         (rooks   (aref boards (colored-piece-index :rook   color)))
         (queens  (aref boards (colored-piece-index :queen  color)))
         (king    (aref boards (colored-piece-index :king   color)))
         (params  (side-params color))
         (cap-e   (side-cap-e-shift params))
         (cap-w   (side-cap-w-shift params)))
    (logior
     (logior (logand (ash (logand pawns +not-file-h+) cap-e) +full-board+)
             (logand (ash (logand pawns +not-file-a+) cap-w) +full-board+))
     (union-attacks (sq knights) (aref +knight-attacks+ sq))
     (union-attacks (sq (logior bishops queens)) (bishop-attack-mask sq occupied))
     (union-attacks (sq (logior rooks queens))   (rook-attack-mask sq occupied))
     (union-attacks (sq king) (aref +king-attacks+ sq)))))

(defun attacked-by-kingless (pos color)
  "Return a bitboard of every square COLOR's opponent attacks, computed with
   COLOR's king removed from occupancy. A king may move to any square outside
   this set, and COLOR is in check exactly when its king square is in it."
  (declare (type position pos) (type color color))
  (let ((king-bb (aref (pos-boards pos) (colored-piece-index :king color))))
    (attacked-by pos (opponent color)
                 :occupied (logandc2 (pos-occupied-squares pos) king-bb))))

(defconst +between+
  ;; between[a][b] = squares strictly between a and b when they are aligned
  ;; on a file, rank, or diagonal; 0 otherwise. Used to find block squares.
  (let ((table (make-array '(64 64) :element-type 'bitboard :initial-element 0)))
    (dolist (dir '(:n :ne :e :se :s :sw :w :nw))
      (dotimes (from 64)
        (let ((offset (direction->offset dir))
              (current from)
              (between 0))
          (loop
            (let ((next (+ current offset)))
              (unless (and (<= 0 next 63)
                           (<= (abs (- (file-of next) (file-of current))) 1))
                (return))
              (setf (aref table from next) between)
              (setf between (logior between (ash 1 next)))
              (setf current next))))))
    table))

(defmacro opposite-dir (direction)
  "Return the compass direction opposite DIRECTION."
  `(ecase ,direction
     (:n :s) (:s :n) (:e :w) (:w :e)
     (:ne :sw) (:sw :ne) (:nw :se) (:se :nw)))

(defun pinned-pieces-into (pos side pin-lines)
  "Return a bitboard of SIDE's pieces pinned to their king by an enemy
slider, writing each pinned piece's restriction line into PIN-LINES, a
64-entry bitboard array owned by the caller.  Entries are written only for
squares whose returned bit is set, so stale array contents never matter."
  (declare (type position pos) (type color side)
           (type (simple-array bitboard (64)) pin-lines))
  (let* ((king-sq (lsb (aref (pos-boards pos) (colored-piece-index :king side))))
         (opp (opponent side))
         (occupied (pos-occupied-squares pos))
         (own (aref (pos-by-color pos) (color-index side)))
         (opp-bishops (aref (pos-boards pos) (colored-piece-index :bishop opp)))
         (opp-rooks   (aref (pos-boards pos) (colored-piece-index :rook   opp)))
         (opp-queens  (aref (pos-boards pos) (colored-piece-index :queen  opp)))
         (diag-sliders (logior opp-bishops opp-queens))
         (orth-sliders (logior opp-rooks   opp-queens))
         (pinned 0))
    (dolist (dir '(:ne :nw :se :sw :n :e :s :w))
      (let* ((plus-p (or (eq dir :n) (eq dir :e) (eq dir :ne) (eq dir :nw)))
             (diagonal-p (or (eq dir :ne) (eq dir :nw) (eq dir :se) (eq dir :sw)))
             (sliders (if diagonal-p diag-sliders orth-sliders))
             (ray-bb (ray dir king-sq))
             (blockers (logand ray-bb occupied)))
        (unless (zerop blockers)
          (let* ((near (the square (if plus-p (lsb blockers) (msb blockers))))
                 (near-bit (ash 1 near))
                 (rest (logandc2 blockers near-bit)))
            (unless (zerop rest)
              (let ((far (the square (if plus-p (lsb rest) (msb rest)))))
                (when (and (logbitp near own)
                           (logbitp far sliders))
                  (setf pinned (logior pinned near-bit))
                  (setf (aref pin-lines near)
                        (logior (ray dir king-sq)
                                (ray (opposite-dir dir) king-sq))))))))))
    pinned))

;;; Interface declarations for callers in other compilation units.
;;; Without these, returned bitboards lose their inferred type at FASL
;;; boundaries and callers fall back to generic (boxing) arithmetic.
(declaim (ftype (function (square keyword bitboard) bitboard)
                ray-attacks+ ray-attacks-))

(declaim (ftype (function (position color) bitboard)
                attacked-by-kingless checkers))

(declaim (ftype (function (position color &key (:occupied bitboard)) bitboard)
                attacked-by))

(declaim (ftype (function (position color) t) king-in-check-p))

(declaim (ftype (function (position color (simple-array bitboard (64))) bitboard)
                pinned-pieces-into))
