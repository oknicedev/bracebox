// Prepares site/ for deployment. index.html is hand-written and needs no build, and
// site/install.sh is the installer's one source of truth (the DMG read-me and the release
// notes link to https://bracebox.oknice.dev/install.sh), so this only sanity-checks the page.
//   node site/build.mjs
import { readFileSync, existsSync } from "node:fs";
import { gzipSync } from "node:zlib";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
for (const f of ["index.html", "og.jpg", "install.sh"]) if (!existsSync(join(here, f))) throw new Error(`site/${f} is missing`);
const html = readFileSync(join(here, "index.html"), "utf8");
for (const needle of ["https://bracebox.oknice.dev/install.sh", "https://bracebox.oknice.dev/og.jpg", "releases/latest/download/BraceBox.dmg", "oknice<span>.</span>dev", "Urbanist OKN", "Atkinson OKN"]) {
  if (!html.includes(needle)) throw new Error(`index.html is missing ${needle}`);
}
if (/<(script|img|iframe)[^>]+src="https?:|<link[^>]+rel="(stylesheet|preload|icon)"[^>]+href="https?:|url\(["']?https?:|fetch\(/.test(html)) throw new Error("index.html loads something from another site");
const kb = n => (n / 1024).toFixed(1);
console.log(`site ready: index.html (${kb(Buffer.byteLength(html))} KB, ${kb(gzipSync(html).length)} KB gzipped), og.jpg, install.sh`);
