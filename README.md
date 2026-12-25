<h1><picture><source media="(prefers-color-scheme: dark)" srcset="logo/texink-dark.svg"><img src="logo/texink.svg" alt="texink" width="300"></picture></h1>

A quiet LaTeX editor for the terminal, made for writing on an Android phone or tablet in Termux, and packaged for Ubuntu. It is one Python file, using only the standard library, and it works offline and without X11.

- **It reads as what LaTeX makes of it.** The preamble is a summary of the document, its packages and commands; formulas, tables, lists, captions and references read as text; a figure shows its file and caption. Move into a piece and it turns into its code; move out and it reads again. ^T switches the whole file to code and back. Comments, and any notes you name in the settings, are hidden and saved back exactly as they were.
- **It makes the PDF for you.** ^S saves and runs `latexmk` in the background; ^E goes to the next error, ^P opens the PDF.
- **You read and write on the page.** ^R, or `texink write`, opens the document in the browser: the text in the PDF's own fonts, with equations, tables and figures typeset by LaTeX with your document's own preamble. Tap a paragraph and write in it, in the same type; tap an equation or a figure and its code opens under the picture. The terminal follows, and either one can save and undo. **Settings** sets the size and the width of the text, with three places to start from:

  | | in the hand | a tablet on its side, as a laptop | for |
  |---|---|---|---|
  | Relaxed | 24 px, 50 characters in a line | 30 px, 70 characters | long reading, tired eyes |
  | Balanced | 21 px, 55 characters | 26 px, 80 characters | writing every day |
  | Page | 17 px, 70 characters | 21 px, 80 characters | judging the text as printed, seeing more at once |

  On a screen, reading was easiest from 24 px (18 points) up in [Rello, Pielot and Marcos 2016](https://researchr.org/publication/RelloPM16); lines of 55 characters were understood better than lines of 100 and judged easiest to read, in the studies reviewed by [Dyson 2004](https://gwern.net/doc/design/typography/2004-dyson.pdf). Each kind of screen keeps its own choice, so a folded phone and its open screen can differ. Or set your own: drag the handle at either edge of the text, or use the sliders, up to the whole screen. [WCAG](https://www.w3.org/WAI/WCAG22/Understanding/visual-presentation) advises at most 80 characters. In the terminal, Alt+← and Alt+→ make the text narrower or wider. Below 45 characters the right edge is left uneven, because stretching short lines opens holes between the words.
- **You can talk a passage through.** Mark some text on the page, press Talk, and say what you want, by typing or dictating. Claude or Codex answers through its own command-line program, and you see the text change, with every change marked, while you talk. Nothing enters your document until you press Keep.

  Or have the conversation aloud: tap **voice** and speak. The text changes, the answer is read to you, and it listens again. Say "keep it", "go back", "read it to me" or "stop", in English or Polish; tap the button while it speaks to take your turn, and the button beside it to change the language it listens for, if your browser is set to more than one. **Settings** on the page has the voice that reads to you, from those your browser offers; each is heard when you choose it.

  The microphone button, or Ctrl+M, turns the microphone off and on. Off means off at once: nothing more is heard, what was heard so far is not sent, and it stays off, also the next time you talk, until you turn it on. The conversation goes on meanwhile: type, and the answer is still read to you.
- **It remembers what you said.** Each document has one conversation, which goes on when you mark another passage or come back another day. Start a new one in Settings when you like.
- **Settings are a tap away.** ^L in the terminal, or **Settings** on the page: the model to talk with, from the list that Claude Code and Codex give for your account; quick or careful answers; colours, library folder, hidden notes. The page also has the language you speak and the voice that reads to you. There is no file to edit.
- **It keeps your work.** Unsaved text is copied every few seconds, because Android may stop Termux at any moment.

```
texink              go on where you stopped
texink FILE.tex     open a file (or a folder)
texink write [FILE] open it, and the page to write on, at once
texink pdf [FILE]   make the PDF, and say plainly what went wrong if it fails
texink new "Title"  start a new paper in the library folder
texink settings     choose the model to talk with, colours, folders
texink --help       every command and key
```

## Install

On Ubuntu 22.04 or later, install the package. If there is one under [Releases](https://github.com/mkarpowi/texink/releases), download it; or build it:

```
sudo apt install git build-essential debhelper
git clone https://github.com/mkarpowi/texink && cd texink
dpkg-buildpackage -us -uc -b
sudo apt install ../texink_*_all.deb
```

This brings LaTeX and everything else that texink needs, several hundred megabytes if you have no LaTeX yet. `sudo apt remove texink` takes the program away and leaves your documents, settings and unsaved copies.

Anywhere else, copy `texink` to a folder on your `PATH`, such as `~/.local/bin`, and make it executable.

It needs Python 3.9 or later and a TeX distribution with `latexmk`. The page also needs poppler-utils (`pdffonts`, `pdftocairo`, `pdftoppm`, `pdftotext`), and uses the document's fonts if they are OpenType files that `kpsewhich` can find. The PDF and the browser are opened by `termux-open` and `termux-open-url` on Android and by `xdg-open` on a Linux desktop; without them, for example over ssh, texink shows the file or the address instead.

Settings (^L) are kept in `~/.config/texink/config`. The page's pictures are kept in `~/.local/state/texink/page`, which can be deleted at any time. The page is served on 127.0.0.1 only, at an address that changes each time, and on Linux only to the user who runs texink.

Talk needs `claude` (Claude Code) or `codex` installed and signed in; choose the program and the model in Settings. When you ask for something, texink sends that company your words, the passage, the document's title and a little of the text on either side. It sends nothing otherwise. The agents are started without tools, and only the marked passage can change. Voice uses the browser's own speech recognition and voices, which may send the sound and the words read out to the browser's maker. Chrome has both; Firefox has no speech recognition, so the button is not shown there. The microphone is off when you turn it off, while texink speaks, after three silences, and when you leave the page. Your keyboard's dictation works too. Claude Code and Codex keep the conversations in their own folders on this device, as they do with every other; texink notes only which one belongs to which document.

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

Written for one writer's use and tested only on Android, in Termux with an Ubuntu proot, with Python 3.12, on one book and on a fresh article. The Ubuntu package passes Ubuntu's own checker, but has not been tried on a desktop computer yet; nor has macOS. Reports and fixes are welcome.

## Licence

MIT, see [LICENSE](LICENSE).
