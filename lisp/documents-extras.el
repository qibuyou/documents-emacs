;;; documents-extras.el --- Load all of documents' optional parts  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; One `require' for the parts that are not loaded with `documents': caret
;; mode, flash labels, highlights, backlinks, night mode and the floating
;; cards.  They bind their keys in `documents-mode-map'.
;;
;;   (with-eval-after-load 'documents (require 'documents-extras))

;;; Code:

(require 'documents)
(require 'documents-float)
(require 'documents-pick)
(require 'documents-caret)
(require 'documents-flash)
(require 'documents-highlight)
(require 'documents-night-mode)
(require 'documents-backlink)

(provide 'documents-extras)
;;; documents-extras.el ends here
