;;;; Zobrist hashing support: a seeded xoshiro256** generator and the
;;;; 793-key table it builds at load time. The table provides keys for
;;;; pos-hash maintenance in the position and FEN layers.

(in-package #:monsoon)

(declaim (optimize (speed 3) (safety 1)))

;;; The generator is plain (unsigned-byte 64) arithmetic seeded through
;;; splitmix64, so the implementation's random state is never touched and
;;; the table below is reproducible from the seed constant.

;; 64-bit seed for the key table; the ASCII bytes of "monsoon!".
(defconst +zobrist-seed+ #x6D6F6E736F6F6E21)

(defconst +mask-64+ #xFFFFFFFFFFFFFFFF)

;; Keys are masked to 62 bits so any XOR chain over them stays a
;; positive fixnum on 64-bit SBCL: maintaining pos-hash never conses.
(defconst +zobrist-mask+ #x3FFFFFFFFFFFFFFF)

;; Declaring the generator helpers inline lets +zobrist-table+ below
;; evaluate its init at compile time (serapeum:defconst is an eval-when
;; form): the calls expand in place instead of needing functions that are
;; not yet available mid-compilation, the same pattern as sq inside
;; +castling-rights-mask+ in types.lisp.
(declaim (inline rotl64 splitmix64 xoshiro256**-seed xoshiro256**-next))

(defun rotl64 (x n)
  "Rotate the 64-bit word X left by N bit positions."
  (declare (type (unsigned-byte 64) x)
           (type (unsigned-byte 6) n))
  (logand +mask-64+
          (logior (ash x n) (ash x (- n 64)))))

(defun splitmix64 (state)
  "Advance the splitmix64 STATE by one step; return the new state and a
64-bit output word as two values."
  (declare (type (unsigned-byte 64) state))
  (let ((z (logand +mask-64+ (+ state #x9E3779B97F4A7C15))))
    (setf z (logand +mask-64+
                    (* (logxor z (ash z -30)) #xBF58476D1CE4E5B9))
          z (logand +mask-64+
                    (* (logxor z (ash z -27)) #x94D049BB133111EB)))
    (values z (logxor z (ash z -31)))))

(defun xoshiro256**-seed (seed)
  "Return a fresh four-word xoshiro256** state, seeded from the 64-bit
SEED through four splitmix64 steps."
  (declare (type (unsigned-byte 64) seed))
  (let ((state (make-array 4 :element-type '(unsigned-byte 64)))
        (s seed))
    (dotimes (i 4)
      (multiple-value-bind (next-s word) (splitmix64 s)
        (setf s next-s
              (aref state i) word)))
    state))

(defun xoshiro256**-next (state)
  "Advance the four-word xoshiro256** STATE by one step and return the
scrambled output word."
  (declare (type (simple-array (unsigned-byte 64) (4)) state))
  (let ((result (logand +mask-64+
                        (* (rotl64 (logand +mask-64+
                                           (* (aref state 1) 5))
                                   7)
                           9)))
        (t-word (logand +mask-64+ (ash (aref state 1) 17))))
    (setf (aref state 2) (logxor (aref state 2) (aref state 0))
          (aref state 3) (logxor (aref state 3) (aref state 1))
          (aref state 1) (logxor (aref state 1) (aref state 2))
          (aref state 0) (logxor (aref state 0) t-word))
    (setf (aref state 2) (rotl64 (aref state 2) 45))
    result))

;;; The key table. Layout: 768 piece keys indexed
;;; colored-piece-code*64 + square, then the side-to-move key, then 16
;;; castling-rights keys (one per 4-bit rights value), then 8
;;; en-passant file keys. Built once at load time, like
;;; +castling-rights-mask+ in types.lisp.

(defconst +zobrist-table+
  (let* ((state (xoshiro256**-seed +zobrist-seed+))
         (table (make-array 793 :element-type 'hash-key)))
    (flet ((next-key ()
             (logand +zobrist-mask+ (xoshiro256**-next state))))
      ;; Piece keys, colored-piece-code 0..11 over squares 0..63.
      (dotimes (cpc 12)
        (dotimes (square 64)
          (setf (aref table (+ (* 64 cpc) square)) (next-key))))
      ;; Side to move: the key is present when Black is to move.
      (setf (aref table 768) (next-key))
      ;; Castling rights: one key per possible 4-bit rights value.
      (dotimes (rights 16)
        (setf (aref table (+ 769 rights)) (next-key)))
      ;; En-passant files; the move layer XORs one in only when an
      ;; en-passant capture is actually possible.
      (dotimes (file 8)
        (setf (aref table (+ 785 file)) (next-key)))
      table)))

(declaim (inline zobrist-piece-key zobrist-side-key
                 zobrist-castling-key zobrist-ep-file-key))

(defun zobrist-piece-key (colored-piece-code square)
  "The Zobrist key for COLORED-PIECE-CODE standing on SQUARE."
  (declare (type colored-piece-code colored-piece-code)
           (type square square))
  (aref +zobrist-table+ (+ (* 64 colored-piece-code) square)))

(defun zobrist-side-key ()
  "The key XORed into pos-hash when the side to move is Black."
  (aref +zobrist-table+ 768))

(defun zobrist-castling-key (rights)
  "The Zobrist key for the castling-rights value RIGHTS."
  (declare (type castling-rights rights))
  (aref +zobrist-table+ (+ 769 rights)))

(defun zobrist-ep-file-key (file)
  "The Zobrist key for the en-passant file FILE."
  (declare (type file file))
  (aref +zobrist-table+ (+ 785 file)))
