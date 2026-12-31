#!/bin/bash
# Signs a drafted release, so that every Yawn out there can install it. Run this yourself, on the Mac that has the key:
#   scripts/sign-update.sh
# It takes the version from app.conf, checks that the draft has the files that make-draft.sh built here from that tag, signs
# the zip, and adds the signed feed to the draft. macOS asks for your keychain. Nobody sees anything before you press
# Publish on GitHub.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
source "$root/scripts/app.conf"
repo=starlit-sh/yawn tag=v$VERSION zip=Yawn-$VERSION.zip account=$BUNDLE_ID
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
stop() { echo "Stopped, nothing was uploaded: $*" >&2; exit 1; }
trap 'stop "see above."' ERR

# Looks for a backup of the secret key in this folder, by file name and by content. Git's own files and downloaded
# packages are skipped.
found=$(cd "$root" && find . \( -name .git -o -name .build -o -name node_modules \) -prune -o -type f \( -name '*update-key*' \
    -o -size -2 -exec grep -qxE '[A-Za-z0-9+/]{43}=|[A-Za-z0-9+/]{128}' {} \; \) -print | head -1)
[ -z "$found" ] || stop "$found looks like the secret key. Move it out of this folder, and never commit it."
[ -n "$UPDATE_KEY" ] || stop "UPDATE_KEY in scripts/app.conf is empty."
"$root/scripts/get-sparkle.sh"
[ "$("$root/.build/sparkle/bin/generate_keys" --account "$account" -p)" = "$UPDATE_KEY" ] || stop "this Mac's key isn't the one in app.conf."

echo "1. Getting the draft of $tag"
[ "$(gh release view "$tag" --repo "$repo" --json isDraft --jq .isDraft)" = true ] || stop "there is no draft of $tag, or it is already published."
gh release download "$tag" --repo "$repo" --pattern "$zip" --pattern "$zip.sha256" --pattern install.sh --dir "$work"

echo "2. Checking that these are the files built on this Mac from $tag"
# Someone who got into the GitHub account could move the tag to other code, or put other files into the draft.
commit=$(git -C "$root" rev-parse --verify --quiet "$tag^{commit}") || stop "there is no tag $tag on this Mac."
[ "$(gh api "repos/$repo/git/ref/tags/$tag" --jq .object.sha)" = "$(git -C "$root" rev-parse "refs/tags/$tag")" ] || stop "$tag on GitHub isn't the one on this Mac."
built=$root/.build/draft/$commit
[ -d "$built" ] || stop "$tag as it is on this Mac wasn't built in this folder. Run scripts/make-draft.sh first."
for file in "$zip" "$zip.sha256" install.sh; do
    cmp "$built/$file" "$work/$file" || stop "$file in the draft isn't the one built on this Mac."
done
"$root/scripts/check-app.sh" "$work/$zip" > "$work/report" || { grep FAIL "$work/report"; stop "the app isn't right."; }
# Only a Mac with this SDK notices a function that macOS 15 lacks. GitHub's Macs, which run the checks, don't have it.
! grep -q "no macOS 15 SDK here" "$work/report" || stop "this Mac has no macOS 15 SDK, so nobody checked that Yawn still opens on macOS 15."
# People run install.sh in Terminal, so it must be the script from the tag, with this version and this zip's checksum
# filled in like in make-release.sh.
git -C "$root" show "$tag:scripts/install.sh" | sed -e "s/@VERSION@/$VERSION/" -e "s/@SHA256@/$(shasum -a 256 < "$work/$zip" | cut -d ' ' -f 1)/" \
    | cmp -s - "$work/install.sh" || stop "install.sh in the draft isn't the one that belongs to this zip."

echo "3. Comparing it with the last release"
last=$(gh release list --repo "$repo" --exclude-drafts --exclude-pre-releases --limit 1 --json tagName --jq '.[].tagName')
earlier=$(git -C "$root" tag --list 'v*' --sort=-version:refname | grep -vxF "$tag" || true)
# GitHub shows no release if the only one was deleted, but some Macs still have that version. Then its tag on this Mac
# is used.
[ -n "$last" ] || last=$(head -1 <<<"$earlier")
if [ -n "$last" ]; then
    # An installed Yawn only accepts updates that are signed with its own key and made for its own bundle ID. If either
    # is different here, no installed Yawn would ever update again, and nobody would see an error.
    was() { git -C "$root" show "$last:scripts/app.conf" | sed -n "s/^$1=//p"; }
    for name in UPDATE_KEY BUNDLE_ID; do
        [ "$(was $name)" = "${!name}" ] || stop "$name in app.conf isn't the one of $last, so no installed Yawn would take this update. A new key has to come in an update signed with the old one, see make-feed.sh."
    done
fi
# Yawn only replaces the installed helper if the new one has a higher version. So this compares the helper with the one
# in every earlier version of Yawn.
helper() { git -C "$root" show "$1:Sources/YawnHelper/Wire.swift" | sed -n 's/.*static let version: UInt64 = //p'; }
new=$(helper "$tag")
for one in $earlier; do
    changed=$(git -C "$root" diff --name-only "$one" "$tag" -- Sources/YawnHelper) old=$(helper "$one")
    [ -z "$changed" ] || [ "$new" -gt "$old" ] || stop "the helper isn't the one of $one, which has version $old. Give it a higher one, or Macs with that one keep it."
done

echo "4. Signing"
"$root/scripts/make-feed.sh" "$work/$zip" "https://github.com/$repo/releases/download/$tag/$zip" "$work/appcast.xml" --account "$account"
gh release upload "$tag" "$work/appcast.xml" --repo "$repo" --clobber
echo "Done. Look at the draft on GitHub, then publish it as a normal release, not as a pre-release."
echo "The website comes after that. website/check-install.sh says how."
