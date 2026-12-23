;;; documents-flash-tests.el --- Tests for the jump labels  -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'documents-flash)
(require 'documents-caret)

(defun documents-flash-tests--old-free-letters (pattern lines)
  (cl-remove-if (lambda (letter)
                  (documents-flash--matches (concat pattern (string letter)) lines))
                (string-to-list documents-flash-letters)))

(defun documents-flash-tests--lines (&rest texts)
  (cl-loop for text in texts for i from 0 collect (list 1 i nil text)))

(ert-deftest documents-flash-the-letters-that-go-on-cannot-label ()
  (let ((lines (documents-flash-tests--lines "the quick brown fox" "jumps over the lazy dog" "Then thaw")))
    (dolist (pattern '("t" "th" "o" "q" "T" "the"))
      (should (equal (documents-flash--free-letters pattern lines)
                     (documents-flash-tests--old-free-letters pattern lines))))
    (should-not (memq ?h (documents-flash--free-letters "t" lines)))
    (should (memq ?z (documents-flash--free-letters "t" lines)))))

(ert-deftest documents-flash-an-overlapping-occurrence-also-blocks ()
  (let ((lines (documents-flash-tests--lines "aab")))
    ;; "a" is followed by "a" and by "b".
    (should-not (memq ?b (documents-flash--free-letters "a" lines)))
    (should-not (memq ?a (documents-flash--free-letters "a" lines)))))

(ert-deftest documents-flash-the-regexp-is-built-once ()
  (let ((calls 0))
    (clrhash documents-flash--regexps)
    (cl-letf (((symbol-function 'regexp-quote)
               (let ((orig (symbol-function 'regexp-quote)))
                 (lambda (s) (cl-incf calls) (funcall orig s)))))
      (unless (featurep 'pinyinlib)
        (documents-flash--regexp "abc")
        (documents-flash--regexp "abc")
        (should (= calls 1))))))

(ert-deftest documents-flash-only-the-nearest-matches-are-marked ()
  (let* ((text (mapconcat #'identity (make-list 200 "ab") " "))
         (lines (documents-flash-tests--lines text))
         (matches (documents-flash--matches "a" lines))
         (documents-flash-max-targets 5))
    (should (= 200 (length matches)))
    (cl-letf (((symbol-function 'documents-flash--box) (lambda (&rest _) '(0 0 1 1))))
      (let ((targets (documents-flash--targets matches)))
        (should (= 5 (length targets)))
        ;; Without a caret the first ones in reading order stay.
        (should (equal (nth 2 (plist-get (car targets) :pos)) 0))))))

(provide 'documents-flash-tests)
