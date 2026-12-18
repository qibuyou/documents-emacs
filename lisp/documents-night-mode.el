;;; documents-night-mode.el --- Night mode for documents  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `documents-night-mode', after `vellumory-night-mode': show one
;; document's pages dark, their colours' lightness inverted and hues kept.
;; It works beside Romacs's documents.el without changing the file:
;;
;;   (add-to-list 'load-path "/path/to/this/directory")
;;   (with-eval-after-load 'documents (require 'documents-night-mode))
;;
;; It takes over `documents-toggle-invert', so `i' toggles the mode.  It
;; relies on documents.el's internals, `documents--id', `documents--show'
;; and `documents-toggle-invert', so a change to those may break it.

;;; Code:

(require 'documents)

(declare-function documents-view--invert "documents-view" (id flag))
(declare-function documents--show "documents" ())
(defvar documents--id)
(defvar documents--inverted)

;;;###autoload
(define-minor-mode documents-night-mode
  "Show this document's pages dark, for reading at night or beside a dark theme.
Each colour's lightness is inverted and its hue kept.  Other documents
keep their colours."
  :lighter " Night"
  :interactive (documents-mode)
  (unless (derived-mode-p 'documents-mode)
    (setq documents-night-mode nil)
    (user-error "Not in a document"))
  (documents-night-mode--apply))

(defun documents-night-mode--apply (&rest _)
  "Send this buffer's view the colours `documents-night-mode' says.
With no view, do nothing: this runs again once `documents--show' makes one."
  (when documents--id
    (documents-view--invert documents--id documents-night-mode)))

(defun documents-night-mode--toggle ()
  "Toggle `documents-night-mode'."
  (documents-night-mode 'toggle))

(defun documents-night-mode--init ()
  "Turn the mode on in a document that is already shown dark."
  (when (or documents-invert documents--inverted) (documents-night-mode 1)))

(defun documents-night-mode-unload-function ()
  "Give documents.el back its own behaviour."
  (advice-remove 'documents--show #'documents-night-mode--apply)
  (advice-remove 'documents-toggle-invert #'documents-night-mode--toggle)
  (remove-hook 'documents-mode-hook #'documents-night-mode--init)
  nil)

(advice-add 'documents--show :after #'documents-night-mode--apply)
(advice-add 'documents-toggle-invert :override #'documents-night-mode--toggle)
(add-hook 'documents-mode-hook #'documents-night-mode--init)

;; Documents already open when this loads.
(dolist (buffer (buffer-list))
  (with-current-buffer buffer
    (when (derived-mode-p 'documents-mode)
      (documents-night-mode--init))))

(provide 'documents-night-mode)
;;; documents-night-mode.el ends here
