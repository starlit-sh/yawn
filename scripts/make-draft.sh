#!/bin/bash
# Builds a release on this Mac and puts it on GitHub as a draft. Nobody can see that until someone publishes it by hand.
#   scripts/make-draft.sh
# For each release, in this order:
#   1. Set VERSION in app.conf, run the tests in CONTRIBUTING.md, and push the commit and its tag, v<version>.
#   2. Run this. It builds the tag's code twice, in new folders, and stops if the two builds differ by a byte.
#   3. Run scripts/sign-update.sh in the same folder, on the Mac that has the key. Without it, no Yawn hears of the new version.
#   4. Publish the draft as a normal release. GitHub leaves a pre-release out of "latest", where Yawn and the website look.
#   5. Only then put install.sh on the website. website/check-install.sh says how.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
source "$root/scripts/app.conf"
repo=starlit-sh/yawn tag=v$VERSION zip=Yawn-$VERSION.zip
work=$(mktemp -d)
# Also deletes both copies of Yawn.app, or macOS might open one of them instead of the installed one.
trap 'rm -rf "$work"' EXIT
stop() { echo "Stopped, no draft was made: $*" >&2; exit 1; }
trap 'stop "see above."' ERR

commit=$(git -C "$root" rev-parse --verify --quiet "$tag^{commit}") || stop "there is no tag $tag on this Mac."
[ "$(gh api "repos/$repo/git/ref/tags/$tag" --jq .object.sha)" = "$(git -C "$root" rev-parse "refs/tags/$tag")" ] || stop "$tag on GitHub isn't the one on this Mac."
git -C "$root" show "$tag:scripts/app.conf" | grep -qx "VERSION=$VERSION" || stop "the code of $tag has another version in scripts/app.conf."
! gh release view "$tag" --repo "$repo" > /dev/null 2>&1 || stop "there is already a release or draft of $tag. Delete the draft first, or use a new version."

"$root/scripts/get-sparkle.sh"
for copy in "$work/1" "$work/2"; do
    git clone --quiet --no-checkout "$root" "$copy"
    git -C "$copy" checkout --quiet "$commit"
    mkdir "$copy/.build"
    cp "$root"/.build/Sparkle-*.zip "$copy/.build/"
    "$copy/scripts/make-release.sh"
done

# sign-update.sh compares the draft with these files.
built=$root/.build/draft/$commit
rm -rf "$built"
mkdir -p "$built"
for file in "$zip" "$zip.sha256" install.sh; do
    cmp "$work/1/.build/package/$file" "$work/2/.build/package/$file" || stop "the two builds don't have the same $file."
    cp "$work/1/.build/package/$file" "$built/"
done

gh release create "$tag" "$built"/* --repo "$repo" --draft --verify-tag --title "Yawn $VERSION" --notes-file - <<END
Download [**$zip**](https://github.com/$repo/releases/download/$tag/$zip) and open it. It needs a MacBook with Apple silicon and macOS 15 or newer.

Apple hasn't checked Yawn, so macOS blocks it the first time you open it.

1. Drag Yawn to Applications.
2. Open it. In the warning, click Done.
3. Go to System Settings > Privacy & Security, scroll down and click Open Anyway.
4. Click Open Anyway again and enter your password.

![The four steps](https://raw.githubusercontent.com/$repo/$tag/design/install-guide/macos-15-and-newer.png)
END
echo "Done. The files are also in $built. Next, run scripts/sign-update.sh."
