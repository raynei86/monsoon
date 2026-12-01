;;;; UCI protocol support

(in-package #:monsoon)

(defconst +uci-startpos-fen+
  "rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1")

(defstruct (uci-option (:constructor make-uci-option
                        (name type &key default min max vars on-press)))
  (name "" :type string)
  (type :string :type keyword)
  (default nil)
  (min nil)
  (max nil)
  (vars nil)
  (on-press nil))

(defstruct (uci-go-parameters (:conc-name uci-go-param-))
  searchmoves
  ponder
  wtime
  btime
  winc
  binc
  movestogo
  depth
  nodes
  mate
  movetime
  infinite)

(defclass uci-engine ()
  ((position
    :accessor uci-engine-position
    :initform (position-from-fen +uci-startpos-fen+))
   (option-values
    :accessor uci-engine-option-values
    :initform (make-hash-table :test #'equal))
   (debug
    :accessor uci-engine-debug
    :initform nil)
   (name
    :initarg :name
    :initform "Monsoon")
   (author
    :initarg :author
    :initform "Unknown")
   (options
    :initarg :options
    :initform nil)
   (search-function
    :accessor uci-engine-search-function
    :initarg :search-function
    :initform nil)
   (output
    :accessor uci-engine-output
    :initform *standard-output*)
   (synchronous
    :accessor uci-engine-synchronous
    :initarg :synchronous
    :initform nil)
   (output-lock
    :reader uci-engine-output-lock
    :initform (make-lock "uci output"))
   (stop-flag
    :accessor uci-engine-stop-flag
    :initform nil)
   (search-thread
    :accessor uci-engine-search-thread
    :initform nil)
   (ponder-capable
    :accessor uci-engine-ponder-capable
    :initarg :ponder-capable
    :initform nil)
   (ponder-hit-flag
    :accessor uci-engine-ponder-hit-flag
    :initform nil)))

(defgeneric uci-engine-name (engine)
  (:documentation "Return the engine name string sent in the UCI 'id name' response.
The default method reads the :name initarg slot; subclasses can still override."))

(defgeneric uci-engine-author (engine)
  (:documentation "Return the author name string sent in the UCI 'id author' response.
The default method reads the :author initarg slot; subclasses can still override."))

(defgeneric uci-engine-options (engine)
  (:documentation "Return a list of UCI-OPTION structs describing the options this engine
supports. These are sent to the GUI after the 'id' lines in response to the 'uci' command.
The default method reads the :options initarg slot; subclasses can still override."))

(defgeneric uci-new-game (engine)
  (:documentation "Called when the GUI sends 'ucinewgame', indicating that a new game is
starting. Engines should reset any game-specific state here (e.g. transposition tables,
hash history). The default implementation does nothing."))

(defgeneric uci-set-option (engine name value)
    (:documentation "Called when the GUI sends 'setoption name NAME value VALUE'. NAME is the
option name as a string; VALUE is the new value as a string, or NIL if none was provided. The
default method fires a declared button's on-press callback, coerces values of declared options
to their type, and stores everything keyed by the downcased name; use UCI-OPTION-VALUE to read
the typed current value with the declared default as fallback."))

(defgeneric uci-position-updated (engine position)
  (:documentation "Called after the internal position has been updated by a 'position' command.
POSITION is the new POSITION object (same object already stored in the engine's
UCI-ENGINE-POSITION slot). This hook allows subclasses to react to position changes (e.g.
update incremental evaluators). The default implementation does nothing."))

(defgeneric uci-go (engine parameters)
    (:documentation "Called when the GUI sends a 'go' command. PARAMETERS is a UCI-GO-PARAMETERS
struct whose slots hold the search constraints (depth, movetime, wtime/btime, etc.). The method
returns (1) the best move (a MOVE object, a UCI move string, or NIL to send 'bestmove 0000'),
(2) an optional ponder move or NIL, and (3) optionally a plist of UCI-SEND-INFO fields (like
(:depth 8 :score-cp 35 :nodes 100)) that the framework sends as the final info line before
bestmove. The default method calls the engine's :search-function as (funcall search engine
position parameters); override it or supply the slot."))

(defgeneric uci-stop (engine)
    (:documentation "Called when the GUI sends 'stop', requesting that the engine stop searching
as soon as possible and send a 'bestmove' response. The default method sets the engine's
stop flag under its lock; a running search polls it with UCI-STOP-REQUESTED-P and should
return promptly so the framework can send the final info and bestmove."))

(defgeneric uci-ponderhit (engine)
    (:documentation "Called when the GUI sends 'ponderhit': the position being pondered has
actually occurred on the board. The default method sets the engine's ponder-hit flag
under its lock; a pondering search polls it with UCI-PONDER-HIT-P and should switch
from pondering to its normal timed logic."))

(defgeneric uci-ready (engine)
  (:documentation "Called just before 'readyok' is sent in response to an 'isready' command.
Engines can use this hook to perform any deferred initialization that should be complete before
the GUI considers the engine ready. The default implementation does nothing."))

(defgeneric uci-quit (engine)
    (:documentation "Called when the GUI sends 'quit', instructing the engine to exit as soon as
possible. UCI-RUN will stop reading input after this returns. The default method requests a
stop so a running search worker exits; subclasses should release additional resources here."))

(defmethod uci-engine-name ((engine uci-engine))
  (slot-value engine 'name))

(defmethod uci-engine-author ((engine uci-engine))
  (slot-value engine 'author))

(defmethod uci-engine-options ((engine uci-engine))
  (append (slot-value engine 'options)
          (when (uci-engine-ponder-capable engine)
            (list (make-uci-option "Ponder" :check :default "false")))))

(defmethod uci-new-game ((engine uci-engine))
  nil)

(defmethod uci-set-option ((engine uci-engine) name value)
  ;; Default: buttons fire their on-press callback; declared options store the
  ;; value coerced to their type; undeclared names store the raw string.
  (let ((option (uci-find-option engine name)))
    (cond ((and option (eq (uci-option-type option) :button))
           (let ((on-press (uci-option-on-press option)))
             (when on-press
               (funcall on-press engine))))
          (option
           (setf (gethash (string-downcase name)
                          (uci-engine-option-values engine))
                 (uci-coerce-option-value option value)))
          (t
           (setf (gethash (string-downcase name)
                          (uci-engine-option-values engine))
                 value)))))

(defmethod uci-position-updated ((engine uci-engine) position)
  (declare (ignore position))
  nil)

(defmethod uci-go ((engine uci-engine) parameters)
  (let ((search (uci-engine-search-function engine)))
    (unless search
      (error "No search function for ~a; pass :search-function or override uci-go."
             (class-of engine)))
    (funcall search engine (uci-engine-position engine) parameters)))

(defmethod uci-stop ((engine uci-engine))
  (with-lock-held ((uci-engine-output-lock engine))
    (setf (uci-engine-stop-flag engine) t)
    nil))

(defmethod uci-ponderhit ((engine uci-engine))
  (with-lock-held ((uci-engine-output-lock engine))
    (setf (uci-engine-ponder-hit-flag engine) t)
    nil))

(defmethod uci-ready ((engine uci-engine))
  nil)

(defmethod uci-quit ((engine uci-engine))
  (uci-stop engine))

(defun uci-option-type-string (type)
  (ecase type
    (:check "check")
    (:spin "spin")
    (:combo "combo")
    (:button "button")
    (:string "string")))

(defun uci-option-line (option)
  (format nil "option name ~a type ~a~@[ default ~a~]~@[ min ~a~]~@[ max ~a~]~@[~{ var ~a~}~]"
          (uci-option-name option)
          (uci-option-type-string (uci-option-type option))
          (uci-option-default option)
          (uci-option-min option)
          (uci-option-max option)
          (uci-option-vars option)))

(defun uci-find-option (engine name)
  "Return ENGINE's declared UCI-OPTION with the downcased NAME, or NIL."
  (find-if (lambda (option)
             (string= (string-downcase (uci-option-name option))
                      (string-downcase name)))
           (uci-engine-options engine)))

(defun uci-coerce-option-value (option value)
  "Coerce VALUE to the typed value of OPTION's declared UCI option type.
Already-typed values pass through; wire strings are validated."
  (ecase (uci-option-type option)
    (:check
     (cond ((eq value t) t)
           ((null value) nil)
           (t (let ((down (string-downcase (string value))))
                (cond ((string= down "true") t)
                      ((string= down "false") nil)
                      (t (error "Invalid check value for ~a: ~a"
                                (uci-option-name option) value)))))))
    (:spin
     (let ((number (if (integerp value)
                       value
                       (handler-case (parse-integer value)
                         (error ()
                           (error "Invalid spin value for ~a: ~a"
                                  (uci-option-name option) value))))))
       (when (and (uci-option-min option) (< number (uci-option-min option)))
         (error "Value for ~a below minimum ~a: ~a"
                (uci-option-name option) (uci-option-min option) number))
       (when (and (uci-option-max option) (> number (uci-option-max option)))
         (error "Value for ~a above maximum ~a: ~a"
                (uci-option-name option) (uci-option-max option) number))
       number))
    (:combo
     (let ((down (string-downcase (string value))))
       (unless (member down (mapcar #'string-downcase (uci-option-vars option))
                       :test #'string=)
         (error "Invalid combo value for ~a: ~a"
                (uci-option-name option) value))
       (string value)))
    (:string
     (if (null value) "" (string value)))
    (:button
     (error "The button option ~a takes no value." (uci-option-name option)))))

(defun uci-option-value (engine name)
  "Return the typed current value of the engine's option NAME. Falls back to
the option's declared default (coerced) when the GUI has not set a value."
  (let* ((key (string-downcase name))
         (option (uci-find-option engine key)))
    (unless option
      (error "Engine does not declare a ~a option." name))
    (multiple-value-bind (stored present)
        (gethash key (uci-engine-option-values engine))
      (if present
          stored
          (uci-coerce-option-value option (uci-option-default option))))))

(defun uci-square-string (square)
  (declare (type square square))
  (let ((file (file-of square))
        (rank (rank-of square)))
    (format nil "~c~c"
            (code-char (+ (char-code #\a) file))
            (code-char (+ (char-code #\1) rank)))))

(defun uci-promotion-char (promotion)
  (ecase promotion
    (:queen #\q)
    (:rook #\r)
    (:bishop #\b)
    (:knight #\n)))

(defun uci-move-string (move)
  (cond
    ((null move) "0000")
    ((stringp move) move)
    ((typep move 'move)
     (with-move (from to promotion flags) move
       (declare (ignore flags))
       (format nil "~a~a~@[~c~]"
               (uci-square-string from)
               (uci-square-string to)
               (when promotion (uci-promotion-char promotion)))))
    (t
     (error "Unsupported move type: ~a" move))))

(defun uci-parse-square (square-str)
  (unless (= (length square-str) 2)
    (error "Invalid square: ~a" square-str))
  (let* ((file-char (char-downcase (char square-str 0)))
         (rank-char (char square-str 1))
         (file (- (char-code file-char) (char-code #\a)))
         (rank-digit (digit-char-p rank-char))
         (rank (when rank-digit (1- rank-digit))))
    (unless (<= 0 file 7)
      (error "Invalid square: ~a (file must be a-h)." square-str))
    (unless (and rank (<= 0 rank 7))
      (error "Invalid square: ~a (rank must be 1-8)." square-str))
    (+ (* rank 8) file)))

(defun uci-promotion-piece (char)
  (ecase (char-downcase char)
    (#\q :queen)
    (#\r :rook)
    (#\b :bishop)
    (#\n :knight)))

(defun uci-lookup-move (position from to promotion)
  (or (find-if (lambda (move)
                 (and (eql from (move-from move))
                      (eql to (move-to move))
                      (eql promotion (move-promotion move))
                      (legal-move-p position move)))
               (generate-moves position))
      (error "Illegal or unknown move: ~a~a~@[~c~]"
             (uci-square-string from)
             (uci-square-string to)
             (when promotion (uci-promotion-char promotion)))))

(defun uci-parse-move (position move-str)
  (unless (and (stringp move-str)
               (<= 4 (length move-str) 5))
    (error "Invalid move: ~a" move-str))
  (let* ((from (uci-parse-square (subseq move-str 0 2)))
         (to (uci-parse-square (subseq move-str 2 4)))
         (promotion (when (= (length move-str) 5)
                      (uci-promotion-piece (char move-str 4)))))
    (uci-lookup-move position from to promotion)))

(defun uci-join-tokens (tokens)
  (format nil "~{~a~^ ~}" tokens))

(defun uci-parse-integer (token name)
  (unless token
    (error "Missing value for ~a." name))
  (let ((value (handler-case
                   (parse-integer token :junk-allowed nil)
                 (error ()
                   (error "Invalid integer for ~a: ~a." name token)))))
    (when (minusp value)
      (error "Value for ~a must be non-negative: ~a." name token))
    value))

(defun uci-parse-setoption (engine tokens)
  (let ((cursor (rest tokens)))
    (unless (and cursor (string= (string-downcase (first cursor)) "name"))
      (error "Invalid setoption command."))
    (setf cursor (rest cursor))
    (let ((name-tokens '())
          (value-tokens '()))
      (loop while cursor
            for token = (first cursor)
            do (if (string= (string-downcase token) "value")
                   (progn
                     (setf cursor (rest cursor))
                     (setf value-tokens cursor)
                     (setf cursor nil))
                   (progn
                     (push token name-tokens)
                     (setf cursor (rest cursor)))))
      (let ((name (uci-join-tokens (nreverse name-tokens)))
            (value (when value-tokens (uci-join-tokens value-tokens))))
        (unless (plusp (length name))
          (error "setoption requires a name."))
        (uci-set-option engine name value)))))

(defun uci-parse-position (engine tokens)
  (let ((cursor (rest tokens)))
    (unless cursor
      (error "position requires arguments."))
    (let ((pos nil))
      (cond
        ((string= (string-downcase (first cursor)) "startpos")
         (setf pos (position-from-fen +uci-startpos-fen+))
         (setf cursor (rest cursor)))
          ((string= (string-downcase (first cursor)) "fen")
           (setf cursor (rest cursor))
           (when (null cursor)
             (error "position fen requires a FEN string."))
           ;; Accept 4-6 FEN fields; missing clock fields default to 0 and 1.
           (let ((fen-tokens '()))
             (loop for token in cursor
                   for index from 0
                   while (and (< index 6)
                              (not (string= (string-downcase token) "moves")))
                   do (push token fen-tokens))
             (setf fen-tokens (nreverse fen-tokens))
             (unless (>= (length fen-tokens) 4)
               (error "position fen requires at least the first four FEN fields."))
             (setf pos (position-from-fen
                        (uci-join-tokens
                         (append fen-tokens
                                   (nthcdr (- (length fen-tokens) 4) '("0" "1"))))))
             (setf cursor (nthcdr (length fen-tokens) cursor))
             (when (and cursor
                        (not (string= (string-downcase (first cursor)) "moves")))
               (error "Unexpected token after FEN: ~a." (first cursor)))))
        (t
         (error "Unknown position specifier: ~a" (first cursor))))
      (when cursor
        (unless (string= (string-downcase (first cursor)) "moves")
          (error "Unexpected token in position command: ~a" (first cursor)))
        (setf cursor (rest cursor))
        (dolist (move-str cursor)
          (setf pos (do-move pos (uci-parse-move pos move-str)))))
      (setf (uci-engine-position engine) pos)
      (uci-position-updated engine pos)
      pos)))

(defun uci-parse-go (engine tokens)
  (let* ((params (make-uci-go-parameters))
         (cursor (rest tokens))
         (keywords '("searchmoves" "ponder" "wtime" "btime" "winc" "binc"
                     "movestogo" "depth" "nodes" "mate" "movetime" "infinite")))
    (loop while cursor do
      (let ((token (string-downcase (first cursor))))
        (cond
          ((string= token "searchmoves")
           (setf cursor (rest cursor))
           (let ((moves '()))
             (loop while (and cursor
                              (not (member (string-downcase (first cursor))
                                           keywords
                                           :test #'string=)))
                   do (push (uci-parse-move (uci-engine-position engine)
                                            (first cursor))
                            moves)
                      (setf cursor (rest cursor)))
             (setf (uci-go-param-searchmoves params) (nreverse moves))))
          ((string= token "ponder")
           (setf (uci-go-param-ponder params) t)
           (setf cursor (rest cursor)))
          ((string= token "wtime")
           (setf (uci-go-param-wtime params)
                 (uci-parse-integer (second cursor) "wtime"))
           (setf cursor (cddr cursor)))
          ((string= token "btime")
           (setf (uci-go-param-btime params)
                 (uci-parse-integer (second cursor) "btime"))
           (setf cursor (cddr cursor)))
          ((string= token "winc")
           (setf (uci-go-param-winc params)
                 (uci-parse-integer (second cursor) "winc"))
           (setf cursor (cddr cursor)))
          ((string= token "binc")
           (setf (uci-go-param-binc params)
                 (uci-parse-integer (second cursor) "binc"))
           (setf cursor (cddr cursor)))
          ((string= token "movestogo")
           (setf (uci-go-param-movestogo params)
                 (uci-parse-integer (second cursor) "movestogo"))
           (setf cursor (cddr cursor)))
          ((string= token "depth")
           (setf (uci-go-param-depth params)
                 (uci-parse-integer (second cursor) "depth"))
           (setf cursor (cddr cursor)))
          ((string= token "nodes")
           (setf (uci-go-param-nodes params)
                 (uci-parse-integer (second cursor) "nodes"))
           (setf cursor (cddr cursor)))
          ((string= token "mate")
           (setf (uci-go-param-mate params)
                 (uci-parse-integer (second cursor) "mate"))
           (setf cursor (cddr cursor)))
          ((string= token "movetime")
           (setf (uci-go-param-movetime params)
                 (uci-parse-integer (second cursor) "movetime"))
           (setf cursor (cddr cursor)))
          ((string= token "infinite")
           (setf (uci-go-param-infinite params) t)
           (setf cursor (rest cursor)))
            (t
             ;; Unknown tokens are ignored per the spec; keep parsing the line.
             (setf cursor (rest cursor))))))
    params))

(defun uci-write-line (engine line)
  "Write LINE to ENGINE's output stream under the engine's output lock."
  (with-lock-held ((uci-engine-output-lock engine))
    (let ((stream (uci-engine-output engine)))
      (format stream "~a~%" line)
      (finish-output stream))))

(defun uci-send-id (engine)
  (uci-write-line engine (format nil "id name ~a" (uci-engine-name engine)))
  (uci-write-line engine (format nil "id author ~a" (uci-engine-author engine)))
  (dolist (option (uci-engine-options engine))
    (uci-write-line engine (uci-option-line option))))

(defun uci-send-bestmove (engine bestmove &optional ponder)
  (let ((bestmove-string (uci-move-string bestmove)))
    (if ponder
        (uci-write-line engine
                        (format nil "bestmove ~a ponder ~a"
                                bestmove-string
                                (uci-move-string ponder)))
        (uci-write-line engine
                        (format nil "bestmove ~a" bestmove-string)))))

(defun uci-info-line (&key depth seldepth time nodes nps pv
                            score-cp score-mate lowerbound upperbound
                            currmove currmovenumber hashfull multipv string)
  "Format one UCI 'info' line; see UCI-SEND-INFO for the field meanings."
  (when (and seldepth (not depth))
    (error "seldepth requires depth in the same info line."))
  (when (and score-cp score-mate)
    (error "Pass either score-cp or score-mate, not both."))
  (when (and lowerbound upperbound)
    (error "Pass either lowerbound or upperbound, not both."))
  (when (and (or lowerbound upperbound) (not (or score-cp score-mate)))
    (error "lowerbound and upperbound require a score."))
  (let ((fields '()))
    (flet ((add (control &rest args)
               (push (apply #'format nil control args) fields)))
      (when depth (add "depth ~d" depth))
      (when seldepth (add "seldepth ~d" seldepth))
      (when multipv (add "multipv ~d" multipv))
      (cond (score-cp
             (add "score cp ~d~@[ ~a~]" score-cp
                  (cond (lowerbound "lowerbound") (upperbound "upperbound"))))
            (score-mate
             (add "score mate ~d~@[ ~a~]" score-mate
                  (cond (lowerbound "lowerbound") (upperbound "upperbound")))))
      (when time (add "time ~d" time))
      (when nodes (add "nodes ~d" nodes))
      (when nps (add "nps ~d" nps))
      (when currmove (add "currmove ~a" (uci-move-string currmove)))
      (when currmovenumber (add "currmovenumber ~d" currmovenumber))
      (when hashfull (add "hashfull ~d" hashfull))
      (when pv (add "pv ~{~a~^ ~}" (mapcar #'uci-move-string pv)))
      (when string (add "string ~a" string)))
    (format nil "info~{ ~a~}" (nreverse fields))))

(defun uci-send-info (engine &rest keys &key depth seldepth time nodes nps pv
                                      score-cp score-mate lowerbound upperbound
                                      currmove currmovenumber hashfull multipv
                                      string)
  "Send one UCI 'info' line through ENGINE's output stream. Call this from a
search function to report progress: DEPTH/SELDEPTH are plies, TIME is
milliseconds, NODES/NPS/HASHFULL are integers, CURRMOVE is a move,
CURRMOVENUMBER counts from 1, PV is a list of moves (objects or UCI strings),
the score is SCORE-CP in centipawns or SCORE-MATE in moves (negative when
being mated) optionally flagged LOWERBOUND/UPPERBOUND, and STRING is verbatim."
  (declare (ignore depth seldepth time nodes nps pv score-cp score-mate
                   lowerbound upperbound currmove currmovenumber hashfull
                   multipv string))
    (uci-write-line engine (apply #'uci-info-line keys)))

(defun uci-stop-requested-p (engine)
  "True after the GUI sends 'stop' or 'quit' while a search runs. A search
function should poll this periodically and return promptly when it holds."
  (with-lock-held ((uci-engine-output-lock engine))
    (uci-engine-stop-flag engine)))

(defun uci-engine-searching-p (engine)
  "True while an asynchronous search worker thread is running."
  (with-lock-held ((uci-engine-output-lock engine))
    (and (uci-engine-search-thread engine)
         (thread-alive-p (uci-engine-search-thread engine)))))

(defun uci-ponder-hit-p (engine)
  "True after the GUI sends 'ponderhit' during a pondering search. The
search should poll this and switch to its normal timed logic, stopping
when its time budget or UCI-STOP-REQUESTED-P says so."
  (with-lock-held ((uci-engine-output-lock engine))
    (uci-engine-ponder-hit-flag engine)))

(defun uci-movetime-budget (position params &key (moves-assumed 30)
                                          (time-fraction 1/2))
  "Return a suggested search budget in milliseconds for the side to move in
POSITION, computed from the clock fields of PARAMS (a UCI-GO-PARAMETERS
struct): the side clock divided by MOVESTOGO or MOVES-ASSUMED, plus the
side increment, capped at TIME-FRACTION of the remaining clock and never
below 1. Returns NIL when the side has no clock in PARAMS, so depth-,
nodes- or infinite-limited searches stay unlimited. A search may use this
for a normal go or after UCI-PONDER-HIT-P switches it to timed; callers
managing time themselves can ignore it."
  (let* ((white-p (eq :white (pos-side-to-move position)))
         (clock (if white-p (uci-go-param-wtime params)
                    (uci-go-param-btime params)))
         (inc (or (if white-p (uci-go-param-winc params)
                    (uci-go-param-binc params))
                  0))
         (moves (max 1 (or (uci-go-param-movestogo params) moves-assumed))))
    (when clock
      (max 1 (min (floor (* clock time-fraction))
                  (+ (floor clock moves) inc))))))

(defun uci-launch-search (engine params)
  "Start ENGINE's search on a worker thread; the worker sends the final info
line and 'bestmove' itself. A 'go' arriving while a live search runs is
refused with an info string (the spec forbids this sequence); when the
running search is already winding down because a new position superseded
it, the launch waits briefly so the new go can start. The stop and
ponder-hit flags are reset first. Position and setoption commands
arriving mid-search (also forbidden by the spec) update the engine for
the next go."
  (labels ((launch ()
             (with-lock-held ((uci-engine-output-lock engine))
               (unless (and (uci-engine-search-thread engine)
                            (thread-alive-p (uci-engine-search-thread engine)))
                 (setf (uci-engine-stop-flag engine) nil)
                 (setf (uci-engine-ponder-hit-flag engine) nil)
                 (setf (uci-engine-search-thread engine)
                       (make-thread
                        (lambda ()
                          (multiple-value-bind (bestmove ponder info)
                              (handler-case (uci-go engine params)
                                (error (condition)
                                  (uci-write-line
                                   engine
                                   (format nil "info string UCI error: ~a" condition))
                                  (values nil nil nil)))
                            (when info
                              (uci-write-line engine (apply #'uci-info-line info)))
                            (uci-send-bestmove engine bestmove ponder))
                          (with-lock-held ((uci-engine-output-lock engine))
                            (setf (uci-engine-search-thread engine) nil)))
                        :name "uci-search"))
                 t))))
    (or (launch)
        (when (uci-stop-requested-p engine)
          ;; The running search was superseded by a new position; give the
          ;; stale worker a moment to finish so this go can start.
          (loop repeat 400
                until (null (uci-engine-searching-p engine))
                do (sleep 0.005))
          (launch))
        (progn
          (uci-write-line engine
                          "info string go ignored: a search is already running")
          nil))))

(defun uci-handle-line (engine line &key (output *standard-output*))
  (when (uci-engine-debug engine)
    ;; Debug mode: report received commands via info string, per the spec.
      (uci-write-line engine (format nil "info string UCI: ~a" line)))
  (setf (uci-engine-output engine) output)
  (let ((tokens (tokens line)))
    (when tokens
      (let ((command (string-downcase (first tokens))))
        (cond
            ((string= command "uci")
             (uci-send-id engine)
             (uci-write-line engine "uciok"))
          ((string= command "isready")
           (uci-ready engine)
             (uci-write-line engine "readyok"))
          ((string= command "ucinewgame")
           (uci-new-game engine))
          ((string= command "setoption")
           (uci-parse-setoption engine tokens))
            ((string= command "position")
             ;; A search can only still be running here after a ponder miss;
             ;; its position is now stale, so ask it to wind down.
             (when (uci-engine-searching-p engine)
               (uci-stop engine))
             (uci-parse-position engine tokens))
            ((string= command "go")
             (let ((params (uci-parse-go engine tokens)))
               (if (uci-engine-synchronous engine)
                   (multiple-value-bind (bestmove ponder info)
                       (uci-go engine params)
                     (when info
                       (uci-write-line engine (apply #'uci-info-line info)))
                     (uci-send-bestmove engine bestmove ponder))
                   (uci-launch-search engine params))))
          ((string= command "stop")
           (uci-stop engine))
          ((string= command "ponderhit")
           (uci-ponderhit engine))
          ((string= command "debug")
           (when (second tokens)
             (setf (uci-engine-debug engine)
                   (string= (string-downcase (second tokens)) "on"))))
          ((string= command "quit")
           (uci-quit engine)
           :quit)
          (t
           nil))))))

(defun uci-run (engine &key (input *standard-input*) (output *standard-output*))
  (loop for line = (read-line input nil nil)
        while line
        do (handler-case
               (when (eq (uci-handle-line engine line :output output) :quit)
                 (return :quit))
             (error (condition)
                 (uci-write-line engine
                                 (format nil "info string UCI error: ~a"
                                         condition))))))
