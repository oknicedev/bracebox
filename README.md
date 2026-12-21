# BraceBox

**Big files. No big deal.** An OK, nice! text editor for macOS: fast and minimalist. It's native
Swift and AppKit (web views only draw the SVG, markdown and DASH previews), and opens a 140 MB file in about two seconds. It colours and
folds code, markup, configs and subtitles, finds and replaces with regular expressions, compares
files, and knows JSON especially well: validating, pretty-printing and diffing it by structure.
It is also a toolbox for video streaming: HLS and DASH manifests, VAST and VMAP ad responses,
SCTE-35 and subtitles are explained, checked, linked and previewed as you edit them.

## What it does

- **Opens any text file**: code, markup, configs, logs, subtitles, playlists, diffs. JSON is
  recognised whatever the extension (`.json`, `.txt`, `.log`, none); invalid JSON opens
  as text, with the exact line and column of the problem and a **Show Error** button.
- **One editor, with folding**: every file opens as text you can edit freely (select, copy, cut,
  paste, delete, type), with line numbers, live JSON validation and syntax colouring (in the
  theme's colours, for the lines on screen, so it stays fast on huge files). Minified JSON opens
  pretty-printed. The line with the cursor is highlighted.
- **Folding**: click a chevron in the gutter to fold an object, array or block to `{⋯}` (⌥-click
  folds everything inside too); click the `⋯` to open it again. ⌥⌘[ / ⌥⌘] fold and unfold at the
  cursor; ⌥⌘← / ⌥⌘→ collapse and expand everything. Collapse All leaves a single block around the
  whole file open (a JSON root, an XML root element), so its insides fold instead. Folding takes
  about as long for a block of a hundred million characters as for one of ten. JSON, JavaScript, TypeScript and CSS fold by brackets, YAML and
  Python by indentation, XML, SVG, DASH, TTML and HTML by element. Folded text is still there:
  selecting, copying or deleting across a fold includes it, the cursor steps over it, and search,
  Go to Line and errors open the folds they land in. Typing on a folded line (a character, Return,
  ⌫) opens the fold first, then makes the edit.
- **Wrap Lines** (⌃⌘W, on by default): long lines wrap to the window. This keeps scrolling fast in
  files with very long lines; turn it off to scroll sideways instead.
- **Go to Line** (⌘L): jump to a line, or `line:column`.
- **Drag and drop**: drop files anywhere on a window to open them (in tabs); drop a folder to
  browse it in the sidebar; hold ⌥ while dropping a file to compare it with the current one.
- **Plain text**: `.txt`, `.log` and other text files open as plain text,
  with no JSON checking or formatting. Files with no (or an unknown) extension open as JSON
  when they start with `{` or `[`, otherwise as plain text. View › Plain Text (⌘3) switches either
  way.
- **New documents** (⌘N, ⌘T) start empty, as plain text. Until saved they follow what you type or
  paste: `{` or `[` makes JSON (validated, saved as typed, with the indentation you use), a `#!` line,
  `<svg`, `WEBVTT`, `- [ ] `, a diff and so on pick that language. Minified JSON pasted into an empty new document (or over
  all of it) is pretty-printed with 2 spaces, and saves that way. Save suggests a matching extension (`.json`,
  `.sh`, `.svg`… or `.txt`), and the name you save under settles the language.
- **Shell scripts**: `.sh`, `.bash`, `.zsh` and files starting with a shell `#!` line open as
  plain text with syntax colouring (comments, strings, `$variables`, keywords, numbers). Saving
  keeps a script executable.
- **Code, markup, playlists and subtitles** open as coloured plain text, by extension or by how the
  file starts:
  - JavaScript and TypeScript (`.js`, `.mjs`, `.ts`, `.tsx`…)
  - HTML, with the CSS and JavaScript inside `<style>` and `<script>` coloured too
  - CSS, SCSS and Less
  - XML, SVG, DASH manifests (`.mpd`) and TTML/DFXP subtitles
  - YAML
  - HLS playlists (`.m3u8`): tags, attributes, values and URIs
  - WebVTT, SRT, SBV and ASS/SSA subtitles: timings, cue settings, tags and notes
  - Python (also scripts starting with a `python` `#!` line)
  - Markdown: headings, emphasis, code, links, lists, tables, quotes and YAML front matter;
    fenced code blocks that name their language (```` ```js ````, ```` ```python ````…) are coloured as that language

  The status bar names the language. Files over a million characters open uncoloured.
- **Todo lists** (`.todo`): markdown todo lists open as a checklist. Click a box to check it, click the
  text to edit it; Return adds an item, Tab and ⇧Tab nest it, ⌘Return checks it, × deletes it. Progress
  shows at the top, and for each heading. What's saved is always the markdown, and a click changes only
  the character in the box. It's lenient about how items are written (`- [ ] Item`, `-[] Item`,
  `-[X]Item`, `* [x] Item`, `1. [ ] Item`); headings, notes and links in between show too. Start a new
  document with `-[] ` or `-[ ] ` and it turns into a checklist as you type. The switch in
  the toolbar (or ⇧⌘L, or ⌘3) shows the markdown as plain text and goes back; ⇧⌘L also shows a `.md` file
  as a checklist.
  In Finder, Space (Quick Look) shows a `.todo` file as its checklist too, read-only, with its progress.
  That's a small Quick Look extension inside the app (`Sources/BraceBoxQuickLook`, sandboxed, reading only
  the file it previews); macOS finds it once BraceBox has been opened, and it can be switched off in
  System Settings › General › Login Items & Extensions.
- **Tables** (`.csv`, `.tsv`): shown as a table, with the column names pinned at the top, line numbers at
  the left and numbers lined up. Click, drag or use the arrows and ⇧ to select (a selection of plain numbers
  shows its sum); double-click, press Return or just type to edit; ⌘C and ⌘V exchange cells with
  spreadsheets. Right-click to add or delete rows, or to say whether the first row is a header; drag a
  column's edge to resize it, double-click it to fit. Commas, semicolons, tabs and bars are told apart, rows
  can be uneven, and quoted cells can hold line breaks. An edit changes only its cells in the file: quoting,
  line endings and everything else stay as written, and so does the encoding (a byte-order mark, UTF-16,
  Windows-1252). The switch in the toolbar (or ⇧⌘L, or ⌘3) shows the plain text, with each column in its
  own colour, and goes back. Files over 60 million characters open as text.
- **Previews** (`.svg`, `.md`): shown to the right of the text, updated as you type. ⌘I hides or shows the
  preview, and the next document does the same. An SVG is fitted to the pane, with its size below: zoom with
  the buttons, a pinch or ⌘-scroll, and put it on a checkerboard, white or black. While the XML is half typed
  the last good picture stays, and the line that's wrong is named (click to go there). Markdown is GitHub's:
  tables, checkboxes, callouts, footnotes, front matter, coloured code and the image files it refers to,
  scrolling along with the text. Math is LaTeX between `$…$` or `$$…$$`, or in a ```` ```math ```` block, drawn
  with macOS's own math font; a command BraceBox doesn't know shows in red. Links open in BraceBox or your browser. Scripts never run, and images on the web load only
  when you press Load Remote Images.
- **Search** (⌘F): searches the text case-insensitively. Matches inside folds are revealed. ⌘G / ⇧⌘G or Return / ⇧Return step through them; the search
  field shows where you are ("3 of 12").
- **Find and Replace** (⇧⌘F): a bar under the toolbar with Find and Replace fields. A selection
  becomes the search. Every match is tinted in the text and the current one outlined, and the bar
  previews what the current match becomes (`user 4` → `person #4`). Options: Match Case (⌥⇧⌘C),
  Whole Words (⌥⇧⌘W), Regular Expression (⌥⌘R, with `$1` group references) and Preserve Case
  (foo → bar, Foo → Bar, FOO → BAR). Return / ⇧Return step through matches; in Replace, Return
  replaces and moves on, ⌥Return replaces all (one undo step). ⌘E searches for the selection; Esc closes.
- **Tabs**: files open as tabs of the front window (switch off in Settings › General). ⌘T or the
  tab bar's + makes a new tab.
- **Sidebar** (⌘D): the current file's folder as a tree of subfolders and every file BraceBox can
  open: JSON and text files, and files with no extension whose start looks like text. It uses the
  theme's document colour. A new document shows the folder last used. Binaries
  (images, archives, PDFs, Office files and the like) are left out. Click a file (or select it and press
  Return) to open it in a tab; ↑ shows the enclosing folder. Right-click to rename a file or folder (in
  place, like Finder; open documents follow the rename), compare a file with the current one, show
  it in Finder or copy its path.
- **Settings** (⌘,): General has the editor font (any installed monospaced family) and size, tabs,
  and making BraceBox the default app for JSON and diff files. Themes lists the built-in themes (System, OK, nice!,
  Frost, Paper, Midnight, Solarized Light/Dark, High Contrast) and your own: + makes an editable
  copy of the selected theme, where you set its name, light/dark window, eight colors, opacity and
  frosted glass. Changes show live in every window.
- **Window**: the document runs under a transparent toolbar. The content behind the toolbar is blurred
  (backdrop blur, as macOS draws its own scroll edges), strongest at the top and easing out just below the
  toolbar (and below the replace bar when it's open), so the toolbar items float over it. The first
  line starts a few points below that, clear of the blur. The replace bar and its field, toggles and buttons use the theme's colours.
- **Save** keeps your file's formatting: an untouched file is written back byte-for-byte. A minified
  file is shown pretty-printed but saved minified, edits included (while it's valid JSON). The
  Format menu re-indents the text (2 or 4 spaces, tabs) or sets the file to save minified; the
  status bar says how it saves. Undo takes back either.
- **Tab** indents the way the file already does: a tab in a tab-indented file, spaces to the next
  stop in one indented with 2, 4 or any other number of spaces. With lines selected, Tab indents them
  all and ⇧Tab takes a level off. A file with no indentation yet gets its format's usual one (JSON as
  shown, YAML 2 spaces, code 4), plain text a tab; TSV always gets a tab.
- **Diff** two files (⇧⌘K from a document, ⌥⇧⌘K for any two files, or ⌥-drop a file onto a window).
  It's structural: object key order is ignored, arrays are aligned item by item, and changed values
  are highlighted. Unchanged runs collapse to a clickable line; ⌥⌘↑ / ⌥⌘↓ jumps between differences.
- **Diff files** (`.diff`, `.patch`, or any unified diff such as `git diff` output) open as text with
  file and hunk headers dimmed, and added and removed lines tinted.

## Streaming toolbox

Open an HLS playlist, a DASH manifest, a VAST or VMAP response, or subtitles (WebVTT, SRT, SBV, ASS,
TTML/IMSC) and the **Stream Inspector** opens beside the text (⌘I, or the toolbar's right-hand
button). It is worked out again as you type, and every row in it jumps to its line.

- **Checks** as you type, with the line marked in the gutter and the text underlined. For HLS:
  target duration, EXTINF/URI pairing, version vs. tags, keys and IVs, codecs, groups, live window,
  program date time drift, ad markers whose planned and actual durations disagree. For DASH:
  periods, segment templates and timelines (gaps, overlaps), `maxSegmentDuration`, content
  protection. For ads: required VAST elements, media files, tracking events, wrappers, macros.
  For subtitles: reading speed, line length and count, overlaps, flicker gaps, numbering, tags.
- **Panels**: an overview with decoded codecs (`avc1.640028` → H.264 High, Level 4.0) and DRM
  systems, a bitrate ladder, renditions, a segment-duration chart with ad breaks and
  discontinuities, an ad-break timeline, VAST tracking beacons on a timeline, and SCTE-35 cues
  decoded field by field.
- **Links**: URIs, BaseURLs, expanded `$Number$`/`$Time$` segment templates, keys, ad tags and
  sidecars are underlined. ⌘-click (or ⌘↩) opens a playlist or manifest in a new tab (fetched from
  the web when it's remote, relative to where the document came from), inspects a segment, plays
  an ad's media file, or copies a tracking beacon (BraceBox never fires one).
- **Segment inspector**: ⌘-click a segment in a playlist or manifest (or ⌥⌘↩ on its line) and
  BraceBox fetches it, with its byte range and init segment, and explains it. For fMP4/CMAF: the box
  tree, tracks with codec strings read from `avcC`/`hvcC`/`av1C`/`esds`, per-track decode times
  and durations, whether video starts on a keyframe, encryption (`tenc` scheme and default KID,
  `pssh` per DRM system) and `emsg` events (SCTE-35 and ID3 decoded). For MPEG-TS: PAT/PMT, each
  PID's codec, first PTS and duration, keyframe at the start, continuity errors, and SCTE-35 and ID3
  timed metadata. For packed audio: ID3 timestamps and ADTS frames. Then it checks the segment
  against the document: actual duration vs. EXTINF, codec vs. CODECS, key ID vs. `default_KID`,
  keyframe vs. `EXT-X-INDEPENDENT-SEGMENTS`. A whole MP4 is read up to its first 4 MB, which also
  tells you whether it's fast-start. Subtitle and caption segments show their cues: WebVTT
  (`wvtt`) and TTML (`stpp`) samples in fMP4, WebVTT segments with their `X-TIMESTAMP-MAP`, TTML
  documents, and CEA-608 captions decoded from the SEI of H.264 and HEVC video in fMP4 or TS
  (CC1–CC4, pop-on, roll-up and paint-on, with each caption's row). Captions the MPD doesn't
  declare are flagged.
- **Subtitles & captions**: a card lists every subtitle and caption track a master playlist or MPD
  offers. That covers WebVTT and TTML renditions, sidecar files, text in fMP4, and CEA-608/708 in
  the video (`CLOSED-CAPTIONS`, `INSTREAM-ID`, and DASH's `cea-608` Accessibility descriptor), with
  language, roles, SDH and forced flags, and which variants use them. It flags `CLOSED-CAPTIONS=NONE`
  on only some variants, variants without the subtitle group, groups with different languages,
  forced subtitles without `AUTOSELECT`, names that read as SDH without the characteristics that
  make players show them as SDH, text AdaptationSets without a Role, and tracks missing from some
  Periods.
- **Rendition alignment**: on an HLS master playlist or a DASH MPD, Check Rendition Alignment (the
  inspector's button, or ⌃⌥⌘A) lays every rendition on one timeline. HLS: it fetches every variant
  and rendition; for VOD it checks segment boundaries against the reference variant, discontinuities
  that are missing or elsewhere, and total durations; for live, program date times of the same
  media sequence number, the live edge each rendition is at, and media and discontinuity sequence
  numbers. DASH: every Representation's segments come from the MPD (SegmentTemplate with a
  SegmentTimeline or a duration, SegmentList, or the sidx of a SegmentBase file, fetched), across
  all Periods. Boundaries are compared within each AdaptationSet (an error when it claims
  `segmentAlignment="true"`), each Representation is checked to cover its Period
  (`presentationTimeOffset` included), and in a live MPD the live edges are compared. Audio segments
  sized to whole AAC frames aren't flagged.
- **Preview**: ⌥⌘P plays the playlist as it is in the editor, edits included, with playback
  statistics; ▶ in the ladder plays one variant. DASH plays inline too, in BraceBox's own Media
  Source Extensions player. It plays the MPD as edited (SegmentTemplate, SegmentTimeline,
  SegmentList, SegmentBase, several Periods, live), picks a Representation by throughput or as you
  choose, lets you switch audio language, and shows the buffer, network rate and switches. Segments
  are fetched by BraceBox itself, so local files and servers without CORS headers work. It plays
  clear fMP4/CMAF, not encrypted streams. For a remote MPD there's also a button for the DASH-IF
  reference player. Both players show subtitles and captions, chosen from a menu. AVPlayer renders
  HLS WebVTT and CEA-608 itself. The DASH player gets cues from BraceBox, which decodes WebVTT and
  TTML in fMP4, text segments, sidecar files and the CEA-608 in the video. A local playlist is
  served to AVPlayer from 127.0.0.1 (it plays HLS only over HTTP), with the folder's segments and
  the playlist as edited. Subtitles play on a caption stage with the cue timeline, placed as the cue
  settings say, over a video beside the file with the same name, or one you pick or drop. The
  cursor follows playback; moving the cursor shows that cue.
- **Thumbnails & trick play**: the pictures players scrub with, decoded with VideoToolbox. The
  sources, in order: the I-frame playlist's byte ranges, the image playlist or DASH
  `thumbnail_tile` sprite, or else the first keyframe of each segment. You get a grid with a large
  preview of the thumbnail under the pointer or playing. Click one to seek the preview. It flags
  I-frames that aren't keyframes, frames that don't match the declared resolution, I-frame playlists
  heavier than their BANDWIDTH, and masters with no I-frame playlist. While a preview plays,
  rewind and fast-forward run at −8× to 16×: AVPlayer uses the I-frames, the DASH player its
  playback rate or stepping back. Local thumbnails load on their own; remote ones on request.
- **Under the cursor**, the status bar explains the tag, attribute, codec, DRM system ID, ISO
  duration, timestamp, SCTE-35 cue or ad macro you're on.
- **From the web**: Stream › Open URL… (⇧⌘O) fetches a document with its HTTP response (status,
  timing, cache and CDN headers, CORS). ⌘R reloads it; Follow Live (⌃⌘R) refetches a live playlist
  or dynamic MPD on its own schedule and flashes the new lines.
- **Tools** (Stream menu): Decode Selection (⇧⌘D: SCTE-35, PSSH, JWT, base64, hex, %-encoding),
  base64 and URL encode/decode, Shift Timings (⌃⌘T, for the selected cues or all), Change Frame
  Rate, Renumber Cues, convert subtitles to WebVTT, SRT or SBV, make playlist URIs absolute, insert
  an ad break (CUE-OUT or DATERANGE, with a matching SCTE-35 splice_insert), fill ad macros with test
  values, follow a VAST wrapper, and New from Template for each of these formats.

Numbers keep their exact text (no float rounding of `12345678901234567890`), and strings keep their
escapes.

## Speed

A 142 MB file, with 5.4 million values and 6.6 million lines, on an M-series Mac:

| | |
|---|---|
| read + parse | ~0.3 s (Foundation's `JSONSerialization` alone takes ~0.8 s) |
| open in the editor, to first paint, including app launch | ~1.6–2 s |
| fold the root of that file (everything but two lines) | ~1 s |
| an 87 MB minified file: open pretty-printed and Collapse All (1.2 million folds), including launch | ~2.8 s |
| save, pretty or minified | 0.1–0.3 s |
| structural diff of two 1 MB files | ~10 ms |

The parser reads bytes into a flat node table, with no per-value objects; it validates, pretty-prints
minified files and drives the diff. The editor is TextKit 1 with non-contiguous layout, so only what's on
screen is laid out. Folds find their regions in one pass over the text (in the background for big files).
Folded text stays in the text storage, but TextKit never works through it: a custom glyph generator
gives it null glyphs in bulk (no font lookups), a custom typesetter gives all of it a single empty line
fragment, the closing line moves up beside its header, and drawing skips it. So a fold costs the same
whatever its size.
- **Unsaved changes, at a glance**: bars in the gutter mark lines added (teal) or changed (amber)
  since the last save; deleted lines are counted in the status bar (a folded line with changes
  inside gets a dot). The toolbar says **Edited · 3 changes**; click it to save, jump to the next
  or previous change (⌃⌥⌘↓ / ⌃⌥⌘↑) or revert. On save it turns into a teal **✓ Saved** and the bars
  fade away. Undo back to the saved text and the document is clean again. Open files with unsaved
  changes get an amber dot in the sidebar.
- **What changed since the save**: the status bar counts lines added and removed (**+12 −3**, green
  and red). Click it (or **View › Show Unsaved Changes**, ⌥⌘U) for the saved file and the text now
  side by side: changed lines paired up with the changed part picked out, unchanged stretches
  folded away (click to show), ⌥⌘↓ / ⌥⌘↑ from change to change. It follows along as you type.
- **Show Special Characters** (View menu, ⌥⌘I): faint marks for spaces (·), tabs (→) and line ends
  (¬, or ↵ for Windows line ends), and accent-coloured ones for what you'd never spot: non-breaking
  and odd-width spaces, zero-width characters, direction marks, byte-order marks, soft hyphens and
  control characters. Put the cursor on one and the status bar names it (`U+200B ZERO WIDTH SPACE`).

## Install

Website, with a playable demo: **[bracebox.oknice.dev](https://bracebox.oknice.dev)**.

Download **BraceBox.dmg** from the [latest release](https://github.com/oknicedev/bracebox/releases/latest)
and drag BraceBox to Applications. Or, in Terminal (it checks the download and skips the macOS
security dialog for this unnotarized build; [read the script](site/install.sh) first):

```bash
curl -fsSL https://bracebox.oknice.dev/install.sh | bash
```

## Updates and About

BraceBox checks GitHub Releases for a new version at launch and twice a day. When there is one,
**BraceBox › Install BraceBox x.y & Restart…** (or **Settings › About**, whose icon gets a red dot)
downloads the zipped app, checks its SHA-256, that it is BraceBox at the expected version and that
it's signed by the same signer as the running copy, then swaps it in as BraceBox quits and reopens.
Documents with unsaved changes ask first; cancel, and the update goes in at the next quit instead.
Apart from that check, BraceBox goes on the network only when you ask it to: Stream › Open URL…,
opening or playing a remote link, Reload, Follow Live and, in a markdown preview, Load Remote Images.

**Settings › About** (also **BraceBox › About BraceBox**) shows the version (with a button that copies
it for bug reports), the update status and links to the website, source code, issues and the
MIT license.

## Releasing

```bash
scripts/publish.sh 1.1               # bump, build, commit "Release v1.1", push, create the GitHub release
scripts/publish.sh 1.1 notes/1.1.md  # with your own release notes
```

`scripts/release.sh` (which publish runs) builds a universal app, `dist/BraceBox.app.zip` + `.sha256`
for the in-app update, and `dist/BraceBox-<version>.dmg` + `dist/BraceBox.dmg` for new installs. Builds
are ad-hoc signed unless `scripts/signing.local` names a certificate you own (see the `.example`); keep
the same signer from release to release, because the updater refuses an update signed by someone else.
Set `NOTARY_PROFILE` to notarize. The always-latest download is
`https://github.com/oknicedev/bracebox/releases/latest/download/BraceBox.dmg`.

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
.build/release/BraceBox --inspect master.m3u8 vast.xml # the Stream Inspector's report in the terminal
.build/release/BraceBox --lint *.m3u8 *.mpd *.vtt    # problems only; exits 1 on errors
.build/release/BraceBox --scte35 /DAvAAAA…          # decode a SCTE-35 cue (base64 or hex)
.build/release/BraceBox --decode <text>             # what Stream › Decode Selection shows
.build/release/BraceBox --segment <file|url>        # the segment inspector [--init i] [--expect s] [--dump]
.build/release/BraceBox --segment list.m3u8 --line n  # …on the segment at that line, in context
.build/release/BraceBox --align master.m3u8|mpd|url # the rendition alignment check, HLS or DASH (exit 1 on errors)
.build/release/BraceBox --dashplay a.mpd [--seconds n] [--seek t] [--level n] [--text name] [--rate r]  # the inline DASH player, offscreen
.build/release/BraceBox --hlsplay a.m3u8 [--seconds n] [--seek t] [--text name] [--rate r]  # the HLS preview (AVPlayer), offscreen
.build/release/BraceBox --thumbs a.m3u8|mpd [--out dir]  # the thumbnails: their source, and each decoded (PNGs into dir)
.build/release/BraceBox --templates dir/            # writes the New from Template documents
.build/release/BraceBox --snapshot a.json out.png [--inspector|--noinspector] [--line n] [--tool segment|align] [--iscroll dy] [--width w] [--height h] [--dark] [--fold] [--search q] [--regex] [--replace r] [--foldline n] [--scroll dy] [--special] [--edititem n] [--check n,… [--after s]] [--markdown] [--cell row,col[,row,col]] [--editcell row,col] [--changes [--savediff]] [--diff b.json] [--theme id] [--font family] [--size n] [--settings [themes|about] [--custom]]
```

© 2026 OK, nice! · Low drama, high five.
