# documents-emacs

给原版 GNU Emacs 用的 PDF / EPUB / XPS / CBZ 阅读器，基于 Rust 动态模块和 [MuPDF](https://mupdf.com)。
移植自 [Romacs](https://github.com/romacs-org/romacs) 的文档查看器（`romacs-documents`），并带上
[qibuyou/documents-enhance](https://github.com/qibuyou/documents-enhance) 的批注功能
（高亮、下划线、反向链接、flash 标签、光标模式、夜间模式）。

[English](README.md)

## 功能

- 连续滚动、缩放、适应宽度/整页、目录（`imenu`）、页码标签、链接、搜索。
- 渲染在工作线程；画面用 CPU 以图片显示，或通过 [egfx](https://github.com/emacs-gfx/egfx) 走 GPU（仅 X11）。
- 高亮 / 下划线 / 笔记批注，直接写入 PDF（增量保存）。
- `f` 标签跳转，`c` 键盘光标选字，夜间模式，反向链接带段落预览。
- 笔记、书签、寄存器、阅读位置存入 SQLite。
- `documents-log-mode` 记录操作和性能数据，便于反馈卡顿。

## 依赖

- GNU Emacs 29.1+，编译时带 `--with-modules`，支持 SQLite。
- 模块 `documents-module.so`（macOS 为 `.dylib`，Windows 为 `.dll`）：下载预编译版或自己编译。
  自己编译需要 Rust 工具链和 C 编译器（MuPDF 从源码编译）。
- 可选：egfx（GPU 路径）。

## 安装

### 1. straight.el + use-package（不需要编译器）

    (use-package documents
      :straight (documents :type git :host github :repo "qibuyou/documents-emacs"
                           :files ("lisp/*.el"))
      :init
      (setq documents-native-auto-install t)   ; 缺模块时直接下载，不询问
      :config
      (documents-install)                      ; 用它打开 PDF/EPUB 等
      (require 'documents-extras))             ; 可选功能

straight 只安装 Lisp 文件；第一次加载时，会从 release `native-v<documents-native-version>`
下载 `.github/workflows/native.yml` 为当前平台编译好的模块，按 `manifest.json` 里的
SHA-256 校验后保存到 `~/.emacs.d/documents/`，不用重启。

预编译平台：Linux x86_64 / arm64（glibc 2.35 及以上）、macOS arm64 / x86_64、
Windows x86_64。Windows 还需要 Microsoft Visual C++ 运行库（Redistributable），
并且用 Emacs 图像显示（egfx 的 GPU 路径只支持 X11 和 Wayland）。

`documents-native-auto-install` 默认是 `ask`（下载前询问）。更新时先
`M-x straight-pull-package`，再 `M-x straight-rebuild-package` 并重启 Emacs；
如果新版 Lisp 需要新模块，启动时会自动下载。

### 2. 手动安装

    git clone https://github.com/qibuyou/documents-emacs
    cd documents-emacs
    make          # 用 Rust 和 C 编译器编译，复制到 lisp/，字节编译
    make test

也可以不 `make`，用 `M-x documents-install-native` 下载模块。然后：

    (use-package documents
      :load-path "/path/to/documents-emacs/lisp"
      :config
      (documents-install)
      (require 'documents-extras))

`documents-extras` 一次加载 `documents-float`、`-pick`、`-caret`、`-flash`、`-highlight`、
`-night-mode`、`-backlink`；只想要部分功能就分别 `require`。

维护者：模块有改动时，提高 `lisp/documents-install.el` 里的 `documents-native-version`，
再推送标签 `native-v<版本>`。workflow 在 pull request 和手动触发时也会运行，只检查各平台能否编译。

## 按键

文档 buffer（`documents-mode`）：

| 键 | 作用 |
|----|------|
| `SPC` `S-SPC` `C-v` `M-v` `<next>` `<prior>` | 按屏滚动 |
| `C-n` `C-p` `<down>` `<up>` | 按行滚动 |
| `n` `p` `<right>` `<left>` | 下一页 / 上一页 |
| `M-<` `M->`、`M-g g`、`M-g l` | 首页 / 末页、跳页、跳页码标签 |
| `l` `r` | 跳转历史后退 / 前进 |
| `+` `-` `W` `P` | 放大 / 缩小 / 适应宽度 / 适应整页 |
| `i` | 反色 |
| `C-s` `s` `C-r` | 搜索 / 下一个 / 上一个（加载 `documents-flash` 后 `s` 变为 flash 跳转，`S` 为下一个） |
| `w` / `M-w` | 复制选区 |
| `v` | 当前页文本 |
| `o` | 目录（`imenu`） |
| `t` `T` | 添加笔记 / 跳到笔记 |
| `m` `'` | 寄存器：设置 / 跳转 |

加载 `documents-extras` 后：

| 键 | 作用 |
|----|------|
| `f` | flash：用字母标签跳转链接、查看高亮笔记（见 Flash） |
| `s` `S` | 按首字母把光标跳到文字上；再次搜索 |
| `c` | 光标模式：在页面文字里像 vim 一样移动和选择 |
| `a h` `a u` | 高亮 / 下划线选区 |
| `a e` `a d` | 编辑笔记 / 删除高亮 |
| `a p` | 给当前屏的高亮打标签，选中的在浮动卡片里显示笔记 |
| `a y` `a Y` `a o` `a r` | 反向链接：复制引文 / 送到笔记 / 打开笔记 / 重读笔记 |
| `a l` | 列出高亮和反向链接，带段落预览 |
| `C-t` | 列出搜索的所有命中，带预览 |
| `documents-night-mode` | 夜间模式（命令，无按键） |

`a l` 和 `C-t` 走你自己的 `completing-read` 界面（vertico、默认补全等），选中项停下
`documents-pick-preview-delay` 秒后才在浮动卡片里画预览。把 `documents-pick-style` 设为 `float` 则用本包自绘的列表。
选中项只能从 vertico 或默认补全读取；ivy、icomplete 能选但没有预览。

## Flash：按标签跳转

`f` 给当前屏的每个链接、高亮和反向链接标上字母（仿 flash.nvim）。按字母即跳转链接，或在卡片里
查看高亮的笔记（`↑ ↓ j k SPC DEL` 滚动，其他键关闭）。`a e`、`a d`、`a p` 也用同样的标签选目标。
加载光标模式后，`s` 可以把光标放到当前屏任意文字上：输入词的前几个字母直到出现标签，再按标签（`RET` 取最近的）。
安装 [pinyinlib](https://github.com/cute-jumper/pinyinlib.el) 后，一个字母也代表拼音以它开头的汉字。
此时搜索的“下一个”改为 `S`。选项：`documents-flash-letters`（标签字母表）、`documents-flash-dot`（标签大小）。

## 反向链接与 Markdown 笔记

指向某段选区的 Markdown 链接

    [引文](file:///path/x.pdf#page=3&rect=3,x0,y0,x1,y1)

会在 PDF 里把那一段着色。反向链接不修改 PDF：着色是从笔记里读出来的
（`documents-backlink-directory`（默认 `~/notes/`）下所有 `.md` 文件，以及已打开的 Markdown buffer）。

在 PDF 里：先选中文字（鼠标，或光标模式：`c`、移动、`v`、移动），然后

| 键 | 作用 |
|----|------|
| `a y` | 高亮选区并复制带链接的引文（`C-u`：只复制链接） |
| `a Y` | 直接放进最近用过的 Markdown 笔记，留在 PDF |
| `a o` | 打开高亮背后的笔记（按标签选） |
| `a l` | 列出高亮和反向链接，预览段落，跳转 |
| `a d` | 确认后删除高亮或反向链接 |
| `a r` | 重新读取笔记 |

**从笔记跳转**（Markdown 到 PDF）：光标放在链接上，`M-x documents-backlink-follow-at-point`
（任何 buffer 都可用，按键自己绑）。装了 [markdown-mode](https://github.com/jrblevin/markdown-mode) 时，
加载 `documents-backlink` 后，对这类链接按 `RET` / `C-c C-o`（`markdown-follow-link-at-point`）也会这样跳。
PDF 在笔记旁边打开并标出那一段，`C-g` 清除标记，其他链接照常。
已测试：在普通 buffer 里跳转能打开 PDF 并定位到段落。**未测试**：markdown-mode 本身（我的环境没装），
所以对 `markdown-follow-link-at-point` 的 advice 没验证过。

## 活文档：没有文件的查看器

页面的生产者（增量 TeX 引擎、笔记本、渲染器）不必每次变化都写一个完整文件就能使用查看器：它建立一个活文档，交来单页 PDF（unibyte 字符串）；只有变化的那一页被重新读取和重绘，查看器对文件能做的一切在它上面也都能做。

```elisp
(require 'documents-live)
(let ((buffer (documents-live-create "*my preview*")))
  (documents-live-set-page 1 pdf-bytes buffer)   ; 第 1 页现在是这个单页 PDF
  (documents-live-set-pages 3 buffer))           ; 文档共 3 页
```

| 函数或钩子 | 作用 |
|---|---|
| `documents-live-create NAME` | 一个显示尚无页面的文档的缓冲区 |
| `documents-live-set-page PAGE PDF` | 替换一页（窗口出现前交来的会先排队） |
| `documents-live-set-pages COUNT` | 文档共 COUNT 页 |
| `documents-live-position` | 读者所在位置 `(PAGE X Y)`：caret，否则选区，否则窗口顶部 |
| `documents-live-reveal HITS [SECONDS]` | 跳到并标出 `(PAGE (X0 Y0 X1 Y1))` 处 |
| `documents-click-functions` | **Ctrl+点击**时以 `(PAGE X Y)` 调用的钩子，对任何文档都有效 |

位置是从 1 起的页码和相对页面左上角的点数。基于它的包：[documents-flashtex](https://github.com/qibuyou/documents-flashtex) 显示增量 LaTeX 预览（FlashTeX），TeX 的逻辑全在那个包里，本包不涉及。

## GPU 路径

安装 [egfx](https://github.com/emacs-gfx/egfx) 后，视图变成由 wgpu 渲染线程绘制的原生窗口，
页面图片不再进入 Emacs，滚动不依赖 Emacs 重绘。需要 `window-system` 为 `x`（X11 或 XWayland），
**pgtk（Wayland）下走“pixels”路径**：模块渲染帧，把原始 RGB 交给 egfx 的原生 GPU 表面（`egfx-present-pixels`），绕开 Emacs 的图像重绘。帧经由 `XDG_RUNTIME_DIR` 下仅本人可读的文件传给 egfx，不生成 Lisp 字符串（避免滚动时频繁 GC）。浮动卡片（选择器预览、反向链接、高亮）显示期间会撤下 GPU 表面、改用图像显示页面（egfx 的 Wayland 表面无法挖洞），卡片关闭后恢复。仅在无头 weston + 软件 Vulkan 下验证过；窗口浮动（未最大化）时 GTK 客户端阴影会让表面偏移约 26 px（egfx 的限制）。`documents-use-gpu` 设为 `nil` 强制用 CPU。日志开头会写明当前路径。

## 性能

CPU 路径每帧是一张 PBM 图片，滚动每帧都要重绘一次（测试机上 1500x900 窗口约 8 ms 里重绘占 6 ms）。已做：

- 每个模块 tick 只强制重绘一次；下一次至少等运动帧耗时的 1.5 倍（交给 egfx 的像素帧为 0.5 倍，因为不需要 Emacs 重绘）；
- 视图滚动时提高 `gc-cons-threshold`，空闲 1 秒后再回收（`documents-gc-threshold`）；
- 文档 buffer 里关闭 `bidi-display-reordering` 和 `auto-hscroll-mode`；
- 滚动目标最多比画面超前 1 行，且有最低滚动速度，松开按键后很快停住；运动中的草稿帧放大时不做平滑。

没做：Vellumory 那种把页面切成图片条、靠移动窗口滚动的方案，那需要不同的架构。
如果仍然吃力，请用 GPU 路径（X11），或带上日志反馈。

### 日志模式

`M-x documents-log-mode` 写入 `documents-log-file`（`~/.emacs.d/documents-log.txt`）：开头是环境
（Emacs、窗口系统、CPU/GPU 路径、字体、主题、mode line），每条命令一行（按住合并），
以及每秒的 Emacs CPU %、渲染线程 CPU %（GPU 路径、Linux）、模块 / 取帧 / 重绘毫秒数和 GC。
只记命令名和按键名，不记文档内容。`M-x documents-log-show` 打开。

## 定制

`M-x customize-group RET documents`。主要选项：`documents-fit`、`documents-invert`、
`documents-use-gpu`、`documents-pixel-scale`、`documents-frame-interval`、`documents-gc-threshold`、
`documents-pick-style`、`documents-float-fraction`、`documents-log-file`。

## 目录

    lisp/                 Emacs Lisp（入口 documents.el）
    module/               动态模块（Rust）：视图、批注、GPU 路径、查询
    crates/romacs-documents/   Romacs 的文档引擎（工作线程池、搜索、选择）
    crates/vendor/mupdf/       mupdf-rs 0.8，加了页树缓存补丁（见其 ROMACS.md）
    test/                 ERT 测试；Rust 测试在代码旁
    .github/workflows/    预编译模块的工作流

## 出处

| 部分 | 来源 |
|---|---|
| `crates/romacs-documents`、`module/src/view/{layout,store}.rs`、多数 `lisp/documents*.el` | Romacs |
| `lisp/documents-{caret,flash,highlight,backlink,night-mode}.el` | qibuyou/documents-enhance（移植） |
| `module/src/{canvas,gpu,annot,emacs,primitives,session,query}.rs`、`lisp/documents-{view,float,pick,log,install,extras}.el` | 本项目新写 |

## 状态

在 Linux/X11 下测试过（Xvfb、软件 Vulkan）：CPU 和 GPU 路径、高亮、夜间模式、光标、flash、列表选择、日志。
**未测试**：真实 Wayland 合成器（pixels 路径只在无头 weston 上跑过）、macOS、真实 GPU、vertico、带真实 Markdown 笔记的反向链接、GitHub 上的预编译工作流。

## 许可

GPL-3.0-or-later（`COPYING`）。`crates/vendor/mupdf` 为 AGPL-3.0（见其 LICENSE），因此编译出的模块也受其约束。
