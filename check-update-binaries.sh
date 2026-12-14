#!/usr/bin/env bash
# Checks that built CrossDesk binaries use this repository's update channel.
#
#   check-update-binaries.sh <directory> <update host> <public key>
#
# <directory> is searched for the app (crossdesk, CrossDesk or crossdesk.exe)
# and the updater (crossdesk_updater or crossdesk_updater.exe). Both verify
# update signatures, and both must
#   - contain the public key: upstream reads it from CROSSDESK_UPDATE_PUBLIC_KEY
#     at build time and compiles in an empty key otherwise, which rejects
#     every update;
#   - contain the update host: patch-app.ps1 puts it there;
#   - not contain upstream's update hosts, wherever upstream may have added
#     them, since those would serve upstream's builds.
# A failure here means the installers would install, but could not update.
set -euo pipefail

if (( $# != 3 )); then
  echo "usage: $0 <directory> <update host> <public key>" >&2
  exit 2
fi
dir="$1" host="$2" key="$3"
if [[ ! "$key" =~ ^[0-9a-f]{64}$ ]]; then
  echo "::error::The public key must be 64 lowercase hex characters." >&2
  exit 2
fi

# Written for the bash 3.2 that macOS ships as well: no mapfile, and no
# expansion of an empty array under set -u.
find_binaries() {
  find "$dir" -type f \( "$@" \) -not -path '*/amf-sdk/*' -not -name '*.pdb' -print
}
apps=()
updaters=()
while IFS= read -r file; do apps+=("$file"); done \
  < <(find_binaries -name crossdesk -o -name CrossDesk -o -name crossdesk.exe)
while IFS= read -r file; do updaters+=("$file"); done \
  < <(find_binaries -name crossdesk_updater -o -name crossdesk_updater.exe)

problems=0
problem() { echo "::error::$1"; problems=$((problems + 1)); }
(( ${#apps[@]} > 0 )) || problem "No CrossDesk app binary found under $dir."
(( ${#updaters[@]} > 0 )) || problem "No CrossDesk updater binary found under $dir."

contains() { LC_ALL=C grep -a -q -F -- "$2" "$1"; }
for binary in ${apps[@]+"${apps[@]}"} ${updaters[@]+"${updaters[@]}"}; do
  ok=true
  if ! contains "$binary" "$key"; then
    problem "$binary does not contain the update public key. Upstream may read it from another setting now; see CROSSDESK_UPDATE_PUBLIC_KEY in apps/desktop/xmake."
    ok=false
  fi
  if ! contains "$binary" "$host"; then
    problem "$binary does not contain the update host $host."
    ok=false
  fi
  for upstream in version.crossdesk.cn downloads.crossdesk.cn; do
    if contains "$binary" "$upstream"; then
      problem "$binary still contains upstream's update host $upstream; patch-app.ps1 missed a place."
      ok=false
    fi
  done
  if $ok; then echo "ok: $binary"; fi
done

if (( problems > 0 )); then
  echo "The update channel check found $problems problem(s); nothing is published from this build." >&2
  exit 1
fi
echo "Update channel check passed: key and host in ${#apps[@]} app and ${#updaters[@]} updater binary(ies), no upstream update host."
