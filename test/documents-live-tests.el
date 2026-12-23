;;; documents-live-tests.el --- Documents built page by page  -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'documents-tests)
(require 'documents-live)

(defun documents-live-tests--pdf (text)
  "A PDF of one page that says TEXT, as a unibyte string."
  (let ((stream (format "BT /F1 24 Tf 20 200 Td (%s) Tj ET" text)))
    (encode-coding-string
     (concat "%PDF-1.4\n"
             "1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n"
             "2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\n"
             "3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 300 400]/Contents 4 0 R"
             "/Resources<</Font<</F1 5 0 R>>>>>>endobj\n"
             (format "4 0 obj<</Length %d>>stream\n%s\nendstream endobj\n" (length stream) stream)
             "5 0 obj<</Type/Font/Subtype/Type1/BaseFont/Helvetica>>endobj\n"
             "trailer<</Root 1 0 R>>\n%%EOF\n")
     'latin-1)))

(defun documents-live-tests--wait (predicate)
  (let ((deadline (+ (float-time) 10)))
    (while (not (funcall predicate))
      (when (> (float-time) deadline) (ert-fail "The view did not get there"))
      (documents-view--tick)
      (sleep-for 0.005))))

(defmacro documents-live-tests--with-live (&rest body)
  (declare (indent 0))
  `(cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
             ((symbol-function 'documents--window-size) (lambda (_) (cons 624 400))))
     (let ((buffer (documents-live-create "*live test*")))
       (unwind-protect (with-current-buffer buffer ,@body)
         (kill-buffer buffer)))))

(ert-deftest documents-live-pages-come-one_by_one-and-are-asked-about ()
  (documents-live-tests--with-live
    (should (documents-live-p))
    (should (equal 0 documents--pages))
    (dotimes (i 3)
      (documents-live-set-page (1+ i) (documents-live-tests--pdf (format "Hello %d" (1+ i)))))
    (should (equal 3 documents--pages))
    (should (= 3 (plist-get (documents-query '(info)) :pages)))
    (should (string-match-p "Hello 2" (documents-query '(text 2))))
    (should (= 3 (length (delete-dups (mapcar #'car (documents-query '(search 1 3 "Hello")))))))))

(ert-deftest documents-live-a-replaced-page-changes-and-the-others-do-not ()
  (documents-live-tests--with-live
    (documents-live-set-page 1 (documents-live-tests--pdf "First"))
    (documents-live-set-page 2 (documents-live-tests--pdf "Second"))
    (documents-live-set-page 2 (documents-live-tests--pdf "Replaced"))
    (should (string-match-p "First" (documents-query '(text 1))))
    (should (string-match-p "Replaced" (documents-query '(text 2))))
    (should-not (string-match-p "Second" (documents-query '(text 2))))))

(ert-deftest documents-live-the-view-draws-a-changed-page ()
  (documents-live-tests--with-live
    (documents-live-set-page 1 (documents-live-tests--pdf "Hello"))
    (documents-live-tests--wait (lambda () (documents-module--frame documents--id)))
    (let (before)
      (documents-live-tests--wait
       (lambda () (setq before (documents-module--frame documents--id))
         (string-match-p "[^\\0\\377\\200]" (substring before 20))))
      (documents-live-set-page 1 (documents-live-tests--pdf "Quite different words here"))
      (documents-live-tests--wait
       (lambda () (not (equal before (documents-module--frame documents--id))))))))

(ert-deftest documents-live-fewer-pages-drop-the-rest ()
  (documents-live-tests--with-live
    (dotimes (i 3) (documents-live-set-page (1+ i) (documents-live-tests--pdf "x")))
    (documents-live-set-pages 2)
    (should (= 2 (plist-get (documents-query '(info)) :pages)))
    (should (equal 2 documents--pages))))

(ert-deftest documents-live-a-click-is-placed-on-its-page ()
  (documents-live-tests--with-live
    (documents-live-set-page 1 (documents-live-tests--pdf "Hello"))
    (documents-live-tests--wait (lambda () (documents-module--frame documents--id)))
    (let ((place (documents-module--locate documents--id 0.5 0.1)))
      (should (eql 1 (nth 0 place)))
      (should (numberp (nth 1 place))))))

(ert-deftest documents-live-pages-given-before-the-window-wait-for-it ()
  (cl-letf (((symbol-function 'display-graphic-p) (lambda (&rest _) t))
            ((symbol-function 'documents--window-size) (lambda (_) (cons 624 400)))
            ((symbol-function 'documents-view--gpu-p) (lambda () nil))
            ((symbol-function 'documents-view--pixels-p) (lambda () t))
            ((symbol-function 'get-buffer-window) (lambda (&rest _) nil)))
    (let ((buffer (documents-live-create "*live waits*")))
      (unwind-protect
          (with-current-buffer buffer
            (should-not documents--id)
            (documents-live-set-page 1 (documents-live-tests--pdf "Early"))
            (documents-live-set-page 2 (documents-live-tests--pdf "Earlier still"))
            (should (equal 2 documents--pages))
            (cl-letf (((symbol-function 'documents-view--pixels-p) (lambda () nil)))
              (documents--show))
            (should documents--id)
            (should (string-match-p "Early" (documents-query '(text 1))))
            (should (= 2 (plist-get (documents-query '(info)) :pages))))
        (kill-buffer buffer)))))

(provide 'documents-live-tests)
;;; documents-live-tests.el ends here

(ert-deftest documents-live-survives-mode-reset ()
  "A second `documents-mode' leaves a live document live."
  (let ((buffer (documents-live-create "*live reset*")))
    (unwind-protect
        (with-current-buffer buffer
          (documents-mode)
          (should (documents-live-p)))
      (kill-buffer buffer))))

(ert-deftest documents-zlive-a-document-without-a-file-has-no-backlinks ()
  (let ((had (featurep 'documents-backlink)))
    (unwind-protect
        (progn
          (require 'documents-backlink)
          (documents-live-tests--with-live
            (documents-live-set-page 1 (documents-live-tests--pdf "Hello"))
            (setq documents-backlink--links 'unread)
            (should-not (documents-backlink--links))))
      ;; Its painting hooks would reach the tests that follow.
      (unless had
        (dolist (f '(documents-backlink documents-flash))
          (when (featurep f) (ignore-errors (unload-feature f t))))))))

(ert-deftest documents-live-a-search-reads-few-pages-at-a-time ()
  (documents-live-tests--with-live
    (should (< (documents--search-step) 10))))

(ert-deftest documents-live-answers-are-kept-until-their-page-changes ()
  (documents-live-tests--with-live
    (documents-live-set-page 1 (documents-live-tests--pdf "First"))
    (documents-live-set-page 2 (documents-live-tests--pdf "Second"))
    (should (string-match-p "First" (documents-query '(text 1))))
    (should (documents-query '(search 1 2 "Second")))
    (should (gethash '(text 1) documents--query-cache))
    ;; The same answer, not the same object: callers may take it apart.
    (should-not (eq (documents-query '(search 1 2 "Second")) (documents-query '(search 1 2 "Second"))))
    (documents-live-set-page 2 (documents-live-tests--pdf "Third"))
    (should (gethash '(text 1) documents--query-cache))
    (should-not (documents-query '(search 1 2 "Second")))
    (should (documents-query '(search 1 2 "Third")))
    (documents-live-set-pages 1)
    (should-not (gethash '(text 1) documents--query-cache))))
