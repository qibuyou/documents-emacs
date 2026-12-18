;;; documents-caret.el --- A keyboard caret in the page text  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `documents-caret-mode', after vellumory-caret.el (Copyright (C) 2026
;; Wolfhard Prell, GPL-3.0-or-later): a caret in the text of the page in
;; view, moved with the keyboard, to select and copy from.  It works beside
;; Romacs's documents.el without changing the file:
;;
;;   (add-to-list 'load-path "/path/to/this/directory")
;;   (with-eval-after-load 'documents (require 'documents-caret))
;;
;; Then in a document: c puts the caret in the page; h j k l, w b e,
;; 0 $, { } move it.  The caret is a bar between two characters.  v starts
;; visual: the caret changes colour, and what lies between where it was and
;; where it is gets selected; e stops after a word's end.  V selects lines, o swaps the ends, y
;; or M-w copies and ends visual.  Esc or C-g ends visual, then leaves the
;; caret; q leaves it at once.  A selection is the document's own, so
;; `documents-add-note' keeps a note on it (on its first page).
;;
;; The engine tells Lisp where words are, not characters.  A character's
;; box is found by asking for the selection at one point, once for each
;; character of a word the caret comes to, and is kept.

;;; Code:

(require 'cl-lib)
(require 'documents)

(declare-function documents-view--goto "documents-view" (id page y center))
(declare-function documents-view--marks "documents-view" (id marks))
(declare-function documents-query "documents" (query))
(declare-function documents--paint-marks "documents" ())
(defvar documents--id)
(defvar documents--page)
(defvar documents--pages)
(defvar documents--top)
(defvar documents--size)
(defvar documents--selection)
(defvar documents-caret-mode)

(defface documents-caret '((t :background "#ff5f00"))
  "The caret in the page text." :group 'documents)
(defface documents-caret-visual '((t :background "#00c853"))
  "The caret while visual, selecting from where `v' was typed." :group 'documents)
(defface documents-caret-selection '((t :background "#5f87ff"))
  "The text selected with the caret: its background tints the page." :group 'documents)

(cl-defstruct (documents-caret--line (:constructor documents-caret--make-line))
  rect words length)

(cl-defstruct (documents-caret--word (:constructor documents-caret--make-word))
  start text rect boxes)

(defvar-local documents-caret--cache nil "Table of page to its vector of lines.")
(defvar-local documents-caret--pos nil "The caret: (PAGE LINE INDEX); INDEX may be the line's length.")
(defvar-local documents-caret--anchor nil "The other end of the selection, or nil.")
(defvar-local documents-caret--unit 'chars "Selection by `chars' or whole `lines'.")
(defvar-local documents-caret--goal nil "The x in points that vertical moves keep.")
(defvar-local documents-caret--areas nil "The selection's boxes, each (PAGE RECT).")
(defvar-local documents-caret--text nil "The selection's text, or nil.")
(defvar-local documents-caret--quotes nil "The selection's text on each page: (PAGE . TEXT).")
(defvar-local documents-caret--scale nil "The view's logical pixels per point, once told.")

;;;; The page's text

(defun documents-caret--beside-p (a b)
  "Whether the boxes A and B are level with each other and apart, as columns."
  (pcase-let ((`(,a0 ,a1 ,a2 ,a3) a) (`(,b0 ,b1 ,b2 ,b3) b))
    (and (or (<= a2 b0) (<= b2 a0))
         (> (- (min a3 b3) (max a1 b1)) (* 0.5 (min (- a3 a1) (- b3 b1)))))))

(defun documents-caret--as-seen (lines)
  "LINES, which come as the file draws them, as they are read on the page.
A file may draw its footer first.  Lines that go on downwards, one under
another, stay together, so a column is read through; those runs are put in
order from the top, and from the left where they stand side by side."
  (let ((runs nil) (previous nil))
    ;; Each run is (BOX . LINES), the lines latest first.
    (dolist (line lines)
      (pcase-let* ((`(,x0 ,y0 ,x1 ,y1) (documents-caret--line-rect line))
                   (height (- y1 y0))
                   (box (car (car runs))))
        (if (and previous
                 (>= y0 (- (nth 1 previous) (* 0.5 height)))
                 (<= (- y0 (nth 3 previous)) (* 3 height))
                 (< x0 (nth 2 box)) (< (nth 0 box) x1))
            (progn
              (setcar (car runs) (list (min x0 (nth 0 box)) (min y0 (nth 1 box))
                                       (max x1 (nth 2 box)) (max y1 (nth 3 box))))
              (push line (cdr (car runs))))
          (push (list (list x0 y0 x1 y1) line) runs))
        (setq previous (list x0 y0 x1 y1))))
    (cl-loop for (_ . run) in (sort (nreverse runs)
                                    (lambda (a b)
                                      (let ((p (car a)) (q (car b)))
                                        (if (documents-caret--beside-p p q)
                                            (< (nth 0 p) (nth 0 q))
                                          (< (nth 1 p) (nth 1 q))))))
             append (reverse run))))

(defun documents-caret--read (page)
  "PAGE's lines, a vector, from the engine's words and lines."
  (let* ((answer (documents-query (list 'words page)))
         (words (plist-get answer :words)))
    (vconcat
     (documents-caret--as-seen
      (cl-loop
       for (text rect) in (plist-get answer :lines)
       collect
      ;; A line is its words in order, joined by one space.
      (let ((joined nil) (start 0) (mine nil))
        (while (and words (not (equal joined text)))
          (pcase-let ((`(,word ,box) (pop words)))
            (push (documents-caret--make-word :start start :text word :rect box) mine)
            (setq joined (if joined (concat joined " " word) word)
                  start (1+ (length joined)))))
        (documents-caret--make-line :rect rect :words (nreverse mine) :length (length text))))))))

(defun documents-caret--lines (page)
  "PAGE's lines, read once."
  (unless documents-caret--cache
    (setq documents-caret--cache (make-hash-table)))
  (or (gethash page documents-caret--cache)
      (puthash page (documents-caret--read page) documents-caret--cache)))

(defun documents-caret--probe (page word)
  "The box of each character of WORD on PAGE, a vector.
Each is (X0 Y0 X1 Y1).  A character the engine does not tell apart, as
in a ligature, gets an even share of what is left of the word."
  (pcase-let* ((`(,left ,top ,right ,bottom) (documents-caret--word-rect word))
               (text (documents-caret--word-text word))
               (n (length text))
               (y (/ (+ top bottom) 2.0))
               (boxes (make-vector n nil))
               (x (+ left 0.05)))
    (dotimes (i n)
      (let ((tries 0) (found nil))
        (while (and (not found) (< tries 4) (< x right))
          (let* ((answer (documents-query (list 'select page x y x y)))
                 (box (car (plist-get answer :rects))))
            (if (and box
                     (equal (plist-get answer :text) (substring text i (1+ i)))
                     ;; Not the one before again, as in "ll".
                     (or (= i 0) (> (nth 0 box) (+ (nth 0 (aref boxes (1- i))) 0.01))))
                (setq found box)
              (setq x (+ x (max 0.1 (/ (- right left) n 4.0)))
                    tries (1+ tries)))))
        (unless found
          (let* ((from (if (= i 0) left (nth 2 (aref boxes (1- i)))))
                 (share (/ (max 0.0 (- right from)) (- n i))))
            (setq found (list from top (+ from share) bottom))))
        (aset boxes i found)
        (setq x (+ (nth 2 found) 0.05))))
    boxes))

(defun documents-caret--boxes (page word)
  "WORD's character boxes on PAGE, found once."
  (or (documents-caret--word-boxes word)
      (setf (documents-caret--word-boxes word) (documents-caret--probe page word))))

(defun documents-caret--line (pos)
  "The line POS is on."
  (aref (documents-caret--lines (nth 0 pos)) (nth 1 pos)))

(defun documents-caret--word-at (line index)
  "The word of LINE holding INDEX, or nil between words and at its end."
  (cl-find-if (lambda (word)
                (let ((start (documents-caret--word-start word)))
                  (and (>= index start) (< index (+ start (length (documents-caret--word-text word)))))))
              (documents-caret--line-words line)))

(defun documents-caret--char (pos)
  "The character at POS as a string; a line's end reads as a newline."
  (let* ((line (documents-caret--line pos)) (i (nth 2 pos))
         (word (documents-caret--word-at line i)))
    (cond (word (let ((at (- i (documents-caret--word-start word))))
                  (substring (documents-caret--word-text word) at (1+ at))))
          ((< i (documents-caret--line-length line)) " ")
          (t "\n"))))

(defun documents-caret--box (pos)
  "The box of the character at POS; at a line's end, a thin one after it."
  (let* ((line (documents-caret--line pos)) (page (nth 0 pos)) (i (nth 2 pos))
         (word (documents-caret--word-at line i)))
    (pcase-let ((`(,_ ,top ,right ,bottom) (documents-caret--line-rect line)))
      (cond
       (word (aref (documents-caret--boxes page word) (- i (documents-caret--word-start word))))
       ((< i (documents-caret--line-length line))
        ;; The space before the word that starts at I + 1.
        (let* ((words (documents-caret--line-words line))
               (next (cl-find (1+ i) words :key #'documents-caret--word-start))
               (previous (cl-find-if (lambda (w) (< (documents-caret--word-start w) i)) words :from-end t))
               (from (if previous (nth 2 (documents-caret--word-rect previous)) (nth 0 (documents-caret--line-rect line))))
               (to (if next (nth 0 (documents-caret--word-rect next)) from)))
          (list from top (max from to) bottom)))
       (t (list right top right bottom))))))

;;;; Positions

(defun documents-caret--before-p (a b)
  "Whether position A comes before B in reading order."
  (or (< (nth 0 a) (nth 0 b))
      (and (= (nth 0 a) (nth 0 b))
           (or (< (nth 1 a) (nth 1 b))
               (and (= (nth 1 a) (nth 1 b)) (< (nth 2 a) (nth 2 b)))))))

(defun documents-caret--next-line (pos)
  "The start of the line after POS's, crossing pages; nil at the end."
  (pcase-let ((`(,page ,line ,_) pos))
    (if (< (1+ line) (length (documents-caret--lines page)))
        (list page (1+ line) 0)
      (cl-loop for next from (1+ page) to documents--pages
               when (> (length (documents-caret--lines next)) 0) return (list next 0 0)))))

(defun documents-caret--previous-line (pos)
  "The start of the line before POS's, crossing pages; nil at the start."
  (pcase-let ((`(,page ,line ,_) pos))
    (if (> line 0)
        (list page (1- line) 0)
      (cl-loop for previous downfrom (1- page) to 1
               for lines = (documents-caret--lines previous)
               when (> (length lines) 0) return (list previous (1- (length lines)) 0)))))

(defun documents-caret--line-start (pos)
  "The start of POS's line."
  (list (nth 0 pos) (nth 1 pos) 0))

(defun documents-caret--line-end (pos)
  "The end of POS's line."
  (list (nth 0 pos) (nth 1 pos) (documents-caret--line-length (documents-caret--line pos))))

(defun documents-caret--forward (pos)
  "The position after POS, or nil at the end of the document."
  (if (< (nth 2 pos) (documents-caret--line-length (documents-caret--line pos)))
      (list (nth 0 pos) (nth 1 pos) (1+ (nth 2 pos)))
    (documents-caret--next-line pos)))

(defun documents-caret--backward (pos)
  "The position before POS, or nil at the start of the document."
  (if (> (nth 2 pos) 0)
      (list (nth 0 pos) (nth 1 pos) (1- (nth 2 pos)))
    (when-let* ((previous (documents-caret--previous-line pos)))
      (documents-caret--line-end previous))))

(defun documents-caret--x (pos)
  "The x where POS's character starts."
  (nth 0 (documents-caret--box pos)))

(defun documents-caret--at-column (pos x)
  "The position on POS's line nearest to the column X.
Only the word under X has its characters looked for."
  (let* ((line (documents-caret--line pos))
         (words (documents-caret--line-words line))
         (word (cl-find-if (lambda (w) (<= x (nth 2 (documents-caret--word-rect w)))) words))
         (index (cond ((null word) (documents-caret--line-length line))
                      ((< x (nth 0 (documents-caret--word-rect word))) (documents-caret--word-start word))
                      (t (let ((boxes (documents-caret--boxes (nth 0 pos) word))
                               (best 0))
                           (dotimes (i (length boxes))
                             (when (< (abs (- x (nth 0 (aref boxes i))))
                                      (abs (- x (nth 0 (aref boxes best)))))
                               (setq best i)))
                           (+ (documents-caret--word-start word) best))))))
    (list (nth 0 pos) (nth 1 pos) index)))

(defun documents-caret--class (pos)
  "The class of the character at POS: `space', `word' or `punct'."
  (let ((char (documents-caret--char pos)))
    (cond ((string-match-p "\\`[[:space:]]+\\'" char) 'space)
          ((string-match-p "\\`[[:alnum:]_]+\\'" char) 'word)
          (t 'punct))))

(defun documents-caret--forward-word (pos)
  "The start of the next word after POS."
  (let ((class (documents-caret--class pos)) (last pos))
    (unless (eq class 'space)
      (while (and pos (eq (documents-caret--class pos) class))
        (setq last pos pos (documents-caret--forward pos))))
    (while (and pos (eq (documents-caret--class pos) 'space))
      (setq last pos pos (documents-caret--forward pos)))
    (or pos last)))

(defun documents-caret--backward-word (pos)
  "The start of this word, or of the one before POS."
  (let ((at (documents-caret--backward pos)))
    (while (and at (eq (documents-caret--class at) 'space))
      (setq at (documents-caret--backward at)))
    (if (null at)
        (documents-caret--line-start pos)
      (let ((class (documents-caret--class at)) before)
        (while (and (setq before (documents-caret--backward at))
                    (eq (documents-caret--class before) class))
          (setq at before))
        at))))

(defun documents-caret--end-of-word (pos)
  "The place just after the end of this word, or of the next one."
  (let ((at pos) next)
    (while (and (eq (documents-caret--class at) 'space)
                (setq next (documents-caret--forward at)))
      (setq at next))
    (let ((class (documents-caret--class at)))
      (while (and (setq next (documents-caret--forward at))
                  (eq (documents-caret--class next) class))
        (setq at next))
      (if (< (nth 2 at) (documents-caret--line-length (documents-caret--line at)))
          (list (nth 0 at) (nth 1 at) (1+ (nth 2 at)))
        at))))

(defun documents-caret--gap-p (above below)
  "Whether a blank space parts the line at ABOVE from the one at BELOW.
So does a jump back up, to the next column."
  (let* ((a (documents-caret--line-rect (documents-caret--line above)))
         (b (documents-caret--line-rect (documents-caret--line below)))
         (height (- (nth 3 a) (nth 1 a))))
    (or (/= (nth 0 above) (nth 0 below))
        (> (- (nth 1 b) (nth 3 a)) (* 0.8 height))
        (< (nth 3 b) (nth 1 a)))))

(defun documents-caret--next-block (pos)
  "The start of the next block of lines after POS's."
  (let ((at pos) next)
    (while (and (setq next (documents-caret--next-line at))
                (not (documents-caret--gap-p at next)))
      (setq at next))
    (or next (documents-caret--line-end at))))

(defun documents-caret--previous-block (pos)
  "The start of POS's block, or of the block before when already there."
  (cl-flet ((start (at)
              (let (before)
                (while (and (setq before (documents-caret--previous-line at))
                            (not (documents-caret--gap-p before at)))
                  (setq at before))
                (documents-caret--line-start at))))
    (let ((first (start pos)))
      (if-let* (((equal first pos)) (before (documents-caret--previous-line pos)))
          (start before)
        first))))

;;;; Selection and display

(defun documents-caret--range ()
  "The selected characters' (FIRST LAST) positions, both included, or nil.
By characters, those between the caret's bar and where visual started."
  (when (and documents-caret--anchor documents-caret--pos)
    (let* ((a documents-caret--anchor) (b documents-caret--pos)
           (first (if (documents-caret--before-p b a) b a))
           (last (if (eq first a) b a)))
      (if (eq documents-caret--unit 'lines)
          (let ((end (documents-caret--line-end last)))
            (list (documents-caret--line-start first)
                  (if (> (nth 2 end) 0) (list (nth 0 end) (nth 1 end) (1- (nth 2 end))) end)))
        (unless (equal first last)
          ;; From a line's end, the first character is on the next line;
          ;; before a line's start, the last one is on the line above.
          (when (>= (nth 2 first) (documents-caret--line-length (documents-caret--line first)))
            (setq first (documents-caret--next-line first)))
          (setq last (documents-caret--backward last))
          (let ((length (documents-caret--line-length (documents-caret--line last))))
            (when (>= (nth 2 last) length)
              (setq last (list (nth 0 last) (nth 1 last) (1- length)))))
          (and first (not (documents-caret--before-p last first))
               (list first last)))))))

(defun documents-caret--center (pos)
  "The middle of the character at POS, (X Y)."
  (pcase-let ((`(,x0 ,y0 ,x1 ,y1) (documents-caret--box pos)))
    (list (/ (+ x0 x1) 2.0) (/ (+ y0 y1) 2.0))))

(defun documents-caret--part (page number from to)
  "The characters FROM up to TO of line NUMBER on PAGE: (TEXT RECT)."
  (let* ((line (aref (documents-caret--lines page) number))
         (text (mapconcat #'documents-caret--word-text (documents-caret--line-words line) " ")))
    (pcase-let ((`(,x0 ,y0 ,x1 ,y1) (documents-caret--line-rect line)))
      (list (substring text from to)
            (list (if (= from 0) x0 (nth 0 (documents-caret--box (list page number from))))
                  y0
                  (if (= to (length text)) x1
                    (nth 2 (documents-caret--box (list page number (1- to)))))
                  y1)))))

(defun documents-caret--select ()
  "Select from the anchor to the caret, or nothing without an anchor.
The lines are taken in the order the caret goes through them, which the
engine's selection, in the file's order, need not keep."
  (let ((range (documents-caret--range)) (areas nil) (quotes nil))
    (when range
      (pcase-let ((`(,first ,last) range))
        (cl-loop
         for page from (nth 0 first) to (nth 0 last)
         for lines = (documents-caret--lines page)
         when (> (length lines) 0)
         do (let ((texts nil))
              (cl-loop
               for number from (if (= page (nth 0 first)) (nth 1 first) 0)
               to (if (= page (nth 0 last)) (nth 1 last) (1- (length lines)))
               for start = (if (and (= page (nth 0 first)) (= number (nth 1 first))) (nth 2 first) 0)
               for end = (if (and (= page (nth 0 last)) (= number (nth 1 last)))
                             (1+ (nth 2 last))
                           (documents-caret--line-length (aref lines number)))
               do (pcase-let ((`(,text ,rect) (documents-caret--part page number start end)))
                    (push text texts)
                    (push (list page rect) areas)))
              (push (cons page (mapconcat #'identity (nreverse texts) "\n")) quotes)))))
    (setq documents-caret--areas (nreverse areas)
          documents-caret--quotes (nreverse quotes)
          documents-caret--text (and documents-caret--quotes
                                     (mapconcat #'cdr documents-caret--quotes "\n"))
          documents--selection
          (when documents-caret--areas
            (let ((page (caar documents-caret--areas)))
              (list :page page :text documents-caret--text
                    :rects (cl-loop for (p rect) in documents-caret--areas
                                    when (= p page) collect rect)))))))

(defun documents-caret--color (face alpha)
  "FACE's background as (R G B ALPHA)."
  (append (or (color-name-to-rgb (or (face-background face nil t) "orange")) '(1.0 0.4 0.0))
          (list alpha)))

(defun documents-caret--marks ()
  "The selection and the caret as the view's marks."
  (when (and documents-caret-mode documents-caret--pos)
    (pcase-let* ((`(,x0 ,y0 ,_ ,y1) (documents-caret--box documents-caret--pos))
                 (width (max (/ 2.0 (or documents-caret--scale 1.5)) (* 0.08 (- y1 y0))))
                 (page (nth 0 documents-caret--pos)))
      (append
       (cl-loop with color = (documents-caret--color 'documents-caret-selection 0.35)
                for (p rect) in documents-caret--areas collect (list p rect color))
       (list (list page (list (- x0 (/ width 2)) y0 (+ x0 (/ width 2)) y1)
                   (documents-caret--color
                    (if documents-caret--anchor 'documents-caret-visual 'documents-caret)
                    0.95)))))))

(defun documents-caret--paint (paint)
  "Call PAINT, `documents--paint-marks', adding the caret to what it sends."
  (let ((extra (documents-caret--marks)))
    (if (not extra)
        (funcall paint)
      (let ((send (symbol-function 'documents-view--marks)))
        (cl-letf (((symbol-function 'documents-view--marks)
                   (lambda (id marks) (funcall send id (append marks extra)))))
          (funcall paint))))))

(defun documents-caret--reveal ()
  "Scroll so the caret's line is in view."
  (when (and documents--id documents-caret--pos)
    (pcase-let* ((page (nth 0 documents-caret--pos))
                 (`(,_ ,y0 ,_ ,y1) (documents-caret--line-rect (documents-caret--line documents-caret--pos)))
                 (height (/ (cdr documents--size) (float (or documents-caret--scale 1.5))))
                 ;; At the top of a page, part of the window may be the page before.
                 (shown (if (> documents--top 0) height (* 0.6 height))))
      (unless (and (= page documents--page) (>= y0 documents--top) (<= y1 (+ documents--top shown)))
        (documents-view--goto documents--id page y0 t)
        ;; Until the view says where it is.
        (setq documents--page page
              documents--top (max 0 (- y0 (/ height 3))))))))

(defun documents-caret--update ()
  "Select, show the caret and bring it into view."
  (documents-caret--select)
  (documents-caret--reveal)
  (documents--paint-marks)
  (force-mode-line-update))

(defun documents-caret--move (pos &optional keep-goal)
  "Put the caret at POS, keeping the column for vertical moves when KEEP-GOAL."
  (unless pos (user-error "No more text"))
  (unless keep-goal (setq documents-caret--goal nil))
  (setq documents-caret--pos pos)
  (documents-caret--update))

;;;; Commands

(defmacro documents-caret--define (name doc motion)
  "Define the command NAME, documented DOC, moving the caret by MOTION."
  (declare (indent 1))
  `(defun ,name (&optional count)
     ,doc
     (interactive "p" documents-mode)
     (dotimes (_ (or count 1))
       (documents-caret--move (,motion documents-caret--pos)))))

(documents-caret--define documents-caret-forward-char "Move the caret to the next character."
  documents-caret--forward)
(documents-caret--define documents-caret-backward-char "Move the caret to the previous character."
  documents-caret--backward)
(documents-caret--define documents-caret-forward-word "Move the caret to the start of the next word."
  documents-caret--forward-word)
(documents-caret--define documents-caret-backward-word "Move the caret to the start of this or the previous word."
  documents-caret--backward-word)
(documents-caret--define documents-caret-end-of-word "Move the caret to the end of this or the next word."
  documents-caret--end-of-word)
(documents-caret--define documents-caret-next-block "Move the caret to the next block of text."
  documents-caret--next-block)
(documents-caret--define documents-caret-previous-block "Move the caret to the start of this or the previous block."
  documents-caret--previous-block)

(defun documents-caret-line-start ()
  "Move the caret to the start of the line."
  (interactive nil documents-mode)
  (documents-caret--move (documents-caret--line-start documents-caret--pos)))

(defun documents-caret-line-end ()
  "Move the caret to the end of the line."
  (interactive nil documents-mode)
  (documents-caret--move (documents-caret--line-end documents-caret--pos)))

(defun documents-caret--vertical (step count)
  "Move the caret COUNT lines by STEP, keeping its column."
  (dotimes (_ (or count 1))
    (let ((goal (or documents-caret--goal (documents-caret--x documents-caret--pos)))
          (line (funcall step documents-caret--pos)))
      (setq documents-caret--goal goal)
      (documents-caret--move (and line (documents-caret--at-column line goal)) t))))

(defun documents-caret-next-line (&optional count)
  "Move the caret down COUNT lines, keeping its column."
  (interactive "p" documents-mode)
  (documents-caret--vertical #'documents-caret--next-line count))

(defun documents-caret-previous-line (&optional count)
  "Move the caret up COUNT lines, keeping its column."
  (interactive "p" documents-mode)
  (documents-caret--vertical #'documents-caret--previous-line count))

(defun documents-caret--toggle (unit)
  "Select by UNIT from the caret, or stop selecting by it."
  (if (and documents-caret--anchor (eq documents-caret--unit unit))
      (setq documents-caret--anchor nil)
    (setq documents-caret--anchor (or documents-caret--anchor documents-caret--pos)))
  (setq documents-caret--unit unit)
  (documents-caret--update))

(defun documents-caret-toggle-selection ()
  "Start selecting characters at the caret, or stop."
  (interactive nil documents-mode)
  (documents-caret--toggle 'chars))

(defun documents-caret-toggle-line-selection ()
  "Start selecting whole lines at the caret, or stop."
  (interactive nil documents-mode)
  (documents-caret--toggle 'lines))

(defun documents-caret-exchange ()
  "Swap the caret and the other end of the selection."
  (interactive nil documents-mode)
  (unless documents-caret--anchor (user-error "No selection"))
  (cl-rotatef documents-caret--anchor documents-caret--pos)
  (documents-caret--move documents-caret--pos))

(defun documents-caret--extending (motion)
  "A command that runs MOTION, selecting from where the caret was."
  (lambda ()
    (interactive)
    (unless documents-caret--anchor
      (setq documents-caret--anchor documents-caret--pos documents-caret--unit 'chars))
    (call-interactively motion)))

(defun documents-caret--end-visual ()
  "Stop selecting, the caret staying."
  (setq documents-caret--anchor nil)
  (documents-caret--update))

(defun documents-caret-copy ()
  "Copy what is selected, and end visual with the caret at its start."
  (interactive nil documents-mode)
  (unless documents-caret--anchor (user-error "No selection; v starts one"))
  (unless documents-caret--text (user-error "Nothing selected; move the caret first"))
  (kill-new documents-caret--text)
  (setq documents-caret--pos (car (documents-caret--range)))
  (documents-caret--end-visual)
  (message "Copied the selection"))

(defun documents-caret-escape ()
  "End visual; without it, leave the caret."
  (interactive nil documents-mode)
  (if documents-caret--anchor
      (documents-caret--end-visual)
    (documents-caret-mode -1)))

(defun documents-caret-quit ()
  "Leave the caret and its selection."
  (interactive nil documents-mode)
  (documents-caret-mode -1))

(defun documents-caret--first-visible ()
  "The start of the first line in view, or of the first one after it."
  (let* ((page documents--page)
         (lines (documents-caret--lines page)))
    (or (cl-loop for line below (length lines)
                 when (> (nth 3 (documents-caret--line-rect (aref lines line))) documents--top)
                 return (list page line 0))
        (documents-caret--next-line (list page (max 0 (1- (length lines))) 0)))))

(defvar documents-caret-mode-map
  (let ((map (make-sparse-keymap)))
    (dolist (binding '((documents-caret-backward-char "h" "<left>" "C-b")
                       (documents-caret-forward-char "l" "<right>" "C-f")
                       (documents-caret-next-line "j" "<down>" "C-n")
                       (documents-caret-previous-line "k" "<up>" "C-p")
                       (documents-caret-forward-word "w" "M-f" "C-<right>")
                       (documents-caret-backward-word "b" "M-b" "C-<left>")
                       (documents-caret-end-of-word "e")
                       (documents-caret-line-start "0" "^" "C-a" "<home>")
                       (documents-caret-line-end "$" "C-e" "<end>")
                       (documents-caret-next-block "}" "M-}")
                       (documents-caret-previous-block "{" "M-{")
                       (documents-caret-toggle-selection "v" "C-SPC")
                       (documents-caret-toggle-line-selection "V")
                       (documents-caret-exchange "o" "C-x C-x")
                       (documents-caret-copy "y" "M-w")
                       (documents-caret-quit "q")
                       (documents-caret-escape "<escape>" "C-g")))
      (dolist (key (cdr binding))
        (keymap-set map key (car binding))))
    (pcase-dolist (`(,key . ,motion)
                   '(("S-<left>" . documents-caret-backward-char) ("S-<right>" . documents-caret-forward-char)
                     ("S-<down>" . documents-caret-next-line) ("S-<up>" . documents-caret-previous-line)
                     ("C-S-<left>" . documents-caret-backward-word) ("C-S-<right>" . documents-caret-forward-word)
                     ("S-<home>" . documents-caret-line-start) ("S-<end>" . documents-caret-line-end)))
      (keymap-set map key (documents-caret--extending motion)))
    map)
  "Keys of the caret; the document's other keys still work.")

(define-minor-mode documents-caret-mode
  "Move a caret through the page text with the keyboard and select from it.

\\{documents-caret-mode-map}"
  :lighter (:eval (cond ((not documents-caret--anchor) " Caret")
                        ((eq documents-caret--unit 'lines) " Caret/Lines")
                        (t " Caret/Select")))
  :keymap documents-caret-mode-map
  :interactive (documents-mode)
  (cond
   ((not documents-caret-mode)
    (when documents-caret--areas (setq documents--selection nil))
    (setq documents-caret--pos nil documents-caret--anchor nil documents-caret--goal nil
          documents-caret--areas nil documents-caret--text nil)
    (when (derived-mode-p 'documents-mode) (documents--paint-marks)))
   ((not (and (derived-mode-p 'documents-mode) documents--id documents--pages))
    (setq documents-caret-mode nil)
    (user-error "No open document here"))
   (t
    (let ((start (documents-caret--first-visible)))
      (unless start
        (setq documents-caret-mode nil)
        (user-error "No text from here on: a scan has none"))
      (setq documents-caret--anchor nil documents-caret--unit 'chars)
      (documents-caret--move start)))))

;;;; Joining documents.el

(defun documents-caret--moved (plist)
  "Keep the scale PLIST says the view has."
  (setq documents-caret--scale (plist-get plist :scale)))

(defun documents-caret--forget (&rest _)
  "Leave the caret and drop the text read: the file is read again."
  (when documents-caret-mode (documents-caret-mode -1))
  (setq documents-caret--cache nil))

(defun documents-caret--cancel (&rest _)
  "Drop the caret's selection with the document's, the caret staying."
  (setq documents-caret--anchor nil
        documents-caret--areas nil documents-caret--text nil))

(defun documents-caret-unload-function ()
  "Give documents.el back its own behaviour."
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when documents-caret-mode (documents-caret-mode -1))))
  (advice-remove 'documents--paint-marks #'documents-caret--paint)
  (advice-remove 'documents--moved #'documents-caret--moved)
  (advice-remove 'documents--revert #'documents-caret--forget)
  (advice-remove 'documents-cancel #'documents-caret--cancel)
  (keymap-unset documents-mode-map "c" t)
  nil)

(advice-add 'documents--paint-marks :around #'documents-caret--paint)
(advice-add 'documents--moved :before #'documents-caret--moved)
(advice-add 'documents--revert :before #'documents-caret--forget)
(advice-add 'documents-cancel :before #'documents-caret--cancel)
(keymap-set documents-mode-map "c" #'documents-caret-mode)

(provide 'documents-caret)
;;; documents-caret.el ends here
