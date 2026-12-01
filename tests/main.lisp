(defpackage monsoon/tests/main
  (:use :cl
        :monsoon
        :rove)
  (:shadow cl:position)) ;; Avoid :use :monsoon in real code; kept for tests.
(in-package :monsoon/tests/main)

;; NOTE: To run this test file, execute `(asdf:test-system :monsoon)' in your Lisp.

(defparameter *starting-position-fen*
  "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1")

(defparameter *lone-knight-fen*
  "4k3/8/8/3N4/8/8/8/4K3 w - - 0 1")

(defparameter *pawn-capture-fen*
  "4k3/8/8/3p4/4P3/8/8/4K3 w - - 0 1")

(defparameter *check-fen*
  "4k3/8/8/8/8/8/4R3/4K3 b - - 0 1")

(defparameter *promotion-fen*
  "2k5/4P3/8/8/8/8/8/4K3 w - - 0 1")

(defun find-move (moves from-square to-square &key promotion)
  "Return the first move in MOVES that matches FROM-SQUARE/TO-SQUARE and optional PROMOTION, or NIL if no matching move is found."
  (find-if (lambda (move)
             (with-move (from to move-promotion flags) move
               
               (and (= from from-square)
                    (= to to-square)
                    (or (null promotion) (eql move-promotion promotion)))))
           moves))

(deftest test-square-and-coordinates
  (testing "sq maps coordinates to indices"
    (ok (= 0 (sq :a1)))
    (ok (= 7 (sq :h1)))
    (ok (= 56 (sq :a8)))
    (ok (= 63 (sq :h8)))
    (ok (= 28 (sq :e4))))
  (testing "file-of and rank-of map indices"
    (ok (= 0 (file-of (sq :a1))))
    (ok (= 0 (rank-of (sq :a1))))
    (ok (= 7 (file-of (sq :h8))))
    (ok (= 7 (rank-of (sq :h8))))))

(deftest test-colored-piece-index
  (testing "colored piece indices are stable"
    (ok (= 0 (colored-piece-index :pawn :white)))
    (ok (= 1 (colored-piece-index :pawn :black)))
    (ok (= 10 (colored-piece-index :king :white)))
    (ok (= 11 (colored-piece-index :king :black)))))

(deftest test-opponent
  (testing "opponent flips colors"
    (ok (eq :black (opponent :white)))
    (ok (eq :white (opponent :black)))))

(deftest test-find-move-helper
  (testing "find-move locates moves by from/to and promotion"
    (let* ((pos (position-from-fen *starting-position-fen*))
           (moves (generate-moves pos))
           (move (find-move moves (sq :g1) (sq :f3))))
      (ok move)
      (with-move (from to promotion flags) move
        
        (ok (= (sq :g1) from))
        (ok (= (sq :f3) to))
        (ok (null promotion)))
      (ok (not (find-move moves (sq :g1) (sq :g3))))))
  (testing "find-move matches promotion moves"
    (let* ((pos (position-from-fen *promotion-fen*))
           (moves (generate-moves pos))
           (move (find-move moves (sq :e7) (sq :e8) :promotion :queen))
           (default-move (find-move moves (sq :e7) (sq :e8))))
      (ok move)
      (with-move (from to promotion flags) move
        
        (ok (= (sq :e7) from))
        (ok (= (sq :e8) to))
        (ok (eq :queen promotion)))
      (ok default-move)
      (with-move (from to promotion flags) default-move
        (ok (= (sq :e7) from))
        (ok (= (sq :e8) to))
        (ok (eq :queen promotion))))))

(deftest test-position-from-fen
  (testing "start position parses correctly"
    (let ((pos (position-from-fen *starting-position-fen*)))
      (ok (eq :white (pos-side-to-move pos)))
      (ok (null (pos-ep-square pos)))
      (ok (= 0 (monsoon::pos-halfmove-clock pos)))
      (ok (= 1 (monsoon::pos-fullmove-number pos)))
      (ok (occupied-p pos (sq :e1)))
      (ok (eq :king (piece-at pos (sq :e1))))
      (ok (eq :white (color-at pos (sq :e1))))
      (ok (eq :king (piece-at pos (sq :e8))))
      (ok (eq :black (color-at pos (sq :e8))))
      (ok (= #b1111 (pos-castling pos))))))

(deftest test-generate-moves-starting-position
  (testing "starting position has 20 pseudo-legal moves"
    (let* ((pos (position-from-fen *starting-position-fen*))
           (moves (generate-moves pos)))
      (ok (= 20 (length moves)))
      (ok (find-move moves (sq :g1) (sq :f3)))
      (ok (find-move moves (sq :b1) (sq :c3))))))

(deftest test-knight-moves-from-center
  (testing "knight moves are generated from d5"
    (let* ((pos (position-from-fen *lone-knight-fen*))
           (moves (generate-moves pos))
           (knight-moves (remove-if-not
                          (lambda (move)
                            (with-move (from to promotion flags) move
                              (declare (ignore to promotion flags))
                              (= from (sq :d5))))
                          moves))
           (king-moves (remove-if-not
                        (lambda (move)
                          (with-move (from to promotion flags) move
                            (declare (ignore to promotion flags))
                            (= from (sq :e1))))
                        moves))
           (expected-knight-move-count 8)
           (expected-king-move-count 5))
      (ok (= expected-knight-move-count (length knight-moves)))
      (ok (= expected-king-move-count (length king-moves)))
      (ok (find-move knight-moves (sq :d5) (sq :f6)))
      (ok (find-move knight-moves (sq :d5) (sq :b4)))
      (ok (find-move king-moves (sq :e1) (sq :d1)))
      (ok (find-move king-moves (sq :e1) (sq :f1)))
      (ok (find-move king-moves (sq :e1) (sq :d2)))
      (ok (find-move king-moves (sq :e1) (sq :e2)))
      (ok (find-move king-moves (sq :e1) (sq :f2))))))

(deftest test-do-move-double-push
  (testing "double pawn push updates en passant square and side to move"
    (let* ((pos (position-from-fen *starting-position-fen*))
           (move (find-move (generate-moves pos)
                            (sq :e2) (sq :e4))))
      (ok move)
      (let ((new-pos (do-move pos move)))
        (ok (not (occupied-p new-pos (sq :e2))))
        (ok (occupied-p new-pos (sq :e4)))
        (ok (eq :pawn (piece-at new-pos (sq :e4))))
        (ok (eq :white (color-at new-pos (sq :e4))))
        (ok (= (sq :e3) (pos-ep-square new-pos)))
        (ok (eq :black (pos-side-to-move new-pos)))))))

(deftest test-do-move-capture
  (testing "captures remove the victim and place the capturing piece"
    (let* ((pos (position-from-fen *pawn-capture-fen*))
           (move (find-move (generate-moves pos)
                            (sq :e4) (sq :d5))))
      (ok move)
      (let ((new-pos (do-move pos move)))
        (ok (not (occupied-p new-pos (sq :e4))))
        (ok (occupied-p new-pos (sq :d5)))
        (ok (eq :pawn (piece-at new-pos (sq :d5))))
        (ok (eq :white (color-at new-pos (sq :d5))))
        (ok (null (pos-ep-square new-pos)))))))

(deftest test-legal-move-p-in-check
  (testing "moves that keep the king in check are illegal"
    (let* ((pos (position-from-fen *check-fen*))
           (moves (generate-moves pos))
           (illegal (find-move moves (sq :e8) (sq :e7))))
      (ok (king-in-check-p pos :black))
      (ok illegal)
      (ok (not (legal-move-p pos illegal))))))

(deftest test-perft-kiwipete
  (testing "perft matches known Kiwipete counts (pins, checks, castling, ep)"
    (let ((pos (position-from-fen
                "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1")))
      (ok (= 48 (monsoon::perft pos 1)))
      (ok (= 2039 (monsoon::perft pos 2)))
      (ok (= 97862 (monsoon::perft pos 3))))))

(deftest test-perft-extended-battery
  (testing "standard positions and castling legality probes"
    (flet ((perft-of (fen depth)
             (monsoon::perft (position-from-fen fen) depth))
           (castle-count (moves)
             (count-if (lambda (m)
                         (with-move (from to promotion flags) m
                           (declare (ignore from to promotion))
                           (logtest flags (logior monsoon::+move-flag-kingside+
                                                 monsoon::+move-flag-queenside+))))
                       moves)))
      (ok (= 4085603 (perft-of "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1" 4)))
      (ok (= 674624 (perft-of "8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - - 0 1" 5)))
      (ok (= 422333 (perft-of "r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq - 0 1" 4)))
      (ok (= 2103487 (perft-of "rnbq1k1r/pp1Pbppp/2p5/8/2B5/8/PPP1NnPP/RNBQK2R w KQ - 1 8" 4)))
      (ok (= 3894594 (perft-of "r4rk1/1pp1qppp/p1np1n2/2b1p1B1/2B1P1b1/P1NP1N2/1PP1QPPP/R4RK1 w - - 0 10" 4)))
      (let ((in-check (generate-legal-moves (position-from-fen "4r2k/8/8/8/8/8/8/R3K2R w KQ - 0 1")))
            (through  (generate-legal-moves (position-from-fen "7k/8/8/8/8/5r2/8/R3K2R w KQ - 0 1"))))
        (ok (= 4 (length in-check)))
        (ok (zerop (castle-count in-check)))
        (ok (= 1 (castle-count through)))))))

(defun position= (a b)
  "Return true if positions A and B have identical state."
  (and (equalp (monsoon::pos-boards a) (monsoon::pos-boards b))
       (equalp (monsoon::pos-by-color a) (monsoon::pos-by-color b))
       (= (monsoon::pos-occupied-squares a) (monsoon::pos-occupied-squares b))
       (eq (pos-side-to-move a) (pos-side-to-move b))
       (= (pos-castling a) (pos-castling b))
       (eql (pos-ep-square a) (pos-ep-square b))
       (= (monsoon::pos-halfmove-clock a) (monsoon::pos-halfmove-clock b))
       (= (monsoon::pos-fullmove-number a) (monsoon::pos-fullmove-number b))
       (= (monsoon::pos-hash a) (monsoon::pos-hash b))))

(deftest test-make-unmake-round-trip
  (testing "do-move! then undo-move! restores the exact position"
    (dolist (fen (list *starting-position-fen*
                       "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1"
                       "8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - - 0 1"
                       "r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq - 0 1"))
      (let* ((moves (generate-legal-moves (position-from-fen fen))))
        (dolist (move moves)
          (let ((pos (position-from-fen fen))
                (before (position-from-fen fen)))
            (multiple-value-bind (moving captured castling ep halfmove fullmove hash)
                (monsoon::do-move! pos move)
              (ok (not (position= pos before)) "position changed after do-move!")
              (monsoon::undo-move! pos move moving captured castling ep halfmove fullmove hash))
            (ok (position= pos before) "position restored after undo-move!")))))))

(deftest test-magic-attack-equivalence
  (testing "magic lookups match ray attacks over every relevant occupancy"
    (let ((failures 0))
      (flet ((check (masks slow lookup)
               (dotimes (sq 64)
                 (let ((mask (aref masks sq))
                       (subset 0))
                   (loop
                     (unless (eql (funcall lookup sq subset)
                                  (funcall slow sq subset))
                       (incf failures))
                     (let ((next (logand (- subset mask) mask)))
                       (when (zerop next) (return))
                       (setf subset next)))))))
        (check monsoon::+rook-magic-masks+ #'monsoon::slow-rook-attacks
               (lambda (sq occ) (monsoon::rook-attack-mask sq occ)))
        (check monsoon::+bishop-magic-masks+ #'monsoon::slow-bishop-attacks
               (lambda (sq occ) (monsoon::bishop-attack-mask sq occ))))
      (ok (zerop failures))))
  (testing "magic lookups match ray attacks over random full occupancies"
    (let ((failures 0)
          (x 88172645463325252))
      (flet ((next-bb ()
               (setf x (logand (+ (* x 6364136223846793005)
                                  1442695040888963407)
                               monsoon::+full-board+))))
        (dotimes (i 256)
          (let ((occ (next-bb)))
            (dotimes (sq 64)
              (unless (eql (monsoon::queen-attack-mask sq occ)
                           (monsoon::ray-queen-attacks sq occ))
                (incf failures))))))
      (ok (zerop failures)))))

(deftest test-streaming-driver-equivalence
  (testing "buffer drivers produce the same moves as the list API"
    (dolist (fen (list *starting-position-fen*
                       "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1"
                       "8/2p5/3p4/KP5r/1R3p1k/8/4P1P1/8 w - - 0 1"
                       "r3k2r/Pppp1ppp/1b3nbN/nP6/BBP1P3/q4N2/Pp1P2PP/R2Q1RK1 w kq - 0 1"
                       *check-fen*
                       "4k3/8/8/8/8/6b1/5P2/4K3 w - - 0 1"
                       "8/8/8/3pP3/8/8/8/4K2k w - d6 0 1"))
      (let* ((pos (position-from-fen fen))
             (streamed-pseudo '())
             (streamed-legal '()))
        (monsoon::do-pseudo-moves (move pos (monsoon::movegen-state 126))
          (push move streamed-pseudo))
        (monsoon::do-legal-moves (move pos (monsoon::movegen-state 126))
          (push move streamed-legal))
        (ok (equal (sort streamed-pseudo #'<)
                   (sort (generate-moves pos) #'<)))
        (ok (equal (sort streamed-legal #'<)
                   (sort (generate-legal-moves pos) #'<))))))
  (testing "a pinned pawn may only capture along its pin line"
    (let* ((pos (position-from-fen "4k3/8/8/8/8/6b1/5P2/4K3 w - - 0 1"))
           (pawn-moves (remove-if-not
                        (lambda (move)
                          (with-move (from to promotion flags) move
                            (declare (ignore to promotion flags))
                            (= from (sq :f2))))
                        (generate-legal-moves pos))))
      (ok (= 1 (length pawn-moves)))
      (ok (find-move pawn-moves (sq :f2) (sq :g3)))))
  (testing "en passant is generated and legal through the driver"
    (let ((ep (find-move (generate-legal-moves
                          (position-from-fen "8/8/8/3pP3/8/8/8/4K2k w - d6 0 1"))
                         (sq :e5) (sq :d6))))
      (ok ep))))
