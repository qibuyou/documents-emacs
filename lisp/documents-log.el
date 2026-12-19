;;; documents-log.el --- Log what you do and what it costs  -*- lexical-binding:t -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; `M-x documents-log-mode' records, in `documents-log-file', the commands you
;; run in document buffers and, once a second, what they cost:
;;
;;   12:01:07.412 cmd   documents-scroll-line <down> x31 held 1.02s  page 11 top 312
;;   12:01:08.000 stat  emacs 38% (user 31 sys 7)  gpu-thread - | ticks 48 frames 47
;;                      module 1.0ms fetch 1.4ms redisplay 6.1ms | gc 2 (15ms) | path cpu
;;
;; "emacs" is the CPU time of the Emacs process over the second, "gpu-thread"
;; that of the module's render thread (GPU path only; Linux), `gpu-busy' the
;; card's own figure where the kernel gives one (amdgpu).  ticks/frames are the
;; module looks and the pictures shown; module/fetch/redisplay the mean milliseconds of
;; each.  A line is written only when something happened.  Header lines say
;; which Emacs, window system, display path, theme and mode line you have.
;;
;; \\[documents-log-show] opens the log; send it when reporting slowness.
;; It does not record what is in the documents, nor what you type besides
;; command names and key names.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar documents-view--stats)
(defvar documents-view--gpu)
(defvar documents--page)
(defvar documents--top)
(defvar documents-use-gpu)
(defvar documents-pixel-scale)
(declare-function documents-view--gpu-p "documents-view" ())
(declare-function documents--event "documents" (event))

(defgroup documents-log nil "Logging of document use and cost." :group 'documents)

(defcustom documents-log-file (locate-user-emacs-file "documents-log.txt")
  "Where `documents-log-mode' writes." :type 'file)
(defcustom documents-log-interval 1.0 "Seconds between `stat' lines." :type 'number)
(defcustom documents-log-idle-lines nil
  "Non-nil: also write `stat' lines when nothing happened." :type 'boolean)

(defvar documents-log--pending nil "Lines not yet written, newest first.")
(defvar documents-log--timer nil)
(defvar documents-log--last-time 0.0)
(defvar documents-log--last-cpu nil "(USER . SYSTEM) clock ticks of Emacs at the last sample.")
(defvar documents-log--last-gpu nil "Clock ticks of the render thread at the last sample.")
(defvar documents-log--gc nil "(COUNT . SECONDS) at the last sample.")
(defvar documents-log--run nil "The command being repeated: (COMMAND KEYS COUNT FIRST LAST PAGE TOP).")
(defvar documents-log--commands 0)
(defvar documents-log--clk (or (ignore-errors (string-to-number (shell-command-to-string "getconf CLK_TCK"))) 100))

(defun documents-log--stamp (&optional time)
  "TIME (seconds as a number, or a time value; default now) as HH:MM:SS.mmm."
  (format-time-string "%H:%M:%S.%3N" (or time (current-time))))

(defun documents-log--add (kind text)
  (push (format "%s %-5s %s\n" (documents-log--stamp) kind text) documents-log--pending))

(defun documents-log--flush ()
  (when documents-log--pending
    (let ((text (apply #'concat (nreverse documents-log--pending))))
      (setq documents-log--pending nil)
      (condition-case err
          (let ((inhibit-message t) (coding-system-for-write 'utf-8))
            (write-region text nil documents-log-file 'append 'silent))
        (error (message "documents-log: cannot write %s: %s" documents-log-file (error-message-string err))
               (documents-log-mode -1))))))

;;;; /proc

(defun documents-log--stat-ticks (file)
  "(USER . SYSTEM) clock ticks from the /proc stat FILE, or nil."
  (ignore-errors
    (let* ((s (with-temp-buffer (insert-file-contents file) (buffer-string))))
      (let* ((end (let ((i (1- (length s)))) (while (and (> i 0) (/= (aref s i) ?\))) (setq i (1- i))) i))
             (f (split-string (substring s (1+ end)))))
        (cons (string-to-number (nth 11 f)) (string-to-number (nth 12 f)))))))

(defun documents-log--gpu-thread-ticks ()
  "Clock ticks of the thread named like the module's render thread, summed."
  (let ((total nil))
    (dolist (dir (ignore-errors (directory-files (format "/proc/%d/task" (emacs-pid)) t "\\`[0-9]+\\'")))
      (let ((name (ignore-errors (with-temp-buffer (insert-file-contents (concat dir "/comm")) (string-trim (buffer-string))))))
        (when (and name (string-match-p "documents-gpu\\|documents-g" name))
          (when-let* ((ticks (documents-log--stat-ticks (concat dir "/stat"))))
            (setq total (cons (+ (car ticks) (or (car total) 0)) (+ (cdr ticks) (or (cdr total) 0))))))))
    total))

(defun documents-log--gpu-busy ()
  "The card's busy percentage where the kernel exposes it, or nil."
  (cl-loop for f in (ignore-errors (file-expand-wildcards "/sys/class/drm/card[0-9]/device/gpu_busy_percent"))
           for v = (ignore-errors (with-temp-buffer (insert-file-contents f) (string-to-number (buffer-string))))
           when v return v))

;;;; Commands

(defun documents-log--in-document-p ()
  (derived-mode-p 'documents-mode))

(defun documents-log--flush-run ()
  (when-let* ((run documents-log--run))
    (setq documents-log--run nil)
    (pcase-let ((`(,command ,keys ,count ,first ,last ,page ,top) run))
      (push (format "%s cmd   %s %s%s  page %s top %s\n" (documents-log--stamp first) command keys
                    (if (> count 1) (format " x%d held %.2fs" count (- last first)) "")
                    page (if top (format "%.0f" top) "-"))
            documents-log--pending))))

(defun documents-log--pre-command ()
  (when (documents-log--in-document-p)
    (let* ((command this-command) (keys (key-description (this-command-keys-vector)))
           (now (float-time)) (run documents-log--run))
      (cl-incf documents-log--commands)
      (if (and run (eq (car run) command) (equal (nth 1 run) keys) (< (- now (nth 4 run)) 0.4))
          (setf (nth 2 run) (1+ (nth 2 run)) (nth 4 run) now)
        (documents-log--flush-run)
        (setq documents-log--run (list command keys 1 now now nil nil))))))

(defun documents-log--post-command ()
  (when (and documents-log--run (documents-log--in-document-p))
    (setf (nth 5 documents-log--run) (and (boundp 'documents--page) documents--page)
          (nth 6 documents-log--run) (and (boundp 'documents--top) documents--top)))
  (when (> (- (float-time) documents-log--last-time) documents-log-interval)
    (documents-log--sample)))

(defun documents-log--event (event)
  (when (consp event)
    (let ((type (nth 2 event)))
      (unless (memq type '(frame moved))
        (documents-log--add "event" (format "%s" type))))))

;;;; Sampling

(defun documents-log--sample ()
  (let* ((now (float-time)) (span (max 0.001 (- now documents-log--last-time)))
         (cpu (documents-log--stat-ticks (format "/proc/%d/stat" (emacs-pid))))
         (gpu (documents-log--gpu-thread-ticks))
         (stats (and (boundp 'documents-view--stats) documents-view--stats))
         (ticks (if stats (aref stats 0) 0.0)) (frames (if stats (aref stats 1) 0.0))
         (ms (lambda (slot n) (if (and stats (> n 0)) (format "%.1fms" (* 1000 (/ (aref stats slot) n))) "-")))
         (gcn (- gcs-done (or (car documents-log--gc) gcs-done)))
         (gct (- gc-elapsed (or (cdr documents-log--gc) gc-elapsed)))
         (busy (> (+ ticks frames documents-log--commands gcn) 0))
         (pct (lambda (new old idx)
                (if (and new old)
                    (/ (* 100.0 (- (if (eq idx 'sum) (+ (car new) (cdr new)) (if (eq idx 'u) (car new) (cdr new)))
                                   (if (eq idx 'sum) (+ (car old) (cdr old)) (if (eq idx 'u) (car old) (cdr old)))))
                       documents-log--clk span)
                  nil))))
    (when (and documents-log--last-cpu (or busy documents-log-idle-lines))
      (documents-log--flush-run)
      (let ((total (funcall pct cpu documents-log--last-cpu 'sum))
            (user (funcall pct cpu documents-log--last-cpu 'u))
            (sys (funcall pct cpu documents-log--last-cpu 's))
            (g (and gpu documents-log--last-gpu (funcall pct gpu documents-log--last-gpu 'sum)))
            (b (documents-log--gpu-busy)))
        (push (format "%s stat  emacs %s (user %s sys %s)  gpu-thread %s%s | cmds %d ticks %d frames %d module %s fetch %s redisplay %s | gc %d (%.0fms) | path %s\n"
                      (documents-log--stamp) (if total (format "%.0f%%" total) "-")
                      (if user (format "%.0f" user) "-") (if sys (format "%.0f" sys) "-")
                      (if g (format "%.0f%%" g) "-") (if b (format "  gpu-busy %d%%" b) "")
                      documents-log--commands (round ticks) (round frames)
                      (funcall ms 3 ticks) (funcall ms 4 frames) (funcall ms 5 frames)
                      gcn (* 1000 gct) (documents-log--path))
              documents-log--pending)))
    (setq documents-log--last-time now documents-log--last-cpu cpu documents-log--last-gpu gpu
          documents-log--gc (cons gcs-done gc-elapsed) documents-log--commands 0)
    (when stats (fillarray stats 0.0))
    (documents-log--flush)))

(defun documents-log--path ()
  (cond ((and (fboundp 'documents-view--gpu-p) (eq documents-view--gpu t)) "gpu")
        ((and (fboundp 'documents-view--pixels-p) (documents-view--pixels-p)) "pixels")
        (t "cpu")))

(defun documents-log--header ()
  (let ((lines
         (list (format "=== documents-log %s ===" (format-time-string "%F %T %z"))
               (format "emacs %s, %s, window-system %s (%s)" emacs-version system-configuration
                       (or window-system 'none) (or (getenv "XDG_SESSION_TYPE") "?"))
               (format "display path: %s  (documents-use-gpu %S; the GPU path needs window-system x, so pgtk/Wayland draws on the CPU)"
                       (documents-log--path) (and (boundp 'documents-use-gpu) documents-use-gpu))
               (format "frame %dx%d px, pixel-scale %s, font height %s, theme %s, mode line %s"
                       (frame-pixel-width) (frame-pixel-height)
                       (and (boundp 'documents-pixel-scale) documents-pixel-scale)
                       (face-attribute 'default :height)
                       (or custom-enabled-themes "none")
                       (cond ((bound-and-true-p doom-modeline-mode) "doom-modeline")
                             ((bound-and-true-p telephone-line-mode) "telephone-line")
                             (t "default or other")))
               (format "gc-cons-threshold %s, native-comp %s" gc-cons-threshold
                       (and (fboundp 'native-comp-available-p) (native-comp-available-p))))))
    (concat (mapconcat #'identity lines "\n") "\n")))

;;;###autoload
(define-minor-mode documents-log-mode
  "Log document commands and what they cost to `documents-log-file'."
  :global t :group 'documents-log
  (cond
   (documents-log-mode
    (let ((inhibit-message t) (coding-system-for-write 'utf-8))
      (make-directory (file-name-directory (expand-file-name documents-log-file)) t)
      (write-region (concat "\n" (documents-log--header)) nil documents-log-file 'append 'silent))
    (setq documents-log--last-time (float-time) documents-log--run nil documents-log--commands 0
          documents-log--last-cpu (documents-log--stat-ticks (format "/proc/%d/stat" (emacs-pid)))
          documents-log--last-gpu (documents-log--gpu-thread-ticks)
          documents-log--gc (cons gcs-done gc-elapsed))
    (when (boundp 'documents-view--stats) (fillarray documents-view--stats 0.0))
    (add-hook 'pre-command-hook #'documents-log--pre-command)
    (add-hook 'post-command-hook #'documents-log--post-command)
    (add-hook 'kill-emacs-hook #'documents-log--stop)
    (advice-add 'documents--event :before #'documents-log--event)
    (setq documents-log--timer (run-with-timer documents-log-interval documents-log-interval #'documents-log--sample))
    (message "Logging to %s" documents-log-file))
   (t
    (documents-log--stop)
    (message "Log written to %s" documents-log-file))))

(defun documents-log--stop ()
  (when (timerp documents-log--timer) (cancel-timer documents-log--timer))
  (setq documents-log--timer nil)
  (remove-hook 'pre-command-hook #'documents-log--pre-command)
  (remove-hook 'post-command-hook #'documents-log--post-command)
  (advice-remove 'documents--event #'documents-log--event)
  (documents-log--flush-run)
  (documents-log--flush))

;;;###autoload
(defun documents-log-show ()
  "Open the log, at its end."
  (interactive)
  (documents-log--flush-run)
  (documents-log--flush)
  (find-file-other-window documents-log-file)
  (goto-char (point-max))
  (auto-revert-mode 1)
  (setq-local auto-revert-verbose nil))

;;;###autoload
(defun documents-log-clear ()
  "Delete the log file."
  (interactive)
  (when (and (file-exists-p documents-log-file) (y-or-n-p (format "Delete %s? " documents-log-file)))
    (delete-file documents-log-file)))

(provide 'documents-log)
;;; documents-log.el ends here
