;;; documents-flash.el --- Labels to jump to links and highlights  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; After flash.nvim: `f' puts a letter on every link and highlight in view;
;; type it to follow the link, or to read the highlight's note.  With
;; documents-highlight.el loaded, `a d' and `a e' pick by label too.
;;
;; With documents-caret.el, `s', with or without the caret, puts the caret
;; on text in view: type what it starts with until its label shows, and type
;; that.  When pinyinlib is installed, after ace-pinyin, a letter also stands
;; for the Chinese characters whose pinyin starts with it.  The search's next
;; match, which `s' was, is then `S'.
;;
;;   (add-to-list 'load-path "/path/to/this/directory")
;;   (with-eval-after-load 'documents (require 'documents-flash))
;;
;; A page is a picture, so no overlay can go on it.  The letters are drawn
;; as the view's marks, a small rectangle for each run of dots.

;;; Code:

(require 'cl-lib)
(require 'documents)

(declare-function documents-view--marks "documents-view" (id marks))
(declare-function documents-query "documents" (query))
(declare-function documents--paint-marks "documents" ())
(declare-function documents--follow "documents" (plist))
(declare-function documents-follow-link "documents-notes" ())
(defvar documents--id)
(defvar documents--page)
(defvar documents--pages)
(defvar documents--top)
(defvar documents--size)
;; documents-caret.el's and, when installed, pinyinlib's, loaded on use.
(declare-function documents-caret-mode "documents-caret" (&optional arg))
(declare-function documents-caret--lines "documents-caret" (page))
(declare-function documents-caret--move "documents-caret" (pos &optional keep-goal))
(declare-function documents-caret--probe "documents-caret" (page word))
(declare-function documents-caret--line-rect "documents-caret" (line))
(declare-function documents-caret--line-words "documents-caret" (line))
(declare-function documents-caret--line-length "documents-caret" (line))
(declare-function documents-caret--word-start "documents-caret" (word))
(declare-function documents-caret--word-text "documents-caret" (word))
(declare-function documents-caret--word-rect "documents-caret" (word))
(declare-function documents-caret--word-boxes "documents-caret" (word))
(declare-function pinyinlib-build-regexp-string "pinyinlib" (str &rest options))
(defvar documents-caret-mode)
(defvar documents-caret--pos)
;; documents-highlight.el's, when it is loaded.
(declare-function documents-highlight--cached "documents-highlight" ())
(declare-function documents-highlight--targets "documents-highlight" ())

(defcustom documents-flash-letters "asdfghjklqwertyuiopzxcvbnm"
  "The letters of labels, the easiest to type first.  Only a to z."
  :type 'string :group 'documents)

(defcustom documents-flash-dot 2
  "The size of a dot of a label's letters, in logical pixels."
  :type 'number :group 'documents)

(defface documents-flash-label '((t :background "#d70000" :foreground "#ffffff"))
  "A label: its box and its letters." :group 'documents)
(defface documents-flash-target '((t :background "#3b9cff"))
  "What a label stands for: its background tints the page." :group 'documents)

(defvar-local documents-flash--scale nil "The view's logical pixels per point, once told.")
(defvar-local documents-flash--marks nil "The labels and tints to draw while choosing.")

;;;; Letters, 5 dots by 7

(defconst documents-flash--font
  ["..... ..... .###. ....# .###. ####. .####"  ; a
   "#.... #.... ####. #...# #...# #...# ####."  ; b
   "..... ..... .###. #.... #.... #...# .###."  ; c
   "....# ....# .#### #...# #...# #...# .####"  ; d
   "..... ..... .###. #...# ##### #.... .###."  ; e
   "..##. .#..# .#... ###.. .#... .#... .#..."  ; f
   "..... .#### #...# #...# .#### ....# .###."  ; g
   "#.... #.... #.##. ##..# #...# #...# #...#"  ; h
   "..#.. ..... .##.. ..#.. ..#.. ..#.. .###."  ; i
   "...#. ..... ..##. ...#. ...#. #..#. .##.."  ; j
   "#.... #.... #..#. #.#.. ##... #.#.. #..#."  ; k
   ".##.. ..#.. ..#.. ..#.. ..#.. ..#.. .###."  ; l
   "..... ..... ##.#. #.#.# #.#.# #.#.# #.#.#"  ; m
   "..... ..... #.##. ##..# #...# #...# #...#"  ; n
   "..... ..... .###. #...# #...# #...# .###."  ; o
   "..... ####. #...# #...# ####. #.... #...."  ; p
   "..... .#### #...# #...# .#### ....# ....#"  ; q
   "..... ..... #.##. ##..# #.... #.... #...."  ; r
   "..... ..... .###. #.... .###. ....# ####."  ; s
   ".#... .#... ###.. .#... .#... .#..# ..##."  ; t
   "..... ..... #...# #...# #...# #..## .##.#"  ; u
   "..... ..... #...# #...# #...# .#.#. ..#.."  ; v
   "..... ..... #...# #...# #.#.# #.#.# .#.#."  ; w
   "..... ..... #...# .#.#. ..#.. .#.#. #...#"  ; x
   "..... #...# #...# #...# .#### ....# .###."  ; y
   "..... ..... ##### ...#. ..#.. .#... #####"] ; z
  "The letters a to z, each seven rows of five dots.")

(defun documents-flash--color (face attribute alpha)
  "FACE's colour ATTRIBUTE as (R G B ALPHA)."
  (append (or (color-name-to-rgb (or (face-attribute face attribute nil t) "red")) '(0.84 0.0 0.0))
          (list alpha)))

(defun documents-flash--label-size (label)
  "LABEL's box, (WIDTH . HEIGHT) in dots, with a dot of margin."
  (cons (1+ (* 6 (length label))) 9))

(defun documents-flash--draw (page x y label unit)
  "The marks of LABEL's box on PAGE with its top left at X, Y, dots UNIT points."
  (pcase-let ((`(,width . ,height) (documents-flash--label-size label))
              (back (documents-flash--color 'documents-flash-label :background 1.0))
              (front (documents-flash--color 'documents-flash-label :foreground 1.0))
              (marks nil))
    (push (list page (list x y (+ x (* width unit)) (+ y (* height unit))) back) marks)
    (cl-loop
     for letter across label for n from 0
     do (cl-loop
         for row in (split-string (aref documents-flash--font (- letter ?a)))
         for r from 0
         do (let ((from 0))
              ;; One rectangle for each run of dots.
              (while (string-match "#+" row from)
                (let ((left (+ x (* unit (+ 1 (* 6 n) (match-beginning 0)))))
                      (right (+ x (* unit (+ 1 (* 6 n) (match-end 0)))))
                      (top (+ y (* unit (1+ r)))))
                  (push (list page (list left top right (+ top unit)) front) marks))
                (setq from (match-end 0))))))
    (nreverse marks)))

;;;; What is in view

(defun documents-flash--page-height (page)
  "PAGE's height in points.
A document built in memory keeps the answer until its page changes."
  (let ((key (list 'height page)))
    (or (and documents--built documents--query-cache (gethash key documents--query-cache))
        (let* ((file (make-temp-file "documents-flash-" nil ".png"))
               (height (unwind-protect
                           ;; The smallest picture there is says how large the page is.
                           (nth 3 (plist-get (documents-query (list 'picture page 1 file)) :area))
                         (delete-file file))))
          (when (and documents--built height)
            (unless documents--query-cache
              (setq documents--query-cache (make-hash-table :test #'equal)))
            (puthash key height documents--query-cache))
          height))))

(defun documents-flash--spans ()
  "The parts of pages in view, each (PAGE TOP BOTTOM) in points."
  (let* ((scale (or documents-flash--scale (user-error "Scroll once first: the view's size is not known yet")))
         (height (/ (cdr documents--size) (float scale)))
         (gap (/ 12.0 scale))
         (page documents--page)
         (spans nil)
         (top documents--top)
         (left height))
    ;; At a page's top, the window may start in the page before.
    (when (and (= top 0) (> page 1))
      (let ((end (documents-flash--page-height (1- page))))
        (push (list (1- page) (- end (/ height 3)) end) spans)))
    (while (and (> left 0) (<= page documents--pages))
      (push (list page top (+ top left)) spans)
      (setq left (- left (- (documents-flash--page-height page) top) gap)
            top 0
            page (1+ page)))
    (nreverse spans)))

(defun documents-flash--visible (page rect spans)
  "Whether RECT on PAGE starts within one of SPANS."
  (cl-some (lambda (span)
             (and (= page (nth 0 span))
                  (>= (nth 3 rect) (nth 1 span))
                  (<= (nth 1 rect) (nth 2 span))))
           spans))

(defun documents-flash--links (spans)
  "The links in view, each (:page :rects :link)."
  (cl-loop for (page) in (cl-remove-duplicates spans :key #'car)
           append (cl-loop for (rect . link) in (documents-query (list 'links page))
                           when (documents-flash--visible page rect spans)
                           collect (list :page page :rects (list rect) :link link))))

(defun documents-flash--highlights (spans)
  "The highlights in view, as documents-highlight.el lists them."
  (when (fboundp 'documents-highlight--cached)
    (cl-remove-if-not (lambda (one)
                        (documents-flash--visible (plist-get one :page) (car (plist-get one :rects)) spans))
                      (documents-highlight--cached))))

;;;; Choosing

(defun documents-flash--labels (count)
  "COUNT labels, all of one length, so that none begins another."
  (let ((labels (mapcar #'string documents-flash-letters)))
    (while (< (length labels) count)
      (setq labels (cl-loop for first in labels
                            append (cl-loop for letter across documents-flash-letters
                                            collect (concat first (string letter))))))
    (cl-subseq labels 0 count)))

(defun documents-flash--place (targets)
  "TARGETS in reading order, each paired with its label: (LABEL . TARGET)."
  (cl-mapcar #'cons (documents-flash--labels (length targets))
             (sort (copy-sequence targets)
                   (lambda (a b)
                     (let ((p (plist-get a :page)) (q (plist-get b :page))
                           (r (car (plist-get a :rects))) (s (car (plist-get b :rects))))
                       (cond ((/= p q) (< p q))
                             ((/= (nth 1 r) (nth 1 s)) (< (nth 1 r) (nth 1 s)))
                             (t (< (nth 0 r) (nth 0 s)))))))))

(defun documents-flash--build (choices typed)
  "The marks for CHOICES whose label starts with TYPED."
  (let ((unit (/ documents-flash-dot (float documents-flash--scale)))
        (tint (documents-flash--color 'documents-flash-target :background 0.3))
        (tints nil) (boxes nil) (labels nil))
    (pcase-dolist (`(,label . ,target) choices)
      (cond
       ((null label)
        (dolist (rect (plist-get target :rects))
          (push (list (plist-get target :page) rect tint) tints)))
       ((string-prefix-p typed label)
        (let* ((page (plist-get target :page))
               (rects (plist-get target :rects))
               (size (documents-flash--label-size label))
               (width (* unit (car size)))
               (height (* unit (cdr size)))
               (x (max 0.0 (- (nth 0 (car rects)) (* 0.7 width))))
               (y (max 0.0 (- (nth 1 (car rects)) (* 0.5 height)))))
          ;; Beside any label already there.
          (let (other)
            (while (setq other (cl-find-if (lambda (box)
                                             (and (= page (nth 0 box))
                                                  (< x (nth 3 box)) (< (nth 1 box) (+ x width))
                                                  (< y (nth 4 box)) (< (nth 2 box) (+ y height))))
                                           boxes))
              (setq x (+ (nth 3 other) unit))))
          (push (list page x y (+ x width) (+ y height)) boxes)
          ;; A highlight shows itself already.
          (when (or (plist-get target :link) (plist-get target :pos))
            (dolist (rect rects)
              (push (list page rect tint) tints)))
          (push (documents-flash--draw page x y label unit) labels)))))
    (apply #'append (nreverse tints) (nreverse labels))))

(defun documents-flash--read (prompt targets)
  "One of TARGETS, by the label typed after PROMPT; nil if cancelled."
  (let ((choices (documents-flash--place targets))
        (typed "")
        (chosen nil)
        (done nil))
    (unwind-protect
        (while (not done)
          (setq documents-flash--marks (documents-flash--build choices typed))
          (documents--paint-marks)
          (let* ((char (read-char-exclusive (concat prompt typed)))
                 (next (concat typed (string (downcase char)))))
            (cond
             ((memq char '(?\e ?\C-g))
              (setq done t))
             ((memq char '(?\d ?\C-h))
              (if (string-empty-p typed)
                  (setq done t)
                (setq typed (substring typed 0 -1))))
             ((assoc next choices)
              (setq chosen (cdr (assoc next choices))
                    done t))
             ((cl-some (lambda (choice) (string-prefix-p next (car choice))) choices)
              (setq typed next)))))
      (setq documents-flash--marks nil)
      (documents--paint-marks))
    chosen))

;;;###autoload
(defun documents-flash ()
  "Label the links and highlights in view; follow or read the one typed."
  (interactive nil documents-mode)
  (let* ((spans (documents-flash--spans))
         (targets (append (documents-flash--links spans) (documents-flash--highlights spans))))
    (unless targets (user-error "No link or highlight in view"))
    (when-let* ((one (documents-flash--read "Jump: " targets)))
      (if (plist-get one :link)
          (documents--follow (plist-get one :link))
        (message "Highlight: %s" (plist-get one :contents))))))

(defun documents-flash--highlight (prompt)
  "In place of `documents-highlight--one': the highlight meant, read with PROMPT."
  (let ((there (documents-highlight--targets)))
    (if (and there (null (cdr there)))
        (car there)
      (or (documents-flash--read
           prompt (or there
                      (documents-flash--highlights (documents-flash--spans))
                      (user-error "No highlight in view")))
          (user-error "Cancelled")))))

;;;; Jumping the caret to text

(defun documents-flash--text (line)
  "LINE's text: its words joined by one space."
  (mapconcat #'documents-caret--word-text (documents-caret--line-words line) " "))

(defun documents-flash--view-lines (spans)
  "The lines in view, each (PAGE NUMBER LINE TEXT)."
  (cl-loop for page in (delete-dups (mapcar #'car spans))
           append (cl-loop for line across (documents-caret--lines page)
                           for number from 0
                           when (documents-flash--visible page (documents-caret--line-rect line) spans)
                           collect (list page number line (documents-flash--text line)))))

(defvar documents-flash--regexps (make-hash-table :test #'equal)
  "The regexp of each pattern built so far.")

(defun documents-flash--regexp (pattern)
  "The regexp for PATTERN: itself, and with pinyinlib each letter may
also be a pinyin initial."
  (or (gethash pattern documents-flash--regexps)
      (puthash pattern
               (if (require 'pinyinlib nil t)
                   (pinyinlib-build-regexp-string pattern)
                 (regexp-quote pattern))
               documents-flash--regexps)))

(defun documents-flash--matches (pattern lines)
  "Where PATTERN is found in LINES, each (LINE-ENTRY START END)."
  (let ((regexp (documents-flash--regexp pattern))
        ;; A capital typed asks for a capital.
        (case-fold-search (string= pattern (downcase pattern))))
    (cl-loop for entry in lines
             append (let ((text (nth 3 entry)) (from 0) (found nil))
                      (while (string-match regexp text from)
                        (push (list entry (match-beginning 0) (match-end 0)) found)
                        (setq from (match-end 0)))
                      (nreverse found)))))

(defun documents-flash--next-chars (pattern lines)
  "The distinct characters that follow an occurrence of PATTERN in LINES.
Occurrences may overlap."
  (let ((regexp (documents-flash--regexp pattern))
        (case-fold-search (string= pattern (downcase pattern)))
        (seen (make-hash-table)))
    (dolist (entry lines)
      (let ((text (nth 3 entry)) (from 0))
        (while (and (< from (length text)) (string-match regexp text from))
          (let ((end (match-end 0)))
            (when (< end (length text)) (puthash (aref text end) t seen))
            (setq from (1+ (match-beginning 0)))))))
    (let (keys) (maphash (lambda (k _) (push k keys)) seen) keys)))

(defun documents-flash--free-letters (pattern lines)
  "The letters that cannot go on from PATTERN in LINES, so may be labels.
The characters that follow PATTERN are found once; each letter is then
only tried against those, not against the whole of LINES."
  (let ((next (documents-flash--next-chars pattern lines))
        (case-fold-search (string= pattern (downcase pattern))))
    (cl-remove-if (lambda (letter)
                    (let ((regexp (documents-flash--regexp (string letter))))
                      (cl-some (lambda (c) (string-match-p regexp (string c))) next)))
                  (string-to-list documents-flash-letters))))

(defun documents-flash--width (char)
  "About how wide CHAR is, beside a Latin letter."
  (if (> (char-width char) 1) 2.0 1.0))

(defun documents-flash--x (word offset)
  "About where the character OFFSET into WORD starts, without asking."
  (let ((text (documents-caret--word-text word))
        (before 0.0) (all 0.0))
    (dotimes (i (length text))
      (let ((width (documents-flash--width (aref text i))))
        (setq all (+ all width))
        (when (< i offset) (setq before (+ before width)))))
    (pcase-let ((`(,left ,_ ,right ,_) (documents-caret--word-rect word)))
      (+ left (* (- right left) (/ before all))))))

(defun documents-flash--box (page line start end exact)
  "The box of the characters START to END of LINE on PAGE.
With EXACT ask the engine for the characters' boxes, else estimate from
the word's, unless they are known already."
  (cl-flet ((edge (index right)
              (let ((word (cl-find-if (lambda (w) (<= (documents-caret--word-start w) index))
                                      (documents-caret--line-words line) :from-end t)))
                (let* ((offset (- index (documents-caret--word-start word)))
                       (length (length (documents-caret--word-text word)))
                       (boxes (or (documents-caret--word-boxes word)
                                  (and exact (documents-caret--probe page word)))))
                  (cond ((>= offset length) (nth 2 (documents-caret--word-rect word)))
                        (boxes (nth (if right 2 0) (aref boxes offset)))
                        (t (documents-flash--x word (if right (1+ offset) offset))))))))
    (pcase-let ((`(,_ ,top ,_ ,bottom) (documents-caret--line-rect line)))
      (list (edge start nil) top (edge (1- end) t) bottom))))

(defcustom documents-flash-max-targets 40
  "How many matches of a jump are marked at most: the nearest to the caret.
Only as many as there are letters can be labelled, and every one marked costs
a box to work out; type another letter to narrow the rest down."
  :type 'integer
  :group 'documents)

(defun documents-flash--targets (matches)
  "MATCHES as targets to label, the nearest to the caret first."
  (let* ((exact (<= (length matches) 12))
         (nearest
          (if (not (and documents-caret-mode documents-caret--pos))
              matches
            (pcase-let ((`(,page ,number ,index) documents-caret--pos))
              (cl-flet ((away (match)
                          (pcase-let ((`((,p ,n ,_ ,_) ,i ,_) match))
                            (+ (* 1000000 (abs (- p page))) (* 1000 (abs (- n number))) (abs (- i index))))))
                (sort (copy-sequence matches) (lambda (a b) (< (away a) (away b)))))))))
    (cl-loop for ((page number line _) start end) in nearest
             repeat documents-flash-max-targets
             collect (list :page page :pos (list page number start)
                           :rects (list (documents-flash--box page line start end exact))))))

(defun documents-flash--pair (targets letters)
  "TARGETS each with one of LETTERS while they last: (LABEL . TARGET)."
  (cl-loop for target in targets
           collect (cons (and letters (string (pop letters))) target)))

;;;###autoload
(defun documents-flash-jump ()
  "Put the caret on text in view, found by what it starts with.
Letters stand for themselves and, with pinyinlib installed, for pinyin
initials.  Type until the target has a label, then the label; RET takes
the nearest.  While visual,
the selection goes with the caret."
  (interactive nil documents-mode)
  (require 'documents-caret)
  (let ((lines (documents-flash--view-lines (documents-flash--spans)))
        (pattern "") (choices nil) (chosen nil) (done nil))
    (unless lines (user-error "No text in view"))
    (unwind-protect
        (while (not done)
          (let ((char (read-char-exclusive (concat "Jump to text: " pattern))))
            (cond
             ((memq char '(?\e ?\C-g)) (setq done t))
             ((eq char ?\r) (setq chosen (cdar choices) done t))
             ((memq char '(?\d ?\C-h))
              (if (string-empty-p pattern)
                  (setq done t)
                (setq pattern (substring pattern 0 -1))))
             ((setq chosen (cdr (assoc (string char) choices))) (setq done t))
             (t (setq pattern (concat pattern (string char))))))
          (unless done
            (let ((matches (and (not (string-empty-p pattern))
                                (documents-flash--matches pattern lines))))
              (if (and (not matches) (not (string-empty-p pattern)))
                  (progn (message "Nothing starts with %s" pattern) (setq done t))
                (setq choices (and matches
                                   (documents-flash--pair
                                    (documents-flash--targets matches)
                                    (documents-flash--free-letters pattern lines))))
                (setq documents-flash--marks (documents-flash--build choices ""))
                (documents--paint-marks)))))
      (setq documents-flash--marks nil)
      (documents--paint-marks))
    (when chosen
      ;; What was labelled is in view: do not scroll to it.
      (cl-letf (((symbol-function 'documents-caret--reveal) #'ignore))
        (unless documents-caret-mode (documents-caret-mode 1))
        (documents-caret--move (plist-get chosen :pos))))))

;;;; Joining documents.el

(defun documents-flash--moved (plist)
  "Keep the scale PLIST says the view has."
  (setq documents-flash--scale (plist-get plist :scale)))

(defun documents-flash--paint (paint)
  "Call PAINT, `documents--paint-marks', drawing the labels over all else."
  (if (not documents-flash--marks)
      (funcall paint)
    (let ((labels documents-flash--marks)
          (send (symbol-function 'documents-view--marks)))
      (cl-letf (((symbol-function 'documents-view--marks)
                 (lambda (id marks) (funcall send id (append marks labels)))))
        (funcall paint)))))

(defun documents-flash-unload-function ()
  "Give documents.el back its own behaviour."
  (advice-remove 'documents--paint-marks #'documents-flash--paint)
  (advice-remove 'documents--moved #'documents-flash--moved)
  (advice-remove 'documents-highlight--one #'documents-flash--highlight)
  (keymap-set documents-mode-map "f" #'documents-follow-link)
  (keymap-set documents-mode-map "s" #'documents-search-again)
  (keymap-unset documents-mode-map "S" t)
  (when (boundp 'documents-caret-mode-map)
    (keymap-unset documents-caret-mode-map "s" t))
  nil)

;; Outermost, so the labels are drawn last.
(advice-add 'documents--paint-marks :around #'documents-flash--paint '((depth . -100)))
(advice-add 'documents--moved :before #'documents-flash--moved)
(with-eval-after-load 'documents-highlight
  (advice-add 'documents-highlight--one :override #'documents-flash--highlight))
(keymap-set documents-mode-map "f" #'documents-flash)
(keymap-set documents-mode-map "s" #'documents-flash-jump)
(keymap-set documents-mode-map "S" #'documents-search-again)
(defvar documents-caret-mode-map)
(with-eval-after-load 'documents-caret
  (keymap-set documents-caret-mode-map "s" #'documents-flash-jump))

(provide 'documents-flash)
;;; documents-flash.el ends here
