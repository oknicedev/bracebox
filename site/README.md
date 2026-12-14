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
- Drop a file on the window, or paste into a new tab (+), to open your own. Files over ~6 MB or 120,000 lines
  open read-only.
- "Things to try" lists ten things to do; doing all of them earns the black belt and a Share button.

Speed figures on the page come from the README's *Speed* table. Keep them in step if that changes.
