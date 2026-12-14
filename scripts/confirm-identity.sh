#!/usr/bin/env bash
# Shows who a signing certificate belongs to and asks before it's used.
#   scripts/confirm-identity.sh "<SIGN_IDENTITY>"
set -euo pipefail
IDENTITY="$1"
PEM="$(security find-certificate -c "$IDENTITY" -p 2>/dev/null || true)"
[[ -n "$PEM" ]] || { echo "✗ No certificate matching \"$IDENTITY\" in your keychain" >&2; exit 1; }
FIELDS="$(printf '%s\n' "$PEM" | openssl x509 -noout -subject -nameopt multiline 2>/dev/null)"
field() { printf '%s\n' "$FIELDS" | awk -F'= ' -v k="$1" '$0 ~ k {print $2; exit}'; }
echo "About to sign with:"
echo "  certificate:  $(field commonName)"
echo "  organisation: $(field organizationName | grep . || echo '(none)')"
echo "  team:         $(field organizationalUnitName | grep . || echo '(none, self-signed)')"
echo "Everyone who downloads the app can read these from its signature."
read -r -p "Sign with this certificate? [y/N] " answer
[[ "$answer" =~ ^[Yy] ]] || { echo "✗ Not signing. Unset SIGN_IDENTITY for an ad-hoc build." >&2; exit 1; }
