# texink

A quiet LaTeX editor for the terminal, made for writing on an Android phone or tablet in Termux. It is one Python file, using only the standard library, and it works offline and without X11.

- **It reads as what LaTeX makes of it.** The preamble is a summary of the document, its packages and commands; formulas, tables, lists, captions and references read as text; a figure shows its file and caption. Move into a piece and it turns into its code; move out and it reads again. ^T switches the whole file to code and back. Comments, and any notes you name in the settings, are hidden and saved back exactly as they were.
- **It makes the PDF for you.** ^S saves and runs `latexmk` in the background; ^E goes to the next error, ^P opens the PDF.
- **It shows the page.** ^R opens a live preview in the browser: the text in the PDF's own fonts, with equations, tables and figures typeset by LaTeX with your document's own preamble. It follows the cursor as you type.
- **It keeps your work.** Unsaved text is copied every few seconds, because Android may stop Termux at any moment.

```
texink              go on where you stopped
texink FILE.tex     open a file (or a folder)
texink pdf [FILE]   make the PDF, and say plainly what went wrong if it fails
texink new "Title"  start a new paper in the library folder
texink --help       every command and key
```

## Install

Copy `texink` to a folder on your `PATH`, such as `~/.local/bin`, and make it executable.

It needs Python 3.9 or later and a TeX distribution with `latexmk`. The preview also needs poppler-utils (`pdffonts`, `pdftocairo`, `pdftoppm`, `pdftotext`), and uses the document's fonts if they are OpenType files that `kpsewhich` can find. On Android, `termux-open` and `termux-open-url` open the PDF and the browser; elsewhere texink shows the file or the address instead.

Settings are in `~/.config/texink/config`. The preview's pictures are kept in `~/.local/state/texink/page`, which can be deleted at any time. The preview is served on 127.0.0.1 only, at an address that changes each time.

## Status

Written for one writer's use and tested only on Android, in Termux with an Ubuntu proot, with Python 3.12, on one book and on a fresh article. It has not been tried on desktop Linux or macOS. Reports and fixes are welcome.

## Licence

MIT, see [LICENSE](LICENSE).
