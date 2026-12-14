#!/usr/bin/env bash
# Publishes a new version to GitHub Releases in one go.
#
#   scripts/publish.sh <version> [notes.md]
#   scripts/publish.sh 1.1                 # "What's new" summarised from the app's commits
#   scripts/publish.sh 1.1 notes/1.1.md    # your own release notes
#
# Steps: checks → bump version in Support/Info.plist → build the DMG
# (scripts/release.sh) → commit + push "Release vX" → create the GitHub release
# with BraceBox-X.dmg, BraceBox.dmg and the in-app update (BraceBox.app.zip
# + .sha256) attached. Running copies of BraceBox find the zip and update themselves.
#
# Download link that always serves the newest version:
#   https://github.com/oknicedev/bracebox/releases/latest/download/BraceBox.dmg
#
# Set NOTARY_PROFILE to notarize (see scripts/release.sh).
set -euo pipefail
cd "$(dirname "$0")/.."

die() { echo "✗ $*" >&2; exit 1; }

VERSION="${1:-}"
NOTES_FILE="${2:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "usage: scripts/publish.sh <version like 1.1> [notes.md]"
TAG="v$VERSION"
PLIST="Support/Info.plist"
[[ -z "$NOTES_FILE" || -f "$NOTES_FILE" ]] || die "notes file not found: $NOTES_FILE"

# --- Preflight -----------------------------------------------------------------
command -v gh >/dev/null || die "GitHub CLI missing: brew install gh"
gh auth status >/dev/null 2>&1 || die "not signed in to GitHub: gh auth login"
git config user.email >/dev/null || die "git has no identity. For this repo, e.g.:
  git config user.name \"Your Name\"
  git config user.email \"<id>+<login>@users.noreply.github.com\""
[[ "$(git branch --show-current)" == "main" ]] || die "switch to main first"
[[ -z "$(git status --porcelain)" ]] || die "commit or stash your changes first"
git fetch -q origin main
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || die "main isn't in sync with origin/main (pull or push first)"
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null && die "tag $TAG already exists"
gh release view "$TAG" >/dev/null 2>&1 && die "release $TAG already exists on GitHub"

# --- Release notes ---------------------------------------------------------------
# Without a notes file, summarise the app changes since the last release: one bullet per
# commit that touched the app's code (website, script and docs commits are left out).
PREV_TAG="$(git describe --tags --abbrev=0 2>/dev/null || true)"
if [[ -z "$NOTES_FILE" ]]; then
  mkdir -p build
  NOTES_FILE="build/release-notes-$VERSION.md"
  CHANGES="$(git log --reverse --format='- %s' ${PREV_TAG:+"$PREV_TAG"..}HEAD -- Sources Support ':!Support/Info.plist')"
  {
    echo "## What's new"
    echo
    echo "${CHANGES:-- Maintenance and build improvements.}"
    if [[ -n "$PREV_TAG" ]]; then
      echo
      echo "**Full Changelog**: https://github.com/oknicedev/bracebox/compare/$PREV_TAG...$TAG"
    fi
  } > "$NOTES_FILE"
fi

CURRENT="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$PLIST")"
BUILD="$(( $(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$PLIST") + 1 ))"
REPO="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"

echo "About to publish BraceBox $VERSION (build $BUILD) to $REPO"
echo "  current version: $CURRENT"
echo "  notes ($NOTES_FILE):"
sed 's/^/    │ /' "$NOTES_FILE"
[[ -z "${SIGN_IDENTITY:-}" && -f scripts/signing.local ]] && source scripts/signing.local
echo "  signing: ${SIGN_IDENTITY:-ad-hoc (no certificate)}"
read -r -p "Continue? [y/N] " answer
[[ "$answer" =~ ^[Yy] ]] || die "cancelled"

# --- Bump and build (undo the bump if the build fails) ------------------------
/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $VERSION" -c "Set CFBundleVersion $BUILD" "$PLIST"
trap 'git checkout -- "$PLIST"' ERR
scripts/release.sh
trap - ERR

DMG="dist/BraceBox-$VERSION.dmg"
[[ -f "$DMG" && -f dist/BraceBox.dmg && -f dist/BraceBox.app.zip && -f dist/BraceBox.app.zip.sha256 ]] \
  || die "release build didn't produce the DMGs and the in-app update zip"
SHA="$(shasum -a 256 "$DMG" | cut -d' ' -f1)"

# --- Commit, push, release ----------------------------------------------------
git commit -q -m "Release $TAG" -- "$PLIST"
git push -q origin main

NOTES_ARGS=(--notes-file "$NOTES_FILE")

gh release create "$TAG" "$DMG" dist/BraceBox.dmg dist/BraceBox.app.zip dist/BraceBox.app.zip.sha256 \
  --target main \
  --title "BraceBox $VERSION" \
  "${NOTES_ARGS[@]}"

# Append install help and the checksum to whatever notes were used.
BODY="$(gh release view "$TAG" --json body --jq .body)"
gh release edit "$TAG" --notes "$BODY

---
**Already using BraceBox?** It finds this update by itself: choose **BraceBox › Install BraceBox $VERSION & Restart…** (or **Settings › About → Install & Restart**).

**New install, quickest:** paste this into Terminal. It verifies the download and avoids the macOS security dialog ([read the script](https://bracebox.oknice.dev/install.sh)):

\`\`\`bash
curl -fsSL https://bracebox.oknice.dev/install.sh | bash
\`\`\`

**New install, with the DMG:** download **BraceBox.dmg** and drag BraceBox to Applications. This build isn't notarized, so macOS first says **\"BraceBox.app\" Not Opened**: click **Done**, then **System Settings → Privacy & Security → Open Anyway**, confirm, and click **Open**. Only needed once.

SHA-256 (\`BraceBox-$VERSION.dmg\`): \`$SHA\`" >/dev/null

echo
echo "✓ Published $TAG"
echo "  Release:      https://github.com/$REPO/releases/tag/$TAG"
echo "  Always-latest download: https://github.com/$REPO/releases/latest/download/BraceBox.dmg"
