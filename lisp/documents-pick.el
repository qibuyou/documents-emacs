;;; documents-pick.el --- Floating list with a preview, for choosing  -*- lexical-binding:t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `documents-pick' chooses one of some candidates in a floating card (see
;; `documents-float'): a list with a filter on the left and a preview of the
;; selected one on the right.  Used by `a l' and C-t of documents-backlink.
;;
;;   n p C-n C-p <down> <up>   move      /   filter: type, RET or ESC stops
;;   RET                        choose    q ESC C-g   cancel
;;
;; Without a graphic display it is a `completing-read'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'documents-float)

(defcustom documents-pick-columns 112 "Width of the picker, in columns." :type 'integer :group 'documents)
(defcustom documents-pick-style 'completing-read
  "How `documents-pick' asks.
`completing-read': your own completion interface (vertico, the default one,
...) with the preview in a small card that follows the selection once it
rests.  `float': a list and preview card drawn by this package."
  :type '(choice (const completing-read) (const float)) :group 'documents)
(defcustom documents-pick-preview-delay 0.12
  "Seconds the selection must rest before its preview is drawn." :type 'number :group 'documents)

(defcustom documents-pick-lines 26 "Height of the picker, in lines." :type 'integer :group 'documents)

(defface documents-pick-selected '((t :inherit highlight :extend t)) "The selected row." :group 'documents)
(defface documents-pick-dim '((t :inherit shadow)) "The prompt and filter." :group 'documents)

(defun documents-pick--frame-windows (list preview)
  "Show LIST and PREVIEW in a card; return (LIST-WINDOW . PREVIEW-WINDOW)."
  (let* ((lw (documents-float-show list 40 documents-pick-lines))
         (frame (window-frame lw)))
    (set-frame-parameter frame 'unsplittable nil)
    (set-window-parameter lw 'no-delete-other-windows t)
    (documents-float-resize frame documents-pick-columns documents-pick-lines)
    (let ((pos (documents-float--center frame)))
      (set-frame-position frame (car pos) (cdr pos)))
    (let ((pw (split-window lw (floor (* 0.4 (window-total-width lw))) 'right)))
      (set-window-buffer pw preview)
      (set-window-dedicated-p pw t)
      (cons lw pw))))

(defun documents-pick--close (list preview)
  (documents-float-hide list)
  (kill-buffer list) (kill-buffer preview))

(defun documents-pick--pick-draw (buffer prompt query searching entries index)
  "Draw ENTRIES in BUFFER, only the rows around INDEX that fit.
A search can have thousands of hits; drawing them all on every key was the cost."
  (let* ((window (get-buffer-window buffer t))
         (rows (max 5 (- (if window (window-body-height window) 20) 3)))
         (first (max 0 (min (- index (/ rows 2)) (- (length entries) rows))))
         (last (min (length entries) (+ first rows))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (propertize (format " %s  %d/%d\n %s %s%s\n\n" prompt (if entries (1+ index) 0)
                                    (length entries)
                                    (if searching "Filter:" "/") query (if searching "▏" ""))
                            'face 'documents-pick-dim))
        (cl-loop for e in (nthcdr first entries) for i from first below last
                 for start = (point)
                 do (insert (format " %s\n" (truncate-string-to-width (car e) 60 nil nil "…")))
                 when (= i index)
                 do (add-face-text-property start (point) 'documents-pick-selected))
        (goto-char (point-min))
        (when window (set-window-point window (point-min)) (set-window-start window (point-min)))))))

(defun documents-pick--float (prompt candidates preview)
  "`documents-pick' in the card this file draws itself (style `float')."
  (progn
    (let* ((list (get-buffer-create " *documents-pick*"))
           (shown (get-buffer-create " *documents-pick-preview*"))
           (query "") (searching nil) (index 0) entries wins chosen
           (haystack (mapcar (lambda (c) (cons (downcase (car c)) c)) candidates))
           (filtered-for nil) (preview-for nil) (drawn 0.0))
      (dolist (b (list list shown))
        (with-current-buffer b
          (setq-local mode-line-format nil cursor-type nil truncate-lines t
                      left-fringe-width 0 right-fringe-width 0)))
      (unwind-protect
          (progn
            (setq wins (documents-pick--frame-windows list shown))
            (cl-labels ((refresh ()
                        (unless (equal filtered-for query)
                          (setq filtered-for query
                                entries (let ((words (split-string (downcase query) " " t)))
                                          (if (null words) candidates
                                            (cl-loop for (text . c) in haystack
                                                     when (cl-every (lambda (w) (string-search w text)) words)
                                                     collect c)))))
                        (setq index (max 0 (min index (1- (max 1 (length entries))))))
                        (documents-pick--pick-draw list prompt query searching entries index)
                        (redisplay t)
                        ;; The preview is a page rendered by MuPDF: not while keys
                        ;; keep coming, only once they pause, and never twice.
                        (when (and (not (input-pending-p)) (sit-for 0.08))
                          (show-preview)))
            (show-preview ()
              (let* ((w (cdr wins))
                     (width (max 64 (- (window-body-width w t) 16)))
                     (height (max 64 (- (window-body-height w t) 16)))
                     (object (and entries (cdr (nth index entries)))))
                (unless (eq object preview-for)
                  (setq preview-for object)
                  (let ((thing (and object
                                    (condition-case nil (funcall preview object width height)
                                      (error nil)))))
                    (with-current-buffer shown
                      (let ((inhibit-read-only t))
                        (erase-buffer)
                        (cond ((imagep thing) (insert-image thing))
                              ((stringp thing) (insert thing))
                              (t (insert "\n  No preview."))))))
                  (redisplay t)))))
              (refresh)
              (catch 'done
                (while t
                  (let ((key (read-key)))
                    (cond
                     (searching
                      (cond ((memq key '(?\r return ?\e escape)) (setq searching nil))
                            ((memq key '(?\d backspace))
                             (setq query (if (string-empty-p query) "" (substring query 0 -1)) index 0))
                            ((and (characterp key) (>= key 32)) (setq query (concat query (string key)) index 0))
                            ((eq key ?\C-g) (setq searching nil query ""))))
                     ((memq key '(?q ?\e escape ?\C-g)) (throw 'done nil))
                     ((memq key '(?n ?\C-n down)) (setq index (min (1+ index) (1- (max 1 (length entries))))))
                     ((memq key '(?p ?\C-p up)) (setq index (max 0 (1- index))))
                     ((eq key ?/) (setq searching t))
                     ((memq key '(?\r return))
                      (setq chosen (cdr (nth index entries)))
                      (throw 'done nil)))
                    (when (or (not (input-pending-p)) (> (- (float-time) drawn) 0.04))
                      (refresh)
                      (setq drawn (float-time))))))))
        (documents-pick--close list shown))
      chosen)))

;;;; Through `completing-read'

(defun documents-pick--table (candidates)
  "A completion table over CANDIDATES that keeps their order."
  (lambda (string predicate action)
    (if (eq action 'metadata)
        '(metadata (display-sort-function . identity) (cycle-sort-function . identity))
      (complete-with-action action candidates string predicate))))

(defun documents-pick--selected (candidates table)
  "The (LABEL . OBJECT) selected in the minibuffer now, or nil.
Vertico's selection when it runs; otherwise the one the input names, or the only
one it leaves.  Interfaces that keep their selection elsewhere get no preview."
  (let ((label (cond ((and (bound-and-true-p vertico-mode) (fboundp 'vertico--candidate))
                      (ignore-errors (vertico--candidate)))
                     (t (let* ((input (minibuffer-contents-no-properties))
                               (all (all-completions input table)))
                          (cond ((assoc input candidates) input)
                                ((= (length all) 1) (car all))))))))
    (and (stringp label) (assoc (substring-no-properties label) candidates))))

(defun documents-pick--completing (prompt candidates preview)
  "Choose with `completing-read', previewing the selection when it rests."
  (let* ((table (documents-pick--table candidates))
         (buffer (get-buffer-create " *documents-pick-preview*"))
         (cache (make-hash-table :test 'eq))
         (graphic (documents-float-available-p))
         (parent (selected-frame)) timer shown minibuffer)
    (with-current-buffer buffer
      (setq-local mode-line-format nil cursor-type nil truncate-lines t
                  left-fringe-width 0 right-fringe-width 0))
    (cl-labels
        ((draw ()
           (setq timer nil)
           (when (and (buffer-live-p minibuffer) (minibufferp minibuffer))
             (when-let* ((entry (with-current-buffer minibuffer (documents-pick--selected candidates table)))
                         ((not (eq (cdr entry) shown))))
               (setq shown (cdr entry))
               (let* ((window (documents-float-show buffer 60 (max 10 (floor (* 0.6 (frame-height))))))
                      (width (max 64 (- (window-body-width window t) 16)))
                      (height (max 64 (- (window-body-height window t) 16)))
                      (thing (or (gethash shown cache)
                                 (puthash shown (or (condition-case nil (funcall preview shown width height)
                                                      (error nil))
                                                    "\n  No preview.")
                                          cache))))
                 (with-current-buffer buffer
                   (let ((inhibit-read-only t))
                     (erase-buffer)
                     (if (imagep thing) (insert-image thing) (insert thing))))
                 (redisplay t)
                 (when (and (frame-live-p parent) (not (eq (selected-frame) parent)))
                   (select-frame parent))))))
         (schedule ()
           (when timer (cancel-timer timer))
           (setq timer (run-with-idle-timer documents-pick-preview-delay nil #'draw)))
         (setup ()
           (setq minibuffer (current-buffer))
           ;; The card must never take the input: a focus event for it is ignored.
           (use-local-map (make-composed-keymap
                           (let ((map (make-sparse-keymap))) (define-key map [switch-frame] #'ignore) map)
                           (current-local-map)))
           (add-hook 'post-command-hook #'schedule nil t)
           (schedule)))
      (unwind-protect
          (cdr (assoc (if graphic
                          (minibuffer-with-setup-hook #'setup (completing-read prompt table nil t))
                        (completing-read prompt table nil t))
                      candidates))
        (when timer (cancel-timer timer))
        (when graphic (documents-float-hide buffer))
        (kill-buffer buffer)))))

(defun documents-pick (prompt candidates preview)
  "Choose one of CANDIDATES, (LABEL . OBJECT); return OBJECT, or nil if cancelled.
PREVIEW is called with OBJECT, a width and a height in pixels, and returns
an image, a string or nil.  `documents-pick-style' says how it is asked."
  (if (and (eq documents-pick-style 'float) (documents-float-available-p))
      (documents-pick--float prompt candidates preview)
    (documents-pick--completing prompt candidates preview)))

(provide 'documents-pick)
;;; documents-pick.el ends here
