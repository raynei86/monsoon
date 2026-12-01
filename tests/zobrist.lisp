(defpackage monsoon/tests/zobrist
  (:use :cl
        :monsoon
        :rove)
  (:shadow cl:position)) ;; Avoid :use :monsoon in real code; kept for tests.
(in-package :monsoon/tests/zobrist)

;; NOTE: To run this test file, execute `(asdf:test-system :monsoon)' in your Lisp.

;;;; Golden reproducibility pins for the Zobrist key table. The seed, the
;;;; splitmix64 and xoshiro256** scramblers, and the table layout are a
;;;; contract: changing any of them must break these literals loudly,
;;;; because a rekeying silently invalidates every hash stored outside
;;;; the image.

(deftest test-zobrist-seed-state
  (testing "splitmix64 seeds the generator deterministically from the seed"
    (ok (equal (coerce (monsoon::xoshiro256**-seed monsoon::+zobrist-seed+) 'list)
               '(#x52D5F6E5D94BA09A #xB0898347A1D6E067
                 #x34AE9B6F7A81D56D #x2A94D32E1C834CED)))))

(deftest test-zobrist-first-outputs
  (testing "the first raw xoshiro256** outputs match the pinned words"
    (let ((state (monsoon::xoshiro256**-seed monsoon::+zobrist-seed+)))
      (ok (= (monsoon::xoshiro256**-next state) #x1609CBB962B90F81))
      (ok (= (monsoon::xoshiro256**-next state) #x59FD04AF832528E1)))))

(deftest test-zobrist-table-golden
  (testing "table entries match the pinned keys"
    (ok (= (monsoon::zobrist-piece-key 0 0) #x1609CBB962B90F81))
    (ok (= (monsoon::zobrist-piece-key 5 63) #x152AA84748A24CED))
    (ok (= (monsoon::zobrist-piece-key 11 31) #x3E9E0F7A790DC241))
    (ok (= (monsoon::zobrist-side-key) #xFECF44E5620F032))
    (ok (= (monsoon::zobrist-castling-key 0) #x1A931D7E839BAF41))
    (ok (= (monsoon::zobrist-castling-key #b1111) #xC3EF75D91BEC003))
    (ok (= (monsoon::zobrist-ep-file-key 0) #xFD02B4BF03B7C62))
    (ok (= (monsoon::zobrist-ep-file-key 7) #x101F239F4E0CE94))))

(deftest test-zobrist-generation-order
  (testing "the table is the seeded generator's output in layout order"
    (let ((state (monsoon::xoshiro256**-seed monsoon::+zobrist-seed+))
          (matching-p t))
      (flet ((check (key)
               (unless (= key (logand monsoon::+zobrist-mask+
                                      (monsoon::xoshiro256**-next state)))
                 (setf matching-p nil))))
        (dotimes (cpc 12)
          (dotimes (square 64)
            (check (monsoon::zobrist-piece-key cpc square))))
        (check (monsoon::zobrist-side-key))
        (dotimes (rights 16)
          (check (monsoon::zobrist-castling-key rights)))
        (dotimes (file 8)
          (check (monsoon::zobrist-ep-file-key file)))
        (ok matching-p)))))

(deftest test-zobrist-fixnum-keys
  (testing "every generated key stays a positive fixnum"
    (ok (loop for key across monsoon::+zobrist-table+
              always (and (typep key 'fixnum) (plusp key))))))

;;;; Incremental-maintenance pins. compute-position-hash folds the table from
;;;; scratch; place-piece!, remove-piece! and do-move! keep pos-hash equal to
;;;; it, and undo-move! restores it exactly.

(defun zobrist-walk (fen depth)
  "Play every legal move to DEPTH; return (NODES MISMATCHES ROOT-RESTORED-P)
comparing the incrementally maintained pos-hash against
compute-position-hash at every node. Uses the per-ply movegen states so
the walk conses nothing per node."
  (let ((pos (monsoon::position-from-fen fen))
        (nodes 0)
        (bad 0))
    (labels ((walk (p d ply)
               (unless (= (monsoon::pos-hash p) (monsoon::compute-position-hash p))
                 (incf bad))
               (incf nodes)
               (when (plusp d)
                 (monsoon::do-legal-moves (move p (monsoon::movegen-state ply))
                   (monsoon::with-move-applied (p move)
                     (walk p (1- d) (1+ ply)))))))
      (walk pos depth 0))
    (list nodes bad
          (= (monsoon::pos-hash pos)
             (monsoon::pos-hash (monsoon::position-from-fen fen))))))

(defun find-legal-move (pos from to)
  "Return the legal move in POS that moves FROM to TO, or NIL."
  (let ((f (monsoon::sq from))
        (t0 (monsoon::sq to)))
    (block found
      (monsoon::do-legal-moves (move pos (monsoon::movegen-state 127))
        (when (and (= (monsoon::move-from move) f)
                   (= (monsoon::move-to move) t0))
          (return-from found move)))
      nil)))

(deftest test-zobrist-startpos-hash
  (testing "the starting position hashes to the pinned value"
    (ok (= (monsoon::pos-hash (monsoon::position-from-fen "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"))
           #x3FA844B706A9788C))))

(deftest test-zobrist-incremental-equals-scratch
  (testing "do-move! and undo-move! keep pos-hash equal to the from-scratch fold"
    (destructuring-bind (nodes bad root-p)
        (zobrist-walk "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1" 3)
      (ok (zerop bad) "startpos depth 3")
      (ok (= nodes 9323))
      (ok root-p "undo restores the startpos hash"))
    (destructuring-bind (nodes bad root-p)
        (zobrist-walk "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1" 2)
      (ok (zerop bad) "kiwipete depth 2")
      (ok (= nodes 2088))
      (ok root-p "undo restores the kiwipete hash"))))

(deftest test-zobrist-transpositions
  (testing "different move orders reaching the same position hash identically"
    (let ((start "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1"))
      (flet ((play (pos squares)
               (loop for (from to) on squares by #'cddr
                     do (monsoon::do-move! pos (find-legal-move pos from to)))))
        (let ((k (monsoon::position-from-fen start)))
          (play k '(:g1 :f3 :g8 :f6 :f3 :g1 :f6 :g8))
          (ok (= (monsoon::pos-hash k)
                 (monsoon::pos-hash (monsoon::position-from-fen start)))
              "Nf3 Nf6 Ng1 Ng8 returns to the startpos hash"))
        (let ((a (monsoon::position-from-fen start))
              (b (monsoon::position-from-fen start)))
          (play a '(:d2 :d4 :g8 :f6 :c2 :c4))
          (play b '(:c2 :c4 :g8 :f6 :d2 :d4))
          (ok (= (monsoon::pos-hash a) (monsoon::pos-hash b))
              "1.d4 Nf6 2.c4 matches 1.c4 Nf6 2.d4"))))))

(deftest test-zobrist-ep-semantics
  (testing "the ep file is hashed only when an en-passant capture is possible"
    (ok (= (monsoon::pos-hash (monsoon::position-from-fen "rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq e3 0 1"))
           (monsoon::pos-hash (monsoon::position-from-fen "rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1")))
        "an ep square no pawn can capture does not change the hash")
    (ok (/= (monsoon::pos-hash (monsoon::position-from-fen "rnbqkbnr/ppp1pppp/8/8/3pP3/8/PPPP1PPP/RNBQKBNR b KQkq e3 0 1"))
            (monsoon::pos-hash (monsoon::position-from-fen "rnbqkbnr/ppp1pppp/8/8/3pP3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1")))
        "a capturable ep square does change the hash")))

(deftest test-zobrist-copy-preserves-hash
  (testing "copy-position carries the hash along"
    (let ((p (monsoon::position-from-fen "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1")))
      (ok (= (monsoon::pos-hash p) (monsoon::pos-hash (monsoon::copy-position p)))))))
