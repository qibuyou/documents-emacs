# Build the module into lisp/, run the tests.
EMACS ?= emacs
CARGO ?= cargo
SUFFIX = $(shell $(EMACS) -Q --batch --eval '(princ module-file-suffix)')
# What cargo calls a cdylib here.
UNAME = $(shell uname)
BUILT = $(if $(filter Darwin,$(UNAME)),libdocuments_module.dylib,$(if $(filter MINGW% MSYS%,$(UNAME)),documents_module.dll,libdocuments_module.so))
MODULE = lisp/documents-module$(SUFFIX)
LOAD = $(EMACS) -Q --batch -L lisp -L test

all: module compile

module:
	$(CARGO) build --release
	cp target/release/$(BUILT) $(MODULE)

compile: module
	$(LOAD) --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile lisp/*.el

test: all
	$(CARGO) test --release
	$(LOAD) -l documents-tests -l documents-view-tests -l documents-live-tests -l documents-flash-tests -f ert-run-tests-batch-and-exit

clean:
	$(CARGO) clean
	rm -f lisp/*.elc $(MODULE)

.PHONY: all module compile test clean
