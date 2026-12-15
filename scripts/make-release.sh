#!/bin/bash
# Builds build/Dombay.zip: Dombay.app plus "Read me first.txt", for sending to a friend.
#
#   scripts/make-release.sh <compiled webhelper.exe>
#
# The helper is required: without it Steam cannot be set up. The zip is made with ditto so that the
# app's signature stays valid.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
helper="${1:-}"
if [[ -z "$helper" || ! -f "$helper" ]]; then
  echo "Usage: scripts/make-release.sh <compiled webhelper.exe>" >&2
  echo "The helper file is required (compile helper/webhelper.c first)." >&2
  exit 1
fi

"$root/scripts/make-app.sh" "$helper"

work="$(mktemp -d "$root/build/release.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/Dombay"
ditto "$root/build/Dombay.app" "$work/Dombay/Dombay.app"
cp "$root/scripts/read-me-first.txt" "$work/Dombay/Read me first.txt"

rm -f "$root/build/Dombay.zip"
ditto -c -k --keepParent "$work/Dombay" "$root/build/Dombay.zip"
echo "Built $root/build/Dombay.zip"
