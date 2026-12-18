;;; documents-view-tests.el --- The view over the module  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; A document buffer driven end to end, the frame composed by the module,
;; with only `display-graphic-p' standing in for a screen.

(require 'documents-tests)
(require 'documents-search)

(defun documents-view-tests--wait (predicate)
  "Take the module's work until PREDICATE is non-nil, or fail."
  (let ((deadline (+ (float-time) 10)))
    (while (not (funcall predicate))
      (when (> (float-time) deadline) (ert-fail "The view did not get there"))
      (documents-view--tick)
      (sleep-for 0.005))))

(defmacro documents-view-tests--with-view (file &rest body)
  "Evaluate BODY in a buffer showing FILE, a PDF of three pages."
  (declare (indent 1))
  `(documents-tests--with-pdf ,file
     (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
               ((symbol-function 'documents--window-size) (lambda (_) (cons 624 400))))
       (let ((buffer (documents-visit ,file)))
         (unwind-protect
             (with-current-buffer buffer
               (documents-view-tests--wait (lambda () (and documents--pages documents-view--image)))
               ,@body)
           (kill-buffer buffer))))))

(defun documents-view-tests--frame ()
  "The frame now: (WIDTH HEIGHT . BYTES)."
  (let ((data (documents-module--frame documents--id)))
    (should (string-match "\\`P6\n\\([0-9]+\\) \\([0-9]+\\)\n255\n" data))
    (cons (string-to-number (match-string 1 data))
          (cons (string-to-number (match-string 2 data)) (substring data (match-end 0))))))

(defun documents-view-tests--dark-p ()
  "Whether any pixel of the frame is near black: text is drawn."
  (let ((bytes (cddr (documents-view-tests--frame))))
    (cl-loop for i from 0 below (length bytes) by 3 thereis (< (aref bytes i) 64))))

(ert-deftest documents-view-shows-pages-as-an-image ()
  (documents-view-tests--with-view file
    (should (= 3 documents--pages))
    (should (eq 'image (car (get-text-property (point-min) 'display))))
    (documents-view-tests--wait #'documents-view-tests--dark-p)
    (pcase-let ((`(,width ,height . ,bytes) (documents-view-tests--frame)))
      (should (equal '(624 400) (list width height)))
      (should (= (length bytes) (* width height 3))))))

(ert-deftest documents-view-goes-to-pages-and-back ()
  (documents-view-tests--with-view file
    (documents-next-page)
    (documents-view-tests--wait (lambda () (= documents--page 2)))
    (documents-last-page)
    (documents-view-tests--wait (lambda () (= documents--page 3)))
    (documents-back)
    (documents-view-tests--wait (lambda () (= documents--page 2)))))

(ert-deftest documents-view-scrolls-smoothly ()
  (documents-view-tests--with-view file
    (documents-scroll-down-page)
    (documents-view--tick)
    (documents-view-tests--wait (lambda () (> documents--top 100)))
    (should-not (documents-view-tests--wait (lambda () (not documents-view--timer))))))

(ert-deftest documents-view-follows-a-clicked-link ()
  (documents-view-tests--with-view file
    ;; Pages are 600 points in 624 pixels less the gaps: one pixel a point.
    ;; The link covers x 72..300, y 70..110 of page 1, the view's first.
    (documents-module--press documents--id (/ 112.0 624) (/ (+ 12 90.0) 400))
    (documents-module--release documents--id)
    (documents-view--wake)
    (documents-view-tests--wait (lambda () (= documents--page 3)))))

(ert-deftest documents-view-selects-by-dragging ()
  (documents-view-tests--with-view file
    (documents-module--press documents--id (/ 80.0 624) (/ (+ 12 90.0) 400))
    (documents-module--motion documents--id (/ 500.0 624) (/ (+ 12 92.0) 400))
    (documents-module--release documents--id)
    (documents-view--wake)
    (documents-view-tests--wait (lambda () documents--selection))
    (should (string-search "irst page" (plist-get documents--selection :text)))
    (documents-copy)
    (should (string-search "irst page" (current-kill 0)))
    (documents-cancel)
    (should-not documents--selection)))

(ert-deftest documents-view-marks-a-search-hit-and-inverts ()
  (documents-view-tests--with-view file
    (documents-search "artery")
    (documents-view-tests--wait (lambda () (= documents--page 2)))
    (should (= 2 (caar documents--marks)))
    (documents-view-tests--wait #'documents-view-tests--dark-p)
    (let ((light (cddr (documents-view-tests--frame))))
      (documents-toggle-invert)
      (documents-view-tests--wait
       (lambda () (not (equal light (cddr (documents-view-tests--frame)))))))))

(ert-deftest documents-view-zooms-and-fits ()
  (documents-view-tests--with-view file
    (let ((first (documents-module--frame documents--id)))
      (documents-fit-page)
      (documents-view-tests--wait
       (lambda () (not (equal first (documents-module--frame documents--id)))))
      (documents-enlarge)
      (documents-shrink)
      (documents-fit-width))))

(ert-deftest documents-view-says-why-a-file-does-not-open ()
  (documents-tests--with-pdf file
    (write-region "not a pdf" nil file nil 'silent)
    (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t)))
      (let ((buffer (documents-visit file)))
        (unwind-protect
            (with-current-buffer buffer
              (documents-view-tests--wait (lambda () documents--problem))
              (should (string-search "MuPDF" (buffer-string))))
          (kill-buffer buffer))))))

(ert-deftest documents-view-is-let-go-with-its-buffer ()
  (let (id)
    (documents-view-tests--with-view _file
      (setq id documents--id))
    (should-not (assq id documents--views))
    (should-error (documents-module--scroll id 1 0) :type 'document-error)
    (should-not (documents-module--frame id))))

(ert-deftest documents-module-refuses-bad-values ()
  (should-error (documents-module--create 1 nil 10 10 1.0) :type 'wrong-type-argument)
  (should-error (documents-module--query "/nowhere.pdf" nil '(info)) :type 'document-error)
  (should-error (documents-module--query "/nowhere.pdf" nil '(bogus)) :type 'document-error))

(provide 'documents-view-tests)
;;; documents-view-tests.el ends here
