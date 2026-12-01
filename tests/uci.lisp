;;;; UCI protocol test gates
;;
;; Stream-scripted rove tests locking the current behavior of the UCI
;; scaffold in src/uci.lisp before any restructuring: handshake, command
;; dispatch, position handling, go parameter parsing, bestmove formatting
;; and the I/O loop. Run with (asdf:test-system :monsoon).

(defpackage monsoon/tests/uci
  (:use :cl
        :monsoon
        :rove)
  (:shadow cl:position))

(in-package :monsoon/tests/uci)

(defparameter *startpos-fen*
  "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1")

(defparameter *promotion-fen*
  "2k5/4P3/8/8/8/8/8/4K3 w - - 0 1")

(defparameter *castle-fen*
  "r3k2r/8/8/8/8/8/8/R3K2R w KQkq - 0 1")

(defparameter *kiwipete-fen*
  "r3k2r/p1ppqpb1/bn2pnp1/3PN3/1p2P3/2N2Q1p/PPPBBPPP/R3K2R w KQkq - 0 1")

(defun handle-line (engine line)
  "Run LINE through UCI-HANDLE-LINE against a string stream.
Return the captured output and the dispatch result."
  (let ((result nil))
    (values (with-output-to-string (out)
              (setf result (uci-handle-line engine line :output out)))
            result)))

(defun has-line (line output)
  "True if OUTPUT contains LINE as a complete newline-terminated line."
  (and (search (concatenate 'string line (string #\newline))
               output
               :test #'char=)
       t))

(defun find-legal-move (position from-square to-square &key promotion)
  "Return the first legal move in POSITION from FROM-SQUARE to TO-SQUARE,
optionally restricted to a PROMOTION piece."
  (find-if (lambda (move)
             (with-move (from to move-promotion flags) move
               (declare (ignore flags))
               (and (= from from-square)
                    (= to to-square)
                    (or (null promotion)
                        (eql move-promotion promotion)))))
           (generate-legal-moves position)))

(defmacro signals-error (&body body)
  "True if BODY signals any error."
  `(handler-case (progn ,@body nil)
     (error () t)))

(defclass stub-engine (uci-engine)
  ((response :initarg :response
             :initform '("e2e4" . "e7e5")
             :reader stub-response)
   (last-params :initform nil
                :accessor stub-last-params)
     (go-count :initform 0
               :accessor stub-go-count))
  (:default-initargs :synchronous t)
  (:documentation "A search stub in the current subclass-and-override style.
RESPONSE is a cons of best move to ponder move; either may be a move
object, a UCI move string, or NIL."))

(defmethod uci-go ((engine stub-engine) parameters)
  (setf (stub-last-params engine) parameters)
  (incf (stub-go-count engine))
  (values (car (stub-response engine)) (cdr (stub-response engine))))

(defclass recorder-engine (uci-engine)
  ((events :initform '()
           :accessor recorder-events))
  (:documentation "Records lifecycle hook calls so dispatch tests can
observe them."))

(defmethod uci-new-game ((engine recorder-engine))
  (push :new-game (recorder-events engine)))

(defmethod uci-position-updated ((engine recorder-engine) position)
  (push (list :position position) (recorder-events engine)))

(defmethod uci-quit ((engine recorder-engine))
  (push :quit (recorder-events engine)))

(defclass option-engine (uci-engine)
  ()
  (:documentation "Advertises options the way the current scaffold
prescribes."))

(defmethod uci-engine-options ((engine option-engine))
  (list (make-uci-option "Hash" :spin :default 1 :min 1 :max 128)
        (make-uci-option "Clear Hash" :button)))

(deftest test-uci-handshake
  (testing "uci identifies the engine and acknowledges uci mode"
    (multiple-value-bind (output result)
        (handle-line (make-instance 'uci-engine) "uci")
      (declare (ignore result))
      (ok (has-line "id name Monsoon" output))
      (ok (has-line "id author Unknown" output))
      (ok (has-line "uciok" output))))
  (testing "declared options are sent before uciok"
    (multiple-value-bind (output result)
        (handle-line (make-instance 'option-engine) "uci")
      (declare (ignore result))
      (ok (has-line "option name Hash type spin default 1 min 1 max 128" output))
      (ok (has-line "option name Clear Hash type button" output))
      (ok (has-line "uciok" output)))))

(deftest test-uci-option-line
  (testing "option lines match the five spec option types"
    (ok (string= "option name Nullmove type check default true"
                 (monsoon::uci-option-line (make-uci-option "Nullmove" :check
                                                        :default "true"))))
    (ok (string= "option name Selectivity type spin default 2 min 0 max 4"
                 (monsoon::uci-option-line (make-uci-option "Selectivity" :spin
                                                        :default 2 :min 0 :max 4))))
    (ok (string= "option name Style type combo default Normal var Solid var Normal var Risky"
                 (monsoon::uci-option-line (make-uci-option "Style" :combo
                                                        :default "Normal"
                                                        :vars '("Solid" "Normal" "Risky")))))
    (ok (string= "option name NalimovPath type string default c:/tb"
                 (monsoon::uci-option-line (make-uci-option "NalimovPath" :string
                                                        :default "c:/tb"))))
    (ok (string= "option name Clear Hash type button"
                 (monsoon::uci-option-line (make-uci-option "Clear Hash" :button))))))

(deftest test-uci-isready
  (testing "isready is answered with readyok"
    (multiple-value-bind (output result)
        (handle-line (make-instance 'uci-engine) "isready")
      (declare (ignore result))
      (ok (string= "readyok" (string-right-trim '(#\newline) output))))))

(deftest test-uci-setoption
  (testing "name and value are stored under a downcased name"
    (let ((engine (make-instance 'uci-engine)))
      (handle-line engine "setoption name Nullmove value true")
      (ok (string= "true" (gethash "nullmove" (uci-engine-option-values engine))))
      (handle-line engine "setoption name Style value Very Risky")
      (ok (string= "Very Risky" (gethash "style" (uci-engine-option-values engine))))
      (handle-line engine "setoption name Clear Hash")
      (ok (nth-value 1 (gethash "clear hash" (uci-engine-option-values engine))))))
  (testing "a setoption without a name is rejected"
    (ok (signals-error
         (handle-line (make-instance 'uci-engine) "setoption value true")))))

(deftest test-uci-debug-command
  (testing "debug on and off toggle the engine debug flag"
    (let ((engine (make-instance 'uci-engine)))
      (handle-line engine "debug on")
      (ok (uci-engine-debug engine))
      (handle-line engine "debug off")
      (ok (null (uci-engine-debug engine))))))

(deftest test-uci-unknown-and-noop-commands
  (testing "unknown commands are ignored without output or error"
    (multiple-value-bind (output result)
        (handle-line (make-instance 'uci-engine) "joho debug on")
      (ok (null result))
      (ok (string= "" output))))
  (testing "stop and ponderhit are accepted no-ops when idle"
    (dolist (line '("stop" "ponderhit"))
      (multiple-value-bind (output result)
          (handle-line (make-instance 'uci-engine) line)
        (ok (null result))
        (ok (string= "" output))))))

(deftest test-uci-lifecycle-hooks
  (testing "ucinewgame and quit reach their hooks"
    (let ((engine (make-instance 'recorder-engine)))
        (handle-line engine "ucinewgame")
      (ok (member :new-game (recorder-events engine)))
      (multiple-value-bind (output result)
          (handle-line engine "quit")
        (declare (ignore output))
        (ok (eq :quit result)))
      (ok (member :quit (recorder-events engine)))))
  (testing "position updates reach the hook with the new position"
    (let ((engine (make-instance 'recorder-engine)))
      (handle-line engine "position startpos moves e2e4")
      (let ((event (find :position (recorder-events engine) :key #'first)))
        (ok event)
        (ok (and (occupied-p (second event) (sq :e4))
                 (eq :white (color-at (second event) (sq :e4)))))))))

(deftest test-uci-position
  (testing "position startpos resets the engine to the start position"
    (let ((engine (make-instance 'uci-engine)))
      (handle-line engine "position startpos moves e2e4")
      (handle-line engine "position startpos")
      (let ((position (uci-engine-position engine)))
        (ok (eq :white (pos-side-to-move position)))
        (ok (= #b1111 (pos-castling position)))
        (ok (eq :king (piece-at position (sq :e1)))))))
  (testing "position moves are applied to the board"
    (let ((engine (make-instance 'uci-engine)))
      (handle-line engine "position startpos moves e2e4 e7e5")
      (let ((position (uci-engine-position engine)))
        (ok (eq :white (pos-side-to-move position)))
        (ok (and (occupied-p position (sq :e4))
                 (eq :white (color-at position (sq :e4)))))
        (ok (and (occupied-p position (sq :e5))
                 (eq :black (color-at position (sq :e5)))))
        (ok (eql (sq :e6) (pos-ep-square position))))))
  (testing "fen plus moves works, including castling"
    (let ((engine (make-instance 'uci-engine)))
      (handle-line engine
                   (format nil "position fen ~a moves e1g1" *kiwipete-fen*))
      (let ((position (uci-engine-position engine)))
        (ok (eq :black (pos-side-to-move position)))
        (ok (and (occupied-p position (sq :g1))
                 (eq :king (piece-at position (sq :g1)))))
        (ok (and (occupied-p position (sq :f1))
                 (eq :rook (piece-at position (sq :f1)))))
        (ok (null (pos-ep-square position))))))
  (testing "an illegal move in the list is rejected"
    (ok (signals-error
         (handle-line (make-instance 'uci-engine) "position startpos moves e2e5")))))

(deftest test-uci-go-parameters
  (testing "all go parameters parse into the parameters struct"
    (let ((engine (make-instance 'stub-engine)))
      (handle-line engine
                   "go wtime 100 btime 200 winc 10 binc 20 movestogo 40 depth 3 nodes 1000 mate 2 movetime 500 infinite")
      (ok (= 1 (stub-go-count engine)))
      (let ((params (stub-last-params engine)))
        (ok (= 100 (uci-go-param-wtime params)))
        (ok (= 200 (uci-go-param-btime params)))
        (ok (= 10 (uci-go-param-winc params)))
        (ok (= 20 (uci-go-param-binc params)))
        (ok (= 40 (uci-go-param-movestogo params)))
        (ok (= 3 (uci-go-param-depth params)))
        (ok (= 1000 (uci-go-param-nodes params)))
        (ok (= 2 (uci-go-param-mate params)))
        (ok (= 500 (uci-go-param-movetime params)))
        (ok (eq t (uci-go-param-infinite params)))
        (ok (null (uci-go-param-ponder params)))
        (ok (null (uci-go-param-searchmoves params))))))
  (testing "searchmoves parses to legal moves and stops at keywords"
    (let ((engine (make-instance 'stub-engine)))
      (handle-line engine "go searchmoves e2e4 d2d4 depth 2")
      (let ((params (stub-last-params engine)))
        (ok (= 2 (length (uci-go-param-searchmoves params))))
        (ok (string= "e2e4"
                     (uci-move-string (first (uci-go-param-searchmoves params)))))
        (ok (string= "d2d4"
                     (uci-move-string (second (uci-go-param-searchmoves params)))))
        (ok (= 2 (uci-go-param-depth params))))))
  (testing "a bare go parses with all parameters unset"
    (let ((engine (make-instance 'stub-engine)))
      (handle-line engine "go")
      (ok (= 1 (stub-go-count engine)))
      (ok (null (uci-go-param-depth (stub-last-params engine)))))))

(deftest test-uci-bestmove
  (testing "string best and ponder moves format directly"
    (multiple-value-bind (output result)
        (handle-line (make-instance 'stub-engine) "go depth 1")
      (declare (ignore result))
      (ok (has-line "bestmove e2e4 ponder e7e5" output))))
  (testing "a move object formats through the board representation"
    (let* ((position (position-from-fen *startpos-fen*))
           (move (find-legal-move position (sq :e2) (sq :e4)))
           (engine (make-instance 'stub-engine :response (cons move nil))))
      (ok move)
      (multiple-value-bind (output result)
          (handle-line engine "go depth 1")
        (declare (ignore result))
        (ok (has-line "bestmove e2e4" output))
        (ok (not (search "ponder" output :test #'char=))))))
  (testing "no best move sends the null move"
    (multiple-value-bind (output result)
        (handle-line (make-instance 'stub-engine :response '(nil . nil))
                     "go depth 1")
      (declare (ignore result))
      (ok (has-line "bestmove 0000" output)))))

(deftest test-uci-move-string
  (testing "null and string moves pass through"
    (ok (string= "0000" (uci-move-string nil)))
    (ok (string= "e2e4" (uci-move-string "e2e4"))))
  (testing "quiet, promotion and castling moves format per spec"
    (let ((position (position-from-fen *startpos-fen*)))
      (ok (string= "e2e4"
                   (uci-move-string
                    (find-legal-move position (sq :e2) (sq :e4))))))
    (let ((position (position-from-fen *promotion-fen*)))
      (ok (string= "e7e8q"
                   (uci-move-string
                    (find-legal-move position (sq :e7) (sq :e8)
                                      :promotion :queen))))
      (ok (string= "e7e8n"
                   (uci-move-string
                    (find-legal-move position (sq :e7) (sq :e8)
                                      :promotion :knight)))))
    (let ((position (position-from-fen *castle-fen*)))
      (ok (string= "e1g1"
                   (uci-move-string
                    (find-legal-move position (sq :e1) (sq :g1))))))))

(deftest test-uci-parse-move
  (testing "legal moves round-trip through parse and format"
    (let ((position (position-from-fen *startpos-fen*)))
      (ok (string= "e2e4" (uci-move-string (uci-parse-move position "e2e4"))))
      (ok (string= "g1f3" (uci-move-string (uci-parse-move position "g1f3")))))
    (let ((position (position-from-fen *promotion-fen*)))
      (ok (string= "e7e8q" (uci-move-string (uci-parse-move position "e7e8q"))))))
  (testing "illegal and malformed moves are rejected"
    (let ((position (position-from-fen *startpos-fen*)))
      (ok (signals-error (uci-parse-move position "e2e5")))
      (ok (signals-error (uci-parse-move position "e2")))
      (ok (signals-error (uci-parse-move position "e9e5"))))))

(deftest test-uci-run-loop
  (testing "a full script drives handshake, position, search and quit"
    (let* ((engine (make-instance 'stub-engine))
           (result nil)
           (output
            (with-output-to-string (out)
              (with-input-from-string
                  (in "uci
isready
position startpos
go depth 1
quit
")
                (setf result (uci-run engine :input in :output out))))))
      (ok (eq :quit result))
      (ok (has-line "uciok" output))
      (ok (has-line "readyok" output))
      (ok (has-line "bestmove e2e4 ponder e7e5" output))))
  (testing "input ending without quit returns nil"
    (let* ((engine (make-instance 'stub-engine))
           (result nil)
           (output
            (with-output-to-string (out)
              (with-input-from-string (in "isready
")
                (setf result (uci-run engine :input in :output out))))))
      (ok (null result))
      (ok (has-line "readyok" output))))
  (testing "a bad command is reported and the loop continues"
    (let ((engine (make-instance 'stub-engine)))
      (let ((output
             (with-output-to-string (out)
               (with-input-from-string
                   (in "position bogus
isready
quit
")
                 (uci-run engine :input in :output out)))))
        (ok (search "info string UCI error" output :test #'char=))
        (ok (has-line "readyok" output))))))

(deftest test-uci-spec-leniency
  (testing "unknown go tokens are ignored and parsing continues"
    (let ((engine (make-instance 'stub-engine)))
      (handle-line engine "go bogus depth 3")
      (let ((params (stub-last-params engine)))
        (ok params)
        (ok (= 3 (uci-go-param-depth params)))))
    (let ((engine (make-instance 'stub-engine)))
      (handle-line engine "go bogus 12 movetime 40")
      (ok (= 40 (uci-go-param-movetime (stub-last-params engine))))))
  (testing "short FENs are accepted with clock defaults"
    (let ((engine (make-instance 'uci-engine)))
      (handle-line engine
                   "position fen rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - moves e2e4")
      (let ((position (uci-engine-position engine)))
        (ok (and (occupied-p position (sq :e4))
                 (eq :white (color-at position (sq :e4)))))
        (ok (= 0 (monsoon::pos-halfmove-clock position)))
        (ok (= 1 (monsoon::pos-fullmove-number position)))))
    (let ((engine (make-instance 'uci-engine)))
      (handle-line engine
                   "position fen r3k2r/8/8/8/8/8/8/R3K2R w KQkq - 7")
      (let ((position (uci-engine-position engine)))
        (ok (= 7 (monsoon::pos-halfmove-clock position)))
        (ok (= 1 (monsoon::pos-fullmove-number position))))))
  (testing "debug mode echoes received commands as info string"
    (let ((engine (make-instance 'uci-engine)))
      (multiple-value-bind (output result)
          (handle-line engine "isready")
        (declare (ignore result))
        (ok (not (search "info string" output :test #'char=))))
      (handle-line engine "debug on")
      (multiple-value-bind (output result)
          (handle-line engine "isready")
        (declare (ignore result))
        (ok (has-line "info string UCI: isready" output))
        (ok (has-line "readyok" output))))))

(deftest test-uci-composition
  (testing "name, author, options and search come from initargs"
    (let ((engine (make-instance 'uci-engine
                                 :name "Foo"
                                 :author "Bar"
                                 :options (list (make-uci-option "Hash" :spin
                                                                 :default 16 :min 1 :max 128))
                                 :search-function
                                 (lambda (engine position params)
                                   (declare (ignore engine position params))
                                     (values "d2d4" nil))
                                   :synchronous t)))
      (multiple-value-bind (output result)
          (handle-line engine "uci")
        (declare (ignore result))
        (ok (has-line "id name Foo" output))
        (ok (has-line "id author Bar" output))
        (ok (has-line "option name Hash type spin default 16 min 1 max 128" output))
        (ok (has-line "uciok" output)))
      (multiple-value-bind (output result)
          (handle-line engine "go depth 1")
        (declare (ignore result))
        (ok (has-line "bestmove d2d4" output)))))
  (testing "the search function receives engine, position and parameters"
    (let* ((seen nil)
           (engine (make-instance 'uci-engine
                                  :search-function
                                  (lambda (engine position params)
                                    (setf seen (list engine position params))
                                      (values "e2e4" nil))
                                    :synchronous t)))
      (handle-line engine "position startpos moves e2e4 e7e5")
      (handle-line engine "go depth 3")
      (ok (eq engine (first seen)))
      (ok (and (occupied-p (second seen) (sq :e5))
               (eq :black (color-at (second seen) (sq :e5)))))
      (ok (= 3 (uci-go-param-depth (third seen))))))
  (testing "a bare engine without a search function still reports the gap"
    (ok (signals-error
           (handle-line (make-instance 'uci-engine :synchronous t) "go depth 1")))))

(deftest test-uci-typed-options
  (testing "check options coerce at set time and default at read time"
    (let ((engine (make-instance 'uci-engine
                                 :options (list (make-uci-option "Nullmove" :check
                                                                 :default "true")))))
      (ok (eq t (uci-option-value engine "Nullmove")))
      (handle-line engine "setoption name Nullmove value false")
      (ok (null (uci-option-value engine "Nullmove")))
      (ok (signals-error
           (handle-line engine "setoption name Nullmove value junk")))))
  (testing "spin options coerce, validate range and reject junk"
    (let ((engine (make-instance 'uci-engine
                                 :options (list (make-uci-option "Hash" :spin
                                                                 :default 16 :min 1 :max 128)))))
      (ok (= 16 (uci-option-value engine "Hash")))
      (handle-line engine "setoption name Hash value 32")
      (ok (= 32 (uci-option-value engine "Hash")))
      (ok (signals-error
           (handle-line engine "setoption name Hash value 200")))
      (ok (signals-error
           (handle-line engine "setoption name Hash value junk")))))
  (testing "combo options validate against their vars, case-insensitively"
    (let ((engine (make-instance
                   'uci-engine
                   :options (list (make-uci-option
                                   "Style" :combo :default "Normal"
                                   :vars '("Solid" "Normal" "Risky"))))))
      (ok (string= "Normal" (uci-option-value engine "Style")))
      (handle-line engine "setoption name Style value risky")
      (ok (string= "risky" (uci-option-value engine "Style")))
      (ok (signals-error
           (handle-line engine "setoption name Style value Very Risky")))))
  (testing "buttons fire their on-press callback and store nothing"
    (let* ((pressed nil)
           (engine (make-instance 'uci-engine
                                  :options (list (make-uci-option
                                                  "Clear Hash" :button
                                                  :on-press (lambda (engine)
                                                              (push engine pressed)))))))
      (handle-line engine "setoption name Clear Hash")
      (ok (and pressed (eq engine (first pressed))))
      (ok (null (nth-value 1
                           (gethash "clear hash"
                                    (uci-engine-option-values engine)))))))
  (testing "undeclared names keep raw storage; typed reads refuse them"
    (let ((engine (make-instance 'uci-engine)))
      (handle-line engine "setoption name Anything value 5")
      (ok (string= "5" (gethash "anything" (uci-engine-option-values engine))))
      (ok (signals-error (uci-option-value engine "Anything"))))))

(deftest test-uci-info-reporting
  (testing "info lines follow the spec field spellings and order"
    (ok (string= "info depth 12 seldepth 14 multipv 1 score cp 214 time 1242 nodes 2124 nps 34928 pv e2e4 e7e5 g1f3"
                 (monsoon::uci-info-line :depth 12 :seldepth 14 :multipv 1
                                         :score-cp 214 :time 1242 :nodes 2124
                                         :nps 34928
                                         :pv '("e2e4" "e7e5" "g1f3"))))
    (ok (string= "info depth 9 score mate 3"
                 (monsoon::uci-info-line :depth 9 :score-mate 3)))
    (ok (string= "info depth 9 score cp 30 lowerbound"
                 (monsoon::uci-info-line :depth 9 :score-cp 30 :lowerbound t)))
    (ok (string= "info depth 1 string hello"
                 (monsoon::uci-info-line :depth 1 :string "hello")))
    (ok (string= "info currmove e2e4 currmovenumber 1"
                 (monsoon::uci-info-line :currmove "e2e4" :currmovenumber 1)))
    (ok (signals-error (monsoon::uci-info-line :seldepth 3)))
    (ok (signals-error (monsoon::uci-info-line :depth 3
                                               :score-cp 1 :score-mate 2)))
    (ok (signals-error (monsoon::uci-info-line :depth 3 :lowerbound t))))
  (testing "the search reports progress through the engine's stream"
    (let ((engine (make-instance
                   'uci-engine
                   :search-function (lambda (engine position params)
                                      (declare (ignore position params))
                                      (uci-send-info engine :depth 5 :score-cp 30)
                                        (values "e2e4" nil))
                                   :synchronous t)))
      (multiple-value-bind (output result)
          (handle-line engine "go depth 5")
        (declare (ignore result))
        (ok (has-line "info depth 5 score cp 30" output))
        (ok (has-line "bestmove e2e4" output)))))
  (testing "the final info from the third value precedes bestmove"
    (let ((engine (make-instance
                   'uci-engine
                   :search-function (lambda (engine position params)
                                      (declare (ignore engine position params))
                                      (values "d2d4" nil
                                                  '(:depth 3 :score-cp 12 :nodes 100)))
                     :synchronous t)))
      (multiple-value-bind (output result)
          (handle-line engine "go depth 3")
        (declare (ignore result))
        (ok (has-line "info depth 3 score cp 12 nodes 100" output))
        (ok (< (search "info depth 3" output :test #'char=)
               (search "bestmove d2d4" output :test #'char=))))))
  (testing "pv moves format from move objects"
    (let* ((position (position-from-fen *startpos-fen*))
           (move (find-legal-move position (sq :e2) (sq :e4))))
      (ok (string= "info pv e2e4 e7e5"
                   (monsoon::uci-info-line :pv (list move "e7e5")))))))

(deftest test-uci-async-search
  (testing "go returns immediately, isready is answered mid-search, and stop settles it"
    (let* ((out (make-string-output-stream))
           (engine (make-instance
                    'uci-engine
                    :synchronous nil
                    :search-function
                    (lambda (engine position params)
                      (declare (ignore position params))
                      (loop until (uci-stop-requested-p engine)
                            do (sleep 0.005))
                      (values "e2e4" nil)))))
      (uci-handle-line engine "go depth 5" :output out)
      (sleep 0.05)
      (ok (monsoon::uci-engine-searching-p engine))
      (uci-handle-line engine "isready" :output out)
      (let ((output (get-output-stream-string out)))
        (ok (has-line "readyok" output))
        (ok (not (search "bestmove" output :test #'char=))))
      (uci-handle-line engine "stop" :output out)
      (loop for i below 2000
            until (null (monsoon::uci-engine-searching-p engine))
            do (sleep 0.005))
      (let ((output (get-output-stream-string out)))
        (ok (has-line "bestmove e2e4" output)))))
  (testing "a second go while searching is refused with an info string"
    (let* ((out (make-string-output-stream))
           (engine (make-instance
                    'uci-engine
                    :synchronous nil
                    :search-function
                    (lambda (engine position params)
                      (declare (ignore position params))
                      (loop until (uci-stop-requested-p engine)
                            do (sleep 0.005))
                      (values "e2e4" nil)))))
      (uci-handle-line engine "go depth 5" :output out)
      (sleep 0.05)
      (uci-handle-line engine "go depth 5" :output out)
      (let ((output (get-output-stream-string out)))
        (ok (search "info string go ignored" output :test #'char=)))
      (uci-handle-line engine "stop" :output out)
      (loop for i below 2000
            until (null (monsoon::uci-engine-searching-p engine))
            do (sleep 0.005))
      (ok (not (monsoon::uci-engine-searching-p engine)))))
  (testing "a search error still yields a bestmove so the GUI is not left waiting"
    (let* ((out (make-string-output-stream))
           (engine (make-instance
                    'uci-engine
                    :synchronous nil
                    :search-function
                    (lambda (engine position params)
                      (declare (ignore engine position params))
                      (error "search exploded")))))
      (uci-handle-line engine "go depth 5" :output out)
      (loop for i below 2000
            until (null (monsoon::uci-engine-searching-p engine))
            do (sleep 0.005))
      (let ((output (get-output-stream-string out)))
        (ok (search "info string UCI error: search exploded" output
                    :test #'char=))
        (ok (has-line "bestmove 0000" output))))))

(deftest test-uci-ponder
  (testing "capable engines advertise the Ponder option; others do not"
    (multiple-value-bind (output result)
        (handle-line (make-instance 'uci-engine :ponder-capable t) "uci")
      (declare (ignore result))
      (ok (has-line "option name Ponder type check default false" output)))
    (multiple-value-bind (output result)
        (handle-line (make-instance 'uci-engine) "uci")
      (declare (ignore result))
      (ok (not (search "option name Ponder" output :test #'char=)))))
  (testing "a pondering search runs until ponderhit and then until stop"
    (let* ((out (make-string-output-stream))
           (trace '())
           (engine (make-instance
                    'uci-engine
                    :synchronous nil
                    :search-function
                    (lambda (engine position params)
                      (declare (ignore position params))
                      (push :started trace)
                      (loop until (or (uci-ponder-hit-p engine)
                                       (uci-stop-requested-p engine))
                            do (sleep 0.005))
                      (push (if (uci-ponder-hit-p engine)
                                :switched-to-timed
                                :stopped-in-ponder)
                            trace)
                      (loop until (uci-stop-requested-p engine)
                            do (sleep 0.005))
                      (values "e2e4" "e7e5")))))
      (uci-handle-line engine "go ponder wtime 100" :output out)
      (sleep 0.05)
      (ok (monsoon::uci-engine-searching-p engine))
      (uci-handle-line engine "ponderhit" :output out)
      (sleep 0.05)
      (ok (monsoon::uci-engine-searching-p engine))
      (uci-handle-line engine "stop" :output out)
      (loop for i below 2000
            until (null (monsoon::uci-engine-searching-p engine))
            do (sleep 0.005))
      (ok (eq :switched-to-timed (first trace)))
      (let ((output (get-output-stream-string out)))
        (ok (has-line "bestmove e2e4 ponder e7e5" output)))))
  (testing "a position superseding a ponder lets the next go start"
    (let* ((out (make-string-output-stream))
           (engine (make-instance
                    'uci-engine
                    :synchronous nil
                    :search-function
                    (lambda (engine position params)
                        (declare (ignore params))
                      (if (occupied-p position (sq :e4))
                          (values "d2d4" nil)
                          (loop until (uci-stop-requested-p engine)
                                do (sleep 0.005)))))))
      (uci-handle-line engine "go ponder" :output out)
      (sleep 0.05)
      (uci-handle-line engine "position startpos moves e2e4" :output out)
      (uci-handle-line engine "go movetime 40" :output out)
      (loop for i below 2000
            until (null (monsoon::uci-engine-searching-p engine))
            do (sleep 0.005))
      (let ((output (get-output-stream-string out)))
        (ok (has-line "bestmove d2d4" output))
        (ok (not (search "go ignored" output :test #'char=)))))))

(deftest test-uci-time-budget
  (testing "the budget splits the side clock over the remaining moves"
    (let ((position (position-from-fen *startpos-fen*)))
      (ok (= 2000 (uci-movetime-budget
                   position
                   (make-uci-go-parameters :wtime 60000))))
      (ok (= 1500 (uci-movetime-budget
                   position
                   (make-uci-go-parameters :wtime 60000 :movestogo 40))))
      (ok (= 2 (uci-movetime-budget
                position
                (make-uci-go-parameters :wtime 80))))))
  (testing "the budget follows the side to move and adds the increment"
    (let ((position (position-from-fen
                     "rnbqkbnr/pppppppp/8/8/4P3/8/PPPPPPPP/RNBQKBNR b KQkq - 0 1")))
      (ok (= 800 (uci-movetime-budget
                  position
                  (make-uci-go-parameters :btime 30000 :binc 200
                                           :movestogo 50))))
      (ok (null (uci-movetime-budget
                 position
                 (make-uci-go-parameters :wtime 30000))))))
  (testing "no clock leaves the search unlimited"
    (let ((position (position-from-fen *startpos-fen*)))
      (ok (null (uci-movetime-budget position (make-uci-go-parameters))))
      (ok (null (uci-movetime-budget
                 position
                 (make-uci-go-parameters :winc 500)))))))
