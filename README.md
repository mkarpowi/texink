# ink

A quiet LaTeX editor for the terminal. One Python file, standard library only; it works offline and without X11, in Termux with proot.

    ink                 go on where you stopped
    ink FILE.tex        open a file (or a folder)
    ink --help          all commands and keys

Needs Python 3.9 or later and `latexmk` with a TeX distribution. Settings are in `~/.config/ink/config`.

Install: `ln -s ~/ink/ink ~/.local/bin/ink`
