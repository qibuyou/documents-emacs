;;; documents-install.el --- Fetch the prebuilt module  -*- lexical-binding: t; -*-

;;; Commentary:

;; `documents-install-native' downloads the dynamic module built by the
;; `native' workflow (.github/workflows/native.yml) for this platform, checks
;; its SHA-256 against the release's manifest.json, and keeps it in
;; `documents-native-directory', so nobody needs a Rust toolchain and a C
;; compiler.  The scheme is the one egfx uses for its own modules.

;;; Code:

(require 'json)
(require 'url)

(defgroup documents-install nil "Prebuilt module for documents." :group 'documents)

(defcustom documents-native-release-url nil
  "Where a release's files are, e.g. https://github.com/OWNER/REPO/releases/download/native-v1.
`manifest.json' and the modules are looked up under it."
  :type '(choice (const nil) string))

(defcustom documents-native-directory (locate-user-emacs-file "documents/")
  "Where the downloaded module is kept."
  :type 'directory)

(defun documents-install--platform ()
  "The platform name the manifest uses, e.g. `linux-x86_64'."
  (let ((arch (car (split-string system-configuration "-"))))
    (format "%s-%s"
            (pcase system-type ('darwin "darwin") ('gnu/linux "linux") ('windows-nt "windows") (_ "unknown"))
            (pcase arch ((or "aarch64" "arm64") (if (eq system-type 'darwin) "arm64" "arm64")) ((or "x86_64" "amd64") "x86_64") (_ arch)))))

(defun documents-install--fetch (url)
  "The body of URL as a unibyte string, or an error."
  (let ((buffer (url-retrieve-synchronously url t t 60)))
    (unless buffer (error "Could not fetch %s" url))
    (with-current-buffer buffer
      (unwind-protect
          (progn
            (goto-char (point-min))
            (unless (looking-at "HTTP/[0-9.]+ 200") (error "Fetching %s: %s" url (buffer-substring (point) (line-end-position))))
            (re-search-forward "\r?\n\r?\n")
            (encode-coding-string (buffer-substring-no-properties (point) (point-max)) 'binary))
        (kill-buffer buffer)))))

;;;###autoload
(defun documents-install-native (&optional force)
  "Download the prebuilt module for this platform, unless one is already here.
With FORCE (prefix argument), fetch it again.  Restart Emacs afterwards."
  (interactive "P")
  (unless documents-native-release-url
    (user-error "Set `documents-native-release-url', or build the module with `make module'"))
  (let* ((manifest (json-parse-string (decode-coding-string (documents-install--fetch (concat (file-name-as-directory documents-native-release-url) "manifest.json")) 'utf-8)
                                      :object-type 'alist :array-type 'list))
         (module (car (alist-get 'modules manifest)))
         (platform (documents-install--platform))
         (entry (alist-get (intern platform) (alist-get 'platforms module)))
         (dest (expand-file-name (concat "documents-module" module-file-suffix) documents-native-directory)))
    (unless entry (user-error "No prebuilt module for %s; build it with `make module'" platform))
    (if (and (not force) (file-exists-p dest)
             (equal (documents-install--sha256 dest) (alist-get 'sha256 entry)))
        (message "documents: module already installed at %s" dest)
      (let ((bytes (documents-install--fetch (car (alist-get 'urls entry))))
            (want (alist-get 'sha256 entry)))
        (unless (equal (secure-hash 'sha256 bytes) want)
          (error "Downloaded module does not match the manifest's SHA-256; not installing"))
        (make-directory documents-native-directory t)
        (let ((tmp (concat dest ".part")))
          (let ((coding-system-for-write 'binary)) (write-region bytes nil tmp nil 'silent))
          (set-file-modes tmp #o755)
          (rename-file tmp dest t))
        (message "documents: installed %s; restart Emacs to load it" dest)))
    dest))

(defun documents-install--sha256 (file)
  "The SHA-256 of FILE."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

(provide 'documents-install)
;;; documents-install.el ends here
