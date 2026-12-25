;;; documents-view.el --- Show the module's views in Emacs  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Romacs draws a document view on its render thread.  GNU Emacs has no
;; such thread, so here the dynamic module composes each frame in memory
;; and this file shows it as one image filling the window.  A timer runs
;; only while the module has work out or a scroll is moving; an idle view
;; costs nothing.
;;
;; The functions here stand where Romacs's `romacs-document' primitives
;; did, with the same arguments, so documents.el is nearly Romacs's own.

;;; Code:

(require 'cl-lib)

(autoload 'documents-install-native "documents-install" nil t)
(declare-function documents-install-file "documents-install" ())
(defvar documents-native-auto-install)

(unless (featurep 'documents-module)
  (unless (and (fboundp 'module-load) module-file-suffix)
    (error "Documents need an Emacs built with dynamic module support"))
  ;; Built here (`make module'), or downloaded by `documents-install-native'.
  (unless (require 'documents-module nil t)
    (require 'documents-install)
    (let ((downloaded (documents-install-file)))
      (when (and (not (file-readable-p downloaded))
                 (pcase documents-native-auto-install
                   ('ask (and (not noninteractive)
                              (y-or-n-p "Download the prebuilt documents module? ")))
                   (value value)))
        (documents-install-native))
      (unless (file-readable-p downloaded)
        (error "The documents module is missing: run `make module', or M-x documents-install-native"))
      (module-load downloaded))))

(declare-function documents--event "documents" (event))
(declare-function documents-module--egfx-register "documents-module" (handle))
(declare-function egfx-canvas "egfx-canvas" (&rest args))
(declare-function egfx-close "egfx-canvas" (canvas))
(declare-function egfx-native-call "egfx-canvas" (canvas method &rest args))
(declare-function egfx-capabilities "egfx-core" (&optional frame))
(declare-function egfx-register-native-module "egfx-core" (init-fn))
(declare-function egfx-present-pixels "egfx-canvas" (canvas bytes width height &rest args))
(declare-function egfx-live-p "egfx-canvas" (canvas))
(declare-function egfx--native-gpu-ready-p "egfx-core" (&optional frame))
(declare-function documents-module--create "documents-module" (path password width height scale))
(declare-function documents-module--create-live "documents-module" (width height scale))
(declare-function documents-module--locate "documents-module" (id u v))
(declare-function documents-module--destroy "documents-module" (id))
(declare-function documents-module--scroll "documents-module" (id lines pages))
(declare-function documents-module--goto "documents-module" (id page y center))
(declare-function documents-module--fit "documents-module" (id fit))
(declare-function documents-module--zoom "documents-module" (id factor))
(declare-function documents-module--invert "documents-module" (id flag))
(declare-function documents-module--marks "documents-module" (id marks))
(declare-function documents-module--resize "documents-module" (id width height))
(declare-function documents-module--background "documents-module" (id color))
(declare-function documents-module--unselect "documents-module" (id))
(declare-function documents-module--wheel "documents-module" (id pixels))
(declare-function documents-module--press "documents-module" (id u v))
(declare-function documents-module--motion "documents-module" (id u v))
(declare-function documents-module--release "documents-module" (id))
(declare-function documents-module--tick "documents-module" ())
(declare-function documents-module--frame "documents-module" (id))
(declare-function documents-module--frame-raw "documents-module" (id))
(declare-function documents-module--frame-draft "documents-module" (id factor))
(declare-function documents-module--frame-file "documents-module" (id file))
(declare-function documents-module--query "documents-module" (path password query))
(defvar documents--id)
(defvar documents--views)

(defcustom documents-pixel-scale 'auto
  "Device pixels drawn for each pixel Emacs lays out.
`auto' asks the frame (`frame-scale-factor'): on a high-density display, where
Emacs lays out in logical pixels, pages are then drawn at the screen's own
resolution, not drawn small and stretched, which blurs text.  A number
forces it (2 on a display scaled to 200%); 1.0 draws one pixel per laid-out
pixel.  Scaling images needs an Emacs that can."
  :type '(choice (const :tag "From the frame" auto) number) :group 'documents)

(defun documents-view--pixel-scale ()
  "`documents-pixel-scale' as a number."
  (if (numberp documents-pixel-scale)
      (float documents-pixel-scale)
    (let ((s (or (ignore-errors (frame-scale-factor)) 1)))
      (float (if (and (numberp s) (> s 0)) s 1)))))

(defcustom documents-frame-interval 0.016
  "Seconds between two looks for new frames while a view is busy."
  :type 'number :group 'documents)

(defcustom documents-wheel-step 120
  "Pixels one notch of a mouse wheel scrolls, when Emacs reports no finer."
  :type 'integer :group 'documents)

(defvar-local documents-view--image nil "The image of the frame shown, or nil.")
(defvar-local documents-view--drafted nil "Non-nil while the frame shown is a shrunk draft.")

(defcustom documents-draft-scale 2
  "While a view moves, its frames are shrunk by this factor, then sharp at rest.
Emacs decodes and draws every frame it is given, and on the CPU path that is
most of what scrolling costs; a frame shrunk by 2 is a quarter of the pixels
and about a quarter of the work.  1 turns it off."
  :type '(choice (const :tag "Off" 1) (const 2) (const 3) (const 4)) :group 'documents)

(defvar documents-view--timer nil "The timer that takes the module's work, or nil.")

;; Bound below, once its commands are defined.
(defvar documents-view-image-map)

;;;; The GPU path, through egfx

;; With egfx (https://github.com/emacs-gfx/egfx) installed, a view is an OS
;; child window laid over its Emacs window, and the module draws into it on
;; the GPU from a thread of its own, as Romacs does: pages are textures
;; uploaded once, and scrolling only moves quads.  Without egfx, or on a
;; display it cannot host, the view is the in-memory frame shown as an image.

(defcustom documents-use-gpu 'auto
  "Whether views are drawn on the GPU through egfx.
`auto' uses it when egfx can host a window here; nil never does."
  :type '(choice (const :tag "When available" auto) (const :tag "Never" nil))
  :group 'documents)

(defvar documents-view--gpu 'unknown "Whether the GPU provider is registered: t, nil or `unknown'.")
(defvar-local documents-view--canvas nil "The egfx canvas of this buffer's view, or nil.")

(defun documents-view--gpu-p ()
  "Non-nil when a new view can be drawn on the GPU."
  (when (and documents-use-gpu (display-graphic-p) (eq (window-system) 'x))
    (when (eq documents-view--gpu 'unknown)
      (setq documents-view--gpu
            (and (require 'egfx-canvas nil t)
                 (ignore-errors
                   (let ((caps (egfx-capabilities)))
                     (and (plist-get caps :native-container)
                          (plist-get caps :native-module-loaded)
                          (egfx-register-native-module #'documents-module--egfx-register)))))))
    (eq documents-view--gpu t)))

(defvar documents-view--pixels 'unknown "Whether egfx can show pixels natively: t, nil or `unknown'.")
(defvar-local documents-view--pixel-canvas nil "The egfx canvas this buffer's frames are presented on, or nil.")
(defvar-local documents-view--pixels-suspended nil "Non-nil while a floating card has taken the GPU canvas down.")

(defun documents-view--pixels-p ()
  "Non-nil when frames can be handed to egfx as pixels instead of images.
That is the way on Wayland (pgtk), where a GTK widget has no surface of its own
for the GPU view to draw on: the module composes the frame, egfx puts it on
the GPU in its own thread, and Emacs never decodes or redisplays it."
  (when (and documents-use-gpu (display-graphic-p) (not (eq (window-system) 'x)))
    (when (eq documents-view--pixels 'unknown)
      (setq documents-view--pixels
            (and (require 'egfx-canvas nil t)
                 (ignore-errors (and (egfx--native-gpu-ready-p) (fboundp 'egfx-present-pixels))))))
    (eq documents-view--pixels t)))

(defun documents-view--make-pixel-canvas (window)
  "An egfx canvas over WINDOW for frames presented as pixels, or nil."
  (condition-case err
      (egfx-canvas :in window :backend 'native-gpu)
    (error (message "Documents: GPU pixels unavailable (%s); drawing on the CPU" (error-message-string err))
           nil)))

(defun documents-view--egfx-event (ev)
  "Run the document event the provider emitted, EV."
  (when (eq (plist-get ev :type) 'doc)
    (pcase-let ((`(,id ,type ,plist) (car (read-from-string (plist-get ev :sexp)))))
      (documents--event (list 'romacs-document id type plist)))))

(defun documents-view--create-gpu (path password window)
  "A view of PATH drawn by the GPU over WINDOW: its id, or nil if it can't be."
  (let ((canvas (egfx-canvas :in window :native-renderer 'romacs-documents
                             :on-native-event #'documents-view--egfx-event
                             ;; Capturing the pointer is what sends it to the provider.
                             :on-wheel #'ignore :on-pointer-down #'ignore)))
    (condition-case err
        (let ((tries 0) id)
          ;; egfx lays its window out on redisplay; it may take a few to appear.
          (while (not id)
            (condition-case failure
                (setq id (egfx-native-call canvas "open" (expand-file-name path) (or password "")))
              (error
               (if (and (string-match-p "not shown yet" (error-message-string failure))
                        (< (cl-incf tries) 40))
                   (progn (redisplay t) (sit-for 0.05))
                 (signal (car failure) (cdr failure))))))
          (setq documents-view--canvas canvas)
          id)
      (error (ignore-errors (egfx-close canvas))
             (message "Documents: GPU view unavailable (%s); drawing on the CPU" (error-message-string err))
             nil))))

;;;; Frames and events

(defun documents-view--wake ()
  "Look for the module's work soon."
  (unless documents-view--timer
    (setq documents-view--timer (run-with-timer 0 nil #'documents-view--tick))))

(defcustom documents-gc-threshold (* 256 1024 1024)
  "The `gc-cons-threshold' while a view is moving, in bytes.
Each frame is a string of megabytes; at the default threshold every
frame would collect garbage, which costs several times what the frame
does.  The garbage is collected once the view comes to rest."
  :type 'integer :group 'documents)

(defvar documents-view--saved-gc nil "The `gc-cons-threshold' before a view moved, or nil.")
(defvar documents-view--cost 0.0 "Seconds the last look at the module's work took.")
(defvar documents-view--ticking nil "Non-nil while `documents-view--tick' runs; it redisplays once itself.")

(defun documents-view--wait ()
  "Seconds to leave before the next look.
At least `documents-frame-interval', and a share of what a moving frame
costs, so that input gets a turn however heavy it is.  An image frame costs
a redisplay, and waits one and a half times as long; one handed to egfx as
pixels leaves Emacs nothing to draw, and waits half as long."
  (max documents-frame-interval
       (* (if (eq documents-view--pixels t) 0.5 1.5) documents-view--cost)))

(defvar documents-view--calm-timer nil "The idle timer `documents-view--calm' set, or nil.")

(defun documents-view--calm ()
  "A while after the view came to rest, restore the collector and collect.
Not at once: a key press is often followed by a pause before it repeats,
and a collection there, or during the sharp frame, is felt as a stutter."
  (when documents-view--saved-gc
    (unless (timerp documents-view--calm-timer)
      (setq documents-view--calm-timer
            (run-with-idle-timer
             1.0 nil
             (lambda ()
               (setq documents-view--calm-timer nil)
               (when (and documents-view--saved-gc (not documents-view--timer))
                 (setq gc-cons-threshold documents-view--saved-gc
                       documents-view--saved-gc nil)
                 (garbage-collect))))))))

(defvar documents-view--last-pump 0.0 "When `documents-view--pump' last ran a tick.")

(defvar documents-view--last-poll 0.0 "When `documents-view--pump' last polled processes.")
(defvar egfx--event-pipe-process)

(defun documents-view--pump ()
  "After a command, while keys keep arriving, look at what is waiting.
A held key leaves Emacs no idle time, so neither timers (the tick) nor
process output (egfx's event pipe, which brings the GPU view's page changes)
get their turn, and the view and the page number would only move once the
key is let go.  Paced by `documents-frame-interval' and by what the last
look cost."
  (when (input-pending-p)
    (let ((now (float-time)))
      (when (and (bound-and-true-p egfx--event-pipe-process)
                 (> (- now documents-view--last-poll) 0.016))
        (setq documents-view--last-poll now)
        (accept-process-output nil 0))
      (when (and documents-view--timer
                 (> (- now documents-view--last-pump) (documents-view--wait)))
        (setq documents-view--last-pump now)
        (cancel-timer documents-view--timer)
        (documents-view--tick)))))

(defvar documents-view--stats (make-vector 8 0.0)
  "Totals since the log last read them.
Slots: ticks, frames, events, then seconds in the module, fetching, redisplay.
Kept always (a few additions per tick); `documents-log' reads and resets them.")

(defmacro documents-view--timed (slot &rest body)
  "Run BODY, adding the seconds it took to `documents-view--stats' SLOT."
  (declare (indent 1))
  `(let ((t0 (float-time)))
     (prog1 (progn ,@body)
       (aset documents-view--stats ,slot (+ (aref documents-view--stats ,slot) (- (float-time) t0))))))

(defun documents-view--tick ()
  "Show new frames, run new events, and come back while there is work.
Frames are taken no faster than Emacs shows them: the next look waits as
long as this one took, so input is never starved."
  (setq documents-view--timer nil)
  (let ((start (float-time)) (documents-view--ticking t))
    (pcase-let ((`(,busy ,events ,changed) (documents-view--timed 3 (documents-module--tick))))
      (cl-incf (aref documents-view--stats 0))
      (cl-incf (aref documents-view--stats 1) (length changed))
      (cl-incf (aref documents-view--stats 2) (length events))
      (when (and busy (not documents-view--saved-gc))
        (setq documents-view--saved-gc gc-cons-threshold
              gc-cons-threshold (max gc-cons-threshold documents-gc-threshold)))
      ;; Scheduled first: an error below must not stop the views.
      (if busy
          (setq documents-view--timer
                (run-with-timer (documents-view--wait) nil #'documents-view--tick))
        (documents-view--calm))
      (let ((draft (and busy (> documents-draft-scale 1) documents-draft-scale)))
        (dolist (id changed)
          (with-demoted-errors "Document frame: %S" (documents-view--timed 4 (documents-view--refresh id draft))))
        ;; At rest the picture is made sharp again.
        (unless busy
          (pcase-dolist (`(,id . ,buffer) documents--views)
            (when (and (buffer-live-p buffer) (buffer-local-value 'documents-view--drafted buffer))
              (with-demoted-errors "Document frame: %S"
                (documents-view--timed 4 (documents-view--refresh id)))
              (setq changed (or changed (list id)))))))
      ;; Events first: the page they tell is on the header this redisplay draws.
      (pcase-dolist (`(,id ,type ,plist) events)
        (with-demoted-errors "Document event: %S"
          (documents--event (list 'romacs-document id type plist))))
      (when (or changed events)
        ;; Show it now, so the cost counts the drawing too.  Forced: arriving
        ;; keys (a held arrow) would otherwise preempt it until they stop.
        (documents-view--timed 5 (redisplay t))
        ;; Smoothed, so one slow frame does not stall the next ten.  Only
        ;; moving frames count: the sharp one at rest costs several times as
        ;; much, and would delay the second frame of the next key press.
        (when busy
          (setq documents-view--cost (+ (* 0.5 documents-view--cost)
                                        (* 0.5 (- (float-time) start)))))))))

(defvar documents-view--frame-files 'unknown
  "Whether frames reach egfx through a file: t, nil or `unknown'.")

(defun documents-view--frame-file (id)
  "The file view ID's frames are handed to egfx in, or nil if there is none.
It lies in XDG_RUNTIME_DIR, which is memory and the user's alone: a page
is not to be left on disk or where others can read."
  (when-let* (((and documents-view--frame-files (fboundp 'documents-module--frame-file)))
              (dir (getenv "XDG_RUNTIME_DIR"))
              ((file-directory-p dir)))
    (expand-file-name (format "documents-%d-%d.rgb" (emacs-pid) id) dir)))

(defun documents-view--present-file (id canvas)
  "Present view ID's frame on CANVAS through a file, without a Lisp string.
Non-nil when it did.  An egfx that cannot read files is not asked again."
  (when-let* ((file (documents-view--frame-file id))
              (size (documents-module--frame-file id file)))
    (condition-case nil
        (and (egfx-present-pixels canvas nil (nth 0 size) (nth 1 size) :format 'rgb24 :file file)
             (setq documents-view--frame-files t))
      (error (setq documents-view--frame-files nil)))))

(defun documents-view--present (id buffer)
  "Present view ID's frame on the egfx canvas of BUFFER, if it has one.
Non-nil when it did, so that the frame needs no image."
  (with-current-buffer buffer
    (when documents-view--pixel-canvas
      (if (egfx-live-p documents-view--pixel-canvas)
          (or (documents-view--present-file id documents-view--pixel-canvas)
              (when-let* ((frame (documents-module--frame-raw id)))
                (egfx-present-pixels documents-view--pixel-canvas (nth 2 frame) (nth 0 frame) (nth 1 frame)
                                     :format 'rgb24)
                t))
        (setq documents-view--pixel-canvas nil)
        nil))))

(defun documents-view--refresh (id &optional draft)
  "Show view ID's frame in its buffer, shrunk by DRAFT (a number above 1) if given."
  (when-let* ((buffer (cdr (assq id documents--views)))
              ((buffer-live-p buffer))
              ((not (documents-view--present id buffer)))
              (data (if (and draft (> draft 1))
                        (documents-module--frame-draft id draft)
                      (documents-module--frame id))))
    (with-current-buffer buffer
      (let ((old documents-view--image)
            (factor (if (and draft (> draft 1)) draft 1))
            (inhibit-read-only t))
        (setq documents-view--drafted (> factor 1)
              documents-view--image
              (apply #'create-image data 'pbm t :scale (/ (float factor) (documents-view--pixel-scale)) :ascent 'center
                     ;; A draft is stretched: smoothing that costs some ten
                     ;; times the rest of the redisplay on a 2x display.
                     (and (> factor 1) '(:transform-smoothing nil))))
        (when (> (buffer-size) 0)
          (with-silent-modifications
            (put-text-property (point-min) (1+ (point-min)) 'display documents-view--image)))
        (when old (image-flush old t))))))

(defun documents-view--placeholder ()
  "The text a view's buffer holds: one character that shows its frame."
  (apply #'propertize " "
         'keymap documents-view-image-map
         'pointer 'arrow
         (and documents-view--image (list 'display documents-view--image))))

;;;; Floating cards

;; egfx's Wayland surface sits above every Emacs frame and cannot be cut
;; through, so a card would be hidden behind it.  While a card is up the
;; canvases are taken down and frames are drawn as images; they come back when
;; the card goes.

(defun documents-view--suspend-pixels ()
  "Take the GPU canvases down for a floating card."
  (dolist (b (buffer-list))
    (with-current-buffer b
      (when documents-view--pixel-canvas
        (ignore-errors (egfx-close documents-view--pixel-canvas))
        (setq documents-view--pixel-canvas nil
              documents-view--pixels-suspended t)
        (when-let* ((id (and (boundp 'documents--id) documents--id)))
          (documents-view--refresh id))))))

(defun documents-view--resume-pixels ()
  "Bring the GPU canvases back after a floating card."
  (dolist (b (buffer-list))
    (with-current-buffer b
      (when documents-view--pixels-suspended
        (setq documents-view--pixels-suspended nil)
        (when-let* ((window (get-buffer-window b t))
                    ((not (frame-parent (window-frame window))))
                    ((documents-view--pixels-p)))
          (setq documents-view--pixel-canvas (documents-view--make-pixel-canvas window))
          (when-let* ((id (and (boundp 'documents--id) documents--id)))
            (documents-view--refresh id)))))))



;;;; Romacs's primitives

(defun documents-view--create (path password width height)
  "A view of the document PATH, opened with PASSWORD, WIDTH by HEIGHT: its id.
It opens on another thread; the outcome comes as a `ready' or `failed'
event."
  (let* ((window (and (documents-view--gpu-p) (get-buffer-window (current-buffer) t)))
         (id (and window (documents-view--create-gpu path password window))))
    (or id
        (let ((scale (documents-view--pixel-scale)))
          (prog1 (documents-module--create (expand-file-name path) password width height scale)
            (setq documents-view--image nil)
            (when-let* ((window (get-buffer-window (current-buffer) t))
                        ((not (frame-parent (window-frame window))))
                        ((documents-view--pixels-p)))
              (setq documents-view--pixel-canvas (documents-view--make-pixel-canvas window)))
            (documents-view--wake))))))

(defun documents-view--create-live (width height)
  "A view of a document built page by page, WIDTH by HEIGHT: its id.
There is no file and no GPU window: the frames are images or, where egfx
can show them, pixels."
  (let ((scale (documents-view--pixel-scale)))
    (prog1 (documents-module--create-live width height scale)
      (setq documents-view--image nil)
      (when-let* ((window (get-buffer-window (current-buffer) t))
                  ((not (frame-parent (window-frame window))))
                  ((documents-view--pixels-p)))
        (setq documents-view--pixel-canvas (documents-view--make-pixel-canvas window)))
      (documents-view--wake))))

(defun documents-view--destroy (id)
  "Let go of view ID."
  (when documents-view--pixel-canvas
    (ignore-errors (egfx-close documents-view--pixel-canvas))
    (setq documents-view--pixel-canvas nil))
  (when documents-view--canvas
    (ignore-errors (egfx-native-call documents-view--canvas "close"))
    (ignore-errors (egfx-close documents-view--canvas))
    (setq documents-view--canvas nil))
  (documents-module--destroy id)
  (when-let* ((file (documents-view--frame-file id)))
    (ignore-errors (delete-file file)))
  (when documents-view--image
    (image-flush documents-view--image t)
    (setq documents-view--image nil)))

(defmacro documents-view--define (name args)
  "Define documents-view--NAME, of ARGS, as the module's, then look for work."
  (let ((ours (intern (format "documents-view--%s" name)))
        (theirs (intern (format "documents-module--%s" name))))
    `(defun ,ours ,args
       ,(format "As `%s', and show what it changes." theirs)
       (,theirs ,@args)
       (documents-view--wake))))

(documents-view--define scroll (id lines pages))
(documents-view--define goto (id page y center))
(documents-view--define fit (id fit))
(documents-view--define zoom (id factor))
(documents-view--define invert (id flag))
(documents-view--define marks (id marks))
(documents-view--define resize (id width height))
(documents-view--define background (id color))
(documents-view--define unselect (id))

;;;; The pointer

(defun documents-view-wheel (event)
  "Scroll the view under the wheel EVENT."
  (interactive "e")
  (let ((window (posn-window (event-start event))))
    (when (windowp window)
      (with-current-buffer (window-buffer window)
        (when (bound-and-true-p documents--id)
          (let* ((delta (nth 4 event))
                 (down (memq (event-basic-type event) '(wheel-down mouse-5)))
                 (pixels (if (and (consp delta) (numberp (cdr delta)) (/= (cdr delta) 0))
                             (- (cdr delta))
                           (if down documents-wheel-step (- documents-wheel-step)))))
            (documents-module--wheel documents--id pixels)
            (documents-view--wake)))))))

(defun documents-view-wheel-zoom (event)
  "Zoom the view under the wheel EVENT."
  (interactive "e")
  (let ((window (posn-window (event-start event))))
    (when (windowp window)
      (with-current-buffer (window-buffer window)
        (when (bound-and-true-p documents--id)
          (documents-view--zoom documents--id
                                (if (memq (event-basic-type event) '(wheel-down mouse-5)) 0.9 (/ 1 0.9))))))))

(defun documents-view--across (position window)
  "Where POSITION lies on the frame shown in WINDOW, as (U V), or nil."
  (when (eq (posn-window position) window)
    (if (buffer-local-value 'documents-view--canvas (window-buffer window))
        ;; A GPU view covers the window's body, which no image stands for.
        (pcase-let ((`(,x . ,y) (posn-x-y position))
                    (width (float (window-body-width window t)))
                    (height (float (window-body-height window t))))
          (when (and (numberp x) (> width 0) (> height 0))
            (list (/ x width) (/ y height))))
      (when (posn-image position)
        (pcase-let ((`(,x . ,y) (posn-object-x-y position))
                    (`(,width . ,height) (posn-object-width-height position)))
          (when (and (> width 0) (> height 0))
            (list (/ (float x) width) (/ (float y) height))))))))

(defvar documents-click-functions nil
  "Functions called with (PAGE X Y) when the page is Ctrl-clicked.
X and Y are in points from the page's top left corner.  The current buffer
is the document's.  This is how a producer of a document finds the source
of what was clicked.")

(defun documents-view-locate (event)
  "The place EVENT is on, as (PAGE X Y) in points from the page's top left, or nil."
  (let* ((start (event-start event))
         (window (posn-window start)))
    (when (and (windowp window) (bound-and-true-p documents--id))
      (when-let* ((at (documents-view--across start window)))
        (apply #'documents-module--locate documents--id at)))))

(defun documents-view-ctrl-click (event)
  "Tell `documents-click-functions' what EVENT, a Ctrl-click on a page, is on."
  (interactive "e")
  (select-window (posn-window (event-start event)))
  (if-let* ((place (documents-view-locate event)))
      (run-hook-with-args-until-success 'documents-click-functions (nth 0 place) (nth 1 place) (nth 2 place))
    (message "Not on a page")))

(defun documents-view-drag (event)
  "A press on the page, EVENT: a drag selects text, a click follows a link."
  (interactive "e")
  (let* ((start (event-start event))
         (window (posn-window start)))
    (select-window window)
    (when-let* (((bound-and-true-p documents--id))
                (id documents--id)
                (at (documents-view--across start window)))
      (apply #'documents-module--press id at)
      (documents-view--wake)
      (let (next)
        (track-mouse
          (while (progn (setq next (read-event))
                        (mouse-movement-p next))
            (when-let* ((to (documents-view--across (event-start next) window)))
              (apply #'documents-module--motion id to)
              (documents-view--wake))))
        (if (and (consp next) (eq (event-basic-type next) 'mouse-1))
            (when-let* ((to (documents-view--across (event-end next) window)))
              (apply #'documents-module--motion id to))
          (push next unread-command-events)))
      ;; A timer may have closed the view while the button was down.
      (when (eql id documents--id)
        (documents-module--release id)
        (documents-view--wake)))))

(defun documents-view--bind (map)
  "Bind the pointer's events in MAP, and return it."
  (dolist (key '([wheel-up] [wheel-down] [mouse-4] [mouse-5]))
    (define-key map key #'documents-view-wheel))
  (dolist (key '([C-wheel-up] [C-wheel-down] [C-mouse-4] [C-mouse-5]))
    (define-key map key #'documents-view-wheel-zoom))
  (dolist (key '([wheel-left] [wheel-right] [mouse-1] [drag-mouse-1] [double-mouse-1] [triple-mouse-1]))
    (define-key map key #'ignore))
  (define-key map [down-mouse-1] #'documents-view-drag)
  (define-key map [C-down-mouse-1] #'ignore)
  (define-key map [C-mouse-1] #'documents-view-ctrl-click)
  map)

;; On the image itself too: there these bindings come before those of
;; global minor modes such as `pixel-scroll-precision-mode'.
(defvar documents-view-image-map (documents-view--bind (make-sparse-keymap))
  "The pointer's keys on a view's image.")

(provide 'documents-view)
;;; documents-view.el ends here
