# BraceBox

**Open it. Fold it. Fix it.** An OK, nice! JSON viewer and editor for macOS. It's native Swift and
AppKit, with no web views, and opens a 140 MB file in under a second.

## What it does

- **Opens any JSON**, whatever the extension (`.json`, `.txt`, `.log`, none). Invalid files open
  as text, with the exact line and column of the problem and a **Show Error** button.
- **Tree view**: pretty-printed, syntax colored, with line numbers. Fold any object or array from the
  gutter chevron, ←/→ or Space (⌥ folds everything inside). Collapse or expand everything with
  ⌥⌘← / ⌥⌘→.
- **Text view** (⌘2): an editor with line numbers, live validation and JSON syntax colouring (in
  the theme's colours, for the lines on screen, so it stays fast on huge files), for free-form edits.
- **Wrap Lines** (⌃⌘W, on by default): Text mode wraps long lines to the window. This keeps
  scrolling fast in files with very long lines (minified or single-line records); turn it off to
  scroll sideways instead.
- **Go to Line** (⌘L): jump to a line; in Text mode `line:column` works too. In the tree, folded
  objects open up to show the line.
- **Drag and drop**: drop files anywhere on a window to open them (in tabs); drop a folder to
  browse it in the sidebar; hold ⌥ while dropping a file to compare it with the current one.
- **Plain text**: `.txt`, `.md`, `.log`, `.csv`, `.yaml` and other text files open as plain text,
  with no JSON checking, tree or formatting. Files with no (or an unknown) extension open as JSON
  when they start with `{` or `[`, otherwise as plain text. View › Plain Text (⌘3) switches either
  way.
- **Shell scripts**: `.sh`, `.bash`, `.zsh` and files starting with a shell `#!` line open as
  plain text with syntax colouring (comments, strings, `$variables`, keywords, numbers). Saving
  keeps a script executable.
- **Search** (⌘F, or just start typing): searches keys and values case-insensitively. Matches
  inside folded objects are revealed. ⌘G / ⇧⌘G or Return / ⇧Return step through them; the search
  field shows where you are ("3 of 12").
- **Find and Replace** (⌥⌘F): replace the current match or all of them, as one undo step.
  Regular expressions (⌥⌘R) work in search and replace, with `$1` group references; Match Case is
  ⌥⇧⌘C. Both are also in the search field's menu.
- **Tabs**: files open as tabs of the front window (switch off in Settings › General). ⌘T or the
  tab bar's + makes a new tab.
- **Sidebar** (⌃⌘S): the current file's folder as a tree of subfolders and every file BraceBox can
  open: JSON and text files, and files with no extension whose start looks like text. Binaries
  (images, archives, PDFs, Office files and the like) are left out. Click a file (or select it and press
  Return) to open it in a tab; ↑ shows the enclosing folder. Right-click to rename a file or folder (in
  place, like Finder; open documents follow the rename), compare a file with the current one, show
  it in Finder or copy its path.
- **Settings** (⌘,): General has the editor font (any installed monospaced family) and size, tabs,
  and making BraceBox the default app for JSON and diff files. Themes lists the built-in themes (System, OK, nice!,
  Frost, Paper, Midnight, Solarized Light/Dark, High Contrast) and your own: + makes an editable
  copy of the selected theme, where you set its name, light/dark window, eight colors, opacity and
  frosted glass. Changes show live in every window.
- **Edit in place**: Return edits a value, ⇧Return renames a key, ⌘Return adds an item, ⌘D duplicates
  and ⌫ deletes. Valid JSON is kept as typed (`42`, `true`, `{"a": 1}`); anything else becomes a string.
  Objects and arrays open in a text sheet. Everything undoes.
- **Save** keeps your file's formatting: an untouched file is written back byte-for-byte, and edits
  keep the detected indent (2 or 4 spaces, tabs or minified), line endings and trailing newline.
  The Format menu re-indents or minifies.
- **Diff** two files (⇧⌘K from a document, ⌥⇧⌘K for any two files, or ⌥-drop a file onto a window).
  It's structural: object key order is ignored, arrays are aligned item by item, and changed values
  are highlighted. Unchanged runs collapse to a clickable line; ⌥⌘↑ / ⌥⌘↓ jumps between differences.
- **Diff files** (`.diff`, `.patch`, or any unified diff such as `git diff` output) open as text with
  file and hunk headers dimmed, and added and removed lines tinted.
- **Copy Path** (⌥⌘C) gives the JSONPath of the selection, for example `$.items[4].address.city`.

Numbers keep their exact text (no float rounding of `12345678901234567890`), and strings keep their
escapes.

## Speed

A 142 MB file, with 5.4 million values and 6.6 million lines, on an M-series Mac:

| | |
|---|---|
| read + parse | ~0.3 s (Foundation's `JSONSerialization` alone takes ~0.8 s) |
| open to first paint, including app launch | under 1 s |
| search all keys and values | ~75 ms |
| regex search all keys and values | ~0.65 s |
| fold all / expand all | ~5 ms / ~40 ms |
| save, pretty or minified | 0.1–0.3 s |
| structural diff of two 1 MB files | ~10 ms |

The parser reads bytes into a flat node table, with no per-value objects. The tree draws only the rows on
screen, and line numbers come from per-subtree line counts, so no text is generated.

## Build

Needs Xcode 16 or later (Swift 6 toolchain) on macOS 14+.

```bash
scripts/build-app.sh            # → build/BraceBox.app (ad-hoc signed, or $SIGN_IDENTITY)
scripts/build-app.sh --install  # also copies to /Applications and launches it
```

Developer commands, all run on the same binary:

```bash
.build/release/BraceBox --bench big.json            # timings and a round-trip check
.build/release/BraceBox --check a.json b.txt        # validate files
.build/release/BraceBox --diff a.json b.json --dump # structural diff in the terminal
.build/release/BraceBox --selftest sample.json      # edit/undo/save checks (expects "version" and "items[].name")
.build/release/BraceBox --snapshot a.json out.png [--dark] [--fold] [--search q] [--regex] [--replace r] [--text] [--diff b.json] [--theme id] [--font family] [--size n] [--settings [themes] [--custom]]
```

© 2026 OK, nice! · Low drama, high five.
