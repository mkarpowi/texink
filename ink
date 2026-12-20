#!/usr/bin/env python3
"""ink - a quiet LaTeX editor for the terminal. Works offline, without X11.

  ink                 go on where you stopped
  ink FILE.tex        open a file (or a folder)
  ink pdf [FILE]      make the PDF, and say plainly what went wrong if it fails
  ink view [FILE]     make the PDF and open it in the Android viewer
  ink new "Title"     start a new paper in the library folder

In the editor
  ^S  save, and make the PDF in the background
  ^P  save, make the PDF, and open it
  ^R  read it in the PDF's own type, with figures, in the browser; it follows you
  ^E  go to the next LaTeX error
  ^O  chapters and sections (press ^O again for all documents)
  ^T  show or hide the LaTeX: preamble, notes, comments
  ^F  find        ^N  find next
  ^Z  undo        ^Y  redo
  ^X  cut         ^C  copy        ^V  paste   (no selection: the paragraph)
  ^U  \\emph{...}  ^W  delete the word before the cursor
  ^Space  start selecting (or Shift+arrows), Esc to stop
  ^G  this help   ^Q  quit

The preamble is never shown. A faint "..." line marks hidden notes or comments;
hidden text cannot be edited by accident and is saved back exactly as it was.
The paragraph you are in shows its LaTeX; the others read as plain text.

Settings: ~/.config/ink/config
"""
import base64, bisect, codecs, configparser, fcntl, functools, glob, hashlib, http.server, json, os
import re, select, shutil, signal, subprocess, sys, termios, threading, time, tty, unicodedata

HOME = os.path.expanduser("~")
CONFIG = os.path.join(os.environ.get("XDG_CONFIG_HOME") or HOME + "/.config", "ink", "config")
STATE = os.path.join(os.environ.get("XDG_STATE_HOME") or HOME + "/.local/state", "ink")
TERMUX = "/data/data/com.termux/files/usr"

DEFAULTS = """\
[ink]
# Widest line of text, in characters.
width = 72
# Where your book and papers live.
library = ~/Publications
# Touch: tap to place the cursor, swipe to scroll (on/off).
mouse = on
# Notes to hide in the text view: environments by name, commands with a backslash.
hide = writingguide storyframe landmarks \\spine \\beat \\beatnote
"""


class Config:
    def __init__(self):
        c = configparser.ConfigParser(interpolation=None)
        c.read_string(DEFAULTS)
        try:
            c.read(CONFIG, encoding="utf-8")
        except (configparser.Error, OSError, UnicodeDecodeError) as e:
            print(f"ink: ignoring {CONFIG}: {e}", file=sys.stderr)
        s = c["ink"]
        try:
            self.width = max(20, s.getint("width"))
        except ValueError:
            self.width = 72
        self.library = os.path.expanduser(s["library"])
        self.mouse = s["mouse"].strip().lower() in ("on", "yes", "true", "1")
        words = s["hide"].split()
        self.envs = {w for w in words if not w.startswith("\\")}
        self.cmds = {w[1:] for w in words if w.startswith("\\")}


# ---------------------------------------------------------------- reading LaTeX

VERBATIM = {"verbatim", "verbatim*", "Verbatim", "lstlisting", "minted", "comment"}
MATHENV = {"equation", "equation*", "align", "align*", "gather", "gather*", "multline",
           "multline*", "displaymath", "tikzcd", "tikzpicture", "tabular", "tabular*", "array"}
HEADS = {"part": 0, "chapter": 0, "section": 1, "subsection": 2, "subsubsection": 3}
BEGIN = re.compile(r"\s*\\begin\{([A-Za-z]+\*?)\}")
COMMENT = re.compile(r"(?<!\\)((?:\\\\)*)%")
INPUT = re.compile(r"\\(?:input|include|subfile)\s*\{([^}]+)\}")
HEAD = re.compile(r"\\(part|chapter|section|subsection)\*?\s*(?:\[[^\]]*\])?\{")


def uncomment(s):
    m = COMMENT.search(s)
    return s[:m.end() - 1] if m else s


def read_text(path):
    with open(path, "rb") as f:
        return f.read().decode("utf-8", "surrogateescape")


def slurp(path):
    try:
        return read_text(path)
    except OSError:
        return ""


def args_end(lines, i, end):
    """Last line of a command that starts on line i, if nothing but its arguments is there."""
    depth, pos, seen = 0, re.match(r"\s*\\[A-Za-z]+\*?", lines[i]).end(), False
    for j in range(i, end):
        s = uncomment(lines[j])
        k = pos if j == i else 0
        while k < len(s):
            c = s[k]
            if c == "\\":
                if depth == 0:
                    return None
                k += 2
                continue
            if c == "{":
                depth, seen = depth + 1, True
            elif c == "}":
                depth -= 1
                if depth < 0:
                    return None
            elif depth == 0 and not c.isspace():
                return None  # text follows the command: leave it in sight
            k += 1
        if depth == 0:
            return j if seen else None
    return None


class Fold:
    """Hidden lines, kept exactly as they are in the file."""
    __slots__ = ("lines", "silent")

    def __init__(self, lines, silent=False):
        self.lines, self.silent = lines, silent


def make_view(lines, cfg, full):
    """Split a file into editable lines (str) and hidden blocks (Fold)."""
    if full:
        return list(lines)
    start, end, n = 0, len(lines), len(lines)
    for i, l in enumerate(lines):
        u = uncomment(l)
        if "\\begin{document}" in u:
            start = i + 1 if not u.split("\\begin{document}", 1)[1].strip() else i
            for j in range(i, n):
                u = uncomment(lines[j])
                if "\\end{document}" in u:
                    end = j if not u.split("\\end{document}", 1)[0].strip() else j + 1
                    break
            break
    runs, i = [], start
    while i < end:
        s = lines[i].strip()
        m = BEGIN.match(s)
        if m and (m[1] in VERBATIM or m[1] in cfg.envs):
            depth, close = 0, None
            for j in range(i, end):
                depth += lines[j].count("\\begin{%s}" % m[1]) if m[1] not in VERBATIM or j == i else 0
                depth -= lines[j].count("\\end{%s}" % m[1])
                if depth <= 0:
                    close = j
                    break
            if close is not None:
                if m[1] in cfg.envs:
                    runs.append([i, close + 1])
                i = close + 1
                continue
        elif s.startswith("%"):
            runs.append([i, i + 1])
        else:
            c = re.match(r"\\([A-Za-z]+)", s)
            if c and c[1] in cfg.cmds:
                j = args_end(lines, i, end)
                if j is not None:
                    runs.append([i, j + 1])
                    i = j + 1
                    continue
        i += 1
    merged = []
    for a, b in runs:
        if merged and not any(l.strip() for l in lines[merged[-1][1]:a]):
            merged[-1][1] = b
        else:
            merged.append([a, b])
    items = [Fold(lines[:start], True)] if start else []
    at = start
    for a, b in merged:
        items += lines[at:a]
        items.append(Fold(lines[a:b], not any(l.strip() for l in lines[start:a])))
        at = b
    items += lines[at:end]
    if end < n:
        items.append(Fold(lines[end:], True))
    if not any(isinstance(x, str) for x in items):
        return list(lines)  # nothing but LaTeX here, so show it
    return items


# ---------------------------------------------------------------- showing LaTeX as text

BOLD, ITAL, DIM, MATH, UNDER, SMALL = 1, 2, 4, 8, 16, 32
SGR = ((BOLD, "1"), (ITAL, "3"), (DIM, "2"), (MATH, "36"), (UNDER, "4"))
WRAPPERS = {"emph": ITAL, "textit": ITAL, "textsl": ITAL, "textbf": BOLD, "textsc": SMALL, "texttt": 0,
            "textrm": 0, "textsf": 0, "text": 0, "spaced": SMALL, "mbox": 0, "title": BOLD | UNDER,
            "author": 0}
SOLID = {"label", "ref", "cref", "Cref", "eqref", "pageref", "autoref", "begin", "end", "input",
         "include", "includegraphics", "bibliography", "bibliographystyle", "vspace", "hspace",
         "addcontentsline", "url"}
SYMBOLS = {"ldots": "…", "dots": "…", "textellipsis": "…", "textendash": "–", "textemdash": "—",
           "textperiodcentered": "·", "item": "•", "S": "§"}
TOKEN = re.compile(r"\\([A-Za-z]+)(\*?)|\\(.)|(---?)|(``|''|,,)|([`'~{}%$])")


def safe(ch):
    return " " if ch == "\t" else "·" if unicodedata.category(ch) in ("Cc", "Cs", "Zl", "Zp") else ch


class Shown:
    """One line as drawn: its characters, where each came from, and its style."""
    __slots__ = ("text", "offs", "attrs", "size")

    def __init__(self, cells, size):
        self.text = "".join(c[0] for c in cells)
        self.offs = [c[1] for c in cells]
        self.attrs = [c[2] for c in cells]
        self.size = size

    def at(self, col):
        return bisect.bisect_left(self.offs, col)

    def col(self, i):
        return self.offs[i] if i < len(self.offs) else self.size


def closing(s, i):
    """Index just past the {...} or [...] that opens at i."""
    pair = {"{": "}", "[": "]"}[s[i]]
    depth = 0
    for k in range(i, len(s)):
        if s[k] == s[i] and (k == 0 or s[k - 1] != "\\"):
            depth += 1
        elif s[k] == pair and (k == 0 or s[k - 1] != "\\"):
            depth -= 1
            if depth == 0:
                return k + 1
    return len(s)


@functools.lru_cache(maxsize=20000)
def shown(line, mode):
    """mode: 'text' reads as prose, 'raw' shows every character, 'code' is raw and unstyled."""
    cells, i, n, attr, stack, raw = [], 0, len(line), 0, [], mode == "raw"

    def put(a, b, style):
        for k in range(a, b):
            cells.append((safe(line[k]), k, style))

    if mode == "code":
        put(0, n, 0)
        return Shown(cells, n)
    while i < n:
        m = TOKEN.search(line, i)
        if not m:
            put(i, n, attr)
            break
        put(i, m.start(), attr)
        i, j = m.start(), m.end()
        name, sym, dash, quote, one = m[1], m[3], m[4], m[5], m[6]
        if name:
            style = WRAPPERS.get(name)
            if name in HEADS:
                style = BOLD | UNDER if HEADS[name] == 0 else BOLD
            k = j
            while name in HEADS and k < n and line[k] == "[":
                k = closing(line, k)
            if style is not None and k < n and line[k] == "{":
                if raw:
                    put(i, k + 1, DIM)
                stack.append((attr, True))
                attr |= style
                j = k + 1
            elif name in SOLID:
                while k < n and line[k] in "[{":
                    k = closing(line, k)
                if raw or name != "label":
                    put(i, k, DIM)
                j = k
            elif name in SYMBOLS and not raw:
                cells.append((SYMBOLS[name], i, attr))
                if line.startswith("{}", j):
                    j += 2
            else:
                put(i, j, DIM)
        elif sym:
            if sym in "([":
                k = line.find("\\" + {"(": ")", "[": "]"}[sym], j)
                j = k + 2 if k >= 0 else n
                put(i, j, MATH)
            elif raw:
                put(i, i + 1, DIM)
                put(i + 1, j, attr)
            elif sym in "%&#$_{}":
                cells.append((sym, i + 1, attr))
            elif sym in ", ;:":
                cells.append((" ", i, attr))
            else:
                put(i, j, DIM)
        elif one == "$":
            d = "$$" if line.startswith("$$", i) else "$"
            k = i + len(d)
            while k < n and not line.startswith(d, k):
                k += 2 if line[k] == "\\" else 1
            j = min(n, k + len(d))
            put(i, j, MATH)
        elif one == "%":
            if raw:
                put(i, n, DIM)
            j = n
        elif one == "{":
            put(i, j, DIM)
            stack.append((attr, False))
        elif one == "}":
            was, hidden = stack.pop() if stack else (attr, False)
            if raw or not hidden:
                put(i, j, DIM)
            attr = was
        elif raw:
            put(i, j, attr)
        else:
            ch = {"---": "—", "--": "–", "``": "“", "''": "”", ",,": "„", "`": "‘", "'": "’",
                  "~": " "}[dash or quote or one]
            cells.append((ch, i, attr))
        i = j
    if not cells and n and not raw:
        put(0, n, DIM)  # never let a line vanish
    return Shown(cells, n)


def plain(s):
    return " ".join(shown(s, "text").text.split())


@functools.lru_cache(maxsize=4096)
def cw(ch):
    if unicodedata.combining(ch) or unicodedata.category(ch) in ("Mn", "Me", "Cf"):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in "WF" else 1


def width(s):
    return len(s) if s.isascii() else sum(map(cw, s))


@functools.lru_cache(maxsize=20000)
def wrap(text, w):
    """Word wrap: a tuple of (start, end) pieces."""
    rows, s, n = [], 0, len(text)
    while True:
        e, used = s, 0
        while e < n and used + cw(text[e]) <= w:
            used += cw(text[e])
            e += 1
        if e >= n:
            rows.append((s, n))
            return tuple(rows)
        k = text.rfind(" ", s, e + 1)
        e = k + 1 if k > s else max(e, s + 1)
        rows.append((s, e))
        s = e


@functools.lru_cache(maxsize=20000)
def count_words(line):
    s = re.sub(r"\$[^$]*\$|\\\(.*?\\\)|\\\[.*?\\\]", " x ", uncomment(line))
    s = re.sub(r"\\(?:%s)\*?(?:\[[^\]]*\])*(?:\{[^}]*\})*" % "|".join(sorted(SOLID)), " ", s)
    s = re.sub(r"\\[A-Za-z]+\*?|\\.", " ", s)
    return len(re.findall(r"[^\W_]+(?:['’\-][^\W_]+)*", s))


# ---------------------------------------------------------------- projects

def is_root(path):
    return any(re.match(r"\s*\\documentclass", l) for l in slurp(path).split("\n"))


def included(root):
    """Files the document is made of, in reading order."""
    seen, base = [], os.path.dirname(root)

    def walk(p):
        seen.append(p)
        for l in slurp(p).split("\n"):
            for name in INPUT.findall(uncomment(l)):
                for d in (base, os.path.dirname(p)):
                    f = os.path.normpath(os.path.join(d, name.strip()))
                    f = f if os.path.isfile(f) else f + ".tex"
                    if os.path.isfile(f):
                        if f not in seen and f.endswith(".tex"):
                            walk(f)
                        break
    walk(root)
    return seen


def find_root(path):
    """The main file (the one with \\documentclass) that this file belongs to."""
    m = re.search(r"^\s*%\s*!T[eE]X\s+root\s*=\s*(.+?)\s*$", slurp(path), re.M)
    if m:
        f = os.path.normpath(os.path.join(os.path.dirname(path), m[1]))
        if os.path.isfile(f):
            return f
    if is_root(path):
        return path
    d, nearest = os.path.dirname(path), None
    for _ in range(6):
        roots = [f for f in sorted(glob.glob(glob.escape(d) + "/*.tex")) if is_root(f)]
        for f in roots:
            if path in included(f):
                return f
        nearest = nearest or (roots[0] if roots else None)
        if d in (HOME, "/"):
            break
        d = os.path.dirname(d)
    return nearest


def documents(top):
    """Every main file below a folder."""
    out = []
    for d, subs, files in os.walk(top):
        subs[:] = sorted(s for s in subs if not s.startswith(".") and d.count("/") - top.count("/") < 6)
        out += [os.path.join(d, f) for f in sorted(files) if f.endswith(".tex") and is_root(os.path.join(d, f))]
    return out


def headings(text):
    lines = text.split("\n")
    body = next((i for i, l in enumerate(lines) if "\\begin{document}" in uncomment(l)), 0)
    for no, l in enumerate(lines):
        if no < body:
            continue
        u = uncomment(l)
        m = HEAD.search(u)
        if m:
            yield HEADS[m[1]], plain(u[m.end():closing(u, m.end() - 1) - 1]), no


def entry(root, places=()):
    """Where to enter a document: the file last open, or else the part changed most recently."""
    parts = included(root)
    last = [p for p in places if p in parts]
    return last[-1] if last else max([p for p in parts if any(True for _ in headings(slurp(p)))] or [root],
                                     key=os.path.getmtime)


def doc_title(path, text):
    first = next((t for _, t, _ in headings(text) if t), None)
    m = re.search(r"^[^%\n]*\\title\s*(?=\{)", text, re.M)
    if m:
        first = plain(text[m.end() + 1:closing(text, m.end()) - 1].replace("\n", " ").replace("\\\\", " "))
    return first or os.path.basename(path)


# ---------------------------------------------------------------- making the PDF

class Result:
    def __init__(self, root):
        self.root, self.pdf = root, os.path.splitext(root)[0] + ".pdf"
        self.made, self.pages, self.errors, self.notes, self.secs = False, 0, [], [], 0
        self.when = time.strftime("%H:%M")


def read_log(root):
    """(errors, warnings, pages); an error is (file, line, message)."""
    base = os.path.dirname(root)
    lines = slurp(os.path.splitext(root)[0] + ".log").split("\n")
    errors, notes, pages = [], [], 0
    for i, l in enumerate(lines):
        m = re.match(r"(.+?\.[A-Za-z]+):(\d+): (.*)", l)
        if m:
            msg = m[3].strip()
            if msg.startswith("==>"):
                continue
            if msg.startswith("Emergency stop") and errors:
                if errors[-1][0] is None:  # a missing package is reported without its line
                    errors[-1] = (os.path.normpath(os.path.join(base, m[1])), int(m[2]), errors[-1][2])
                continue
            if msg.startswith("Undefined control sequence"):
                for c in lines[i + 1:i + 8]:
                    k = re.match(r"l\.\d+ (.*)", c)
                    if k:
                        name = re.findall(r"\\(?:[A-Za-z@]+|.)", k[1])
                        msg = "Unknown command " + (name[-1] if name else "")
                        break
            e = (os.path.normpath(os.path.join(base, m[1])), int(m[2]), re.sub(r"^(LaTeX|Package \S+) Error: ", "", msg))
            if e not in errors:
                errors.append(e)
        elif l.startswith("!") and "==>" not in l:
            errors.append((None, 0, l.lstrip("! ").removeprefix("LaTeX Error: ")))
        elif re.match(r"LaTeX Warning: (Reference|Citation) .*undefined", l) or re.match(r"Package natbib Warning: Citation .*undefined", l):
            k = re.search(r"[`'](.+?)'", l)
            note = ("citation " if "Citation" in l else "reference ") + (k[1] if k else "?")
            if note not in notes:
                notes.append(note)
        m = re.match(r"Output written on .*?\((\d+) pages?", l)
        if m:
            pages = int(m[1])
    return errors, notes, pages


def latexmk(root):
    cmd = ["latexmk", "-interaction=nonstopmode", "-file-line-error"]
    base = os.path.dirname(root)
    head = slurp(root).split("\\begin{document}")[0]
    if not any(os.path.exists(os.path.join(base, f)) for f in (".latexmkrc", "latexmkrc")):
        m = re.search(r"^\s*%\s*!T[eE]X\s+(?:TS-)?program\s*=\s*(\w+)", head, re.M)
        want = m[1].lower() if m else ""
        body = "\n".join(uncomment(l) for l in head.split("\n"))
        if not want and re.search(r"\\usepackage[^\n]*\{[^}]*(fontspec|unicode-math|polyglossia)", body):
            want = "lualatex"
        if want == "xelatex" and not shutil.which("xelatex"):
            want = "lualatex"
        cmd.append({"lualatex": "-lualatex", "xelatex": "-xelatex"}.get(want, "-pdf"))
    # After a failed run latexmk may answer "nothing to do" although the text has changed.
    if read_log(root)[0] or not os.path.exists(os.path.splitext(root)[0] + ".pdf"):
        cmd.append("-g")
    return cmd + [os.path.basename(root)]


def build(root):
    r, t0 = Result(root), time.time()
    if not shutil.which("latexmk"):
        r.errors = [(None, 0, "latexmk is not installed")]
        return r
    os.makedirs(STATE, exist_ok=True)
    # latexmk writes to a file, not a pipe, so that it can finish after the editor is closed.
    out = os.open(os.path.join(STATE, hashlib.sha1(root.encode("utf-8", "surrogateescape")).hexdigest() + ".out"),
                  os.O_RDWR | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        fcntl.flock(out, fcntl.LOCK_EX)  # the child inherits the lock, so two runs never mix
        os.ftruncate(out, 0)
        p = subprocess.run(latexmk(root), cwd=os.path.dirname(root), stdin=subprocess.DEVNULL,
                           stdout=out, stderr=out, start_new_session=True,
                           env=dict(os.environ, max_print_line="2000"))
        told = os.pread(out, 1 << 20, 0).decode("utf-8", "replace").strip().split("\n")
    except OSError as e:
        r.errors = [(None, 0, str(e))]
        return r
    finally:
        os.close(out)
    r.errors, r.notes, r.pages = read_log(root)
    r.made = os.path.exists(r.pdf) and (p.returncode == 0 or r.pages > 0 and os.path.getmtime(r.pdf) >= t0 - 2)
    if p.returncode and not r.errors:
        bad = [l.strip() for l in told if re.search(r"error|not found|fail", l, re.I)]
        r.errors = [(None, 0, (bad or told)[-1] or "latexmk failed")]
    r.secs, r.when = time.time() - t0, time.strftime("%H:%M")
    return r


def open_pdf(pdf):
    """Open in the Android viewer. Returns an error message, or None."""
    tool = shutil.which("termux-open") or TERMUX + "/bin/termux-open"
    if not os.path.exists(tool):
        return "PDF is at " + pdf
    path = os.path.realpath(pdf)
    if not path.startswith(("/sdcard", "/storage", "/data/data/com.termux")):
        # Inside proot, Android needs the path as seen from outside.
        l2s = os.environ.get("PROOT_L2S_DIR", "")
        outside = ([os.path.dirname(l2s)] if l2s else []) + glob.glob(TERMUX + "/var/lib/proot-distro/containers/*/rootfs") \
            + glob.glob(TERMUX + "/var/lib/proot-distro/installed-rootfs/*")
        seen = lambda p: next((d + p for d in outside if os.path.exists(d + p)), None)
        if not seen(path):  # a folder only proot knows: use a copy
            try:
                path = shutil.copy(path, os.path.join(STATE, os.path.basename(path)))
            except OSError:
                pass
        path = seen(path)
        if not path:
            return "Android cannot see this folder. PDF: " + pdf
    try:
        p = subprocess.run([tool, "--content-type", "application/pdf", path], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=180, start_new_session=True)
    except (OSError, subprocess.TimeoutExpired) as e:
        return f"Could not open the PDF: {e}"
    if p.returncode:
        return "Could not open the PDF: " + p.stdout.decode("utf-8", "replace").strip().split("\n")[-1]


# ---------------------------------------------------------------- the text

class Buffer:
    def __init__(self, path, cfg):
        self.path, self.cfg = path, cfg
        self.full, self.row, self.col, self.anchor, self.goal = False, 0, 0, None, None
        self.undos, self.redos, self.kind, self.version, self.top = [], [], None, 0, 0
        self.cache, self.laid = {}, (None, None)
        self.load()
        self.row = self.near(0)
        while self.row + 1 < len(self.items) and not self.line.strip() and isinstance(self.items[self.row + 1], str):
            self.row += 1

    # -- file
    def load(self):
        with open(self.path, "rb") as f:
            self.disk = f.read()
        self.mtime = os.stat(self.path).st_mtime_ns
        self.set_text(self.disk.decode("utf-8", "surrogateescape"))

    def set_text(self, t):
        crlf = t.count("\r\n")
        self.eol = "\r\n" if crlf and crlf == t.count("\n") else "\n"
        self.items = make_view(t.split(self.eol), self.cfg, self.full)
        self.version += 1

    def lines(self):
        out = []
        for x in self.items:
            out.append(x) if isinstance(x, str) else out.extend(x.lines)
        return out

    def data(self):
        return self.memo("data", lambda: self.eol.join(self.lines()).encode("utf-8", "surrogateescape"))

    @property
    def dirty(self):
        return self.data() != self.disk

    def memo(self, key, make):
        if self.cache.get("v") != self.version:
            self.cache = {"v": self.version}
        if key not in self.cache:
            self.cache[key] = make()
        return self.cache[key]

    def words(self):
        return self.memo("words", lambda: sum(count_words(x) for x in self.items if isinstance(x, str)))

    def title(self):
        return self.memo("title", lambda: doc_title(self.path, "\n".join(self.lines())))

    def write(self):
        data, tmp = self.data(), self.path + ".ink~"
        try:
            with open(tmp, "wb") as f:
                f.write(data)
                f.flush()
                os.fsync(f.fileno())
            try:
                shutil.copymode(self.path, tmp)
            except OSError:
                pass
            os.replace(tmp, self.path)
        except OSError:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            with open(self.path, "wb") as f:  # e.g. a folder where new files are not allowed
                f.write(data)
                f.flush()
                os.fsync(f.fileno())
        self.disk, self.mtime = data, os.stat(self.path).st_mtime_ns
        self.kind = None

    def changed_outside(self):
        try:
            m = os.stat(self.path).st_mtime_ns
            if m == self.mtime:
                return False
            with open(self.path, "rb") as f:
                if f.read() == self.disk:
                    self.mtime = m
                    return False
            return True
        except FileNotFoundError:
            return False

    # -- places
    @property
    def line(self):
        return self.items[self.row]

    def near(self, i):
        """The editable line at i, or else the next one, or else the one before."""
        n = len(self.items)
        i = max(0, min(i, n - 1))
        for k in list(range(i, n)) + list(range(i - 1, -1, -1)):
            if isinstance(self.items[k], str):
                return k

    def step(self, i, d):
        i += d
        while 0 <= i < len(self.items):
            if isinstance(self.items[i], str):
                return i
            i += d

    def file_line(self):
        return sum(1 if isinstance(x, str) else len(x.lines) for x in self.items[:self.row])

    def go_line(self, no):
        """Move to a line of the file. False if that line is hidden."""
        at = 0
        for i, x in enumerate(self.items):
            size = 1 if isinstance(x, str) else len(x.lines)
            if no < at + size:
                self.row, self.col = self.near(i), 0
                return isinstance(x, str)
            at += size
        self.row, self.col = self.near(len(self.items) - 1), 0
        return True

    def toggle(self):
        no, col = self.file_line(), self.col
        self.full = not self.full
        self.items = make_view(self.lines(), self.cfg, self.full)
        self.version += 1
        self.anchor = self.kind = self.goal = None
        self.col = min(col, len(self.line)) if self.go_line(no) else 0

    # -- undo
    def snap(self):
        return list(self.items), self.row, self.col, self.full, self.eol

    def mark(self, kind=None):
        """Call before every change. Runs of typing become one step."""
        if not (kind and self.kind == (kind, self.row, self.col)):
            self.undos.append(self.snap())
            del self.undos[:-1000]
        self.redos.clear()
        self.version += 1
        self.goal = self.kind = None

    def undo(self, src, dst):
        if not src:
            return False
        dst.append(self.snap())
        self.items, self.row, self.col, self.full, self.eol = src.pop()
        self.items = list(self.items)
        self.version += 1
        self.anchor = self.kind = self.goal = None
        return True

    # -- editing
    def selection(self):
        if self.anchor is None or self.anchor == (self.row, self.col):
            return None
        return tuple(sorted((self.anchor, (self.row, self.col))))

    def selected(self):
        s = self.selection()
        if not s:
            return ""
        (r1, c1), (r2, c2) = s
        if r1 == r2:
            return self.items[r1][c1:c2]
        mid = [x for x in self.items[r1 + 1:r2] if isinstance(x, str)]
        return "\n".join([self.items[r1][c1:], *mid, self.items[r2][:c2]])

    def cut_out(self, r1, c1, r2, c2):
        """Delete a stretch of text; hidden blocks inside it stay."""
        head, tail = self.items[r1][:c1], self.items[r2][c2:]
        folds = [x for x in self.items[r1 + 1:r2] if isinstance(x, Fold)]
        self.items[r1:r2 + 1] = [head, *folds, tail] if folds else [head + tail]
        self.row, self.col, self.anchor = r1, c1, None

    def insert(self, s, kind=None):
        s = s.replace("\r\n", "\n").replace("\r", "\n")
        sel = self.selection()
        self.mark(None if sel else kind)
        if sel:
            self.cut_out(*sel[0], *sel[1])
        self.anchor = None
        parts, l = s.split("\n"), self.line
        tail = l[self.col:]
        new = [l[:self.col] + parts[0], *parts[1:]]
        col = len(new[-1])
        new[-1] += tail
        self.items[self.row:self.row + 1] = new
        self.row, self.col = self.row + len(new) - 1, col
        if kind and not s[-1:].isspace():
            self.kind = (kind, self.row, self.col)

    def erase(self, r, c):
        """Delete from the cursor to (r, c). False if a hidden block is in the way."""
        (r1, c1), (r2, c2) = sorted(((self.row, self.col), (r, c)))
        if any(isinstance(x, Fold) for x in self.items[r1:r2 + 1]):
            return False
        back = (r, c) < (self.row, self.col)
        self.mark("back" if back and r1 == r2 else None)
        self.cut_out(r1, c1, r2, c2)
        if back and r1 == r2:
            self.kind = ("back", self.row, self.col)
        return True

    def beside(self, d):
        """The place one character left (-1) or right (+1)."""
        r, c, l = self.row, self.col, self.line
        if d < 0 and c > 0:
            c -= 1
            while c > 0 and cw(l[c]) == 0:
                c -= 1
            return r, c
        if d > 0 and c < len(l):
            c += 1
            while c < len(l) and cw(l[c]) == 0:
                c += 1
            return r, c
        k = self.step(r, d)
        if k is None:
            return r, c
        return (k, len(self.items[k])) if d < 0 else (k, 0)

    def word(self, d):
        r, c, l = self.row, self.col, self.line
        if (d < 0 and c == 0) or (d > 0 and c == len(l)):
            return self.beside(d)
        if d > 0:
            return r, c + re.match(r"\s*(\w+|[^\w\s]+)?", l[c:]).end()
        return r, re.search(r"(\w+|[^\w\s]+)?\s*$", l[:c]).start()

    # -- layout
    def layout(self, w):
        def make():
            rows, views, env = [], {}, None
            for i, x in enumerate(self.items):
                if isinstance(x, Fold):
                    if not x.silent:
                        rows.append((i, -1, -1))
                    continue
                mode = "raw" if self.full or i == self.row else "text"
                if env is None and "\\begin{" in x:
                    m = BEGIN.match(x)
                    if m and (m[1] in VERBATIM or m[1] in MATHENV) and "\\end{%s}" % m[1] not in x:
                        env = m[1]
                elif env is not None:
                    if "\\end{%s}" % env in x:
                        env = None
                    else:
                        mode = "code" if env in VERBATIM else "raw"
                v = views[i] = shown(x, mode)
                rows += [(i, a, b) for a, b in wrap(v.text, w)]
            return rows, views
        key = (w, self.row, self.version)
        if self.laid[0] != key:
            self.laid = key, make()
        return self.laid[1]

    def visual(self, w):
        """The screen row and column of the cursor."""
        rows, views = self.layout(w)
        v = views[self.row]
        p = v.at(self.col)
        k = bisect.bisect_left(rows, (self.row, -1, -1))
        while k + 1 < len(rows) and rows[k + 1][0] == self.row and rows[k + 1][1] <= p:
            k += 1
        return k, width(v.text[rows[k][1]:p])

    def to_visual(self, w, k, x):
        """Put the cursor at screen row k, column x."""
        rows, views = self.layout(w)
        i, a, b = rows[k]
        if a < 0:
            self.row, self.col = self.near(i), 0
            return
        v, p = views[i], a
        last = k + 1 == len(rows) or rows[k + 1][0] != i
        while p < (b if last else b - 1) and x >= cw(v.text[p]):
            x -= cw(v.text[p])
            p += 1
        self.row, self.col = i, v.col(p)


# ---------------------------------------------------------------- the terminal

CSI = re.compile(r"\x1b\[([<?0-9;]*)([A-Za-z~])")
ARROWS = {"A": "up", "B": "down", "C": "right", "D": "left", "H": "home", "F": "end", "P": "f1"}
TILDE = {"1": "home", "7": "home", "4": "end", "8": "end", "3": "del", "5": "pgup", "6": "pgdn", "11": "f1"}


class Terminal:
    def __init__(self, mouse):
        self.mouse, self.buf, self.old, self.prev = mouse, "", None, []
        self.dec = codecs.getincrementaldecoder("utf-8")("replace")
        self.rfd, self.wfd = os.pipe()
        os.set_blocking(self.rfd, False)
        os.set_blocking(self.wfd, False)

    def __enter__(self):
        self.old = termios.tcgetattr(0)
        tty.setraw(0)
        signal.signal(signal.SIGWINCH, lambda *a: self.wake())
        self.out("\x1b[?1049h\x1b[?2004h" + ("\x1b[?1000h\x1b[?1006h" if self.mouse else ""))
        return self

    def __exit__(self, *a):
        self.out("\x1b[?1000l\x1b[?1006l\x1b[?2004l\x1b[0m\x1b[?25h\x1b[?1049l")
        termios.tcsetattr(0, termios.TCSAFLUSH, self.old)

    def wake(self):
        try:
            os.write(self.wfd, b"x")
        except (BlockingIOError, OSError):
            pass

    def out(self, s):
        b = s.encode("utf-8", "replace")
        while b:
            b = b[os.write(1, b):]

    def size(self):
        c, r = os.get_terminal_size(1)
        return max(c, 10), max(r, 3)

    def paint(self, rows, cursor):
        """Draw only the rows that changed."""
        size = self.size()
        if len(rows) != len(self.prev) or getattr(self, "was", None) != size:
            self.prev, self.was = [None] * len(rows), size
        s = "\x1b[?25l"
        for y, r in enumerate(rows):
            if r != self.prev[y]:
                s += f"\x1b[{y + 1};1H\x1b[0m\x1b[2K{r}\x1b[0m"
        self.prev = rows
        if cursor:
            s += f"\x1b[{cursor[0] + 1};{cursor[1] + 1}H\x1b[?25h"
        self.out(s)

    def key(self, timeout):
        """Next key as (name, data), or None after the timeout or a wake-up."""
        while True:
            k = self.parse()
            if k:
                return k
            lone = self.buf == "\x1b"
            ready, _, _ = select.select([0, self.rfd], [], [], 0.05 if lone else timeout)
            if self.rfd in ready:
                try:
                    os.read(self.rfd, 4096)
                except BlockingIOError:
                    pass
            if 0 in ready:
                b = os.read(0, 65536)
                if not b:
                    raise EOFError
                self.buf += self.dec.decode(b)
                continue
            if lone:
                self.buf = ""
                return "esc", None
            return None

    def parse(self):
        b = self.buf
        if not b:
            return None
        if b[0] != "\x1b":
            m = re.match(r"[^\x00-\x1f\x7f]+", b)
            if m:
                self.buf = b[m.end():]
                return "text", m[0]
            self.buf = b[1:]
            c = ord(b[0])
            name = {0: "c-space", 8: "bs", 9: "tab", 10: "enter", 13: "enter", 127: "bs"}.get(c)
            return name or "c-" + chr(c + 96), None
        if b.startswith("\x1b[200~"):
            e = b.find("\x1b[201~")
            if e < 0:
                return None
            self.buf = b[e + 6:]
            return "paste", b[6:e]
        m = CSI.match(b)
        if m:
            self.buf = b[m.end():]
            nums, last = m[1], m[2]
            if nums.startswith("<"):
                q = nums[1:].split(";")
                if len(q) == 3 and all(q):
                    return "mouse", (int(q[0]), int(q[1]) - 1, int(q[2]) - 1, last == "M")
                return "none", None
            q = nums.split(";")
            name = TILDE.get(q[0]) if last == "~" else ARROWS.get(last)
            mod = int(q[1]) - 1 if len(q) > 1 and q[1].isdigit() else 0
            return (("c-" if mod & 4 else "") + ("s-" if mod & 1 else "") + name if name else "none"), None
        if re.match(r"\x1b\[[<?0-9;]*$", b) or b in ("\x1b", "\x1bO"):
            return None
        if b[1] == "O":
            self.buf = b[3:]
            return ARROWS.get(b[2], "none"), None
        self.buf = b[2:]
        return ("a-bs" if b[1] == "\x7f" else "none"), None


def fit(s, w):
    if width(s) <= w:
        return s
    while s and width(s) > w - 1:
        s = s[:-1]
    return s + "…" if w > 0 else ""


def clean(s):
    return "".join(map(safe, s))


# ---------------------------------------------------------------- the page, in the browser

LAYOUT = re.compile(r"\\(?:centering|noindent|small|footnotesize|par|smallskip|medskip|bigskip|maketitle|newpage|"
                    r"clearpage|begingroup|endgroup|mainmatter|frontmatter|backmatter|tableofcontents|nopagebreak|pagebreak)(?![A-Za-z])")
SILENT = re.compile(r"(?:\\(?:addcontentsline|markboth|markright|setcounter|addtocounter|renewcommand|newcommand|color|label|"
                    r"vspace|hspace|bibliographystyle)\*?(?:\[[^\]]*\])*(?:\{(?:[^{}]|\{[^{}]*\})*\})+\s*)")
REF = re.compile(r"\\([cC]ref|ref|eqref|autoref|pageref)\*?\{([^}]*)\}")
FLOATS = {"figure", "figure*", "table", "table*", "wrapfigure"}
GRAPHIC = re.compile(r"\\includegraphics\*?(?:\[[^\]]*\])?\{([^}]*)\}")
html = lambda s: s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def preamble(root):
    return slurp(root).split("\\begin{document}")[0]


def read_aux(path, seen=None):
    """{label: (number, kind)} as of the last PDF."""
    seen, out = seen if seen is not None else set(), {}
    if path in seen:
        return out
    seen.add(path)
    for l in slurp(path).split("\n"):
        m = re.match(r"\\newlabel\{(.+?)@cref\}\{\{\[([a-z]+)\]\[[^\]]*\]\[[^\]]*\]([^}]*)\}", l)
        if m:
            out[m[1]] = (m[3], m[2])
            continue
        m = re.match(r"\\newlabel\{([^}]+)\}\{\{([^{}]*)\}", l)
        if m:
            out.setdefault(m[1], (m[2], ""))
        m = re.match(r"\\@input\{([^}]+)\}", l)
        if m:
            out.update(read_aux(os.path.join(os.path.dirname(path), m[1]), seen))
    return out


class Press:
    """Typesets formulas and figures with the document's own preamble, and keeps the pictures."""
    SHIP = r"""
\begin{document}
\makeatletter
\ifdefined\nopagecolor\nopagecolor\fi
\hoffset=-1in \voffset=-1in
\let\inkcolor\current@color
\def\inkset{\let\current@color\inkcolor\set@color}
\def\inktight{\abovedisplayskip=0pt\belowdisplayskip=0pt\abovedisplayshortskip=0pt\belowdisplayshortskip=0pt
  \topsep=0pt\partopsep=0pt\parskip=0pt}
\ifdefined\pdfpagewidth\else\let\pdfpagewidth\pagewidth\let\pdfpageheight\pageheight\fi
\def\inkship#1{\dimen0=\wd0 \advance\dimen0 4pt \dimen2=\ht0 \advance\dimen2 \dp0 \advance\dimen2 4pt
  \pdfpagewidth=\dimen0 \pdfpageheight=\dimen2
  \typeout{INKDONE:#1:\the\wd0:\the\ht0:\the\dp0:\f@size}%
  \shipout\vbox{\kern2pt\hbox{\kern2pt\box0\kern2pt}\kern2pt}}
\renewenvironment{figure}[1][]{\def\@captype{figure}}{\par}
\renewenvironment{table}[1][]{\def\@captype{table}}{\par}
\makeatother
"""
    FACES = ("", "\\itshape", "\\bfseries", "\\bfseries\\itshape")

    def __init__(self, root, changed):
        self.root, self.changed, self.base = root, changed, os.path.dirname(root)
        self.dir = os.path.join(STATE, "page")
        os.makedirs(self.dir, exist_ok=True)
        self.have, self.want, self.more, self.busy = {}, {}, threading.Condition(), False
        self.head = preamble(root)
        styles = "".join(slurp(f) for f in sorted(glob.glob(glob.escape(self.base) + "/*.sty")))
        self.id = hashlib.sha1((self.SHIP + self.head + styles).encode("utf-8", "surrogateescape")).hexdigest()
        colour = lambda n, d: (re.findall(r"\\definecolor\{%s\}\{HTML\}\{(\w{6})\}" % n, self.head + styles) or [d])[-1]
        self.paper, self.ink = colour("paper", "FFFFFF"), colour("ink", "1A1A1A")
        self.book = "{bookstyle}" in self.head
        self.capital = "capitalise" in self.head
        self.fonts = [self.get("font", f) for f in self.FACES]
        threading.Thread(target=self.run, daemon=True).start()

    def get(self, kind, src):
        """The picture as a dict; None while it is being made; False if LaTeX could not."""
        stamp = ""
        for g in GRAPHIC.findall(src):
            for f in glob.glob(glob.escape(os.path.join(self.base, g)) + "*"):
                stamp += f"{f}{os.path.getmtime(f)}"
        key = hashlib.sha1(f"{self.id}\0{kind}\0{src}\0{stamp}".encode("utf-8", "surrogateescape")).hexdigest()[:20]
        if key not in self.have:
            try:
                with open(os.path.join(self.dir, key + ".json")) as f:
                    self.have[key] = json.load(f)
            except (OSError, ValueError):
                if not self.sound(src):
                    return False
                with self.more:
                    self.want[key] = (kind, src)
                    self.more.notify()
                return None
        return self.have[key]

    @staticmethod
    def sound(s):
        """Half-typed LaTeX is not worth a run."""
        t = re.sub(r"\\.", "", s, flags=re.S)
        return t.count("{") == t.count("}") and sorted(re.findall(r"\\begin\{(.*?)\}", s)) == sorted(re.findall(r"\\end\{(.*?)\}", s))

    def run(self):
        while True:
            with self.more:
                while not self.want:
                    self.more.wait()
            time.sleep(0.6)  # let the typing settle
            with self.more:
                jobs, self.want, self.busy = self.want, {}, True
            try:
                self.typeset(list(jobs.items()))
            except Exception as e:  # the page must never disturb the editor
                for k in jobs:
                    self.have.setdefault(k, False)
                self.trouble = str(e)
            self.busy = False
            self.changed()

    def typeset(self, jobs, again=True):
        work = os.path.join(self.dir, "work")
        os.makedirs(work, exist_ok=True)
        tex = [self.head, "\n\\nofiles", self.SHIP]
        for n, (_, (kind, src)) in enumerate(jobs):
            if kind == "font":
                body = "\\hbox{%s Ink}" % src
            elif kind == "line":
                body = "\\hbox{\\inkset\\mathsurround=0pt %s}" % src
            elif kind == "wide":  # a float or a list, set to the width of the text
                body = "\\hbox{\\begin{minipage}{\\textwidth}\\inkset\\inktight\n%s\n\\end{minipage}}" % src
            tex.append("\\typeout{INKNEXT:%d}\n\\setbox0=%s\\inkship{%d}\n" % (n, body, n))
        tex.append("\\csname @@end\\endcsname\n\\end{document}\n")
        with open(os.path.join(work, "page.tex"), "w", encoding="utf-8", errors="surrogateescape") as f:
            f.write("".join(tex))
        flags = latexmk(self.root)
        engine = "lualatex" if "-lualatex" in flags else "xelatex" if "-xelatex" in flags else "pdflatex"
        env = dict(os.environ, TEXINPUTS=f".:{self.base}:" + os.environ.get("TEXINPUTS", ""), max_print_line="2000")
        pdf = os.path.join(work, "page.pdf")
        if os.path.exists(pdf):
            os.unlink(pdf)
        subprocess.run([engine, "-interaction=nonstopmode", "page.tex"], cwd=work, env=env, timeout=180,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        at, bad, done = None, set(), {}
        for l in slurp(os.path.join(work, "page.log")).split("\n"):
            if l.startswith("INKNEXT:"):
                at = int(l[8:])
            elif l.startswith("! ") and at is not None:
                bad.add(at)
            elif l.startswith("INKDONE:"):
                n, w, h, d, size = l[8:].split(":")
                done[int(n)] = [float(x.removesuffix("pt")) / float(size) for x in (w, h, d)] + [4 / float(size)]
        shipped = sorted(done)
        for n, (key, (kind, src)) in enumerate(jobs):
            if n not in done or n in bad or not os.path.exists(pdf):
                if n not in done and n not in bad and again and len(jobs) > 1:
                    with self.more:
                        self.want.setdefault(key, (kind, src))  # lost because of another one: try again
                else:
                    self.have[key] = False
                continue
            page = str(shipped.index(n) + 1)
            if kind == "font":
                told = subprocess.run(["pdffonts", "-f", page, "-l", page, pdf], capture_output=True, text=True).stdout
                name = told.split("\n")[2].split()[0].split("+")[-1] if told.count("\n") > 2 else ""
                file = next((p for x in (name, name.lower()) if x for p in [subprocess.run(
                    ["kpsewhich", x + ".otf"], capture_output=True, text=True).stdout.strip()] if p), "")
                r = {"name": name, "file": file}
            else:
                name = os.path.join(self.dir, key)
                subprocess.run(["pdftocairo", "-svg", "-f", page, "-l", page, pdf, name + ".svg"], check=True)
                ext = ".svg"
                if os.path.getsize(name + ".svg") > 400000:  # thousands of dots: a fine picture is lighter
                    subprocess.run(["pdftocairo", "-png", "-transp", "-singlefile", "-r", "400", "-f", page, "-l", page,
                                    pdf, name], check=True)
                    os.unlink(name + ".svg")
                    ext = ".png"
                w, h, d, pad = done[n]
                r = {"src": key + ext, "w": w, "h": h, "d": d, "pad": pad}
            with open(os.path.join(self.dir, key + ".json"), "w") as f:
                json.dump(r, f)
            self.have[key] = r


class Leaf:
    """One state of the text, as HTML blocks."""
    def __init__(self, items, row, col, press, labels, kept):
        self.items, self.row, self.col, self.press, self.labels, self.kept = items, row, col, press, labels, kept
        self.blocks, self.number = [], 0
        self.build()

    def build(self):
        it, n, i, para, flush = self.items, len(self.items), 0, [], True  # flush: no indent

        def close():
            nonlocal para, flush
            if para:
                t = self.prose(para)
                if t.strip():
                    self.blocks.append(f'<p{" class=n" if flush else ""}>{t}</p>')
                    flush = False
            para = []

        while i < n:
            x = it[i]
            if isinstance(x, Fold):
                if not all(l.lstrip().startswith("%") for l in x.lines):
                    close()
                i += 1
                continue
            s, j = x.strip(), i
            m, h = BEGIN.match(x), HEAD.match(s)
            if not s:
                close()
            elif not LAYOUT.sub("", SILENT.sub("", uncomment(s))).strip():
                pass  # nothing to print
            elif m:
                close()
                depth = 0
                while j < n:
                    if isinstance(it[j], str):
                        u = uncomment(it[j])
                        depth += u.count("\\begin{%s}" % m[1]) - u.count("\\end{%s}" % m[1])
                        if depth <= 0:
                            break
                    j += 1
                j = min(j, n - 1)
                self.env(m[1], i, j)
                flush = m[1] not in FLOATS and j + 1 < n and isinstance(it[j + 1], str) and bool(it[j + 1].strip())
            elif s.startswith(("\\[", "$$")):
                close()
                end = "\\]" if s.startswith("\\[") else "$$"
                while j < n and not (isinstance(it[j], str) and it[j].find(end, it[j].find("$$") + 2 if j == i and end == "$$" else 0) >= 0):
                    j += 1
                j = min(j, n - 1)
                src = self.source(i, j).strip()[2:]
                src = src.rsplit(end, 1)[0].strip()
                self.picture("line", "$\\displaystyle " + " ".join(src.split("\n")) + "$", i, j, "eq", src)
                flush = j + 1 < n and isinstance(it[j + 1], str) and bool(it[j + 1].strip())
            elif h:
                close()
                a = x.index(s) + h.end()
                b = closing(x, a - 1) - 1
                tag = {0: "h1", 1: "h2"}.get(HEADS[h[1]], "h3")
                label = re.search(r"\\label\{([^}]+)\}", x)
                num = self.labels.get(label[1], ("",))[0] if label else ""
                over = ""
                if tag == "h1" and self.press and self.press.book and num.isdigit() and int(num) < 10:
                    over = "<small>adventure " + "zero one two three four five six seven eight nine".split()[int(num)] + "</small>"
                self.blocks.append(f"<{tag}>{over}{self.prose([(i, a, b)])}</{tag}>")
                flush = True
            elif re.fullmatch(r"\\(?:sectionbreak|scenebreak)", uncomment(s).strip()):
                close()
                self.blocks.append(f"<div class=br>{self.mark(i, i)}∗</div>")
            elif (c := re.match(r"\\([A-Za-z]+)", s)) and c[1] not in WRAPPERS and c[1] not in SOLID and c[1] not in SYMBOLS \
                    and not para and not LAYOUT.match(s) and not REF.match(s) and args_end([s], 0, 1) is not None:
                self.picture("wide", uncomment(s).strip(), i, i, "eq", s)
            else:
                para.append((i, 0, len(x)))
            i = j + 1
        close()

    def source(self, i, j):
        return "\n".join(uncomment(x) for x in self.items[i:j + 1] if isinstance(x, str))

    def mark(self, i, j):
        return "<a class=c></a>" if i <= self.row <= j else ""

    def env(self, name, i, j):
        src = self.source(i, j)
        if name not in FLOATS:
            label = re.search(r"\\label\{([^}]+)\}", src)
            num = self.labels.get(label[1], ("",))[0] if label else ""
            return self.picture("wide", "\\def\\theequation{%s}" % (num or "·") + src, i, j, "eq", src)
        # A float: LaTeX draws the figure; the caption is text, so it follows the typing.
        caption, inside = "", None
        for r in range(i, j + 1):
            x = self.items[r]
            m = re.search(r"\\caption\*?\s*(?:\[[^\]]*\])?\{", x) if isinstance(x, str) else None
            if m:
                b = closing(x, m.end() - 1)
                caption = self.prose([(r, m.end(), max(m.end(), b - 1))])
                inside = r == self.row
                break
        label = re.search(r"\\label\{([^}]+)\}", src)
        num = self.labels.get(label[1], ("",))[0] if label else ""
        m = re.search(r"\\caption\*?\s*(?:\[[^\]]*\])?\{", src)
        if m:
            src = src[:m.start()] + src[closing(src, m.end() - 1):]
        src = re.sub(r"\\label\{[^}]*\}", "", src)
        body = re.sub(r"^\s*\\begin\{[^}]*\}(?:\[[^\]]*\])?|\\end\{[^}]*\}\s*$", "", src)
        alone = re.sub(r"\\centering(?![A-Za-z])", "", body).strip()
        kind = "line" if GRAPHIC.fullmatch(alone) else "wide"
        word = "Table" if name.startswith("table") else "Figure"
        if caption:
            caption = f"<figcaption><span class=sc>{word}{' ' + num if num else ''}.</span> {caption}</figcaption>"
        self.picture(kind, alone if kind == "line" else src, i, j, "fig", alone, caption, inside)

    def picture(self, kind, src, i, j, cls, shown_as, after="", marked=False):
        self.number += 1
        r = self.press.get(kind, src) if self.press else False
        slot = (cls, self.number)
        old = ""
        if r:
            if r["w"] < 0.05 or r["h"] + r["d"] < 0.05:
                return  # a command that prints nothing
            self.kept[slot] = r
        elif slot in self.kept:  # being changed: show the last good one, paler
            r, old = self.kept[slot], " old"
        body = self.image(r, False) if r else f"<pre>{html(shown_as)}</pre>"
        here = "" if marked else self.mark(i, j)
        self.blocks.append(f'<figure class="{cls}{old}{" on" if i <= self.row <= j else ""}">{here}{body}{after}</figure>')

    @staticmethod
    def image(r, inline=True):
        p = r["pad"] / 2
        style = f"width:{r['w'] + 2 * p:.3f}em"
        if not inline:
            style += f";aspect-ratio:{r['w'] + 2 * p:.3f}/{r['h'] + r['d'] + 2 * p:.3f}"
        else:
            style += f";height:{r['h'] + r['d'] + 2 * p:.3f}em;vertical-align:{-r['d'] - p:.3f}em;margin:{-p:.3f}em"
        return f'<img src="pic/{r["src"]}" style="{style}" decoding=sync alt="">'

    def prose(self, segs):
        out = []
        for row, a, b in segs:
            line = self.items[row][a:b]
            v = shown(line, "text")
            cur = v.at(self.col - a) if row == self.row and a <= self.col <= b else None
            p, n = 0, len(v.text)
            while p < n:
                q = p
                while q < n and v.attrs[q] == v.attrs[p]:
                    q += 1
                here = cur is not None and p <= cur < q
                out.append(self.run(line, v, p, q, cur if here else None))
                p = q
            if cur is not None and cur >= n:
                out.append("<a class=c></a>")
            out.append("\n")
        return "".join(out).strip("\n")

    def run(self, line, v, p, q, cur):
        attr, mark = v.attrs[p], "<a class=c></a>"
        raw = line[v.offs[p]:v.offs[q - 1] + 1]
        if attr == MATH:
            r = self.press.get("line", raw) if self.press else False
            return (mark if cur is not None else "") + (self.image(r) if r else f"<span class=m>{html(raw)}</span>")
        if attr & DIM:
            t = LAYOUT.sub("", raw)
            t = html(t).replace("\\\\", "<br>")
            t = REF.sub(lambda m: self.refer(m[1], m[2]), t)
            if "\\" in t or "{" in t or "}" in t:
                t = f"<span class=d>{t}</span>"
            return (mark if cur is not None else "") + t

        def text(a, b):
            return html("".join("\u00a0" if line[v.offs[k]] == "~" and v.text[k] != "~" else "”" if v.text[k] == '"' else v.text[k]
                                for k in range(a, b)))
        t = text(p, q) if cur is None else text(p, cur) + mark + text(cur, q)
        for bit, a, b in ((ITAL, "<i>", "</i>"), (BOLD, "<b>", "</b>"), (SMALL, "<span class=sc>", "</span>")):
            if attr & bit:
                t = a + t + b
        return t

    def refer(self, how, names):
        out = []
        for name in names.split(","):
            num, kind = self.labels.get(name.strip(), ("??", ""))
            num = f"({num})" if how == "eqref" or kind == "equation" and how.lower() == "cref" else num
            if how.lower() in ("cref", "autoref") and kind:
                num = (kind.capitalize() if how[0] == "C" or self.press.capital else kind) + "\u00a0" + num
            out.append(num)
        return " and ".join(out)


PAGE = """<!doctype html><html lang=en><meta charset=utf-8><meta name=viewport content="width=device-width">
<title>ink</title><style>
%(faces)s
:root{--s:21px}
html{background:#%(paper)s;color:#%(ink)s}
body{margin:0;font:var(--s)/1.36 page,Baskerville,serif;font-variant-numeric:lining-nums proportional-nums;
 -webkit-text-size-adjust:none;overflow-x:hidden}
#p{max-width:28.6em;margin:0 auto;padding:2em 1.1em 60vh}
p{margin:0;text-indent:1.5em;text-align:justify;hyphens:auto;overflow-wrap:break-word}
p.n{text-indent:0}
h1,h2,h3{font-weight:%(weight)s;font-style:%(slant)s;text-align:%(align)s;line-height:1.25;text-indent:0}
h1{font-size:1.75em;margin:1.2em 0 1.6em}h2{font-size:1.15em;margin:1.8em 0 .8em}h3{font-size:1em;margin:1.4em 0 .6em}
h1 small{display:block;font-size:.58em;font-style:normal;font-variant-caps:small-caps;letter-spacing:.11em;margin-bottom:.8em}
.sc{font-variant-caps:small-caps;letter-spacing:.06em}
.br{text-align:center;margin:1em 0}
figure{margin:1em 0;text-align:center}figure.fig{margin:2em 0}
figure img{max-width:100%%;height:auto;display:block;margin:0 auto}
figcaption{font-size:.91em;line-height:1.3;text-align:justify;margin-top:.8em}
.old img{opacity:.45}
.m,.d,pre{opacity:.55;font:.8em/1.4 monospace;white-space:pre-wrap;text-align:left}
.c{display:inline-block;width:0;height:1em;vertical-align:-.15em;box-shadow:0 0 0 .04em #b5482a}
figure>.c{float:left;height:1.2em}
#z{position:fixed;right:.4em;bottom:.4em;opacity:.45}
#z button{font:20px serif;width:2.2em;height:2.2em;border:0;background:none;color:inherit}
.off #p{opacity:.5}.off:after{content:"ink is closed";position:fixed;left:1em;bottom:1em;font-style:italic}
</style><body><div id=p>%(body)s</div><div id=z><button>&minus;</button><button>+</button></div><script>
%(script)s
</script></body></html>"""

SCRIPT = """const P=document.getElementById('p'),R=document.documentElement,E=new Map();let was='';
let size=+(localStorage.inkSize||21);
function zoom(d){size=Math.max(12,Math.min(48,size+d));localStorage.inkSize=size;R.style.setProperty('--s',size+'px')}
zoom(0);const B=document.querySelectorAll('#z button');B[0].onclick=()=>zoom(-1);B[1].onclick=()=>zoom(1);
function follow(){const c=P.querySelector('.c');if(!c)return;const r=c.getBoundingClientRect(),h=window.innerHeight;
 if(r.top<h*.12||r.bottom>h*.72)window.scrollTo({top:window.scrollY+r.top-h*.4,behavior:'smooth'})}
function update(d){
 for(const k in d.html){const t=document.createElement('template');t.innerHTML=d.html[k];E.set(k,t.content.firstChild)}
 const keep=new Set(d.order.map(k=>E.get(k)));
 for(const e of Array.from(P.children))if(!keep.has(e))e.remove();
 let at=P.firstElementChild;
 for(const k of d.order){const e=E.get(k);if(e===at)at=at.nextElementSibling;else P.insertBefore(e,at)}
 for(const k of Array.from(E.keys()))if(!d.order.includes(k))E.delete(k);
 document.title=d.title;if(d.at!==was){was=d.at;follow()}}
const S=new EventSource('events');
S.onopen=()=>document.body.classList.remove('off');
S.onerror=()=>document.body.classList.add('off');
S.onmessage=m=>update(JSON.parse(m.data));
"""


class Page:
    """Shows the text in the PDF's own type, on a page only this device can open."""
    def __init__(self, cfg):
        self.cfg, self.state, self.beat, self.more = cfg, None, 0, threading.Condition()
        self.press, self.labels, self.kept, self.auxed, self.lock = None, {}, {}, None, threading.Lock()
        self.made = (None, None)
        token, page = base64.urlsafe_b64encode(os.urandom(12)).decode(), self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                try:
                    page.answer(self, self.path.removeprefix(f"/{token}/") if self.path.startswith(f"/{token}/") else None)
                except (BrokenPipeError, ConnectionResetError):
                    pass
        try:
            self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 8417), Handler)
        except OSError:  # another ink is open
            self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.url = f"http://127.0.0.1:{self.server.server_port}/{token}/"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def show(self, b, root):
        """Called by the editor after every key."""
        state = (b.path, b.version, b.row, b.col, root)
        if self.state and self.state[0] == state:
            return
        items, row, col = list(b.items), b.row, b.col
        if b.full:
            no, at = b.file_line(), 0
            items = make_view(b.lines(), self.cfg, False)
            for row, x in enumerate(items):
                at += 1 if isinstance(x, str) else len(x.lines)
                if at > no:
                    break
            if not isinstance(items[row], str):
                row, col = -1, 0
        if not self.state or self.state[0][0] != b.path:
            self.kept = {}
        self.state = (state, items, row, col, b.title())
        self.changed()

    def changed(self):
        with self.more:
            self.beat += 1
            self.more.notify_all()

    def leaf(self):
        with self.lock:
            beat = self.beat
            if self.made[0] == beat:
                return self.made[1]
            state, items, row, col, title = self.state
            root = state[4]
            if root and (not self.press or self.press.root != root or self.press.head != preamble(root)):
                self.press = Press(root, self.changed)
            elif not root:
                self.press = None
            aux = os.path.splitext(root)[0] + ".aux" if root else ""
            stamp = os.path.getmtime(aux) if os.path.exists(aux) else 0
            if self.auxed != (aux, stamp):
                self.auxed, self.labels = (aux, stamp), read_aux(aux)
            made = {}
            for h in Leaf(items, row, col, self.press, self.labels, self.kept).blocks:
                k = hashlib.sha1(h.encode("utf-8", "replace")).hexdigest()[:12]
                while k in made:
                    k += "x"
                made[k] = h
            self.made = beat, (made, title, f"{state[0]}:{row}:{col}")
            return self.made[1]

    def faces(self):
        out = []
        for n, f in enumerate(self.press.fonts if self.press else []):
            f = f or self.press.get("font", Press.FACES[n])
            if f and f["file"]:
                out.append("@font-face{font-family:page;src:url(font/%d);font-style:%s;font-weight:%s}"
                           % (n, "italic" if n % 2 else "normal", "bold" if n > 1 else "normal"))
        return "\n".join(out)

    def document(self):
        made, _, _ = self.leaf()
        if self.press:  # the first time, LaTeX has to say which font it uses
            for _ in range(600):
                if all(self.press.get("font", f) is not None for f in Press.FACES):
                    break
                time.sleep(0.1)
        book = self.press and self.press.book
        return PAGE % {"faces": self.faces(), "paper": self.press.paper if self.press else "FFFFFF",
                       "ink": self.press.ink if self.press else "1A1A1A", "weight": "normal" if book else "bold",
                       "slant": "italic" if book else "normal", "align": "center" if book else "left",
                       "body": "", "script": SCRIPT}

    def answer(self, req, path):
        kind, body, keep = None, b"", False
        if path == "":
            kind, body = "text/html; charset=utf-8", self.document().encode("utf-8", "replace")
        elif path == "events":
            return self.events(req)
        elif path and re.fullmatch(r"font/[0-3]", path) and self.press:
            f = self.press.get("font", Press.FACES[int(path[-1])])
            if f and f["file"]:
                with open(f["file"], "rb") as h:
                    kind, body = "font/otf", h.read()
        elif path and re.fullmatch(r"pic/[0-9a-f]{20}\.(svg|png)", path) and self.press:
            with open(os.path.join(self.press.dir, path[4:]), "rb") as h:
                kind, body, keep = "image/svg+xml" if path.endswith("svg") else "image/png", h.read(), True
        req.send_response(200 if kind else 404)
        req.send_header("Content-Type", kind or "text/plain")
        req.send_header("Content-Length", str(len(body)))
        req.send_header("Cache-Control", "max-age=31536000, immutable" if keep else "no-store")
        req.end_headers()
        req.wfile.write(body)

    def events(self, req):
        req.send_response(200)
        req.send_header("Content-Type", "text/event-stream")
        req.send_header("Cache-Control", "no-store")
        req.end_headers()
        sent, beat = {}, -1
        while True:
            with self.more:
                if self.beat == beat and not self.more.wait_for(lambda: self.beat != beat, 15):
                    beat = beat  # nothing new: a comment keeps the line open
                quiet, beat = self.beat == beat, self.beat
            if quiet:
                req.wfile.write(b": still here\n\n")
            else:
                made, title, at = self.leaf()
                new = {k: h for k, h in made.items() if k not in sent}
                sent = made
                msg = json.dumps({"order": list(made), "html": new, "title": title, "at": at})
                req.wfile.write(f"data: {msg}\n\n".encode("utf-8", "replace"))
            req.wfile.flush()


def open_url(url):
    tool = shutil.which("termux-open-url") or TERMUX + "/bin/termux-open-url"
    if not os.path.exists(tool):
        return "The page is at " + url
    try:
        p = subprocess.run([tool, url], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                           timeout=60, start_new_session=True)
    except (OSError, subprocess.TimeoutExpired) as e:
        return f"Could not open the browser ({e}). The page is at {url}"
    said = p.stdout.decode("utf-8", "replace").strip()
    if p.returncode or re.search(r"error|exception|denied|not found", said, re.I):
        return f"The browser did not open. Copy this address into it: {url}"
    return f"If no browser opened, copy this address into it: {url}"


# ---------------------------------------------------------------- the editor

class Builder:
    """Makes PDFs in the background, one at a time."""
    def __init__(self, wake):
        self.wake, self.lock, self.busy, self.next, self.fresh, self.last = wake, threading.Lock(), None, None, None, {}

    def request(self, root):
        with self.lock:
            if self.busy:
                self.next = root
                return
            self.busy = root
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while True:
            root = self.busy
            try:
                r = build(root)
            except Exception as e:  # the editor must survive whatever happens here
                r = Result(root)
                r.errors = [(None, 0, f"{type(e).__name__}: {e}")]
            with self.lock:
                self.last[root] = r
                self.busy, self.next = self.next, None
                if not self.busy:
                    self.fresh = r
            self.wake()
            if not self.busy:
                return


class Editor:
    def __init__(self, cfg, term):
        self.cfg, self.term, self.buffers, self.buf, self.root = cfg, term, {}, None, None
        self.msg, self.clip, self.query, self.show, self.err = "", "", "", False, -1
        self.free, self.marking, self.saved_v, self.saved_t, self.polled = False, False, None, 0, 0
        self.builder, self.told = Builder(term.wake), None
        self.state, self.page = load_state(), None

    # -- files
    def open(self, path, line=None):
        path = os.path.realpath(path)
        if self.buf and self.buf.path != path and not self.leave():
            return False
        b = self.buffers.get(path)
        note = ""
        if b is None:
            try:
                b = Buffer(path, self.cfg)
            except OSError as e:
                self.msg = f"Cannot open: {e.strerror}"
                return False
            self.to_place(b)
            note = self.recover(b)
            self.buffers[path] = b
        elif b.changed_outside():
            b.mark()
            b.load()
            b.row, b.col = b.near(b.row), 0
        self.buf, self.free, self.err = b, False, -1
        self.root = find_root(path)
        if line is not None:
            if not b.go_line(line):
                b.toggle()
                b.go_line(line)
            b.anchor = b.goal = None
            b.top = max(0, b.visual(self.text_width())[0] - 2)
        self.msg = note
        if not note and self.root and path not in included(self.root):
            self.msg = f"A separate file: {os.path.basename(self.root)} does not include it, so the PDF will not show it"
        self.state["last"] = path
        self.remember()
        return True

    def to_place(self, b):
        no, col = self.state["places"].get(b.path, (None, 0))
        if no is not None and b.go_line(no):
            b.col = min(col, len(b.line))

    def remember(self):
        b = self.buf
        self.state["places"][b.path] = (b.file_line(), b.col)
        save_state(self.state)

    def leave(self):
        """Before going to another file: save this one."""
        self.remember()
        return not self.buf.dirty or self.save()

    def save(self):
        b = self.buf
        if b.dirty:
            if b.changed_outside():
                k = self.choose("Another program changed this file.  o: keep mine  r: take theirs  Esc: wait", "or")
                if k is None:
                    return False
                if k == "r":
                    b.mark()
                    b.load()
                    b.row, b.col = b.near(b.row), 0
                    self.msg = "Took the other version; ^Z brings yours back"
                    self.forget(b)
                    return True
            try:
                b.write()
            except OSError as e:
                self.msg = f"NOT SAVED: {e.strerror}. A safety copy is kept"
                self.safety(True)
                return False
        self.forget(b)
        self.remember()
        return True

    # -- safety copies: Android may stop Termux at any moment
    def copy_path(self, b):
        return os.path.join(STATE, hashlib.sha1(b.path.encode("utf-8", "surrogateescape")).hexdigest() + ".unsaved")

    def safety(self, now=False):
        b = self.buf
        if not b or (b.path, b.version) == self.saved_v or not (now or time.time() - self.saved_t > 3):
            return
        self.saved_v, self.saved_t = (b.path, b.version), time.time()
        if not b.dirty:
            return self.forget(b)
        try:
            os.makedirs(STATE, exist_ok=True)
            p = self.copy_path(b)
            with open(p + "~", "wb") as f:
                f.write(hashlib.sha1(b.disk).hexdigest().encode() + b"\n" + b.data())
                f.flush()
                os.fsync(f.fileno())
            os.replace(p + "~", p)
            self.remember()
        except OSError as e:
            self.msg = f"No safety copy: {e.strerror}"

    def forget(self, b):
        try:
            os.unlink(self.copy_path(b))
        except OSError:
            pass

    def recover(self, b):
        try:
            with open(self.copy_path(b), "rb") as f:
                base, data = f.read().split(b"\n", 1)
        except (OSError, ValueError):
            return ""
        if data == b.disk:
            self.forget(b)
            return ""
        if base.decode("ascii", "replace") != hashlib.sha1(b.disk).hexdigest():
            p = os.path.splitext(b.path)[0] + ".recovered-" + time.strftime("%H%M%S") + ".tex"
            with open(p, "wb") as f:
                f.write(data)
            self.forget(b)
            return "Unsaved text from last time is in " + os.path.basename(p)
        b.mark()
        b.set_text(data.decode("utf-8", "surrogateescape"))
        b.row, b.col = b.near(0), 0
        self.to_place(b)
        return "Brought back your unsaved text; ^Z returns to the saved file"

    # -- drawing
    def text_width(self):
        return min(self.cfg.width, self.term.size()[0] - 2)

    def pdf_state(self):
        if not self.root:
            return "no main file"
        if self.builder.busy:
            return "making PDF…"
        r = self.builder.last.get(self.root)
        if not r:
            return "^G help"
        if r.errors:
            n = len(r.errors)
            return f"✗ {n} error{'s' * (n > 1)} ^E"
        return f"✓ {r.pages} p. {r.when}"

    def status(self, cols):
        if self.msg:
            return " " + fit(clean(self.msg), cols - 2)
        b, right = self.buf, self.pdf_state()
        left = f"{' •' if b.dirty else ''}  {b.words():,} words"
        if cols < 50:
            left = left.replace(" words", "")
        room = cols - width(left) - width(right) - 4
        left = (fit(clean(b.title()), room) if room > 3 else "") + left
        return " " + left + " " * max(1, cols - 2 - width(left) - width(right)) + right

    def draw(self, prompt=None):
        cols, height = self.term.size()
        b, w, h = self.buf, self.text_width(), height - 1
        pad = " " * ((cols - w) // 2)
        rows, views = b.layout(w)
        k, x = b.visual(w)
        if not self.free:
            m = min(2, (h - 1) // 2)
            b.top = min(max(b.top, k - h + 1 + m), max(0, k - m))
        b.top = max(0, min(b.top, len(rows) - 1))
        sel, out = b.selection(), []
        for y in range(h):
            if b.top + y >= len(rows):
                out.append("")
                continue
            i, a, e = rows[b.top + y]
            if a < 0:
                out.append(pad + "\x1b[2m⋯")
                continue
            v, s, last = views[i], pad, None
            for p in range(a, e):
                at = (i, v.offs[p])
                style = (v.attrs[p], bool(sel and sel[0] <= at < sel[1]))
                if style != last:
                    s += "\x1b[0" + "".join(";" + c for bit, c in SGR if style[0] & bit) + (";7" if style[1] else "") + "m"
                    last = style
                s += v.text[p]
            out.append(s)
        if prompt is not None:
            text = fit(clean(prompt), cols - 3)
            out.append(" " + text)
            self.term.paint(out, (h, 1 + width(text)))
            return
        out.append("\x1b[2m" + self.status(cols))
        here = k - b.top
        self.term.paint(out, (here, len(pad) + x) if 0 <= here < h else None)

    # -- asking
    def wait(self, draw):
        """Draw and wait for a key, while the background work goes on."""
        while True:
            draw()
            k = self.term.key(2)
            if k and k[0] != "none":
                return k
            self.background()

    def choose(self, text, keys):
        while True:
            k, data = self.wait(lambda: self.draw(text))
            if k == "esc":
                return None
            if k == "text" and data[0].lower() in keys:
                return data[0].lower()

    def ask(self, label, text="", change=None):
        fresh = bool(text)
        while True:
            k, data = self.wait(lambda: self.draw(label + text))
            if k in ("esc", "c-q", "c-c"):
                return None
            if k == "enter":
                return text
            if k in ("text", "paste"):
                text, fresh = ("" if fresh else text) + data.replace("\n", " "), False
            elif k == "bs":
                text, fresh = "" if fresh else text[:-1], False
            if change:
                change(text)

    def pick(self, title, entries, at=0):
        """A list to choose from. entries: (indent, label, right, value)."""
        query, top = "", 0
        while True:
            words = query.lower().split()
            found = [e for e in entries if all(q in e[1].lower() for q in words)] if words else entries
            at = max(0, min(at, len(found) - 1))

            def draw():
                nonlocal top
                cols, height = self.term.size()
                w, h = min(self.cfg.width, cols - 2), height - 1
                pad = " " * ((cols - w) // 2)
                top = max(min(top, at - 1), at - h + 2, 0)
                out = []
                for y in range(h):
                    if top + y >= len(found):
                        out.append("")
                        continue
                    ind, label, right, _ = found[top + y]
                    ind = 0 if words else ind
                    left = "  " * ind + fit(clean(label), w - 2 * ind - width(right) - 2)
                    s = left + " " * (w - width(left) - width(right)) + right
                    style = "7" if top + y == at else "0" if ind == 0 else "2"
                    out.append(f"{pad}\x1b[{style}m{s}")
                out.append(" " + fit(clean(query) if query else f"\x00{title}", cols - 3).replace("\x00", "\x1b[2m"))
                self.term.paint(out, (h, 1 + width(clean(query))))

            k, data = self.wait(draw)
            page = self.term.size()[1] - 3
            if k in ("esc", "c-q", "c-c", "c-g"):
                return None
            if k == "enter" and found:
                return found[at][3]
            if k == "c-o":
                return "documents"
            if k == "text":
                query, at = query + data, 0
            elif k == "bs":
                query, at = query[:-1], 0
            elif k in ("up", "down", "pgup", "pgdn", "home", "end"):
                at += {"up": -1, "down": 1, "pgup": -page, "pgdn": page, "home": -len(found), "end": len(found)}[k]
            elif k == "mouse" and data[3]:
                if data[0] in (64, 65):
                    at += 1 if data[0] == 65 else -1
                elif data[0] == 0 and top + data[2] < len(found) and data[2] < self.term.size()[1] - 1:
                    return found[top + data[2]][3]

    def outline(self):
        here, no, entries, at = self.buf.path, self.buf.file_line(), [], 0
        files = included(self.root) if self.root else [here]
        near = {os.path.dirname(f) for f in files} | {os.path.dirname(here)}
        others = [f for d in sorted(near) for f in sorted(glob.glob(glob.escape(d) + "/*.tex")) if f not in files]
        empty = []
        for f in files + others:
            mine = f == here
            text = self.buf.data().decode("utf-8", "surrogateescape") if mine else slurp(f)
            n = sum(count_words(x) for x in make_view(text.split("\n"), self.cfg, False) if isinstance(x, str))
            heads = list(headings(text))
            if f in others or not heads:
                (empty if f in files else entries).append((0, os.path.basename(f), f"{n:,}", (f, None)))
                if mine:
                    at = len(entries) - 1 if f in others else at
                continue
            for j, (level, name, l) in enumerate(heads):
                if mine and l <= no:
                    at = len(entries)
                level = min(level, 2) if heads[0][0] == 0 else max(0, level - 1)
                entries.append((level, name or "(untitled)", f"{n:,}" if j == 0 else "", (f, l)))
        entries += empty
        got = self.pick("type to search · Enter opens · ^O all documents", entries, at)
        if got == "documents":
            docs = documents(self.cfg.library)
            if self.root and self.root not in docs:
                docs.append(self.root)
            got = self.pick("all documents · type to search · Enter opens",
                            [(0, self.doc_name(d), os.path.basename(d), (d, None)) for d in docs],
                            docs.index(self.root) if self.root in docs else 0)
            if got and got != "documents":
                got = (entry(got[0], self.state["places"]), None)
        if got and got != "documents":
            self.open(*got)

    def doc_name(self, root):
        """Its title, or else the folder it lives in."""
        name = doc_title(root, slurp(root))
        if name != os.path.basename(root):
            return name
        path = os.path.relpath(root, self.cfg.library).split(os.sep)
        return path[0] if path[0] not in ("..", name) else os.path.basename(os.path.dirname(root))

    def help(self):
        lines = __doc__.strip().replace('"..."', '"⋯"').split("\n")
        top = 0
        while True:
            def draw():
                cols, h = self.term.size()
                rows = []
                for l in lines[top:]:
                    m = re.match(r"\s*\S+(?: \S+)*\s{2,}|\s*", l)  # wrapped lines align under the text
                    ind = min(m.end(), 8)
                    if len(l) > cols - 2 and m.end() > ind:
                        rows.append(" " + m[0])
                        l = " " * ind + l[m.end():]
                    first, rest = l[:ind], l[ind:]
                    rows += [" " + (" " * ind if j else first) + rest[a:b] for j, (a, b) in enumerate(wrap(rest, cols - 2 - ind))]
                rows = rows[:h - 1] + [""] * (h - 1 - len(rows))
                self.term.paint(rows + ["\x1b[2m ↑↓ scroll · any other key goes back"], None)
            k, data = self.wait(draw)
            if k in ("down", "pgdn") or (k == "mouse" and data[0] == 65):
                top = min(top + 1, len(lines) - 3)
            elif k in ("up", "pgup") or (k == "mouse" and data[0] == 64):
                top = max(0, top - 1)
            elif k != "mouse":
                return

    # -- actions
    def make(self, show=False):
        if not self.save():
            return
        if not self.root:
            self.msg = "Saved. No main file with \\documentclass found, so no PDF"
            return
        self.show = self.show or show
        self.err = -1
        self.builder.request(self.root)

    def view(self, pdf):
        self.told = open_pdf(pdf) or ""
        self.term.wake()

    def read(self):
        """Show the page in the browser."""
        try:
            self.page = self.page or Page(self.cfg)
        except OSError as e:
            self.msg = f"No page: {e.strerror}"
            return
        self.page.show(self.buf, self.root)
        self.msg = "Opening the page…"

        def go():
            self.told = open_url(self.page.url) or ""
            self.term.wake()
        threading.Thread(target=go, daemon=True).start()

    def background(self):
        """Called when nothing is typed, and after the PDF is made."""
        r, self.builder.fresh = self.builder.fresh, None
        if r:
            if r.errors:
                f, l, text = r.errors[0]
                self.msg = f"✗ {text}" + (f" · ^E goes there ({os.path.basename(f)}, line {l})" if f else "")
            elif r.notes:
                self.msg = f"✓ {r.pages} p. · not defined: {', '.join(r.notes[:3])}" + ("…" if len(r.notes) > 3 else "")
            if self.show:
                self.show = False
                if r.made:
                    self.msg = self.msg or "Opening the PDF…"
                    threading.Thread(target=self.view, args=(r.pdf,), daemon=True).start()
        if self.told is not None:
            self.msg, self.told = self.told or ("" if self.msg.startswith("Opening") else self.msg), None
        self.safety()
        b = self.buf
        if b and time.time() - self.polled > 2:
            self.polled = time.time()
            if b.changed_outside() and not b.dirty:
                no = b.file_line()
                b.mark()
                b.load()
                b.row = b.near(0)
                b.go_line(no)
                self.msg = "Another program changed this file; this is the new version"

    def next_error(self):
        r = self.builder.last.get(self.root)
        errors = [e for e in (r.errors if r else []) if e[0] and os.path.isfile(e[0])
                  and e[0].startswith(os.path.dirname(self.root) + "/")]
        if not errors:
            self.msg = r.errors[0][2] if r and r.errors else "No errors"
            return
        n = (self.err + 1) % len(errors)
        f, l, text = errors[n]
        if self.open(f, l - 1):
            self.err = n
            self.msg = f"{n + 1}/{len(errors)}  {text}"

    def find(self, text, skip=False, origin=None):
        b = self.buf
        if not text:
            return
        fold = text == text.lower()
        want = text.lower() if fold else text
        r0, c0 = origin or (b.row, b.col)
        n = len(b.items)
        for k in range(n + 1):
            i = (r0 + k) % n
            x = b.items[i]
            if isinstance(x, Fold):
                continue
            hay = x.lower() if fold else x
            c = hay.find(want, c0 + skip if k == 0 else 0)
            if c >= 0 and not (k == n and c > c0):
                b.row, b.col, b.anchor, b.goal = i, c, None, None
                self.msg = ""
                return
        self.msg = f"Not found: {text}" + ("" if b.full else "  (hidden notes are not searched; ^T shows them)")

    def copy(self, text):
        self.clip = text
        self.term.out("\x1b]52;c;" + base64.b64encode(text.encode("utf-8", "replace")).decode() + "\x07")

    def move(self, k):
        b, w = self.buf, self.text_width()
        keep = "s-" in k or self.marking
        k = k.replace("s-", "")
        if keep and b.anchor is None:
            b.anchor = (b.row, b.col)
        if not keep:
            b.anchor = None
        if k not in ("up", "down", "pgup", "pgdn"):
            b.goal = None
        if k in ("left", "right"):
            b.row, b.col = b.beside(1 if k == "right" else -1)
        elif k in ("c-left", "c-right"):
            b.row, b.col = b.word(1 if k == "c-right" else -1)
        elif k in ("c-home", "c-up"):
            b.row, b.col = b.near(0), 0
        elif k in ("c-end", "c-down"):
            b.row = max(i for i, x in enumerate(b.items) if isinstance(x, str))
            b.col = len(b.line)
        elif k in ("home", "end"):
            rows, views = b.layout(w)
            r = b.visual(w)[0]
            _, a, e = rows[r]
            v = views[b.row]
            last = r + 1 == len(rows) or rows[r + 1][0] != b.row
            to = v.col(a) if k == "home" else v.col(e if last else e - 1)
            b.col = (0 if k == "home" else len(b.line)) if to == b.col else to
        else:
            rows, _ = b.layout(w)
            r, x = b.visual(w)
            b.goal = x if b.goal is None else b.goal
            page = max(1, self.term.size()[1] - 4)
            d = {"up": -1, "down": 1, "pgup": -page, "pgdn": page}[k]
            t = max(0, min(r + d, len(rows) - 1))
            s = 1 if d > 0 else -1
            while 0 <= t < len(rows) and rows[t][1] < 0:
                t += s
            if 0 <= t < len(rows) and t != r:
                b.to_visual(w, t, b.goal)
            elif t != r or abs(d) == 1:
                b.col = len(b.line) if d > 0 else 0

    def tap(self, data):
        code, x, y, down = data
        b, (cols, height), w = self.buf, self.term.size(), self.text_width()
        if not down:
            return
        if code in (64, 65):
            self.free = True
            b.top += 1 if code == 65 else -1
        elif code == 0 and y < height - 1:
            rows, _ = b.layout(w)
            b.to_visual(w, min(b.top + y, len(rows) - 1), max(0, x - (cols - w) // 2))
            b.anchor = b.goal = b.kind = None
            self.marking = False

    def quit(self):
        b = self.buf
        if b.dirty:
            k = self.choose("Save before leaving?  y: yes  n: no, throw away  Esc: stay", "yn")
            if k is None or (k == "y" and not self.save()):
                return False
        self.forget(b)
        self.remember()
        return True

    def press(self, k, data):
        """Handle one key. True means quit."""
        b = self.buf
        if k == "mouse":
            return self.tap(data)
        self.msg, self.free = "", False
        hidden = "Hidden notes are here; ^T shows them"
        if k == "text":
            b.insert(data, "type")
        elif k == "paste":
            b.insert(data)
        elif k == "enter":
            b.insert("\n")
        elif k == "tab":
            b.insert("  ")
        elif k in ("bs", "del", "c-w", "a-bs", "c-del"):
            sel = b.selection()
            to = b.beside(-1) if k == "bs" else b.beside(1) if k == "del" else b.word(1 if k == "c-del" else -1)
            if sel:
                b.mark()
                b.cut_out(*sel[0], *sel[1])
            elif to != (b.row, b.col) and not b.erase(*to):
                self.msg = hidden
            b.anchor = None
        elif k in ("c-x", "c-c"):
            sel = b.selection()
            self.copy(b.selected() if sel else b.line + "\n")
            if k == "c-c":
                self.msg = "Copied"
            elif sel:
                b.mark()
                b.cut_out(*sel[0], *sel[1])
            else:
                b.mark()
                i = b.row
                if sum(isinstance(x, str) for x in b.items) > 1 and i + 1 < len(b.items) and isinstance(b.items[i + 1], str):
                    del b.items[i]
                else:
                    b.items[i] = ""
                b.row, b.col = b.near(i), 0
            b.anchor = None
        elif k == "c-v":
            if self.clip:
                b.insert(self.clip)
            else:
                self.msg = "Nothing to paste here; for Android's clipboard, long-press and choose Paste"
        elif k == "c-u":
            t = b.selected()
            if "\n" in t:
                self.msg = "Select within one paragraph"
                return
            b.insert("\\emph{" + t + "}")
            b.col -= 0 if t else 1
        elif k == "c-z":
            self.msg = "" if b.undo(b.undos, b.redos) else "Nothing to undo"
        elif k == "c-y":
            self.msg = "" if b.undo(b.redos, b.undos) else "Nothing to redo"
        elif k == "c-s":
            self.make()
        elif k == "c-p":
            self.make(True)
        elif k == "c-r":
            self.read()
        elif k == "c-e":
            self.next_error()
        elif k == "c-t":
            b.toggle()
            self.msg = "All LaTeX shown; ^T hides it" if b.full else ""
        elif k == "c-o":
            self.outline()
        elif k == "c-f":
            origin = (b.row, b.col)
            got = self.ask("Find: ", self.query, lambda t: self.find(t, origin=origin))
            if got is None:
                b.row, b.col = origin
                self.msg = ""
            else:
                self.query = got
                self.find(got, origin=origin)
        elif k == "c-n":
            self.find(self.query, True) if self.query else setattr(self, "msg", "^F first")
        elif k in ("c-g", "f1"):
            self.help()
        elif k == "c-space":
            self.marking = not self.marking
            b.anchor = (b.row, b.col) if self.marking else None
            self.msg = "Selecting: move, then ^C or ^X; Esc stops" if self.marking else ""
            return
        elif k == "esc":
            b.anchor = None
        elif k == "c-q":
            return self.quit()
        elif k.replace("c-", "").replace("s-", "") in ("up", "down", "left", "right", "home", "end", "pgup", "pgdn"):
            self.move(k)
            return
        self.marking = False

    def run(self):
        def gone(*a):
            raise EOFError
        signal.signal(signal.SIGHUP, gone)
        signal.signal(signal.SIGTERM, gone)
        try:
            while True:
                self.draw()
                if self.page:
                    self.page.show(self.buf, self.root)
                k = self.term.key(2)
                if k is None:
                    self.background()
                elif k[0] != "none" and self.press(*k):
                    return
                self.safety()
        except BaseException:
            self.safety(True)
            raise


# ---------------------------------------------------------------- starting

def load_state():
    try:
        with open(os.path.join(STATE, "state.json"), encoding="utf-8") as f:
            s = json.load(f)
        return {"last": s.get("last"), "places": dict(s.get("places", {}))}
    except (OSError, ValueError, AttributeError, TypeError):
        return {"last": None, "places": {}}


def save_state(s):
    try:
        os.makedirs(STATE, exist_ok=True)
        p = os.path.join(STATE, "state.json")
        place = s["places"].pop(s["last"], None)  # most recent goes last
        if place:
            s["places"][s["last"]] = place
        s["places"] = dict(list(s["places"].items())[-200:])
        with open(p + "~", "w", encoding="utf-8") as f:
            json.dump(s, f)
        os.replace(p + "~", p)
    except (OSError, ValueError):
        pass


def locate(arg, cfg):
    """Which file does the person mean?"""
    last = load_state()["last"]
    last = last if last and os.path.isfile(last) else None
    if arg and not os.path.isdir(arg):
        for p in (arg, arg + ".tex", arg + "tex"):
            if os.path.isfile(p):
                return os.path.realpath(p)
        sys.exit(f"ink: there is no file {arg}\n     (ink new \"Title\" starts a paper)")
    d = os.path.realpath(arg or ".")
    if last and (last.startswith(d + "/") or not arg and not glob.glob(glob.escape(d) + "/*.tex")):
        return last
    top = d if arg or d != HOME else cfg.library
    docs = documents(top) or (documents(cfg.library) if not arg else [])
    if docs:
        return entry(docs[0])
    sys.exit("ink: no LaTeX documents here. Start one with: ink new \"Title\"")


PAPER = r"""\documentclass[11pt,a4paper]{article}
\usepackage[T1]{fontenc}
\usepackage[utf8]{inputenc}
\usepackage{lmodern}
\usepackage{amsmath,amssymb,amsthm,mathtools}
\usepackage{microtype}
\usepackage{graphicx}
\usepackage[round,authoryear]{natbib}
\usepackage[hidelinks]{hyperref}
\usepackage[capitalise,noabbrev]{cleveref}
\newtheorem{theorem}{Theorem}
\newtheorem{proposition}[theorem]{Proposition}
\newtheorem{lemma}[theorem]{Lemma}
\newtheorem{corollary}[theorem]{Corollary}
\theoremstyle{definition}
\newtheorem{definition}[theorem]{Definition}
\begin{document}
\title{TITLE}
\author{AUTHOR}
\maketitle

\begin{abstract}
Abstract.
\end{abstract}

\section{Introduction}


% With the first \cite, put entries in references.bib and uncomment:
% \bibliographystyle{plainnat}
% \bibliography{references}
\end{document}
"""


def new_paper(title, cfg):
    slug = "-".join(re.findall(r"[^\W_]+", title)) or "paper"
    path = os.path.join(cfg.library, slug, slug + ".tex")
    if os.path.exists(path):
        sys.exit(f"ink: {path} is already there")
    try:
        author = subprocess.run(["git", "config", "--global", "user.name"], capture_output=True, text=True).stdout.strip()
    except OSError:
        author = ""
    tex = lambda s: re.sub(r"([&%$#_{}])", r"\\\1", s)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "x", encoding="utf-8") as f:
        f.write(PAPER.replace("TITLE", tex(title)).replace("AUTHOR", tex(author) or "Author"))
    return path


def command_pdf(path, show):
    root = find_root(path)
    if not root:
        sys.exit(f"ink: no main file with \\documentclass found for {path}")
    print(f"Making {os.path.splitext(root)[0]}.pdf ...", flush=True)
    r = build(root)
    for f, l, text in r.errors[:10]:
        print(f"  ✗ {os.path.relpath(f)} line {l}: {text}" if f else f"  ✗ {text}")
    if len(r.errors) > 10:
        print(f"  ... and {len(r.errors) - 10} more")
    for n in r.notes[:10]:
        print(f"  ? not defined: {n}")
    if r.made:
        print(f"{'Made, with errors' if r.errors else 'Done'}: {r.pages} page{'s' * (r.pages != 1)}, {r.secs:.0f} s\n{r.pdf}")
    else:
        print("No new PDF was made.")
    if show and r.made:
        problem = open_pdf(r.pdf)
        if problem:
            sys.exit(problem)
    sys.exit(1 if r.errors else 0)


def main():
    args, cfg = sys.argv[1:], Config()
    if not os.path.exists(CONFIG):
        try:
            os.makedirs(os.path.dirname(CONFIG), exist_ok=True)
            with open(CONFIG, "x", encoding="utf-8") as f:
                f.write(DEFAULTS)
        except OSError:
            pass
    if args and args[0] in ("-h", "--help", "help"):
        print(__doc__.strip())
        return
    if args and args[0] in ("pdf", "view"):
        command_pdf(locate(args[1] if len(args) > 1 else None, cfg), args[0] == "view")
    if args and args[0] == "new":
        if len(args) < 2:
            sys.exit('ink: give it a title: ink new "My Paper"')
        path = new_paper(" ".join(args[1:]), cfg)
    elif args and args[0].startswith("-"):
        sys.exit(f"ink: unknown option {args[0]}\n\n{__doc__.strip()}")
    else:
        path = locate(args[0] if args else None, cfg)
    if not (os.isatty(0) and os.isatty(1)):
        sys.exit("ink: the editor needs a terminal (ink pdf works without one)")
    try:
        with Terminal(cfg.mouse) as term:
            ed = Editor(cfg, term)
            if not ed.open(path):
                raise OSError(ed.msg)
            ed.run()
    except EOFError:
        pass
    except OSError as e:
        sys.exit(f"ink: {e}")


if __name__ == "__main__":
    main()
