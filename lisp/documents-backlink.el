;;; documents-backlink.el --- PDF++ style backlinks for documents-mode  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A Markdown link that names a selection,
;;   [text](file:///x.pdf#page=3&rect=3,x0,y0,x1,y1_3,x0,y0,x1,y1)
;; tints that passage in the PDF.  The PDF file is never changed: the tints
;; are read from the notes.
;;
;; Select with the pointer, or with documents-caret.el (c, move, v, move).
;; In a PDF:
;;   a y   highlight the selection and copy a quote with a link (C-u: the link
;;         only); the highlight lasts once a saved note holds the link
;;   a Y   put that straight into the last Markdown note, and stay here
;;   a o   open the note behind a highlight (labels with documents-flash.el)
;;   a d   delete a highlight or a backlink, after asking
;;   a l   list highlights and backlinks (marked 反向), and go to one
;;   a r   read the notes again
;;   f     also labels backlinks: shows the note at one (arrows scroll), o opens
;;   C-s   search; C-t in the prompt, or alone, lists every match with a preview
;; Following such a link in Markdown opens the PDF and marks the passage
;; (C-g drops the mark).

;;; Code:

(require 'cl-lib)
(require 'documents)

(declare-function documents-mark "documents" (hits))
(declare-function documents-goto-page "documents" (page &optional y center))
(declare-function documents--paint-marks "documents" ())
(declare-function documents-cancel "documents" ())
(declare-function documents-query "documents" (query))
(declare-function documents-search "documents-search" (text))
(declare-function documents--follow "documents" (link))
(declare-function documents-flash--links "documents-flash" (spans))
(declare-function documents-flash--draw "documents-flash" (page x y label unit))
(declare-function documents-flash--label-size "documents-flash" (label))
(defvar documents-flash-dot)
(defvar documents-flash--scale)
(declare-function documents-flash--highlights "documents-flash" (spans))
(require 'documents-float)
(declare-function romacs-layer-show "romacs-layer" (buffer &rest args))
(declare-function romacs-layer-hide "romacs-layer" (buffer))
(defvar documents--pages)
(defvar documents--sought)
(declare-function documents-highlight--list "documents-highlight" ())
(declare-function documents-highlight--write "documents-highlight" (op &rest fields))
(declare-function documents-highlight--selection "documents-highlight" ())
(declare-function documents-highlight--touching "documents-highlight" (all page rects))
(declare-function documents-caret--center "documents-caret" (pos))
(defvar documents-caret--pos)
(declare-function documents-caret-mode "documents-caret" (&optional arg))
(declare-function documents-flash--read "documents-flash" (prompt targets))
(declare-function documents-flash--spans "documents-flash" ())
(declare-function documents-flash--visible "documents-flash" (page rect spans))
(defvar documents--page)
(defvar documents--selection)
(defvar documents-caret--areas)
(defvar documents-caret--text)
(defvar romacs-markdown-follow-link-functions)

(defcustom documents-backlink-directory "~/notes/"
  "Where the Markdown notes are, subdirectories included."
  :type 'directory :group 'documents)

(defface documents-backlink '((t :background "#c678dd"))
  "A passage a note links to: its background tints the page." :group 'documents)

(defface documents-backlink-current '((t :background "#ff8c00"))
  "The linked passage last chosen from the list." :group 'documents)

(defvar-local documents-backlink--current nil
  "The areas of the passage last chosen from the list, or nil.")

(defvar-local documents-backlink--links 'unread
  "Links to this document, each (:note :pos :text :page :areas), or `unread'.")

(defvar-local documents-backlink--pending nil
  "Areas copied with `a y', tinted before any note holds their link.")

;;;; Links

(defun documents-backlink--encode (path)
  "Percent-encode the characters of PATH that would break a Markdown link."
  (replace-regexp-in-string
   "[] ()<>#%?[]" (lambda (c) (format "%%%02X" (aref c 0))) path t t))

(defun documents-backlink--decode (path)
  "Undo `documents-backlink--encode' on PATH."
  (decode-coding-string (url-unhex-string (encode-coding-string path 'utf-8)) 'utf-8))

(defun documents-backlink--file (dest dir)
  "The file that the path part DEST of a link names, from a note in DIR."
  (expand-file-name
   (if (string-match "\\`file://\\(?:localhost\\)?" dest)
       (documents-backlink--decode (substring dest (match-end 0)))
     (documents-backlink--decode dest))
   dir))

(defun documents-backlink--areas (string)
  "The boxes STRING names, \"P,X0,Y0,X1,Y1_...\", as (PAGE RECT)."
  (cl-loop for one in (split-string (or string "") "_" t)
           for numbers = (mapcar #'string-to-number (split-string one ","))
           when (= (length numbers) 5)
           collect (list (car numbers) (cdr numbers))))

(defun documents-backlink--format-areas (areas)
  "AREAS, each (PAGE RECT), as a link carries them."
  (mapconcat (lambda (area)
               (format "%d,%s" (car area)
                       (mapconcat (lambda (n) (format "%.1f" n)) (cadr area) ",")))
             areas "_"))

(defun documents-backlink--parse (dest)
  "DEST as (PATH PAGE AREAS) if it links to a page of a PDF."
  (when (string-match "\\`\\(.*\\.[pP][dD][fF]\\)#page=\\([0-9]+\\)\\(.*\\)\\'" dest)
    (let ((path (match-string 1 dest))
          (page (string-to-number (match-string 2 dest)))
          (rest (match-string 3 dest)))
      (list path page
            (and (string-match "&rect=\\([0-9.,_]+\\)" rest)
                 (documents-backlink--areas (match-string 1 rest)))))))

;;;; Reading the notes

(defun documents-backlink--notes ()
  "The notes to read: those in the directory, and Markdown files being visited."
  (delete-dups
   (append
    (when (file-directory-p documents-backlink-directory)
      ;; Not the lock files, ".#name.md", that unsaved buffers leave.
      (mapcar #'file-truename
              (cl-remove-if-not
               #'file-exists-p
               (directory-files-recursively documents-backlink-directory
                                            "\\`\\(?:[^.]\\|\\.[^#]\\).*\\.md\\'"))))
    (cl-loop for buffer in (buffer-list)
             for file = (buffer-file-name buffer)
             when (and file (string-suffix-p ".md" file))
             collect (file-truename file)))))

(defun documents-backlink--scan (pdf)
  "The links to PDF in the notes."
  (let ((target (file-truename pdf)) (found nil))
    (dolist (note (documents-backlink--notes))
      ;; One note that cannot be read does not lose the rest.
      (with-demoted-errors "Note skipped: %S"
       (with-temp-buffer
        ;; What is being written counts before it is saved.
        (let ((visiting (find-buffer-visiting note)))
          (if visiting
              (insert (with-current-buffer visiting
                        (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max)))))
            (insert-file-contents note)))
        (goto-char (point-min))
        (while (re-search-forward "](\\([^)\n]+\\))" nil t)
          (let ((pos (match-beginning 0)) (dest (match-string 1)))
            (pcase (save-match-data (documents-backlink--parse dest))
              (`(,path ,page ,areas)
               (when (save-match-data
                       (equal target (file-truename
                                      (documents-backlink--file path (file-name-directory note)))))
                 (push (list :note note :pos pos :page page :areas areas
                             :text (string-trim (buffer-substring-no-properties
                                                 (line-beginning-position) (line-end-position))))
                       found)))))))))
    (nreverse found)))

(defun documents-backlink--links ()
  "This document's backlinks, read once until something changes."
  (when (eq documents-backlink--links 'unread)
    ;; A document built in memory has no file for a note to link to.
    (setq documents-backlink--links
          (and buffer-file-name
               (with-demoted-errors "Backlinks not read: %S"
                 (documents-backlink--scan buffer-file-name))))
    ;; A passage a note holds now is the note's to keep or drop.
    (dolist (link documents-backlink--links)
      (dolist (area (plist-get link :areas))
        (setq documents-backlink--pending
              (cl-remove (documents-backlink--format-areas (list area))
                         documents-backlink--pending
                         :key (lambda (a) (documents-backlink--format-areas (list a)))
                         :test #'equal)))))
  documents-backlink--links)

(defun documents-backlink-refresh (&optional drop)
  "Read the notes again and draw the highlights, in every open document.
With DROP, as when called by key, forget what `a y' tinted here."
  (interactive (list t))
  (when drop (setq documents-backlink--pending nil))
  (dolist (buffer (buffer-list))
    (with-current-buffer buffer
      (when (derived-mode-p 'documents-mode)
        (setq documents-backlink--links 'unread)
        (documents--paint-marks)))))

(defun documents-backlink--saved ()
  "Refresh when a note is saved."
  (when (and buffer-file-name (string-suffix-p ".md" buffer-file-name))
    (documents-backlink-refresh)))

;;;; Drawing

(defun documents-backlink--color (face)
  "FACE's background as (R G B A), for a tint."
  (append (or (color-name-to-rgb (or (face-background face nil t) "orchid"))
              '(0.78 0.47 0.87))
          '(0.4)))

(defun documents-backlink--key (area)
  "What tells AREA apart, to the precision a link keeps."
  (documents-backlink--format-areas (list area)))

(defun documents-backlink--passages ()
  "Every highlighted passage, each a list of areas, in reading order."
  (sort (cl-delete-duplicates
         (append (cl-loop for link in (documents-backlink--links)
                          when (plist-get link :areas) collect (plist-get link :areas))
                 (mapcar #'list documents-backlink--pending))
         :key (lambda (areas) (documents-backlink--key (car areas)))
         :test #'equal)
        (lambda (a b)
          (let ((p (car a)) (q (car b)))
            (if (= (car p) (car q))
                (< (nth 1 (cadr p)) (nth 1 (cadr q)))
              (< (car p) (car q)))))))

(defun documents-backlink--paint (paint)
  "Call PAINT, `documents--paint-marks', with the linked passages tinted."
  (if (not (and (derived-mode-p 'documents-mode) buffer-file-name))
      (funcall paint)
    (let* ((color (documents-backlink--color 'documents-backlink))
           (here (documents-backlink--color 'documents-backlink-current))
           (current (mapcar #'documents-backlink--key documents-backlink--current))
           ;; One tint for one area, or the colour doubles.
           (areas (cl-delete-duplicates
                   (apply #'append (mapcar #'copy-sequence (documents-backlink--passages)))
                   :key #'documents-backlink--key :test #'equal))
           (tints (cl-loop for (page rect) in areas
                           collect (list page rect
                                         (if (member (documents-backlink--key (list page rect)) current)
                                             here
                                           color))))
           (send (symbol-function 'documents-view--marks)))
      (cl-letf (((symbol-function 'documents-view--marks)
                 (lambda (id marks) (funcall send id (append tints marks)))))
        (funcall paint)))))

(defun documents-backlink--unmark (&rest _)
  "Forget the current passage, before C-g does what else it does."
  (when documents-backlink--current
    (setq documents-backlink--current nil)
    (documents--paint-marks)))

;;;; From the PDF

(defun documents-backlink--selection ()
  "The selection as (TEXT . AREAS), each area (PAGE RECT)."
  (let ((text (plist-get documents--selection :text)))
    (unless text (user-error "Select text first: drag, or c then v"))
    (cons text
          (if (and (bound-and-true-p documents-caret--areas)
                   (eq text (bound-and-true-p documents-caret--text)))
              documents-caret--areas
            (let ((page (plist-get documents--selection :page)))
              (mapcar (lambda (rect) (list page rect)) (plist-get documents--selection :rects)))))))

(defun documents-backlink--snippet (link-only)
  "What to put in a note for the selection; only the link with LINK-ONLY."
  (pcase-let* ((`(,text . ,areas) (documents-backlink--selection))
               (page (car (car areas)))
               (link (format "[%s, p. %d](file://%s#page=%d&rect=%s)"
                             (replace-regexp-in-string
                              "[][]" "\\\\\\&" (file-name-base buffer-file-name))
                             page
                             (documents-backlink--encode (expand-file-name buffer-file-name))
                             page (documents-backlink--format-areas areas))))
    (if link-only
        link
      (format "> %s\n> %s\n\n" (string-trim (replace-regexp-in-string "[ \t\n]+" " " text)) link))))

(defun documents-backlink--done ()
  "Drop the selection, and leave documents-caret.el's caret if it is on."
  (when (bound-and-true-p documents-caret-mode)
    (documents-caret-mode -1))
  (documents-cancel))

(defun documents-backlink-copy (&optional link-only)
  "Copy a quote of the selection with a link to it; with LINK-ONLY, the link."
  (interactive "P" documents-mode)
  (let ((areas (cdr (documents-backlink--selection))))
    (kill-new (documents-backlink--snippet link-only))
    (setq documents-backlink--pending (append documents-backlink--pending areas))
    ;; Draws the marks again, the new tint with them.
    (documents-backlink--done))
  (message "Copied and highlighted: paste into a note and save to keep it"))

(defun documents-backlink-send (&optional link-only)
  "Put the selection's quote and link into the last Markdown note used."
  (interactive "P" documents-mode)
  (let ((snippet (documents-backlink--snippet link-only))
        (note (or (cl-find-if (lambda (b)
                                (let ((file (buffer-file-name b)))
                                  (and file (string-suffix-p ".md" file))))
                              (buffer-list))
                  (user-error "Open a Markdown note first"))))
    (with-current-buffer note
      (let ((window (get-buffer-window note)))
        (when window (goto-char (window-point window)))
        (unless (or (bolp) link-only) (insert "\n"))
        (insert snippet)
        (when window (set-window-point window (point)))))
    (documents-backlink--done)
    (documents-backlink-refresh)
    (message "Added to %s (not saved yet)" (buffer-name note))))

(defun documents-backlink--visit (link)
  "Go to the note LINK is in."
  (find-file-other-window (plist-get link :note))
  (widen)
  (goto-char (plist-get link :pos)))

(defun documents-backlink--choose (links)
  "One of LINKS, read by the note's line."
  (let ((choices (cl-loop for link in links
                          for n from 1
                          collect (cons (format "%d. p.%d  %s: %s" n (plist-get link :page)
                                                (file-name-base (plist-get link :note))
                                                (plist-get link :text))
                                        link))))
    (cdr (assoc (completing-read "Backlink: " choices nil t) choices))))

(defun documents-backlink--in-view ()
  "The links whose passage is in view, as targets for documents-flash.el."
  (let ((spans (documents-flash--spans)))
    (cl-loop for link in (documents-backlink--links)
             for areas = (plist-get link :areas)
             for first = (car areas)
             when (and first (documents-flash--visible (car first) (cadr first) spans))
             collect (list :page (car first)
                           :rects (cl-loop for (page rect) in areas
                                           when (= page (car first)) collect rect)
                           :backlink link))))

(defun documents-backlink--pick (all prompt)
  "The link meant: by label if in view, else from a list; with ALL, any."
  ;; Read again: a link just pasted may not be saved yet.
  (setq documents-backlink--links 'unread)
  (documents--paint-marks)
  (let* ((links (or (documents-backlink--links)
                    (user-error "No note links to this PDF (read %d Markdown files, from %s and open buffers); paste the link into a .md note first"
                                (length (documents-backlink--notes))
                                documents-backlink-directory)))
         ;; Labels need documents-flash.el to know what is in view; when it
         ;; cannot tell, choose from a list.
         (targets (and (not all) (featurep 'documents-flash)
                       (ignore-errors (documents-backlink--in-view)))))
    (cond
     ((cdr targets)
      (plist-get (documents-flash--read prompt targets) :backlink))
     (targets (plist-get (car targets) :backlink))
     (t (let* ((here (cl-remove-if-not (lambda (l) (= (plist-get l :page) documents--page)) links))
               (some (if (or all (null here)) links here)))
          (if (cdr some) (documents-backlink--choose some) (car some)))))))

(defun documents-backlink-open (&optional all)
  "Open the note behind a highlight; with ALL, choose from every backlink."
  (interactive "P" documents-mode)
  (when-let* ((link (documents-backlink--pick all "Note: ")))
    (documents-backlink--visit link)))

;;;; Deleting

(defun documents-backlink--bounds (pos)
  "Around the link whose \"](\" is at POS: (LINK QUOTE), each (BEG . END).
LINK is the link, its whole line when nothing else is on it.  QUOTE is
that line with the quoted lines above it, or nil when there are none."
  (save-excursion
    (goto-char pos)
    (let* ((bol (line-beginning-position))
           (beg (if (re-search-backward "\\(?:^\\|[^\\\\]\\)\\(\\[\\)" bol t)
                    (match-beginning 1)
                  (user-error "The link has changed; try again")))
           (end (progn (goto-char pos) (search-forward ")" (line-end-position))))
           (alone (and (string-match-p "\\`[ \t]*\\(?:>[ \t]*\\)*\\'"
                                       (buffer-substring-no-properties bol beg))
                       (string-blank-p (buffer-substring-no-properties end (line-end-position))))))
      (if (not alone)
          (list (cons beg end) nil)
        (goto-char pos)
        (let ((line (cons bol (min (point-max) (1+ (line-end-position)))))
              (top bol))
          (when (string-match-p "\\`[ \t]*>" (buffer-substring-no-properties bol beg))
            (goto-char bol)
            ;; Up to the block's start, or to the link of the quote before.
            (while (and (= (forward-line -1) 0)
                        (looking-at "[ \t]*>")
                        (not (string-match-p "](.*#page=" (buffer-substring-no-properties
                                                          (point) (line-end-position)))))
              (setq top (point))))
          (list line (and (< top bol) (cons top (cdr line)))))))))

(defun documents-backlink--candidates ()
  "Everything `a d' can remove, each (:page :rects) and what it is."
  (append
   (when (fboundp 'documents-highlight--list)
     (cl-loop for one in (with-demoted-errors "Highlights not read: %S"
                           (documents-highlight--list))
              collect (list :page (plist-get one :page) :rects (plist-get one :rects)
                            :highlight one)))
   (cl-loop for link in (documents-backlink--links)
            for areas = (plist-get link :areas)
            for page = (if areas (car (car areas)) (plist-get link :page))
            collect (list :page page
                          :rects (cl-loop for (p rect) in areas when (= p page) collect rect)
                          :backlink link))
   (cl-loop for (page rect) in documents-backlink--pending
            collect (list :page page :rects (list rect) :pending (list page rect)))))

(defun documents-backlink--name (one)
  "ONE candidate as a line to choose it by."
  (let ((link (plist-get one :backlink))
        (highlight (plist-get one :highlight)))
    (format "p.%d  %s" (plist-get one :page)
            (cond (highlight (format "高亮  %s" (string-replace "\n" " " (plist-get highlight :contents))))
                  (link (format "反向 ← %s  %s" (file-name-base (plist-get link :note))
                                (plist-get link :text)))
                  (t (format "反向（未贴进笔记）  %s"
                             (or (documents-backlink--quote (list (plist-get one :pending))) "")))))))

(defun documents-backlink--candidate (all)
  "The one meant: at the selection or caret, else by label, else from a list."
  (setq documents-backlink--links 'unread)
  (documents--paint-marks)
  (let* ((every (or (documents-backlink--candidates) (user-error "No highlight or backlink")))
         (at (and (not all) (fboundp 'documents-highlight--selection)
                  (cl-loop for (page _ rects) in (documents-highlight--selection)
                           append (documents-highlight--touching every page rects))))
         (at (or at
                 (and (not all) (bound-and-true-p documents-caret--pos)
                      (fboundp 'documents-highlight--touching)
                      (pcase-let ((`(,x ,y) (documents-caret--center documents-caret--pos)))
                        (documents-highlight--touching
                         every (car documents-caret--pos) (list (list x y (+ x 0.1) (+ y 0.1))))))))
         (seen (or at (and (not all) (featurep 'documents-flash)
                           (ignore-errors
                             (let ((spans (documents-flash--spans)))
                               (cl-remove-if-not
                                (lambda (one)
                                  (and (plist-get one :rects)
                                       (documents-flash--visible (plist-get one :page)
                                                                 (car (plist-get one :rects)) spans)))
                                every)))))))
    (cond
     ((and seen (not (cdr seen))) (car seen))
     ((and seen (featurep 'documents-flash) (cl-every (lambda (one) (plist-get one :rects)) seen))
      (documents-flash--read "Delete: " seen))
     (t (let* ((here (cl-remove-if-not (lambda (one) (= (plist-get one :page) documents--page)) every))
               (choices (cl-loop for one in (or seen (and (not all) here) every)
                                 for n from 1
                                 collect (cons (format "%s  #%d" (documents-backlink--name one) n) one))))
          (cdr (assoc (completing-read "Delete: " choices nil t) choices)))))))

(defun documents-backlink--delete-link (link)
  "Ask, then delete LINK from its note: what was done, or nil."
  (let ((buffer (find-file-noselect (plist-get link :note)))
        (done nil))
    (save-window-excursion
      ;; Show what is about to go.
      (switch-to-buffer-other-window buffer)
      (widen)
      (goto-char (plist-get link :pos))
      (pcase-let* ((`(,line ,quote) (documents-backlink--bounds (point)))
                   (clean (not (buffer-modified-p)))
                   (choice (car (read-multiple-choice
                                 (format "删除 %s 里的这条反链？" (buffer-name))
                                 (append '((?l "只删链接"))
                                         (and quote '((?q "连引文一起删")))
                                         '((?n "取消"))))))
                   (bounds (pcase choice (?l line) (?q quote))))
        (when bounds
          (delete-region (car bounds) (cdr bounds))
          ;; Saved only if nothing else was waiting to be.
          (when clean (save-buffer))
          (setq done (if clean "已删除并保存" "已删除；笔记还有别的改动，请自己保存")))))
    done))

(defun documents-backlink-delete (&optional all)
  "Delete a highlight or a backlink, after asking; with ALL, choose from every one."
  (interactive "P" documents-mode)
  (when-let* ((one (documents-backlink--candidate all)))
    (let* ((highlight (plist-get one :highlight))
           (link (plist-get one :backlink))
           (done
            (cond
             (link (documents-backlink--delete-link link))
             ((y-or-n-p (format "删除%s「%s」？"
                                (if highlight "写进 PDF 的高亮" "临时高亮")
                                (truncate-string-to-width (documents-backlink--name one) 60 nil nil t)))
              (if highlight
                  (documents-highlight--write
                   "delete" :targets (vector (list :page (plist-get highlight :page)
                                                   :id (plist-get highlight :id))))
                (setq documents-backlink--pending
                      (remove (plist-get one :pending) documents-backlink--pending)))
              "已删除"))))
      (when done
        (setq documents-backlink--current nil)
        (documents-backlink--done)
        (documents-backlink-refresh))
      (message "%s" (or done "已取消")))))

;;;; The preview

(defcustom documents-backlink-preview t
  "Whether `a l' shows the passage beside the list.
It needs `romacs-complete-mode'."
  :type 'boolean :group 'documents)

(defcustom documents-backlink-preview-size '(60 . 16)
  "The preview's largest size, (COLUMNS . LINES)."
  :type '(cons integer integer) :group 'documents)

(defvar-local documents-backlink--previewing nil
  "In the list's minibuffer: (DOCUMENT CHOICES).")
(defvar-local documents-backlink--shown nil "The entry last drawn.")

(declare-function romacs-complete--candidate "romacs-complete" (&optional hl))
(declare-function romacs-complete--preview-draw "romacs-complete" (image placement))
(defvar romacs-complete--layer)
(defvar romacs-complete--preview-state)

(defun documents-backlink--dark-p (document)
  "Whether DOCUMENT's pages are shown inverted."
  (with-current-buffer document
    (if (boundp 'documents-night-mode)
        ;; documents-night-mode.el takes `i' over, so it knows best.
        (symbol-value 'documents-night-mode)
      (or (bound-and-true-p documents--inverted) (bound-and-true-p documents-invert)))))

(defconst documents-backlink--dark-filter
  (concat "<filter id=\"dark\" color-interpolation-filters=\"sRGB\">"
          "<feColorMatrix type=\"matrix\" values=\""
          "0.574 -1.430 -0.144 0 1 "
          "-0.426 -0.430 -0.144 0 1 "
          "-0.426 -1.430 0.856 0 1 "
          "0 0 0 1 0\"/></filter>")
  "Lightness inverted and hues kept, near what Romacs does to a page.
It is an inversion followed by a half turn of the hues.")

(defun documents-backlink--picture (document page rects width height)
  "An image of DOCUMENT's PAGE around RECTS, the passage tinted.
It fits WIDTH by HEIGHT pixels."
  (let ((file (make-temp-file "documents-backlink-" nil ".png")))
    (unwind-protect
        (let* ((crop (list 0.0 (max 0.0 (- (apply #'min (mapcar #'cadr rects)) 160))
                           ;; Clipped to the page, so this is all of its width.
                           100000.0 (+ (apply #'max (mapcar (lambda (r) (nth 3 r)) rects)) 160)))
               (info (with-current-buffer document
                       (documents-query (list 'picture page width file crop))))
               (wide (plist-get info :width))
               (high (plist-get info :height)))
          (pcase-let* ((`(,left ,top ,right ,_) (plist-get info :area))
                       (scale (/ wide (float (- right left)))))
            (create-image
             (concat
              (format "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" width=\"%d\" height=\"%d\">" wide high)
              (if (documents-backlink--dark-p document) documents-backlink--dark-filter "")
              (format "<image width=\"%d\" height=\"%d\"%s xlink:href=\"data:image/png;base64,%s\"/>"
                      wide high
                      (if (documents-backlink--dark-p document) " filter=\"url(#dark)\"" "")
                      (with-temp-buffer
                        (set-buffer-multibyte nil)
                        (insert-file-contents-literally file)
                        (base64-encode-string (buffer-string) t)))
              (mapconcat (pcase-lambda (`(,x0 ,y0 ,x1 ,y1))
                           (format "<rect x=\"%.1f\" y=\"%.1f\" width=\"%.1f\" height=\"%.1f\" fill=\"#ff8c00\" fill-opacity=\"0.35\"/>"
                                   (* scale (- x0 left)) (* scale (- y0 top))
                                   (* scale (- x1 x0)) (* scale (- y1 y0))))
                         rects "")
              "</svg>")
             'svg t :scale 1 :max-width width :max-height height)))
      (delete-file file))))

(defun documents-backlink--placement (panel)
  "The preview's (ANCHOR COLUMNS LINES), beside PANEL or else below it."
  (let* ((root (frame-parent panel))
         (cw (frame-char-width root))
         (ch (frame-char-height root))
         (at (frame-position panel))
         (beside (+ (car at) (frame-pixel-width panel) 12))
         (side (>= (/ (- (frame-native-width root) beside 24) cw) 40))
         (left (if side beside (car at)))
         (top (if side (cdr at) (+ (cdr at) (frame-pixel-height panel) 12)))
         (columns (min (car documents-backlink-preview-size)
                       (/ (- (frame-native-width root) left 24) cw)))
         (lines (min (cdr documents-backlink-preview-size)
                     (/ (- (frame-native-height root) top 24) ch))))
    (when (and (>= columns 16) (>= lines 4))
      (list (cons left top) columns lines))))

(defun documents-backlink--preview (other &rest args)
  "In the list's minibuffer, draw the current passage; else call OTHER.
For `romacs-complete--preview', called with ARGS."
  (if (not documents-backlink--previewing)
      (apply other args)
    (with-demoted-errors "Preview: %S"
      (pcase-let* ((`(,document ,choices) documents-backlink--previewing)
                   (entry (cdr (assoc (romacs-complete--candidate) choices)))
                   (panel romacs-complete--layer)
                   (placement (and entry panel (documents-backlink--placement panel))))
        (when (and placement (not (eq entry documents-backlink--shown)))
          (setq documents-backlink--shown entry)
          (let ((root (frame-parent panel)))
            (romacs-complete--preview-draw
             (documents-backlink--picture
              document (plist-get entry :page) (plist-get entry :rects)
              (* (1- (nth 1 placement)) (frame-char-width root))
              (* (nth 2 placement) (frame-char-height root)))
             placement))
          ;; So that leaving the minibuffer takes the card down.
          (setq romacs-complete--preview-state t))))))

(with-eval-after-load 'romacs-complete
  (advice-add 'romacs-complete--preview :around #'documents-backlink--preview))

;;;; The list

(defun documents-backlink--quote (areas)
  "The page's text under the first page of AREAS, or nil."
  (let* ((page (car (car areas)))
         (rects (cl-loop for (p rect) in areas when (= p page) collect rect)))
    (pcase-let ((`(,x0 ,y0 ,_ ,y1) (car rects))
                (`(,_ ,v0 ,u1 ,v1) (car (last rects))))
      (ignore-errors
        (plist-get (documents-query (list 'select page (+ x0 0.05) (/ (+ y0 y1) 2.0)
                                          (- u1 0.05) (/ (+ v0 v1) 2.0)))
                   :text)))))

(defun documents-backlink--entry (page y tag text areas rects)
  "A line of the list: PAGE, TAG and TEXT, going Y down, colouring AREAS.
RECTS are the passage's on PAGE, for the preview."
  (list :page page :y y :areas areas :rects rects
        :name (format "p.%-4d %s  %s" page tag
                      (truncate-string-to-width
                       (string-trim (replace-regexp-in-string "[ \t\n]+" " " (or text "")))
                       70 nil nil t))))

(defun documents-backlink--entries ()
  "The PDF's own highlights and the backlinks, in reading order."
  (sort
   (append
    ;; documents-highlight.el's, when it is loaded and can read the file.
    (when (fboundp 'documents-highlight--list)
      (cl-loop for one in (with-demoted-errors "Highlights not read: %S"
                            (documents-highlight--list))
               collect (documents-backlink--entry
                        (plist-get one :page) (nth 1 (car (plist-get one :rects)))
                        "高亮" (plist-get one :contents) nil (plist-get one :rects))))
    (cl-loop for areas in (documents-backlink--passages)
             for (page rect) = (car areas)
             for key = (documents-backlink--key (car areas))
             for link = (cl-find-if (lambda (l)
                                      (and (plist-get l :areas)
                                           (equal key (documents-backlink--key (car (plist-get l :areas))))))
                                    (documents-backlink--links))
             collect (documents-backlink--entry
                      page (nth 1 rect)
                      (if link
                          (format "反向 ← %s" (file-name-base (plist-get link :note)))
                        "反向（未贴进笔记）")
                      (or (documents-backlink--quote areas) (plist-get link :text))
                      areas
                      (cl-loop for (p r) in areas when (= p page) collect r))))
   (lambda (a b)
     (if (= (plist-get a :page) (plist-get b :page))
         (< (plist-get a :y) (plist-get b :y))
       (< (plist-get a :page) (plist-get b :page))))))

(defun documents-backlink-list ()
  "Choose a highlight or a backlinked passage, and go to it."
  (interactive nil documents-mode)
  (setq documents-backlink--links 'unread)
  (let ((entry (documents-backlink--choose-passage
                "Highlight: " (or (documents-backlink--entries)
                                  (user-error "No highlight or backlink")))))
    (setq documents-backlink--current (plist-get entry :areas))
    (documents--paint-marks)
    (documents-goto-page (plist-get entry :page) (plist-get entry :y) t)))

(declare-function documents-highlight--show-note "documents-highlight" (one))
(declare-function documents-pick "documents-pick" (prompt candidates preview))

(defun documents-backlink--choose-passage (prompt entries)
  "One of ENTRIES, each (:name :page :rects), read after PROMPT.
A floating list with the passage drawn beside it."
  (require (quote documents-pick))
  (let ((document (current-buffer)))
    (or (documents-pick
     (string-trim-right prompt "[: ]+")
     (cl-loop for entry in entries
              for n from 1
              collect (cons (format "%s  #%d" (plist-get entry :name) n) entry))
     (when documents-backlink-preview
       (lambda (entry width height)
         (documents-backlink--picture document (plist-get entry :page)
                                      (plist-get entry :rects) width height))))
        ;; Cancelled: quit, as `completing-read' does.
        (signal 'quit nil))))

;;;; Searching

(defconst documents-backlink--most-hits 500 "The most matches one list holds.")

(defun documents-backlink--hits (text)
  "Every match of TEXT in the document, each (PAGE RECT), up to a limit."
  (let ((first 1) (found nil) (count 0))
    (while (and (<= first documents--pages) (< count documents-backlink--most-hits))
      (let ((hits (documents-query (list 'search first (min documents--pages (+ first 63)) text))))
        (setq found (nconc found (copy-sequence hits))
              count (+ count (length hits))
              first (+ first 64))))
    (seq-take found documents-backlink--most-hits)))

(defun documents-backlink--line-at (lines rect)
  "The text of the one of LINES, each (TEXT BOX), that RECT is on."
  (let ((middle (/ (+ (nth 1 rect) (nth 3 rect)) 2.0)))
    (car (cl-find-if (pcase-lambda (`(,_ (,x0 ,y0 ,x1 ,y1)))
                       (and (<= y0 middle y1) (< (nth 0 rect) x1) (> (nth 2 rect) x0)))
                     lines))))

(defun documents-backlink-search-list (text)
  "List every match of TEXT with its page shown beside, and go to one."
  (interactive (list (read-string (format-prompt "Search all" documents--sought) nil nil documents--sought))
               documents-mode)
  (when (string-empty-p text) (user-error "Nothing to search for"))
  (setq documents--sought text)
  (message "Searching...")
  (let* ((cache (make-hash-table))
         (entries (cl-loop for (page rect) in (or (documents-backlink--hits text)
                                                  (user-error "No %s" text))
                           for lines = (or (gethash page cache)
                                           (puthash page (plist-get (documents-query (list 'words page)) :lines)
                                                    cache))
                           collect (list :page page :rects (list rect)
                                         :name (format "p.%-4d %s" page
                                                       (or (documents-backlink--line-at lines rect) text)))))
         (entry (documents-backlink--choose-passage (format "%s (%d): " text (length entries)) entries)))
    (documents-mark (list (list (plist-get entry :page) (car (plist-get entry :rects)))))))

(defun documents-backlink-search ()
  "Search as `documents-search' does; C-t in the prompt lists every match."
  (interactive nil documents-mode)
  (let* ((list-all nil)
         (text (minibuffer-with-setup-hook
                   (:append (lambda ()
                              (let ((map (make-sparse-keymap)))
                                (set-keymap-parent map (current-local-map))
                                (keymap-set map "C-t" (lambda () (interactive)
                                                        (setq list-all t)
                                                        (exit-minibuffer)))
                                (use-local-map map))))
                 (read-string (format-prompt "Search (C-t: list all)" documents--sought)))))
    (when (string-empty-p text)
      (setq text (or documents--sought (user-error "Nothing to search for"))))
    (if list-all
        (documents-backlink-search-list text)
      (documents-search text))))

;;;; Labels, `f'

(defun documents-backlink--note-text (link)
  "The whole text of LINK's note, unsaved changes included."
  (with-temp-buffer
    (let* ((note (plist-get link :note))
           (visiting (find-buffer-visiting note)))
      (if visiting
          (insert (with-current-buffer visiting
                    (save-restriction (widen) (buffer-substring-no-properties (point-min) (point-max)))))
        (insert-file-contents note)))
    (buffer-string)))

(defun documents-backlink--start (pos)
  "Where to start showing a note linked at POS: its heading, or a few above."
  (save-excursion
    (goto-char (min (point-max) pos))
    (forward-line -6)
    (let ((far (point)))
      (goto-char (min (point-max) pos))
      (if (re-search-backward "^#+ " far t) (point) far))))

(defun documents-backlink--scroll (window lines)
  "Scroll the card in WINDOW by LINES screen lines."
  (when (window-live-p window)
    (with-current-buffer (window-buffer window)
      (save-excursion
        (goto-char (window-start window))
        (vertical-motion lines window)
        ;; Not past the last line.
        (when (eobp) (vertical-motion -1 window))
        (set-window-start window (point))
        (set-window-point window (point))))))

(defconst documents-backlink--scrolling
  '((down . 1) (up . -1) (?j . 1) (?k . -1) (?\C-n . 1) (?\C-p . -1)
    (next . 12) (prior . -12) (?\s . 12) (?\d . -12)
    (wheel-down . 3) (wheel-up . -3) (mouse-5 . 3) (mouse-4 . -3))
  "The keys that scroll a note's card, and by how many lines.")

(defun documents-backlink--read-key ()
  "Read a key; a mouse event comes back as its symbol."
  (let ((key (read-key)))
    (if (consp key) (car key) key)))

(defun documents-backlink--peek (link)
  "Show LINK's note in a card, at the link; o or RET opens the note."
  (let ((card (get-buffer-create " *documents-backlink-note*"))
        (text (documents-backlink--note-text link))
        (start nil)
        (window nil)
        (key nil))
    (with-current-buffer card
      (let ((inhibit-read-only t))
        (erase-buffer)
        (when (fboundp 'romacs-markdown-mode)
          (delay-mode-hooks (romacs-markdown-mode)))
        (insert text)
        (font-lock-ensure)
        (setq start (documents-backlink--start (plist-get link :pos)))
        (setq-local mode-line-format nil cursor-type nil truncate-lines nil
                    header-line-format (format " %s    ↑↓ 滚动  o 打开  q 关闭"
                                               (file-name-nondirectory (plist-get link :note))))
        (goto-char start)))
    (unwind-protect
        (progn
          (let ((lines (min 18 (with-current-buffer card (count-lines (point-min) (point-max))))))
            (if (fboundp 'romacs-layer-show)
                (romacs-layer-show card :position 'center :columns 72 :lines (+ lines 2) :max-lines 20)
              (documents-float-show card 72 (+ lines 2))))
          (setq window (get-buffer-window card t))
          (when window
            (set-window-start window start)
            (set-window-point window start))
          ;; Key repeat can outrun a child frame's redisplay.  Take every key
          ;; already waiting, scroll by their sum once, and only then redraw.
          (catch 'done
            (while t
              (setq key (documents-backlink--read-key))
              (let ((lines 0))
                (while (assq key documents-backlink--scrolling)
                  (cl-incf lines (cdr (assq key documents-backlink--scrolling)))
                  (setq key (and (input-pending-p) (documents-backlink--read-key))))
                (unless (zerop lines)
                  (documents-backlink--scroll window lines))
                (when key (throw 'done nil))))))
      (if (fboundp 'romacs-layer-hide)
          (romacs-layer-hide card)
        (documents-float-hide card)))
    (cond
     ((memq key '(?o ?\r return)) (documents-backlink--visit link))
     ((memq key '(?q ?\e ?\C-g escape)))
     ;; Anything else closes the card and does what it does.
     (t (push key unread-command-events)))))

(defun documents-backlink-flash ()
  "Label links, highlights and backlinks in view; follow, read or peek one."
  (interactive nil documents-mode)
  (setq documents-backlink--links 'unread)
  (documents--paint-marks)
  (let* ((spans (documents-flash--spans))
         (targets (append (documents-flash--links spans)
                          (documents-flash--highlights spans)
                          (documents-backlink--in-view))))
    (unless targets (user-error "No link, highlight or backlink in view"))
    (when-let* ((one (documents-flash--read "Jump: " targets)))
      (cond ((plist-get one :backlink) (documents-backlink--peek (plist-get one :backlink)))
            ((plist-get one :link) (documents--follow (plist-get one :link)))
            (t (documents-highlight--show-note one))))))

;; A link, a highlight and a backlink often cover the same words, so their
;; labels are told apart: a link's is before the passage, the others' after
;; it, a backlink's in the backlink's colour.
(defun documents-backlink--after-p (choice)
  "Whether CHOICE, (LABEL . TARGET), is labelled after its passage: a
highlight or a backlink, not a link or a line `s' jumps to."
  (let ((target (cdr choice)))
    (and (car choice)
         (or (plist-get target :backlink)
             (not (or (plist-get target :link) (plist-get target :pos)))))))

(defun documents-backlink--labels (build choices typed)
  "Call BUILD, `documents-flash--build', on CHOICES and TYPED, adding
the labels that go after their passage."
  (let* ((marks (funcall build (cl-remove-if #'documents-backlink--after-p choices) typed))
         (unit (/ documents-flash-dot (float documents-flash--scale)))
         (colour (append (butlast (documents-backlink--color 'documents-backlink)) '(1.0)))
         (boxes nil))
    (pcase-dolist (`(,label . ,target) (cl-remove-if-not #'documents-backlink--after-p choices))
      (when (string-prefix-p typed label)
        (let* ((page (plist-get target :page))
               (last (car (last (plist-get target :rects))))
               (size (documents-flash--label-size label))
               (x (+ (nth 2 last) unit))
               (y (max 0.0 (- (nth 1 last) (* 0.5 unit (cdr size))))))
          ;; Two on one passage stand side by side.
          (while (member (list page x y) boxes)
            (setq x (+ x (* unit (1+ (car size))))))
          (push (list page x y) boxes)
          (let ((drawn (documents-flash--draw page x y label unit)))
            ;; The first mark is the box behind the letters.
            (when (plist-get target :backlink)
              (setf (nth 2 (car drawn)) colour))
            (setq marks (append marks drawn))))))
    marks))

(with-eval-after-load 'documents-flash
  (advice-add 'documents-flash--build :around #'documents-backlink--labels))

;; documents-flash.el's `f', with the backlinks added.
(with-eval-after-load 'documents-flash
  (advice-add 'documents-flash :override #'documents-backlink-flash))

;;;; From a note

(defun documents-backlink--follow (dest)
  "Open DEST and mark its passage, if it is a link with one.  For
`romacs-markdown-follow-link-functions'."
  (pcase (documents-backlink--parse dest)
    (`(,path ,_ ,(and areas (pred consp)))
     (let ((file (documents-backlink--file path default-directory)))
       (when (file-exists-p file)
         (pop-to-buffer (find-file-noselect file) '((display-buffer-reuse-window
                                                     display-buffer-use-some-window)
                                                    (inhibit-same-window . t)))
         (documents-mark areas)
         t)))))

;;; Following from Markdown in stock Emacs

(defun documents-backlink--url-at-point ()
  "The destination of the Markdown link `[text](dest)' at point, or nil."
  (or (and (fboundp 'markdown-link-url) (ignore-errors (markdown-link-url)))
      (save-excursion
        (let ((origin (point)) url)
          (beginning-of-line)
          (while (and (not url) (re-search-forward "\\[[^]\n]*\\](<?\\([^)>\n]+\\)>?)" (line-end-position) t))
            (when (<= (match-beginning 0) origin (match-end 0))
              (setq url (match-string-no-properties 1))))
          url))))

;;;###autoload
(defun documents-backlink-follow-at-point ()
  "Open the PDF the Markdown link at point names, with its passage marked.
Works in any buffer holding `[text](file:///x.pdf#page=3&rect=...)'.  With
`markdown-mode', `markdown-follow-link-at-point' (RET, C-c C-o) does this
too for such links, once documents-backlink is loaded."
  (interactive)
  (let ((dest (documents-backlink--url-at-point)))
    (unless (and dest (documents-backlink--follow dest))
      (user-error "No link to a PDF passage here"))))

(defun documents-backlink--markdown-follow (&rest _)
  "Take links to PDF passages for `markdown-follow-link-at-point'."
  (when-let* ((dest (documents-backlink--url-at-point)))
    (documents-backlink--follow dest)))

(with-eval-after-load 'markdown-mode
  (advice-add 'markdown-follow-link-at-point :before-until #'documents-backlink--markdown-follow))

;;;; Keys and hooks

(keymap-set documents-mode-map "C-s" #'documents-backlink-search)
(keymap-set documents-mode-map "C-t" #'documents-backlink-search-list)
(keymap-set documents-mode-map "a y" #'documents-backlink-copy)
(keymap-set documents-mode-map "a Y" #'documents-backlink-send)
(keymap-set documents-mode-map "a o" #'documents-backlink-open)
(keymap-set documents-mode-map "a l" #'documents-backlink-list)
;; documents-highlight.el takes `a l' and `a d'; these do both kinds.
(keymap-set documents-mode-map "a d" #'documents-backlink-delete)
(with-eval-after-load 'documents-highlight
  (keymap-set documents-mode-map "a l" #'documents-backlink-list)
  (keymap-set documents-mode-map "a d" #'documents-backlink-delete))
(keymap-set documents-mode-map "a r" #'documents-backlink-refresh)

(advice-add 'documents--paint-marks :around #'documents-backlink--paint)
(advice-add 'documents-quit-or-cancel :before #'documents-backlink--unmark)
(add-hook 'after-save-hook #'documents-backlink--saved)
(add-hook 'romacs-markdown-follow-link-functions #'documents-backlink--follow)

(provide 'documents-backlink)
;;; documents-backlink.el ends here
