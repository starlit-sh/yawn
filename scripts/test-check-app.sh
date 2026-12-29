#!/bin/bash
# Breaks a built Yawn on purpose and expects check-app.sh to notice. Runs and installs nothing.
#   scripts/test-check-app.sh <Yawn.app>
set -uo pipefail

scripts=$(cd "$(dirname "$0")" && pwd -P)
source "$scripts/app.conf"
[ $# -eq 1 ] && [ -d "$1" ] || { echo "usage: scripts/test-check-app.sh <Yawn.app>" >&2; exit 2; }
lab=$(mktemp -d)
trap 'rm -rf "$lab"' EXIT
app=$lab/Yawn.app
failures=0

fresh() { rm -rf "$lab/Yawn.app"; ditto "$1" "$app"; }
sign() { codesign --force --sign - --options "$1" --identifier "$2" "${@:3}" 2>/dev/null; }
seal() { sign runtime "$BUNDLE_ID" --entitlements "$scripts/yawn.entitlements" "$app"; }
# check-app.sh must complain about exactly what the test broke, and about nothing else.
expect() {   # what was done, the only complaint allowed
    local complaints; complaints=$("$scripts/check-app.sh" ${mode---test} "$app" | grep FAIL | sed 's/^ *FAIL *//')
    if [ "$complaints" = "$2" ]; then echo "  ok    $1"; else echo "  FAIL  $1, but it said: ${complaints:-nothing}"; failures=$((failures + 1)); fi
}

fresh "$1"
expect "untouched app passes" ""

fresh "$1"; perl -pi -e 's/__yawn_helper/__yawn_nobody/g' "$app/Contents/MacOS/Yawn"; seal
expect "missing hash is noticed" "Yawn holds no helper hash, so it would refuse to install the helper"

wrong="Yawn's helper hash doesn't match the helper inside the app"
hash=$(shasum -a 256 < "$1/Contents/MacOS/YawnHelper" | cut -d ' ' -f 1)
fresh "$1"; perl -pi -e "s/$hash/'0' x 64/ge" "$app/Contents/MacOS/Yawn"; seal
expect "wrong hash is noticed" "$wrong"

fresh "$1"; sign runtime,kill "$HELPER_ID" "$app/Contents/MacOS/YawnHelper"; seal
expect "helper signed again after its hash was taken is noticed" "$wrong"

fresh "$1"; printf x >> "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Resources/ReleaseNotesColorStyle.css"
sign runtime org.sparkle-project.Sparkle "$app/Contents/Frameworks/Sparkle.framework"; seal
complaint=$("$scripts/check-app.sh" --test "$app" | grep FAIL)
case $complaint in *"differs from Sparkle's own release"*) echo "  ok    changed Sparkle is noticed" ;; *) echo "  FAIL  changed Sparkle: ${complaint:-nothing}"; failures=$((failures + 1)) ;; esac

fresh "$1"; sign runtime "$BUNDLE_ID" "$app"
expect "Yawn that can't load Sparkle is noticed" "Yawn's special rights is '', expected '{\"com.apple.security.cs.disable-library-validation\":true}'"

fresh "$1"; sign runtime "$BUNDLE_ID.hook" --entitlements "$scripts/yawn.entitlements" "$app/Contents/MacOS/YawnHook"; seal
expect "that right on another program is noticed" "YawnHook's special rights is '{\"com.apple.security.cs.disable-library-validation\":true}', expected ''"

fresh "$1"; plutil -remove CFBundleURLTypes "$app/Contents/Info.plist" 2>/dev/null; [ "$("$scripts/offers-agents.sh")" = yes ] || plutil -insert CFBundleURLTypes -json '[{}]' "$app/Contents/Info.plist"; seal
expect "links that don't fit the offered agents are noticed" "$([ "$("$scripts/offers-agents.sh")" = yes ] && echo "start of its links is '', expected '$BUNDLE_ID'" || echo "has links, but offers no agent")"

fresh "$1"; perl -pi -e 's/yawn-key-x{55}/"0123456789abcdef" x 4/ge' "$app/Contents/Resources/Wake Mac.xml"; seal
expect "a Wake Mac with somebody's key is noticed" "Wake Mac has no place for yawn-key-$(printf 'x%.0s' {1..55})
Wake Mac holds a key or an address"

# Sparkle can replace the whole app. So get-sparkle.sh must only accept the exact file, no matter what the server sends
# or what is already in the folder.
mkdir -p "$lab/get/scripts" "$lab/get/.build" "$lab/stubs"
cp "$scripts/get-sparkle.sh" "$lab/get/scripts/"
(cd "$lab" && echo evil > wrong && zip -q wrong.zip wrong)
printf '#!/bin/bash\nwhile [ "$1" != --output ]; do shift; done\ncp "%s" "$2"\n' "$lab/wrong.zip" > "$lab/stubs/curl"; chmod +x "$lab/stubs/curl"
cp "$lab/wrong.zip" "$lab/get/.build/$(sed -n 's/^version=\(.*\)/Sparkle-\1.zip/p' "$scripts/get-sparkle.sh")"
if PATH=$lab/stubs:$PATH "$lab/get/scripts/get-sparkle.sh" 2>/dev/null || [ -n "$(find "$lab/get/.build" -type f)" ]; then
    echo "  FAIL  a Sparkle that isn't Sparkle's was taken"; failures=$((failures + 1))
else echo "  ok    a Sparkle that isn't Sparkle's is refused"; fi

# From here on, the app is checked like a release, without --test.
mode=
key=; [ -n "$UPDATE_KEY" ] || key="no key for updates, so nobody would ever get the next version. Put it into UPDATE_KEY in app.conf"$'\n'
missing="${key}Config.relay in Real.swift doesn't start with https://wake.getyawn.dev, so nobody could wake a Mac from an iPhone
Config.counter in Real.swift doesn't start with https://count.getyawn.dev, so the first Macs would never be counted"
# Also turns every link to a shortcut into this one, which has to be as long as a real one.
release() { fresh "$1"; perl -pi -e "s/(wake|count)(?=\.getyawn\.dev)/'x' x length \$1/ge; s|https://www\.icloud\.com/shortcuts/[0-9a-f]{32}|$2|g" "$app/Contents/MacOS/Yawn"; seal; }
link=https://www.icloud.com/shortcuts/
release "$1" "${link}0123456789abcdef0123456789abcdef"      # the pretend one
expect "a release without its addresses${key:+ and without a key for updates} is noticed, but it needs no Wake Mac link" "$missing"
release "$1" "${link}00112233445566778899aabbccddeeff"
expect "a link to the shared Wake Mac is fine" "$missing"
for wrong in "${link}00112233445566778899aabbccddeefg" https://www.icloud.com/shortcutz/00112233445566778899aabbccddeeff; do
    release "$1" "$wrong"
    expect "a wrong link is noticed" "$missing
Config.shortcut in Real.swift isn't the link of a shortcut: $wrong"
done

echo
if [ $failures -eq 0 ]; then echo "All checker tests passed."; else echo "$failures failed."; exit 1; fi
