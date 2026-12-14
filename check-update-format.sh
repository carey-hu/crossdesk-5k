#!/usr/bin/env bash
# Checks that make-update-manifest.mjs still writes what upstream's own
# generator, .github/scripts/update_version_manifest.py, writes for the same
# installers.
#
#   check-update-format.sh <upstream checkout> <this repository>
#
# Upstream keeps that generator in step with the app's update check. When
# upstream changes the format (field names, the signed payload, file names),
# a new release of the app may no longer accept this repository's manifests:
# machines would update to it once and then never again. This check fails as
# soon as the change reaches upstream's development branch.
#
# Both generators sign with the same throwaway key. Ed25519 signatures are
# deterministic, so equal payloads give equal signatures. Needs node, python3
# and openssl 3.
set -euo pipefail

if (( $# != 2 )); then
  echo "usage: $0 <upstream checkout> <this repository>" >&2
  exit 2
fi
upstream="$1" ours="$2"
generator="$upstream/.github/scripts/update_version_manifest.py"
if [[ ! -f "$generator" ]]; then
  echo "::error::Upstream no longer has .github/scripts/update_version_manifest.py. Find out how upstream writes version.json now and compare it with make-update-manifest.mjs."
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
openssl genpkey -algorithm ed25519 -out "$work/key.pem" 2>/dev/null
public=$(openssl pkey -in "$work/key.pem" -pubout -outform DER | tail -c 32 | od -An -v -tx1 | tr -d ' \n')
CROSSDESK_UPDATE_PRIVATE_KEY="$(cat "$work/key.pem")"
export CROSSDESK_UPDATE_PRIVATE_KEY CROSSDESK_UPDATE_PUBLIC_KEY="$public"
host=update.example.com

status=0
# Upstream's spellings, and this repository's republished ones.
for version in 1.2.3-20260101 1.2.3-4-20260102 1.2.3.1-20260103 1.2.3.1-4-20260104; do
  site="$work/$version"
  mkdir -p "$site/artifacts"
  printf 'windows %s\n' "$version" > "$site/artifacts/crossdesk-win-x64-v$version.exe"
  printf 'macos %s\n' "$version" > "$site/artifacts/crossdesk-macos-arm64-v$version.pkg"
  cp "$site/artifacts/"* "$site/"
  printf 'notes\n' > "$site/notes.md"
  node "$ours/make-update-manifest.mjs" --tag "v$version" --host "$host" --site "$site" \
    --name "CrossDesk v$version" --notes "$site/notes.md" > /dev/null
  python3 - "$generator" "$site" "$host" "v$version" <<'PY' || status=1
import importlib.util
import json
import sys

generator, site, host, tag = sys.argv[1:]
spec = importlib.util.spec_from_file_location("upstream_manifest", generator)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
problems = []
try:
    module.DOWNLOAD_BASE = f"https://{host}/"
    theirs = module.artifact_downloads(f"{site}/artifacts")
    metadata = module.version_info(tag)
except Exception as error:  # upstream renamed or changed its functions
    print(f"::error::Cannot run upstream's update_version_manifest.py the way this check expects: {error!r}")
    sys.exit(1)
with open(f"{site}/version.json", encoding="utf-8") as file:
    ours = json.load(file)
known = {"latest_version", "version", "releaseDate", "patch"}
for key in sorted(known | set(metadata)):
    if key not in known:
        problems.append(f"upstream's release metadata has a new field {key!r}")
    elif ours.get(key) != metadata.get(key):
        problems.append(f"{key}: ours {ours.get(key)!r}, upstream's {metadata.get(key)!r}")
for platform in ("windows-x64", "macos-arm64"):
    if platform not in theirs:
        problems.append(f"upstream no longer publishes {platform}")
        continue
    mine, upstream = ours["downloads"].get(platform), theirs[platform]
    if mine != upstream:
        problems.append(f"{platform}:\n    ours:       {json.dumps(mine, sort_keys=True)}"
                        f"\n    upstream's: {json.dumps(upstream, sort_keys=True)}")
if problems:
    print(f"::error::The update manifest for {tag} is not what upstream writes. "
          "Update make-update-manifest.mjs before the next release.")
    for problem in problems:
        print("  " + problem)
    sys.exit(1)
print(f"ok: {tag} is written the same way as upstream's")
PY
done
exit "$status"
