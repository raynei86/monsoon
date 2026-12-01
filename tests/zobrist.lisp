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
