;;; documents-highlight.el --- Highlight notes in PDFs  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Highlight the text selected with the pointer or with documents-caret.el,
;; as a highlight annotation in the PDF itself, which other readers show
;; too.  `a h' highlights (with C-u, with a note), `a e' edits a highlight's
;; note, `a d' removes it, `a l' goes to one.
;;
;;   (add-to-list 'load-path "/path/to/this/directory")
;;   (with-eval-after-load 'documents (require 'documents-highlight))
;;
;; In `documents-night-mode' the page is inverted, highlights with it, so
;; each is tinted again with `documents-highlight-night'.
;;
;; The engine only reads, so the module writes: `documents-module--annotate'
;; is documents-enhance's C program on MuPDF, rebuilt in Rust inside the
;; module (no second program to build).  This changes the PDF, by appending
;; to it.  A document is known by its contents, so its place and notes are
;; moved to what it is afterwards.

;;; Code:

(require 'cl-lib)
(require 'documents-float)
(require 'documents)

(declare-function documents-cancel "documents" ())
(declare-function documents-goto-page "documents" (page &optional y center))
(declare-function documents-query "documents" (query))
(declare-function documents--identify "documents" ())
(declare-function documents--leave "documents" ())
(declare-function documents--open "documents" ())
(declare-function documents--paint-marks "documents" ())
(declare-function documents-view--marks "documents-view" (id marks))
(declare-function documents-module--annotate "documents-module" (request))
(declare-function documents-store-identity "documents-store" (file))
(declare-function documents-store-notes "documents-store" (id))
(declare-function documents-store--move "documents-store" (old id))
(defvar documents--password)
(defvar documents--page)
(defvar documents--top)
(defvar documents--pending)
(defvar documents--selection)
(defvar documents--identity)
(defvar documents--notes)
(defvar documents-night-mode)
;; documents-caret.el's, when it is loaded.
(defvar documents-caret--pos)
(defvar documents-caret--areas)
(defvar documents-caret--text)
(defvar documents-caret--quotes)
(declare-function documents-caret--center "documents-caret" (pos))

(defcustom documents-highlight-color "#ffd933"
  "The colour of new highlights, as #RRGGBB."
  :type 'string :group 'documents)

(defface documents-highlight-night '((t :background "#ffd933"))
  "The tint over a highlight in night mode." :group 'documents)

(defcustom documents-highlight-night-opacity 0.4
  "How strong the night mode's tint is, from 0 to 1.
Higher is brighter, and the text on it harder to read."
  :type 'number :group 'documents)

(defvar-local documents-highlight--cache nil
  "The file's highlights as last read: (MODIFICATION-TIME . LIST).")

;;;; The file

(defun documents-highlight--call (op &rest fields)
  "Ask the module for OP with FIELDS, a plist, on this document: its answer."
  (let* ((request (json-serialize (append (list :op op :file (expand-file-name buffer-file-name))
                                          (and documents--password (list :password documents--password))
                                          fields)))
         (answer (json-parse-string (documents-module--annotate request)
                                    :object-type 'plist :array-type 'list)))
    (when (plist-get answer :error)
      (user-error "%s" (plist-get answer :error)))
    answer))

(defun documents-highlight--write (op &rest fields)
  "Change the file by OP with FIELDS, and show it as it is then."
  (unless (file-writable-p buffer-file-name)
    (user-error "The file cannot be written"))
  (documents--identify)
  (documents--leave)
  (let ((old documents--identity))
    (apply #'documents-highlight--call op fields)
    ;; The same document with other contents: keep its place and notes.
    (setq documents--identity (documents-store-identity buffer-file-name))
    (unless (equal old documents--identity)
      (documents-store--move old documents--identity))
    (setq documents--notes (documents-store-notes documents--identity)))
  (set-visited-file-modtime)
  ;; A new view reads the file again; the pages and the caret stay.
  (setq documents--pending (cons documents--page documents--top))
  (documents--open))

(defun documents-highlight--list ()
  "The file's highlights, each (:page :id :rects :contents)."
  (plist-get (documents-highlight--call "list") :highlights))

;;;; The selection

(defun documents-highlight--quote (page rects)
  "The text of PAGE from the start of RECTS' first box to the end of the last."
  (pcase-let ((`(,x0 ,y0 ,_ ,y1) (car rects))
              (`(,_ ,v0 ,u1 ,v1) (car (last rects))))
    (plist-get (documents-query (list 'select page (+ x0 0.05) (/ (+ y0 y1) 2.0)
                                      (- u1 0.05) (/ (+ v0 v1) 2.0)))
               :text)))

(defun documents-highlight--selection ()
  "The selected passages, one for each page: (PAGE QUOTE RECTS)."
  (let ((text (plist-get documents--selection :text)))
    (cond
     ((null text) nil)
     ;; The caret's selection may go over pages; `documents--selection'
     ;; has the first only.  The pointer's replaces it.
     ((and (bound-and-true-p documents-caret--areas) (eq text documents-caret--text))
      (cl-loop for page in (delete-dups (mapcar #'car documents-caret--areas))
               for rects = (cl-loop for (p rect) in documents-caret--areas
                                    when (= p page) collect rect)
               collect (list page
                             (or (alist-get page (bound-and-true-p documents-caret--quotes))
                                 (documents-highlight--quote page rects))
                             rects)))
     (t (list (list (plist-get documents--selection :page) text
                    (plist-get documents--selection :rects)))))))

;;;; Which highlight

(defun documents-highlight--overlap-p (a b)
  "Whether the boxes A and B share some area."
  (pcase-let ((`(,a0 ,a1 ,a2 ,a3) a) (`(,b0 ,b1 ,b2 ,b3) b))
    (and (< a0 b2) (< b0 a2) (< a1 b3) (< b1 a3))))

(defun documents-highlight--touching (all page rects)
  "The highlights among ALL on PAGE that share some area with RECTS."
  (cl-remove-if-not
   (lambda (one)
     (and (= (plist-get one :page) page)
          (cl-some (lambda (area)
                     (cl-some (lambda (rect) (documents-highlight--overlap-p area rect)) rects))
                   (plist-get one :rects))))
   all))

(defun documents-highlight--describe (one)
  "ONE highlight as a line to choose it by."
  (format "p. %d  %s  #%d" (plist-get one :page)
          (truncate-string-to-width (string-replace "\n" " " (plist-get one :contents)) 70 nil nil t)
          (plist-get one :id)))

(defun documents-highlight--choose (prompt all)
  "One of ALL the highlights, read with PROMPT."
  (unless all (user-error "No highlight there"))
  (let ((choices (mapcar (lambda (one) (cons (documents-highlight--describe one) one)) all)))
    (cdr (assoc (completing-read prompt choices nil t) choices))))

(defun documents-highlight--targets ()
  "The highlights meant: the selection's, else the caret's, else nil."
  (let ((passages (documents-highlight--selection))
        (all (documents-highlight--list)))
    (cond
     (passages (cl-loop for (page _ rects) in passages
                        append (documents-highlight--touching all page rects)))
     ((bound-and-true-p documents-caret--pos)
      (pcase-let ((`(,x ,y) (documents-caret--center documents-caret--pos)))
        (documents-highlight--touching all (car documents-caret--pos)
                                       (list (list x y (+ x 0.1) (+ y 0.1)))))))))

(defun documents-highlight--one (prompt)
  "One highlight: at the selection or the caret, else one of the page's."
  (let ((there (documents-highlight--targets)))
    (cond ((null (cdr there))
           (or (car there)
               (documents-highlight--choose
                prompt (cl-remove-if-not (lambda (one) (= (plist-get one :page) documents--page))
                                         (documents-highlight--list)))))
          (t (documents-highlight--choose prompt there)))))

;;;; Night mode

(defconst documents-highlight--bulge 0.2357
  "How far a highlight's rounded ends reach, of its height.
It is the control points' distance in the curve MuPDF draws.")

(defun documents-highlight--rounded (rect)
  "RECT as slices that follow the rounded ends a highlight is drawn with.
Night mode tints over that shape, and marks can only be boxes."
  (pcase-let* ((`(,x0 ,y0 ,x1 ,y1) rect)
               (h (- y1 y0))
               (k documents-highlight--bulge)
               (n 12))
    ;; On a turned page the ends are not left and right: leave such boxes.
    (if (> h (* 2 (- x1 x0)))
        (list rect)
      (cl-flet ((height (u) (+ y0 (* h (+ (* 3 k u (- 1 u) (- 1 u))
                                          (* 3 (- 1 k) u u (- 1 u))
                                          (* u u u))))))
        (cl-loop for i below n
                 for u = (/ (+ i 0.5) n)
                 for out = (* 3 k h u (- 1 u))
                 collect (list (- x0 out) (height (/ (float i) n))
                               (+ x1 out) (height (/ (float (1+ i)) n))))))))

(defun documents-highlight--cached ()
  "The file's highlights, read again only when the file has changed."
  (let ((time (file-attribute-modification-time (file-attributes buffer-file-name))))
    (unless (equal time (car documents-highlight--cache))
      ;; Painting must go on without them: not a PDF, or the program not built.
      (setq documents-highlight--cache
            (cons time (with-demoted-errors "Highlights not read: %S"
                         (documents-highlight--list))))))
  (cdr documents-highlight--cache))

(defun documents-highlight--paint (paint)
  "Call PAINT, `documents--paint-marks', tinting highlights in night mode."
  (if (not (and (bound-and-true-p documents-night-mode) buffer-file-name))
      (funcall paint)
    (let* ((color (append (or (color-name-to-rgb (face-background 'documents-highlight-night nil t))
                              '(1.0 0.85 0.2))
                          (list documents-highlight-night-opacity)))
           (tints (cl-loop for one in (documents-highlight--cached)
                           append (cl-loop for rect in (plist-get one :rects)
                                           append (cl-loop for slice in (documents-highlight--rounded rect)
                                                           collect (list (plist-get one :page)
                                                                         slice color)))))
           (send (symbol-function 'documents-view--marks)))
      (cl-letf (((symbol-function 'documents-view--marks)
                 ;; Beneath the search's marks and the caret.
                 (lambda (id marks) (funcall send id (append tints marks)))))
        (funcall paint)))))

(defun documents-highlight--repaint ()
  "Draw this document's marks again, as night mode goes on or off."
  (when (derived-mode-p 'documents-mode)
    (documents--paint-marks)))

;;;; Commands

;;;###autoload
(defun documents-highlight (&optional note kind)
  "Highlight the selected text in the PDF.
Its contents are NOTE, asked for with a prefix argument, else the text.
KIND is \"highlight\" (the default), \"underline\", \"strikeout\" or \"squiggly\"."
  (interactive (list (and current-prefix-arg (read-string "Note: "))) documents-mode)
  (let ((passages (or (documents-highlight--selection)
                      (user-error "Select text first: drag, or c then v"))))
    (documents-highlight--write
     "add"
     :kind (or kind "highlight")
     :color (vconcat (mapcar (lambda (start)
                               (/ (string-to-number (substring documents-highlight-color start (+ start 2)) 16)
                                  255.0))
                             '(1 3 5)))
     :author (or user-full-name "")
     :passages (vconcat (cl-loop for (page quote rects) in passages
                                 collect (list :page page
                                               :contents (if (or (null note) (string-empty-p note)) quote note)
                                               :rects (vconcat (mapcar #'vconcat rects))))))
    (documents-cancel)
    (message "Highlighted")))

;;;###autoload
(defun documents-underline (&optional note)
  "Underline the selected text in the PDF, with NOTE as with `documents-highlight'."
  (interactive (list (and current-prefix-arg (read-string "Note: "))) documents-mode)
  (documents-highlight note "underline"))

;;;###autoload
(defun documents-highlight-delete ()
  "Remove highlights from the PDF: the selection's, else one."
  (interactive nil documents-mode)
  (let* ((selected (and (documents-highlight--selection) (documents-highlight--targets)))
         (targets (or selected (list (documents-highlight--one "Remove highlight: ")))))
    (documents-highlight--write
     "delete" :targets (vconcat (mapcar (lambda (one)
                                          (list :page (plist-get one :page) :id (plist-get one :id)))
                                        targets)))
    (documents-cancel)
    (message "Removed %d highlight%s" (length targets) (if (cdr targets) "s" ""))))

;;;###autoload
(defun documents-highlight-edit ()
  "Change the note of a highlight."
  (interactive nil documents-mode)
  (let* ((one (documents-highlight--one "Edit highlight: "))
         (contents (read-string "Note: " (plist-get one :contents))))
    (documents-highlight--write "edit" :page (plist-get one :page) :id (plist-get one :id)
                                :contents contents)
    (documents-cancel)
    (message "Note saved")))

(declare-function documents-flash--read "documents-flash" (prompt targets))
(declare-function documents-flash--spans "documents-flash" ())
(declare-function documents-flash--highlights "documents-flash" (spans))

;;;###autoload
(defun documents-highlight-peek ()
  "Label the highlights in view like `f'; show the note of the one chosen."
  (interactive nil documents-mode)
  (require 'documents-flash)
  (let ((targets (documents-flash--highlights (documents-flash--spans))))
    (unless targets (user-error "No highlight in view"))
    (when-let* ((one (documents-flash--read "Note: " targets)))
      (documents-highlight--show-note one))))

(defun documents-highlight--show-note (one)
  "Show the note of highlight ONE in a floating card; any key closes it."
  (require 'documents-float)
  (let ((text (or (plist-get one :contents) ""))
        (card (get-buffer-create " *documents-highlight-note*")))
    (when (string-empty-p text) (user-error "This highlight has no note"))
    (with-current-buffer card
      (let ((inhibit-read-only t))
        (erase-buffer) (insert text)
        (setq-local mode-line-format nil cursor-type nil truncate-lines nil word-wrap t)
        (goto-char (point-min))))
    (unwind-protect
        (progn
          (documents-float-show
           card 48 (min documents-float-max-lines
                        (+ 1 (with-current-buffer card (count-lines (point-min) (point-max))))))
          (let ((key (read-key)))
            (unless (memq key '(?q ?\e ?\C-g escape)) (push key unread-command-events))))
      (documents-float-hide card))))

;;;###autoload
(defun documents-highlight-goto ()
  "Choose one of the PDF's highlights and go to it."
  (interactive nil documents-mode)
  (let ((one (documents-highlight--choose "Highlight: " (documents-highlight--list))))
    (documents-goto-page (plist-get one :page) (nth 1 (car (plist-get one :rects))) t)))

(defun documents-highlight-unload-function ()
  "Take the keys back."
  (advice-remove 'documents--paint-marks #'documents-highlight--paint)
  (remove-hook 'documents-night-mode-hook #'documents-highlight--repaint)
  (keymap-unset documents-mode-map "a" t)
  nil)

(keymap-set documents-mode-map "a h" #'documents-highlight)
(keymap-set documents-mode-map "a u" #'documents-underline)
(keymap-set documents-mode-map "a e" #'documents-highlight-edit)
(keymap-set documents-mode-map "a d" #'documents-highlight-delete)
(keymap-set documents-mode-map "a p" #'documents-highlight-peek)
(keymap-set documents-mode-map "a l" #'documents-highlight-goto)

(advice-add 'documents--paint-marks :around #'documents-highlight--paint)
(add-hook 'documents-night-mode-hook #'documents-highlight--repaint)

(provide 'documents-highlight)
;;; documents-highlight.el ends here
