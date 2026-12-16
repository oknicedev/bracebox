# BraceBox landing page

One self-contained page (`index.html`, no outside requests) with a playable mini BraceBox in it.

| File | What it is |
|---|---|
| `index.html` | The page. Hand-written HTML, CSS and JS; the oknice.dev footer fonts are inlined subsets. |
| `og.jpg` | Social preview (1200×630), drawn by `swift scripts/assets/draw.swift og <out.png>`, then saved as JPEG (`sips -s format jpeg`). |
| `install.sh` | The Terminal installer, served at `https://bracebox.oknice.dev/install.sh`. This is its only copy. |
| `build.mjs` | Sanity-checks the page (installer and download URLs, footer mark, no outside requests) and prints its size. |

Preview: `python3 -m http.server 4177 --directory site`, then open http://localhost:4177.

Deploy: pushing to `main` deploys through Cloudflare Workers Builds (config in `wrangler.jsonc`,
build command `node site/build.mjs`). `site/.assetsignore` keeps everything except `index.html`,
`og.jpg` and `install.sh` off the site. Check afterwards:
`curl -fsSL https://bracebox.oknice.dev/install.sh | head -3`.

## The demo

It's a small editor written for the page, not the app: nothing in it leaves the browser.

- **Editor**: a virtualised view (only the lines on screen are drawn), with typing, undo (⌘Z), Return
  auto-indent, folding (chevrons, ⌥-click, ⌥⌘[ ], ⌥⌘← / ⌥⌘→), Go to Line (⌘L), gutter change bars and the
  *Edited · n changes* pill against the last ⌘S, and the app's built-in theme colours (from `Theme.swift`).
- **JSON**: a one-pass validator that reports the line, column and reason, finds fold regions, and
  pretty-prints minified JSON with numbers copied exactly (hover `12345678901234567890`).
- **Find & Replace** (⌘F, ⇧⌘F): match case, whole words, regex with `$1`, Preserve Case, a preview of the
  current replacement.
- **Special characters** (⌥⌘I): the YAML sample hides five (BOM, zero-width space, no-break space, soft
  hyphen, narrow no-break space); the status bar names the one at the cursor.
- **huge.json**: written on the spot (1,000,000 lines; about 250,000 on phones), then validated by the same
  scanner. The timings it shows are the browser's, measured while it works.
- **Diff**: the same two files by structure (key order ignored, arrays aligned) and line by line, as git would.
- **Streaming** (`master.m3u8`): a slice of the Stream Inspector for HLS (⌘I toggles it). It's checked on
  every keystroke, with problems in the gutter and underlined, a bitrate ladder with decoded codec strings,
  renditions and I-frame playlists. The status bar explains the tag, attribute or codec under the cursor.
  ⌘-click a URI (or ⌘↩, or ↗ in the inspector) to open a variant: every video variant gets the same sample
  media playlist with one over-long segment, an ad break and a real SCTE-35 `splice_insert` (CRC included),
  shown as a segment chart, the break planned vs. actual and the cue field by field. The checks and texts
  follow the app's README; keep them in step when the app's streaming checks change.
- Drop a file on the window, or paste into a new tab (+), to open your own. Files over ~6 MB or 120,000 lines
  open read-only.
- "Things to try" lists twelve things to do; doing all of them earns the black belt and a Share button.

The **Documents** section has four small ones of its own: a todo list that shows the markdown it would save,
a CSV that switches between table and text, and markdown and SVG you can edit beside their preview. The SVG is
shown as an image, so nothing in it runs or loads; the markdown reader covers only the basics, footnotes and simple
LaTeX math (as MathML) included; the app knows far more commands.

Speed figures on the page come from the README's *Speed* table. Keep them in step if that changes.
