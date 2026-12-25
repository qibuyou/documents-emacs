# documents-emacs

A fast PDF / EPUB / XPS / CBZ viewer for stock GNU Emacs, built on a Rust dynamic
module and [MuPDF](https://mupdf.com). It is a port of the document viewer of
[Romacs](https://github.com/romacs-org/romacs) (`romacs-documents`), with the editing
features of [qibuyou/documents-enhance](https://github.com/qibuyou/documents-enhance)
(highlights, underlines, backlinks, flash labels, caret mode, night mode).

[中文说明](README_zh.md)

## Features

- Continuous scrolling, zoom, fit width / page, outline (`imenu`), page labels, links, search.
- Rendering on worker threads; frames drawn on the CPU as images, or on the GPU through
  [egfx](https://github.com/emacs-gfx/egfx) (X11 only, see below).
- Highlight / underline / note annotations written into the PDF (incremental save).
- `f` flash labels for links and highlights, `c` caret mode (select text from the keyboard),
  night mode, backlinks with a preview of the passage.
- Notes, bookmarks, registers and reading places kept in SQLite.
- `documents-log-mode` records what you do and what it costs, for performance reports.

## Requirements

- GNU Emacs 29.1 or newer built with `--with-modules`, and SQLite support.
- The module `documents-module.so` (`.dylib` on macOS, `.dll` on Windows): download it or build it.
  Building needs a Rust toolchain and a C compiler (MuPDF is compiled from source).
- Optional: egfx for the GPU path.

## Installation

### 1. With straight.el and use-package (no compiler needed)

    (use-package documents
      :straight (documents :type git :host github :repo "qibuyou/documents-emacs"
                           :files ("lisp/*.el"))
      :init
      (setq documents-native-auto-install t)   ; download the module without asking
      :config
      (documents-install)                      ; open PDF/EPUB/... files with it
      (require 'documents-extras))             ; optional parts, see below

straight installs the Lisp; the first time it loads, the module built by
`.github/workflows/native.yml` for your platform is downloaded from the release
`native-v<documents-native-version>`, checked against the SHA-256 in its
`manifest.json`, and saved in `~/.emacs.d/documents/`. No restart is needed.

Prebuilt platforms: Linux x86_64 and arm64 (glibc 2.35 or newer), macOS arm64
and x86_64, Windows x86_64. Windows also needs the Microsoft Visual C++
Redistributable, and draws through Emacs images (the egfx GPU path is for X11
and Wayland).

Leave `documents-native-auto-install` at its default, `ask`, to be asked first.
After `M-x straight-pull-package`, rebuild (`M-x straight-rebuild-package`) and
restart Emacs; if the new Lisp goes with a newer module, it is downloaded then.

### 2. By hand

    git clone https://github.com/qibuyou/documents-emacs
    cd documents-emacs
    make            # build with Rust and a C compiler, copy to lisp/, byte-compile
    make test       # cargo tests and the ERT tests

or skip `make` and let `M-x documents-install-native` fetch the module. Then:

    (use-package documents
      :load-path "/path/to/documents-emacs/lisp"
      :config
      (documents-install)
      (require 'documents-extras))

`documents-extras` loads `documents-float`, `-pick`, `-caret`, `-flash`, `-highlight`,
`-night-mode` and `-backlink`. Load only the ones you want instead if you prefer.

Maintainers: when the module changes, raise `documents-native-version` in
`lisp/documents-install.el` and push the tag `native-v<version>`. The workflow
also runs on pull requests (and by hand) to check that every platform builds.

## Keys

In a document buffer (`documents-mode`):

| Key | Command |
|-----|---------|
| `SPC` `S-SPC` `C-v` `M-v` `<next>` `<prior>` | scroll by screen |
| `C-n` `C-p` `<down>` `<up>` | scroll by line |
| `n` `p` `<right>` `<left>` | next / previous page |
| `M-<` `M->`, `M-g g`, `M-g l` | first / last page, go to page, go to page label |
| `l` `r` | back / forward in the jump history |
| `+` `-` `W` `P` | zoom in / out, fit width, fit page |
| `i` | invert colours |
| `C-s` `s` `C-r` | search, next, previous (`s` is flash-jump and `S` search-again once `documents-flash` is loaded) |
| `w` / `M-w` | copy the selection |
| `v` | text of the current page |
| `o` | outline (`imenu`) |
| `t` `T` | add a note / go to a note |
| `m` `'` | register: set / jump |

With `documents-extras`:

| Key | Command |
|-----|---------|
| `f` | flash: letter labels to follow a link or read a highlight's note (see Flash) |
| `s` `S` | jump the caret to text by its first letters; search again |
| `c` | caret mode: vim-like movement and selection in the page text |
| `a h` `a u` | highlight / underline the selection |
| `a e` `a d` | edit the note / delete the highlight |
| `a p` | label the highlights in view; the one you pick shows its note in a card |
| `a y` `a Y` `a o` `a r` | backlinks: copy a quote with link / send it to a note / open the note / reread notes |
| `a l` | list highlights and backlinks with a preview of the passage |
| `C-t` | list every match of a search with a preview |
| `documents-night-mode` | dark pages (command, no key) |

`a l` and `C-t` ask through your own `completing-read` interface (vertico, the default one, ...)
and draw the preview in a floating card once the selection has rested for
`documents-pick-preview-delay` seconds. Set `documents-pick-style` to `float` for a list and
preview card drawn by this package. The selection is read from vertico or from the default
completion; ivy and icomplete list but do not preview.

## Flash: jump by label

`f` puts a letter on every link, highlight and backlink in view (after flash.nvim). Type the letter
to follow the link, or to read the highlight's note in a card (`↑ ↓ j k SPC DEL` scroll it, any other
key closes). `a e`, `a d` and `a p` choose their target by label the same way.
With caret mode loaded, `s` puts the caret on any text in view: type the first letters of the word
until it has a label, then the label (`RET` takes the nearest). With
[pinyinlib](https://github.com/cute-jumper/pinyinlib.el) installed a letter also stands for Chinese
characters whose pinyin starts with it. The search's "next match" is then `S`.
Options: `documents-flash-letters` (the label alphabet), `documents-flash-dot` (label size).

## Backlinks and Markdown notes

A Markdown link that names a selection,

    [quote](file:///path/x.pdf#page=3&rect=3,x0,y0,x1,y1)

tints that passage in the PDF. The PDF is never changed by backlinks: the tints are read from your
notes (every `.md` file under `documents-backlink-directory`, default `~/notes/`, plus Markdown
buffers you have open).

In a PDF: select text (mouse, or caret mode: `c`, move, `v`, move), then

| Key | |
|-----|-|
| `a y` | highlight the selection and copy a quote with its link (`C-u`: the link only) |
| `a Y` | put it straight into the last Markdown note you used, and stay in the PDF |
| `a o` | open the note behind a highlight (pick by label) |
| `a l` | list highlights and backlinks, preview the passage, go to one |
| `a d` | delete a highlight or backlink, after asking |
| `a r` | read the notes again |

**Following from the note** (Markdown to PDF): put point on the link and press
`M-x documents-backlink-follow-at-point` (works in any buffer; bind it as you like). With
[markdown-mode](https://github.com/jrblevin/markdown-mode), `RET` / `C-c C-o`
(`markdown-follow-link-at-point`) does it too for such links once `documents-backlink` is loaded. The PDF opens
beside the note with the passage marked; `C-g` clears the mark. Other links behave as usual.
Tested here: following from a plain buffer opens the PDF at the passage. Not tested: markdown-mode itself
(not installed in my environment), so the advice on `markdown-follow-link-at-point` is untested.

## Live documents: the viewer without the file

A producer of pages (an incremental TeX engine, a notebook, a renderer) can use the viewer without writing a
whole file for each change. It makes a live document and hands over one-page PDFs (unibyte strings); only the page
that changed is read and drawn again, and everything the viewer does with a file works on it.

```elisp
(require 'documents-live)
(let ((buffer (documents-live-create "*my preview*")))
  (documents-live-set-page 1 pdf-bytes buffer)   ; page 1 is now this one-page PDF
  (documents-live-set-pages 3 buffer))           ; the document has 3 pages
```

| Function or hook | Does |
|---|---|
| `documents-live-create NAME` | a buffer showing a document with no pages yet |
| `documents-live-set-page PAGE PDF` | replace one page (given before a window exists, it waits) |
| `documents-live-set-pages COUNT` | the document is COUNT pages long |
| `documents-live-position` | where the reader is, as `(PAGE X Y)`: caret, else selection, else window top |
| `documents-live-reveal HITS [SECONDS]` | go to and mark `(PAGE (X0 Y0 X1 Y1))` places |
| `documents-click-functions` | hook run with `(PAGE X Y)` on **Ctrl-click**, for any document |

Places are pages from 1 and points from the page's top left. Packages built on it:
[documents-flashtex](https://github.com/qibuyou/documents-flashtex) shows an incremental LaTeX preview (FlashTeX); TeX lives there, this package knows nothing of it.

## GPU path

With [egfx](https://github.com/emacs-gfx/egfx) installed, a view becomes a native
window drawn by a wgpu render thread: no page images cross into Emacs, so scrolling does not depend on
Emacs's redisplay. It needs `window-system` `x` (X11 or XWayland); **on pgtk (Wayland) a "pixels" path is used instead**: the module renders the frame and hands raw RGB to egfx's native GPU surface (`egfx-present-pixels`), skipping Emacs's image redisplay. Frames reach egfx through an owner-only file in `XDG_RUNTIME_DIR`, not as Lisp strings, which kept the collector busy while scrolling. While a floating card (picker preview, backlinks, highlights) is up, the GPU surface is taken down and the page is drawn as an image, because egfx's Wayland surface cannot be cut through; it returns when the card closes. It was verified only on headless weston with software Vulkan; when floating (not maximized) the GTK client-side shadow can offset the surface by about 26 px (egfx limitation).
Set `documents-use-gpu` to `nil` to force the CPU path. The log header says which one is in use.

## Performance

On the CPU path each frame is one PBM image, so scrolling costs a redisplay per frame (about
6 of 8 ms per frame in a 1500x900 window on a test VM). Measures taken:

- one forced redisplay per module tick; the next one waits 1.5 times as long as a moving frame
  takes (0.5 times when egfx takes the pixels, leaving Emacs nothing to draw);
- `gc-cons-threshold` is raised while a view moves and the garbage collected after 1 s idle
  (`documents-gc-threshold`);
- `bidi-display-reordering` and `auto-hscroll-mode` are off in document buffers;
- the scroll target runs at most 1 line ahead of the picture and has a minimum speed, so a held key
  stops soon after release; stretched draft frames are not smoothed.

Not done: Vellumory-style strips of images scrolled by moving the window; that needs a different
architecture. If scrolling is still too heavy, use the GPU path (X11) or report with a log.

### Log mode

`M-x documents-log-mode` writes `documents-log-file` (`~/.emacs.d/documents-log.txt`): a header
(Emacs, window system, CPU/GPU path, font, theme, mode line), each command (a held key is one line),
and every second the Emacs CPU %, the render thread's CPU % (GPU path, Linux), module / fetch / redisplay
milliseconds and GC. Only command and key names are recorded, never document text.
`M-x documents-log-show` opens it.

## Customization

`M-x customize-group RET documents`. The main options: `documents-fit`, `documents-invert`,
`documents-use-gpu`, `documents-pixel-scale`, `documents-frame-interval`, `documents-gc-threshold`,
`documents-pick-style`, `documents-float-fraction`, `documents-log-file`.

## Layout

    lisp/                 Emacs Lisp (documents.el is the entry point)
    module/               the dynamic module (Rust): views, annotations, GPU path, queries
    crates/romacs-documents/   Romacs's document engine (worker pool, search, selection)
    crates/vendor/mupdf/       mupdf-rs 0.8 with a page-tree cache patch (see its ROMACS.md)
    test/                 ERT tests;  Rust tests live next to the code
    .github/workflows/    prebuilt module workflow

## What is whose

| Part | Origin |
|---|---|
| `crates/romacs-documents`, `module/src/view/{layout,store}.rs`, most of `lisp/documents*.el` | Romacs |
| `lisp/documents-{caret,flash,highlight,backlink,night-mode}.el` | qibuyou/documents-enhance, ported |
| `module/src/{canvas,gpu,annot,emacs,primitives,session,query}.rs`, `lisp/documents-{view,float,pick,log,install,extras}.el` | new here |

## Status

Tested on Linux under X11 (Xvfb, software Vulkan): CPU and GPU paths, highlights, night mode, caret,
flash, picker, log. **Not tested:** real Wayland compositors (the pixels path ran only on headless weston), macOS, a real GPU, vertico, backlinks with real
Markdown notes, the prebuilt-module workflow on GitHub.

## License

GPL-3.0-or-later (`COPYING`). `crates/vendor/mupdf` is AGPL-3.0 (see its LICENSE), so a built module is too.
