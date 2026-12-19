;;; documents-flashtex.el --- Show flashtex.el's live LaTeX preview in documents  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; flashtex.el (https://github.com/vale981/flashtex.el) typesets a LaTeX
;; document incrementally while you type and shows the result in its own
;; viewer, an external GTK program.  This file lets the Emacs buffer of
;; documents show it instead:
;;
;;   (use-package documents-flashtex
;;     :after (documents flashtex)
;;     :config (documents-flashtex-mode 1))
;;
;; then `M-x flashtex-mode' in a LaTeX buffer as usual.  After every compile
;; flashtex.el publishes the whole PDF (preview.pdf in its private copy of
;; the project) and tells its viewer; here that tells a documents buffer,
;; which reloads the file and keeps its place.
;;
;;   Forward search   `C-c C-v' in the LaTeX buffer (flashtex's own command)
;;                    goes to the page and marks the line's glyphs.
;;   Inverse search   `C-c C-v' in the preview, with some text selected
;;                    (drag, or double-click a word): visits the source of
;;                    the selection.  Without a selection, of the top of the
;;                    window.
;;
;; What this does not do: flashtex's own viewer also draws each page the
;; moment the engine sends it, before the compile ends.  Here a page arrives
;; when the compile has finished, so the preview trails the keystroke by the
;; compile's time, not by tens of milliseconds.  The viewer's crop (`c') and
;; its zathurarc keys do not exist here; documents' keys and options apply.

;;; Code:

(require 'cl-lib)
(require 'documents)

(declare-function flashtex--session-pdf "flashtex" (session))
(declare-function flashtex--inverse "flashtex" (session page x y))
(declare-function flashtex--goto-source "flashtex" (file line column))

(defgroup documents-flashtex nil "flashtex.el previews in documents." :group 'documents)

(defcustom documents-flashtex-display-action
  '((display-buffer-reuse-window display-buffer-pop-up-window) (inhibit-same-window . t))
  "How the preview's window is made when there is none."
  :type 'sexp :group 'documents-flashtex)

(defvar documents-flashtex--buffers nil
  "Alist (SESSION . BUFFER): the documents buffer showing each session.")

(defvar-local documents-flashtex--session nil "In a preview buffer: its flashtex session.")

(defun documents-flashtex--buffer (session pdf)
  "The documents buffer of SESSION showing PDF, made if needed."
  (let ((buffer (cdr (assq session documents-flashtex--buffers))))
    (when (and (buffer-live-p buffer)
               (not (equal (buffer-local-value 'buffer-file-name buffer) pdf)))
      (kill-buffer buffer)
      (setq buffer nil))
    (unless (buffer-live-p buffer)
      (setq buffer (find-file-noselect pdf t))
      (with-current-buffer buffer (setq documents-flashtex--session session))
      (setf (alist-get session documents-flashtex--buffers) buffer))
    buffer))

(defun documents-flashtex--display (buffer)
  "Show BUFFER in a window unless one shows it, without taking the selection."
  (unless (get-buffer-window buffer t)
    (display-buffer buffer documents-flashtex-display-action)))

(defun documents-flashtex--show (session message)
  "Show the published preview of SESSION.\nMESSAGE is flashtex's plist (:pdf :pages :page :focus)."
  (let* ((pdf (plist-get message :pdf))
         (focus (let ((f (plist-get message :focus))) (and (vectorp f) (append f nil))))
         (page (1+ (or (plist-get message :page) 0)))
         (fresh (not (buffer-live-p (cdr (assq session documents-flashtex--buffers)))))
         (buffer (documents-flashtex--buffer session pdf)))
    (with-current-buffer buffer
      (unless fresh
        ;; The file under the buffer was replaced: read it again, keeping the place.
        (let ((inhibit-message t)) (revert-buffer t t t)))
      (when focus
        (documents-goto-page page (nth 1 focus) t)))
    (documents-flashtex--display buffer)))

(defun documents-flashtex--mark (session message)
  "Forward search: MESSAGE is flashtex's (:page :mark RECT) for SESSION."
  (let ((pdf (flashtex--session-pdf session)))
    (when pdf
      (let ((buffer (documents-flashtex--buffer session pdf))
            (rect (append (plist-get message :mark) nil))
            (page (1+ (plist-get message :page))))
        (documents-flashtex--display buffer)
        (with-current-buffer buffer
          (documents-mark (list (list page rect))))))))

(defun documents-flashtex--send (session object)
  "Stand in for flashtex's `flashtex--viewer-send': OBJECT goes to the preview."
  (cond ((plist-get object :pdf) (documents-flashtex--show session object))
        ((and (plist-get object :mark) (plist-member object :page))
         (documents-flashtex--mark session object))))

(defun documents-flashtex--open (session)
  "Stand in for `flashtex--open-viewer': show SESSION's preview if it has one."
  (when-let* ((pdf (flashtex--session-pdf session)))
    (documents-flashtex--display (documents-flashtex--buffer session pdf))))

;;;###autoload
(defun documents-flashtex-inverse-search ()
  "Visit the LaTeX source of the selection, or of the top of the window."
  (interactive nil documents-mode)
  (let ((session (or documents-flashtex--session (user-error "Not a FlashTeX preview"))))
    (pcase-let* ((sel documents--selection)
                 (rect (car (plist-get sel :rects)))
                 (`(,page ,x ,y)
                  (if rect
                      (list (plist-get sel :page) (nth 0 rect) (/ (+ (nth 1 rect) (nth 3 rect)) 2.0))
                    (list documents--page 72.0 (or documents--top 0.0)))))
      (if-let* ((source (flashtex--inverse session (1- page) x y)))
          (apply #'flashtex--goto-source source)
        (user-error "No source for this position")))))

;;;###autoload
(define-minor-mode documents-flashtex-mode
  "Show flashtex.el previews in documents instead of flashtex's own viewer."
  :global t :group 'documents-flashtex
  (cond
   (documents-flashtex-mode
    (require 'flashtex)
    (advice-add 'flashtex--viewer-send :override #'documents-flashtex--send)
    (advice-add 'flashtex--open-viewer :override #'documents-flashtex--open)
    (define-key documents-mode-map (kbd "C-c C-v") #'documents-flashtex-inverse-search))
   (t
    (advice-remove 'flashtex--viewer-send #'documents-flashtex--send)
    (advice-remove 'flashtex--open-viewer #'documents-flashtex--open)
    (define-key documents-mode-map (kbd "C-c C-v") nil))))

(provide 'documents-flashtex)
;;; documents-flashtex.el ends here
