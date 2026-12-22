# texink

A quiet LaTeX editor for the terminal, made for writing on an Android phone or tablet in Termux. It is one Python file, using only the standard library, and it works offline and without X11.

- **It reads as what LaTeX makes of it.** The preamble is a summary of the document, its packages and commands; formulas, tables, lists, captions and references read as text; a figure shows its file and caption. Move into a piece and it turns into its code; move out and it reads again. ^T switches the whole file to code and back. Comments, and any notes you name in the settings, are hidden and saved back exactly as they were.
- **It makes the PDF for you.** ^S saves and runs `latexmk` in the background; ^E goes to the next error, ^P opens the PDF.
- **You read and write on the page.** ^R, or `texink write`, opens the document in the browser: the text in the PDF's own fonts, with equations, tables and figures typeset by LaTeX with your document's own preamble. Tap a paragraph and write in it, in the same type; tap an equation or a figure and its code opens under the picture. The terminal follows, and either one can save and undo. **Aa** sets the size and the width of the text, with three places to start from:

  | | in the hand | a tablet on its side, as a laptop | for |
  |---|---|---|---|
  | Relaxed | 24 px, 50 characters in a line | 30 px, 70 characters | long reading, tired eyes |
  | Balanced | 21 px, 55 characters | 26 px, 80 characters | writing every day |
  | Page | 17 px, 70 characters | 21 px, 80 characters | judging the text as printed, seeing more at once |

  On a screen, reading was easiest from 24 px (18 points) up in [Rello, Pielot and Marcos 2016](https://researchr.org/publication/RelloPM16); lines of 55 characters were understood better than lines of 100 and judged easiest to read, in the studies reviewed by [Dyson 2004](https://gwern.net/doc/design/typography/2004-dyson.pdf). Each kind of screen keeps its own choice, so a folded phone and its open screen can differ. Or set your own: drag the handle at either edge of the text, or use the sliders, up to the whole screen. [WCAG](https://www.w3.org/WAI/WCAG22/Understanding/visual-presentation) advises at most 80 characters. In the terminal, Alt+← and Alt+→ make the text narrower or wider. Below 45 characters the right edge is left uneven, because stretching short lines opens holes between the words.
- **You can talk a passage through.** Mark some text on the page, press Talk, and say what you want, by typing or dictating. Claude or Codex answers through its own command-line program, and you see the text change, with every change marked, while you talk. Nothing enters your document until you press Keep.
- **It keeps your work.** Unsaved text is copied every few seconds, because Android may stop Termux at any moment.

```
texink              go on where you stopped
texink FILE.tex     open a file (or a folder)
texink write [FILE] open it, and the page to write on, at once
texink pdf [FILE]   make the PDF, and say plainly what went wrong if it fails
texink new "Title"  start a new paper in the library folder
texink --help       every command and key
```

## Install

Copy `texink` to a folder on your `PATH`, such as `~/.local/bin`, and make it executable.

It needs Python 3.9 or later and a TeX distribution with `latexmk`. The page also needs poppler-utils (`pdffonts`, `pdftocairo`, `pdftoppm`, `pdftotext`), and uses the document's fonts if they are OpenType files that `kpsewhich` can find. On Android, `termux-open` and `termux-open-url` open the PDF and the browser; elsewhere texink shows the file or the address instead.

Settings are in `~/.config/texink/config`; `theme` can be `paper`, `night` or `terminal` (your terminal's own colours). The page's pictures are kept in `~/.local/state/texink/page`, which can be deleted at any time. The page is served on 127.0.0.1 only, at an address that changes each time.

Talk needs `claude` (Claude Code) or `codex` installed and signed in; `agent` in the settings says which comes first. When you ask for something, texink sends that company your words, the passage, the document's title and a little of the text on either side. It sends nothing otherwise. The agent is started without tools (Claude) or in a read-only sandbox (Codex), and only the marked passage can change. The microphone button uses the browser's own speech recognition, which may send the sound to the browser's maker; your keyboard's dictation works too.

## Phones, foldables and tablets

The page and the terminal fit themselves to the screen: a phone upright or on its side, a foldable closed or open, a tablet, or half of any of them in split view. Fold, unfold or turn the device while you write: the piece stays open and the line you are reading stays where it was. If the browser asks for desktop sites, the page corrects its size.

To set up a new Android device, install [Termux](https://github.com/termux/termux-app), then in it:

```
pkg install proot-distro
proot-distro install ubuntu
proot-distro login ubuntu
```

and in Ubuntu, where this logs you in as root, as `apt` needs:

```
apt update
apt install git python3 latexmk poppler-utils texlive-latex-extra texlive-fonts-recommended texlive-science
git clone https://github.com/mkarpowi/texink ~/texink
mkdir -p ~/.local/bin && ln -s ~/texink/texink ~/.local/bin/texink
```

If `texink` is not found, log in again, or add `~/.local/bin` to your `PATH`. Add whatever fonts and packages your documents use. If you work in Ubuntu as another user, run the last two lines as that user; fonts and packages for TeX can also go in that user's own `~/texmf`, without root. On Samsung devices, add Termux to Settings → Battery → Background usage limits → Never auto sleeping apps, so that texink is not stopped while the browser is in front.

If something looks wrong on a screen, `~/.local/state/texink/screens.json` and `page-errors.txt` say what the browser reported. They stay on your device.

## Status

Written for one writer's use and tested only on Android, in Termux with an Ubuntu proot, with Python 3.12, on one book and on a fresh article. It has not been tried on desktop Linux or macOS. Reports and fixes are welcome.

## Licence

MIT, see [LICENSE](LICENSE).
