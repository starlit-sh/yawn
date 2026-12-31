#!/bin/bash
# Is the script behind https://getyawn.dev/install the install.sh of the newest release on GitHub, byte for byte?
#   website/check-install.sh          checks what the website gives out now. Anyone can run this.
#   website/check-install.sh <file>   checks a file, before it is put online
#
# For each release, after it is published on GitHub, because before that there is nothing to compare with:
#   1. Run this with the install.sh that scripts/make-draft.sh left in .build/draft/<commit>, on the Mac that built the
#      release. Don't take the one from GitHub, or this would compare it with itself.
#   2. Only if they are the same, copy it to website/public/install and put the website online.
#
# The website gives out the file itself, not a link to GitHub. Someone who takes over only GitHub can't change it, and
# the checksum in it refuses their zip. Someone who takes over only the website can change it, but this shows it.
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
get() { curl -fsSL --proto '=https' --proto-redir '=https' --max-time 60 -o "$work/$1" "$2" || { echo "Couldn't get $2"; exit 2; }; }

get release https://github.com/starlit-sh/yawn/releases/latest/download/install.sh
if [ $# -gt 0 ]; then cp "$1" "$work/ours"; else get ours https://getyawn.dev/install; fi
if cmp -s "$work/release" "$work/ours"; then echo "Same as the newest release."; exit 0; fi
echo "NOT the same as the newest release:"
diff "$work/release" "$work/ours" || true
exit 1
