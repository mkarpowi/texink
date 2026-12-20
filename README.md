# ink

A quiet LaTeX editor for the terminal. One Python file, standard library only; it works offline and without X11, in Termux with proot.

    ink                 go on where you stopped
    ink FILE.tex        open a file (or a folder)
    ink --help          all commands and keys

## The page in the browser

Ctrl+R opens the chapter in the browser, in the PDF's own type, with equations and figures typeset by LaTeX. It follows the cursor and updates as you type. The page is served on 127.0.0.1 only, at an address that changes each time.

It also needs `pdffonts` and `pdftocairo` (poppler-utils), and `termux-open-url` to open the browser by itself. Pictures are kept in `~/.local/state/ink/page`, which can be deleted at any time.

Needs Python 3.9 or later and `latexmk` with a TeX distribution. Settings are in `~/.config/ink/config`.

Install: `ln -s ~/ink/ink ~/.local/bin/ink`
