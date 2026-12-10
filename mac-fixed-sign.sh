#!/usr/bin/env bash
# Gives every macOS build the same signing identity.
#
# Upstream packages an ad-hoc signed app when it has no Developer ID. macOS
# ties Screen Recording and Accessibility permission to the signature, and an
# ad-hoc signature is different in every build, so each update loses both
# permissions. Signing every build with one self-signed certificate keeps the
# app's designated requirement constant, and the permissions with it.
#
# The certificate is not issued by Apple: Gatekeeper still asks before the
# first launch, exactly as it does for an ad-hoc build.
#
# Usage (on a macOS runner):
#   MACOS_SIGN_P12_BASE64=... MACOS_SIGN_P12_PASSWORD=... mac-fixed-sign.sh
#   mac-fixed-sign.sh --cleanup
#
# Without the two variables the script does nothing and the build stays
# ad-hoc. Otherwise it exports, through $GITHUB_ENV:
#   CROSSDESK_5K_SIGN_HASH  SHA-1 of the certificate
#   CROSSDESK_5K_SIGN_NAME  its common name
#   CROSSDESK_5K_SIGN_BIN   a directory holding a `codesign` stand-in; put it
#                           first in PATH while upstream's packaging runs
set -euo pipefail

work="${RUNNER_TEMP:?RUNNER_TEMP is not set}/crossdesk-5k-sign"
keychain="$work/sign.keychain-db"

if [[ "${1:-}" == "--cleanup" ]]; then
  if [[ -f "$keychain" ]]; then
    security delete-keychain "$keychain" || true
  fi
  rm -rf "$work"
  exit 0
fi

if [[ -z "${MACOS_SIGN_P12_BASE64:-}" || -z "${MACOS_SIGN_P12_PASSWORD:-}" ]]; then
  echo "::notice::No signing certificate is configured; the app keeps its ad-hoc signature."
  exit 0
fi

rm -rf "$work"
mkdir -p "$work/bin"
chmod 700 "$work"

# A throwaway keychain that only exists for this job. The private key is
# imported as non-extractable and usable by codesign without a prompt.
keychain_password="$(uuidgen)-$(uuidgen)"
printf '%s' "$MACOS_SIGN_P12_BASE64" | base64 --decode > "$work/sign.p12"
security create-keychain -p "$keychain_password" "$keychain"
security set-keychain-settings -lut 21600 "$keychain"
security unlock-keychain -p "$keychain_password" "$keychain"
security import "$work/sign.p12" -k "$keychain" -f pkcs12 \
  -P "$MACOS_SIGN_P12_PASSWORD" -x -T /usr/bin/codesign > /dev/null
rm -f "$work/sign.p12"
security set-key-partition-list -S apple-tool:,apple:,codesign: -s \
  -k "$keychain_password" "$keychain" > /dev/null

existing=()
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"
  line="${line#\"}"
  line="${line%\"}"
  if [[ -n "$line" ]]; then existing+=("$line"); fi
done < <(security list-keychains -d user)
security list-keychains -d user -s "$keychain" ${existing[@]+"${existing[@]}"}

identity_line="$(security find-identity -p codesigning "$keychain" | awk '$1 ~ /^[0-9]+\)$/ { print; exit }')"
identity_hash="$(awk '{ print $2 }' <<<"$identity_line")"
identity_name="$(sed -n 's/^[^"]*"\([^"]*\)".*$/\1/p' <<<"$identity_line")"
if [[ ! "$identity_hash" =~ ^[0-9A-Fa-f]{40}$ || -z "$identity_name" ]]; then
  echo "::error::The signing certificate did not yield a code-signing identity."
  security find-identity -p codesigning "$keychain" || true
  exit 1
fi

# Prove the identity can sign and that the result verifies, before the long
# packaging step depends on it.
probe="$work/probe"
echo 'int main(void) { return 0; }' | xcrun clang -x c - -o "$probe"
try_sign() {
  /usr/bin/codesign --force --timestamp=none --sign "$identity_hash" \
    --keychain "$keychain" "$probe" &&
    /usr/bin/codesign --verify --strict "$probe"
}
if ! try_sign 2> "$work/sign.log"; then
  cat "$work/sign.log" >&2
  echo "Signing needs the certificate to be trusted on this machine; adding trust for code signing."
  security find-certificate -c "$identity_name" -p "$keychain" > "$work/cert.pem"
  sudo security authorizationdb write com.apple.trust-settings.admin allow > /dev/null 2>&1 || true
  sudo security add-trusted-cert -d -r trustRoot -p codeSign \
    -k /Library/Keychains/System.keychain "$work/cert.pem"
  if ! try_sign; then
    echo "::error::The fixed signing certificate cannot sign on this runner."
    exit 1
  fi
fi

# Upstream's scripts call `codesign --sign -` for an ad-hoc signature. This
# stand-in signs those requests with the fixed certificate instead and passes
# every other invocation (verify, display) through untouched.
cat > "$work/bin/codesign" <<SHIM
#!/bin/bash
identity="$identity_hash"
keychain="$keychain"
args=()
while (( \$# )); do
  case "\$1" in
    --sign|-s)
      if [[ "\${2-}" == "-" ]]; then
        args+=(--sign "\$identity" --keychain "\$keychain" --timestamp=none)
        shift 2
        continue
      fi
      ;;
    --sign=-)
      args+=(--sign "\$identity" --keychain "\$keychain" --timestamp=none)
      shift
      continue
      ;;
  esac
  args+=("\$1")
  shift
done
exec /usr/bin/codesign "\${args[@]}"
SHIM
chmod 755 "$work/bin/codesign"

{
  echo "CROSSDESK_5K_SIGN_HASH=$identity_hash"
  echo "CROSSDESK_5K_SIGN_NAME=$identity_name"
  echo "CROSSDESK_5K_SIGN_BIN=$work/bin"
} >> "${GITHUB_ENV:?GITHUB_ENV is not set}"

echo "Fixed signing identity ready: $identity_name ($identity_hash)"
/usr/bin/codesign --display -r- "$probe" 2>&1 | sed -n 's/^designated => /Probe requirement: /p'
