#!/usr/bin/env bash
# Checks how a packaged app is signed.
#
# When mac-fixed-sign.sh prepared the fixed certificate, the bundle and every
# executable and library inside it must be signed with that certificate;
# anything else fails the build, so a release never silently falls back to an
# ad-hoc signature. Without the certificate the script only reports.
#
# Usage: mac-verify-signature.sh <App.app>
set -euo pipefail

app="${1:?Expected an app bundle}"
expected="$(printf '%s' "${CROSSDESK_5K_SIGN_HASH:-}" | tr '[:upper:]' '[:lower:]')"

requirement() {
  /usr/bin/codesign --display -r- "$1" 2>&1 | sed -n 's/^designated => //p'
}

echo "Signature of $app"
/usr/bin/codesign --display --verbose=4 "$app" 2>&1 |
  grep -E '^(Identifier|Format|CodeDirectory|Signature|Authority|TeamIdentifier)' || true
echo "Designated requirement: $(requirement "$app")"

if [[ -z "$expected" ]]; then
  echo "::notice::Ad-hoc signed build: no fixed signing certificate is configured."
  exit 0
fi

status=0
check() {
  local target="$1" found
  found="$(requirement "$target" | tr '[:upper:]' '[:lower:]')"
  if [[ "$found" != *"h\"$expected\""* ]]; then
    echo "::error::Not signed with the fixed certificate: $target"
    echo "  requirement: ${found:-<none>}" >&2
    status=1
  fi
}

check "$app"
count=1
for dir in "$app/Contents/MacOS" "$app/Contents/Frameworks"; do
  [[ -d "$dir" ]] || continue
  while IFS= read -r -d '' file; do
    check "$file"
    count=$((count + 1))
  done < <(find "$dir" -type f \( -perm -100 -o -name '*.dylib' \) -print0)
done

if (( status != 0 )); then
  exit 1
fi
echo "All $count signed items carry the fixed certificate ${CROSSDESK_5K_SIGN_NAME:-} ($expected)."
