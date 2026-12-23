;;; documents-live.el --- Documents built page by page  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; The viewer without the file.  A producer of pages (an incremental TeX
;; engine, a notebook, a renderer) makes a live document and hands it pages
;; as it makes them; only the page that changed is read again and drawn
;; again, and the rest of the view stays as it was.  Everything the viewer
;; does with a file works on it: scrolling, zoom, selection, links, search,
;; marks, the caret, night mode.
;;
;; A page is a PDF of one page, a unibyte string; a producer that draws
;; something else has only to turn it into that.
;;
;; The interface:
;;
;;   (documents-live-create NAME)            a buffer, showing no pages yet
;;   (documents-live-set-page PAGE PDF)      page PAGE is now PDF
;;   (documents-live-set-pages COUNT)        the document has COUNT pages
;;   (documents-live-position)               where the reader is, as (PAGE X Y)
;;   (documents-live-reveal PAGE RECTS)      show and mark places on a page
;;   `documents-click-functions'             a Ctrl-click's place
;;
;; Places are PAGE from 1 and X Y in points from the page's top left, the
;; units a PDF and SyncTeX use.

;;; Code:

(require 'documents)

;;;###autoload
(defun documents-live-check-installation ()
  "Signal a user error when the installed files do not fit each other.
A byte-compiled file older than its source, left over from an earlier
version, is loaded in place of it and gives half-new, half-old behaviour."
  (interactive)
  (let (stale)
    (dolist (library '("documents" "documents-view" "documents-live" "documents-float"
                       "documents-flashtex"))
      (let ((file (locate-library library)))
        (when (and file (string-suffix-p ".elc" file)
                   (file-newer-than-file-p (concat (file-name-sans-extension file) ".el") file))
          (push file stale))))
    (cond
     (stale
      (user-error "Out-of-date compiled files, delete them and restart Emacs: %s"
                  (string-join (nreverse stale) " ")))
     ((not (boundp 'documents--built))
      (user-error "documents.el (%s) is older than documents-live.el: reinstall documents-emacs"
                  (locate-library "documents")))
     ((not (fboundp 'documents-module--live-set))
      (user-error "The module is too old for live documents: rebuild it (make module)"))
     (t (when (called-interactively-p 'any) (message "documents-live: installation is consistent"))))))

(declare-function documents-module--live-set "documents-module" (id page pdf))
(declare-function documents-module--live-resize "documents-module" (id count))
(declare-function documents-caret--box "documents-caret" (pos))
(defvar documents-caret--pos)

;;;###autoload
(defun documents-live-create (name)
  "A buffer named NAME that shows a document built page by page, and shows it.
It has no pages until `documents-live-set-page' gives it some."
  (with-current-buffer (generate-new-buffer name)
    (documents-mode)
    (setq documents--built t
          documents--title name
          documents--labels nil
          documents--outline nil
          documents--pages 0)
    (documents--open)
    (current-buffer)))

(defun documents-live-p (&optional buffer)
  "Non-nil if BUFFER, by default the current one, is a live document."
  (and (buffer-live-p (or buffer (current-buffer)))
       (buffer-local-value 'documents--built (or buffer (current-buffer)))))

(defvar-local documents-live--queue nil
  "Pages and counts given before the view existed, newest first.")

(defun documents-live--flush ()
  "Give the view what was handed over before it existed."
  (let ((queue (reverse documents-live--queue)))
    (setq documents-live--queue nil)
    (pcase-dolist (`(,kind . ,value) queue)
      (if (eq kind 'pages)
          (documents-module--live-resize documents--id value)
        (documents-module--live-set documents--id (car value) (cdr value))))
    (documents-view--wake)))

;;;###autoload
(defun documents-live-set-page (page pdf &optional buffer)
  "Make page PAGE (from 1) of the live document BUFFER the one-page PDF string PDF.
The pages before PAGE that were missing stay blank until theirs come."
  (with-current-buffer (or buffer (current-buffer))
    (unless (documents-live-p) (user-error "Not a live document"))
    (documents--forget-queries page)
    (if documents--id
        (documents-module--live-set documents--id page pdf)
      ;; The window is not there yet: the page waits for the view.
      (push (cons 'page (cons page pdf)) documents-live--queue))
    (setq documents--pages (max (or documents--pages 0) page))
    (when documents--id (documents-view--wake))))

;;;###autoload
(defun documents-live-set-pages (count &optional buffer)
  "Make the live document BUFFER COUNT pages long: later pages go."
  (with-current-buffer (or buffer (current-buffer))
    (unless (documents-live-p) (user-error "Not a live document"))
    (documents--forget-queries)
    (if documents--id
        (documents-module--live-resize documents--id count)
      (push (cons 'pages count) documents-live--queue))
    (setq documents--pages count)
    (when (> documents--page count) (setq documents--page (max 1 count)))
    (when documents--id (documents-view--wake))))

(defun documents-live-position (&optional buffer)
  "Where the reader of BUFFER is, as (PAGE X Y).
It is the caret if there is one, else the selected text, else the top of
the window: the place a producer would want the source of."
  (with-current-buffer (or buffer (current-buffer))
    (let ((caret (and (bound-and-true-p documents-caret-mode)
                      (bound-and-true-p documents-caret--pos)
                      (fboundp 'documents-caret--box)
                      documents-caret--pos)))
      (cond
       (caret (pcase-let ((`(,x0 ,y0 ,x1 ,y1) (documents-caret--box caret)))
                (list (nth 0 caret) (/ (+ x0 x1) 2.0) (/ (+ y0 y1) 2.0))))
       ((and documents--selection (plist-get documents--selection :rects))
        (pcase-let ((`(,x0 ,y0 ,x1 ,y1) (car (plist-get documents--selection :rects))))
          (list (plist-get documents--selection :page) (/ (+ x0 x1) 2.0) (/ (+ y0 y1) 2.0))))
       (t (list (documents-current-page) 72.0
                (+ 20.0 (if (numberp documents--top) documents--top 0))))))))

(defun documents-live-reveal (hits &optional seconds buffer)
  "Mark HITS in BUFFER and go to the first.\nHITS is a list of (PAGE (X0 Y0 X1 Y1)).  The marks go after SECONDS, if given."
  (with-current-buffer (or buffer (current-buffer))
    (documents-mark hits)
    (when seconds
      (let ((b (current-buffer)))
        (run-with-timer seconds nil
                        (lambda ()
                          (when (buffer-live-p b)
                            (with-current-buffer b
                              (setq documents--marks nil)
                              (documents--paint-marks)))))))))

(provide 'documents-live)
;;; documents-live.el ends here
