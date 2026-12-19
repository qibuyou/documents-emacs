;;; documents-float.el --- Floating cards for documents  -*- lexical-binding:t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; A centered card in a child frame, made the way egfx-browser makes its
;; popups (egfx-browser-popup.el): an undecorated, unfocusable child frame
;; above its parent, kept hidden and reused rather than deleted, and followed
;; by `egfx-refresh' so that egfx's native windows (the GPU page view) stack
;; correctly under it.  No other package is needed.
;;
;; `documents-float-show' shows a buffer in the card, `documents-float-hide'
;; takes it down.  Without a graphic display a normal window is used.
;; Used by `documents-pick' (a l, C-t), `documents-highlight-peek' (a p) and
;; the note card of `documents-backlink'.

;;; Code:

(require 'cl-lib)

(declare-function egfx-refresh "egfx")
(declare-function color-name-to-rgb "color")
(declare-function color-rgb-to-hex "color")
(defvar documents-night-mode)
(require 'color)

(defgroup documents-float nil "Floating cards for documents." :group 'documents)

(defcustom documents-float-columns 72 "Width of a card, in columns." :type 'integer)
(defcustom documents-float-max-lines 20 "Height of a card, at most, in lines." :type 'integer)
(defcustom documents-float-background nil
  "Background of a card, or nil to take it from the theme.\nNil gives the default background, a little lighter or darker."
  :type '(choice (const nil) string))
(defcustom documents-float-foreground nil
  "Text color of a card, or nil for the theme's."
  :type '(choice (const nil) string))
(defcustom documents-float-border nil
  "Border color of a card, or nil to blend the theme's two colors."
  :type '(choice (const nil) string))

(defun documents-float--colors (parent)
  "The card's (BACKGROUND FOREGROUND BORDER) on frame PARENT.
They follow the theme; a night-mode document gets a dark card too."
  (let* ((fg0 (or (face-foreground 'default parent) "#222222"))
         (bg0 (or (face-background 'default parent) "#ffffff"))
         (dark (or (eq (frame-parameter parent 'background-mode) 'dark)
                   (bound-and-true-p documents-night-mode)))
         (rgb (lambda (c) (or (ignore-errors (color-name-to-rgb c)) '(0.5 0.5 0.5))))
         (mix (lambda (a b k)
                (apply #'color-rgb-to-hex
                       (append (cl-mapcar (lambda (x y) (+ (* x (- 1 k)) (* y k)))
                                          (funcall rgb a) (funcall rgb b))
                               '(2)))))
         (bg (or documents-float-background
                 (if dark (funcall mix (if (eq (frame-parameter parent 'background-mode) 'dark) bg0 "#000000") "#ffffff" 0.07)
                   (funcall mix bg0 "#000000" 0.04))))
         (fg (or documents-float-foreground
                 (if (and dark (not (eq (frame-parameter parent 'background-mode) 'dark))) "#e6e6e6" fg0))))
    (list bg fg (or documents-float-border (funcall mix bg fg 0.35)))))

(defvar documents-float--frame nil "The card's child frame, hidden between uses.")

(defun documents-float-available-p ()
  "Non-nil when a card can be a child frame."
  (and (display-graphic-p) (fboundp 'make-frame)))

(defun documents-float--refresh ()
  (when (fboundp 'egfx-refresh) (ignore-errors (egfx-refresh))))

(defcustom documents-float-fraction '(0.85 . 0.8)
  "The largest share of the parent frame a card takes, (WIDTH . HEIGHT).
A card is COLUMNS by LINES, but never bigger than this: with a large or
scaled font that many columns would not fit."
  :type '(cons number number))

(defun documents-float-resize (frame columns lines)
  "Size child FRAME to COLUMNS by LINES, within `documents-float-fraction'."
  (let* ((parent (frame-parent frame))
         (frame-resize-pixelwise t)
         (width (min (* columns (frame-char-width frame))
                     (floor (* (car documents-float-fraction) (frame-pixel-width parent)))))
         (height (min (* lines (frame-char-height frame))
                      (floor (* (cdr documents-float-fraction) (frame-pixel-height parent))))))
    (set-frame-size frame width height t)))

(defun documents-float--center (frame)
  "Position of child FRAME, centered in its parent, as (X . Y)."
  (let ((parent (frame-parent frame)))
    (cons (max 8 (/ (- (frame-pixel-width parent) (frame-pixel-width frame)) 2))
          (max 8 (/ (- (frame-pixel-height parent) (frame-pixel-height frame)) 3)))))

(defun documents-float--make-frame (parent)
  (let ((default-frame-alist nil)
        (window-system-default-frame-alist nil)
        (after-make-frame-functions nil)
        (before-make-frame-hook nil))
    (make-frame
     `((parent-frame . ,parent) (undecorated . t) (fullscreen . nil)
       (no-accept-focus . t) (no-focus-on-map . t) (no-other-frame . t)
       (skip-taskbar . t) (desktop-dont-save . t) (unsplittable . t)
       (no-special-glyphs . t) (minibuffer . nil) (visibility . nil)
       (cursor-type . nil)
       (font . ,(face-attribute 'default :font parent))
       (left-fringe . 8) (right-fringe . 8)
       (border-width . 0) (internal-border-width . 1) (child-frame-border-width . 1)
       (vertical-scroll-bars . nil) (horizontal-scroll-bars . nil)
       (menu-bar-lines . 0) (tool-bar-lines . 0) (tab-bar-lines . 0)
       (background-color . ,(nth 0 (documents-float--colors parent)))
       (foreground-color . ,(nth 1 (documents-float--colors parent)))
       (background-mode . ,(frame-parameter parent 'background-mode))
       (width . 40) (height . 5) (z-group . above)))))

(defun documents-float-frame (buffer)
  "The visible card showing BUFFER, or nil."
  (let ((frame documents-float--frame))
    (and (frame-live-p frame) (frame-visible-p frame)
         (eq (window-buffer (frame-root-window frame)) buffer)
         frame)))

(defun documents-float-show (buffer &optional columns lines)
  "Show BUFFER in a centered floating card; return its window.
The card is COLUMNS by LINES, at most `documents-float-max-lines' high."
  (if (not (documents-float-available-p))
      (display-buffer buffer)
    (when (fboundp 'documents-view--suspend-pixels) (documents-view--suspend-pixels))
    (let* ((parent (let ((f (selected-frame))) (or (frame-parent f) f)))
           (reuse (and (frame-live-p documents-float--frame)
                       (eq (frame-parent documents-float--frame) parent)))
           (frame (if reuse documents-float--frame
                    (when (frame-live-p documents-float--frame)
                      (delete-frame documents-float--frame))
                    (setq documents-float--frame (documents-float--make-frame parent))))
           (frame-resize-pixelwise nil)
           (window (progn
                     ;; A reused card may still be split (the picker does that).
                     (set-frame-parameter frame 'unsplittable t)
                     (delete-other-windows (frame-first-window frame))
                     (frame-root-window frame))))
      (set-window-dedicated-p window nil)
      (set-window-buffer window buffer)
      (set-window-dedicated-p window t)
      (set-window-parameter window 'no-other-window t)
      (set-window-hscroll window 0)
      (set-window-vscroll window 0)
      (pcase-let ((`(,bg ,fg ,border) (documents-float--colors parent)))
        (modify-frame-parameters frame `((background-color . ,bg) (foreground-color . ,fg)))
        (set-face-background 'child-frame-border border frame)
        (set-face-background 'internal-border border frame)
        (set-face-background 'fringe bg frame))
      (documents-float-resize frame (or columns documents-float-columns)
                              (min (or lines documents-float-max-lines) documents-float-max-lines))
      (let ((pos (documents-float--center frame)))
        (set-frame-position frame (car pos) (cdr pos)))
      (unless (frame-visible-p frame)
        (make-frame-visible frame)
        (ignore-errors (raise-frame frame)))
      (when (eq (selected-frame) frame) (select-frame parent))
      (documents-float--refresh)
      ;; A child frame mapped in one go can stay unpainted on GTK.
      (force-window-update window)
      (sit-for 0.05)
      (redraw-frame frame)
      (force-window-update window)
      (redisplay t)
      window)))

(defun documents-float-hide (buffer)
  "Take down the card showing BUFFER."
  (let ((frame (documents-float-frame buffer)))
    (cond
     (frame
      (ignore-errors (make-frame-invisible frame t))
      (when-let* ((parent (frame-parent frame)) ((frame-live-p parent)))
        (select-frame parent))
      (run-at-time 0 nil #'documents-float--refresh)
      (when (fboundp 'documents-view--resume-pixels) (documents-view--resume-pixels)))
     (t (when-let* ((w (get-buffer-window buffer t))) (quit-window nil w))))))

(provide 'documents-float)
;;; documents-float.el ends here
