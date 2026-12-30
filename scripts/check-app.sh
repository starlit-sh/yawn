#!/bin/bash
# Checks a built Yawn for mistakes and private information. Never runs it.
#   scripts/check-app.sh [--test] <Yawn.app or Yawn-x.y.z.zip>
# With --test the app may lack the key for updates and the addresses in Config. What gets published may not.
# Put extra words that must never be published in PRIVATE_WORDS, separated by commas.
set -uo pipefail

scripts=$(cd "$(dirname "$0")" && pwd -P)
source "$scripts/app.conf"
test=; [ "${1:-}" != --test ] || { test=1; shift; }
[ $# -eq 1 ] && [ -e "$1" ] || { echo "usage: scripts/check-app.sh [--test] <Yawn.app or .zip>" >&2; exit 2; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
problems=0
good() { echo "  ok    $*"; }
bad() { echo "  FAIL  $*"; problems=$((problems + 1)); }
note() { echo "  note  $*"; }
same() { if [ "$2" = "$3" ]; then good "$1: $2"; else bad "$1 is '$2', expected '$3'"; fi; }
# `head -1` closes the pipe early, which is fine here.
first() { head -1 || true; }

app=${1%/}
if [ -f "$app" ]; then
    zip=$app
    echo "Zip"
    [ "$(basename "$zip")" = "Yawn-$VERSION.zip" ] && good "named for version $VERSION" || bad "name doesn't match version $VERSION"
    if [ -f "$zip.sha256" ]; then
        (cd "$(dirname "$zip")" && shasum -a 256 -c "$(basename "$zip").sha256" >/dev/null 2>&1) && good "checksum matches" || bad "checksum doesn't match"
    else
        bad "no checksum file beside it"
    fi
    extra=$(zipinfo -1 "$zip" | grep -vE '^Yawn\.app/' | first)
    [ -z "$extra" ] && good "holds only Yawn.app" || bad "also holds $extra"
    ditto -x -k "$zip" "$work/unzipped" || bad "can't be unpacked"
    app=$work/unzipped/Yawn.app
fi
contents=$app/Contents

echo "Files"
expected="Info.plist
MacOS/Yawn
MacOS/YawnHelper
MacOS/YawnHook
Resources/Antigravity.png
Resources/GrokBot.png
Resources/Sparkle-license.txt
Resources/Wake Mac.xml
Resources/Yawn.icns
_CodeSignature/CodeResources"
# Sparkle has its own check below.
found=$(cd "$app" 2>/dev/null && find . ! -type d ! -path './Contents/Frameworks/Sparkle.framework/*' | sed 's|^\./Contents/||' | LC_ALL=C sort)
difference=$(diff <(echo "$expected") <(echo "$found") | grep '^[<>]' | sed 's/^</missing/; s/^>/unexpected/')
[ -z "$difference" ] && good "exactly the expected files" || bad "$difference"
links=$(find "$app" -type l ! -path "$contents/Frameworks/Sparkle.framework/*" | first)
[ -z "$links" ] && good "no links outside Sparkle" || bad "has a link: $links"
junk=$(find "$app" \( -name .DS_Store -o -name '._*' -o -name '*.swiftmodule' -o -name '*.dSYM' \) | first)
[ -z "$junk" ] && good "no leftovers" || bad "leftover file: $junk"
loose=$(find "$app" -perm +022 | first)
[ -z "$loose" ] && good "nobody else can write to it" || bad "writable by others: $loose"
iconutil -c iconset "$contents/Resources/Yawn.icns" -o "$work/icon.iconset" 2>/dev/null
# Not 10: macOS 26 and newer would put a grey frame around the icon if it had the plain 16 and 32 pixel sizes.
same "icon sizes" "$(find "$work/icon.iconset" -name '*.png' 2>/dev/null | wc -l | tr -d ' ')" 8

# Yawn later fills in the server's address and the user's own key here. In the app itself, the shortcut may only have
# the placeholders for them.
shortcut="$contents/Resources/Wake Mac.xml"
plutil -lint -s "$shortcut" >/dev/null 2>&1 && grep -q WFWorkflowActions "$shortcut" && good "Wake Mac is well formed" || bad "Wake Mac isn't well formed"
missing=
for word in https://yawn-server.invalid "$(printf 'yawn-key-%055d' 0 | tr 0 x)" "$(printf 'yawn-pass-%054d' 0 | tr 0 x)"; do
    grep -qF -- "$word" "$shortcut" 2>/dev/null || missing="$missing $word"
done
[ -z "$missing" ] && good "Wake Mac has every place that Yawn fills in" || bad "Wake Mac has no place for$missing"
real=$(grep -oE '[0-9a-f]{64}|https://[^<]*' "$shortcut" 2>/dev/null | grep -vF https://yawn-server.invalid | first)
[ -z "$real" ] && good "Wake Mac holds no key and no address" || bad "Wake Mac holds a key or an address"

echo "Info.plist"
value() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }
info=$contents/Info.plist
same "identifier" "$(value "$info" CFBundleIdentifier)" "$BUNDLE_ID"
same "version" "$(value "$info" CFBundleShortVersionString)" "$VERSION"
same "build" "$(value "$info" CFBundleVersion)" "$VERSION"
same "oldest macOS" "$(value "$info" LSMinimumSystemVersion)" "$MIN_MACOS"
same "no Dock icon" "$(value "$info" LSUIElement)" true
same "main program" "$(value "$info" CFBundleExecutable)" Yawn
same "icon" "$(value "$info" CFBundleIconFile)" Yawn
offers=$("$scripts/offers-agents.sh") || bad "can't tell whether it offers an agent"
if [ "$offers" = yes ]; then same "start of its links" "$(value "$info" CFBundleURLTypes.0.CFBundleURLSchemes.0)" "$BUNDLE_ID"
else [ -z "$(value "$info" CFBundleURLTypes)" ] && good "no links, because it offers no agent" || bad "has links, but offers no agent"; fi

if [ -z "$(value "$info" SUPublicEDKey)" ]; then
    left=$(plutil -p "$info" | grep '"SU' | first)
    [ -z "$left" ] || bad "has settings for updates but no key: $left"
    if [ -n "$test" ]; then note "no key for updates, so this copy can't update itself. Fine for a test, never publish it"
    else bad "no key for updates, so nobody would ever get the next version. Put it into UPDATE_KEY in app.conf"; fi
else
    same "update key" "$(value "$info" SUPublicEDKey)" "$UPDATE_KEY"
    same "update key length" "$(value "$info" SUPublicEDKey | base64 -d 2>/dev/null | wc -c | tr -d ' ')" 32
    same "update feed" "$(value "$info" SUFeedURL)" "$UPDATE_FEED"
    for yes in SUEnableAutomaticChecks SUAutomaticallyUpdate SURequireSignedFeed SURequireFeedBundleIdentifier SUVerifyUpdateBeforeExtraction; do
        same "$yes" "$(value "$info" $yes)" true
    done
    same SUAllowsPackageUpdates "$(value "$info" SUAllowsPackageUpdates)" false
    same SUSignedFeedFailureExpirationInterval "$(value "$info" SUSignedFeedFailureExpirationInterval)" 0
fi

if [ -z "$test" ]; then
    echo "Addresses"
    # From Config in Sources/Yawn/Real.swift. The pretend shortcut in Demo.swift doesn't count.
    addresses=$(LC_ALL=C grep -aoE 'https://(wake|count)\.getyawn\.dev|https?://[[:graph:]]*(icloud\.com|/shortcuts/)[[:graph:]]*' "$contents/MacOS/Yawn" 2>/dev/null \
        | grep -vxF https://www.icloud.com/shortcuts/0123456789abcdef0123456789abcdef)
    address() { grep -qF "$2" <<<"$addresses" && good "$1" || bad "Config.$3 in Real.swift doesn't start with $2, so $4"; }
    address "server that wakes Macs" https://wake.getyawn.dev relay "nobody could wake a Mac from an iPhone"
    address "counter" https://count.getyawn.dev counter "the first Macs would never be counted"
    links=$(grep -E 'icloud\.com|/shortcuts/' <<<"$addresses")
    wrong=$(grep -vxE 'https://www\.icloud\.com/shortcuts/[0-9a-f]{32}' <<<"$links" | first)
    if [ -z "$links" ]; then note "no link to the shared Wake Mac, so setup never shows a QR code"
    elif [ -z "$wrong" ]; then good "link to the shared Wake Mac"
    else bad "Config.shortcut in Real.swift isn't the link of a shortcut: $wrong"; fi
fi

echo "Sparkle"
# Everything in it must be what Sparkle published. Only the outer signature is ours, because we left parts out.
"$scripts/get-sparkle.sh" || bad "Sparkle's release can't be fetched, so there is nothing to compare with"
listed() {
    (cd "$1" 2>/dev/null && find . ! -path './Versions/B/_CodeSignature*' | grep -vE '^\./(Versions/B/)?(Headers|PrivateHeaders|Modules|XPCServices)(/|$)' | LC_ALL=C sort | while IFS= read -r file; do
        if [ -L "$file" ]; then echo "$file -> $(readlink "$file")"; elif [ -d "$file" ]; then echo "$file/"
        elif [ "$file" = ./Versions/B/Sparkle ]; then
            # Signed again first, because a signature's size leaves a trace that removing it doesn't undo.
            cp "$file" "$work/bare"; codesign --force --sign - --identifier bare "$work/bare" 2>/dev/null; codesign --remove-signature "$work/bare"
            echo "$file $(shasum -a 256 < "$work/bare")"
        else echo "$file $(stat -f %Lp "$file") $(shasum -a 256 < "$file")"; fi
    done)
}
original=$(listed "$scripts/../.build/sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework")
difference=$(diff <(echo "$original") <(listed "$contents/Frameworks/Sparkle.framework") | grep '^[<>]' | first)
[ -n "$original" ] && [ -z "$difference" ] && good "the same as Sparkle's own release" || bad "differs from Sparkle's own release: $difference"

echo "Programs"
sdk15=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX15*.sdk "$(xcode-select -p)"/Platforms/MacOSX.platform/Developer/SDKs/MacOSX15*.sdk 2>/dev/null | first)
for name in Yawn YawnHook YawnHelper; do
    binary=$contents/MacOS/$name
    [ -x "$binary" ] || { bad "$name can't be run"; continue; }
    same "$name chip" "$(lipo -archs "$binary")" arm64
    same "$name oldest macOS" "$(vtool -show-build "$binary" | awk '$1 == "minos" {print $2}')" "$MIN_MACOS"
    outside=$(otool -L "$binary" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/)')
    if [ $name = Yawn ]; then same "$name's only library that isn't macOS's" "$outside" @rpath/Sparkle.framework/Versions/B/Sparkle
    else [ -z "$outside" ] && good "$name uses only parts of macOS" || bad "$name needs $outside"; fi
    search=$(otool -l "$binary" | awk '/LC_RPATH/ {r = 1} r && $1 == "path" {print $2; r = 0}' | grep -vx /usr/lib/swift)
    if [ $name = Yawn ]; then same "where else $name looks for code" "$search" @executable_path/../Frameworks
    else [ -z "$search" ] && good "$name looks nowhere else for code" || bad "$name searches $search"; fi
    if [ -n "$sdk15" ]; then
        # Every macOS function and class that the program can't start without must be listed in Apple's macOS 15 SDK.
        missing=$(perl -e '
            my ($sdk, $binary) = @ARGV; my %need;
            open my $in, "-|", "/usr/bin/dyld_info", "-imports", $binary or die "dyld_info: $!";
            while (<$in>) { $need{$1} = $1 if /^\s+0x\w+\s+(\S+)/ && !/weak-import|\(from Sparkle\)/ }
            die "nothing read from $binary\n" unless %need;
            s/^_OBJC_(?:(?:META)?CLASS|IVAR|EHTYPE)_\$_// for values %need;
            my %left = map { $_ => 1 } values %need;
            open my $list, "-|", "find", "-L", "$sdk/usr/lib", "$sdk/System/Library/Frameworks", "-name", "*.tbd" or die;
            while (my $path = <$list>) {
                chomp $path; open my $file, "<", $path or next; local $/;
                my $text = <$file>; delete $left{$1} while $text =~ /([\w\$.]+)/g;
            }
            print join " ", (sort keys %left)[0 .. ($#{[keys %left]} > 4 ? 4 : $#{[keys %left]})];
        ' "$sdk15" "$binary" 2>&1)
        [ -z "$missing" ] && good "$name needs nothing newer than macOS 15" || bad "$name needs things macOS 15 lacks: $missing"
    else
        note "no macOS 15 SDK here, so $name's needs weren't compared with it"
    fi
done

echo "Signature"
codesign --verify --strict --deep --all-architectures "$app" 2>"$work/verify" && good "valid, and covers every file" || bad "$(cat "$work/verify")"
signed() {
    local details; details=$(codesign -dv "$1" 2>&1)
    same "$2 identifier" "$(sed -n 's/^Identifier=//p' <<<"$details")" "$3"
    grep -q 'flags=.*runtime' <<<"$details" && good "$2 is hardened" || bad "$2 lacks the hardened runtime"
    same "$2's special rights" "$(codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -convert json -o - - 2>/dev/null)" "${4:-}"
}
signed "$app" Yawn "$BUNDLE_ID" '{"com.apple.security.cs.disable-library-validation":true}'
signed "$contents/MacOS/YawnHook" YawnHook "$BUNDLE_ID.hook"
signed "$contents/MacOS/YawnHelper" YawnHelper "$HELPER_ID"
# Yawn refuses to install any helper but the one whose SHA-256 is inside its own code.
read -r offset length < <(otool -l "$contents/MacOS/Yawn" 2>/dev/null | awk '
    $1 == "sectname" {mine = $2 == "__yawn_helper"} mine && $1 == "segname" {mine = $2 == "__TEXT"}
    mine && $1 == "size" {size = $2} mine && $1 == "offset" {print $2, size; exit}')
if [ -z "${offset:-}" ]; then
    bad "Yawn holds no helper hash, so it would refuse to install the helper"
else
    held=$(tail -c +$((offset + 1)) "$contents/MacOS/Yawn" | head -c $((length)))
    [ "$held" = "$(shasum -a 256 < "$contents/MacOS/YawnHelper" | cut -d ' ' -f 1)" ] \
        && good "Yawn holds this exact helper's hash" || bad "Yawn's helper hash doesn't match the helper inside the app"
fi
case $(codesign -dvv "$app" 2>&1) in
    *Signature=adhoc*) note "ad-hoc signed: every new version looks like a different app to macOS" ;;
    *) note "signed by $(codesign -dvv "$app" 2>&1 | sed -n 's/^Authority=//p' | first)" ;;
esac

echo "Private information"
me=$(id -un)
{
    printf '%s\n' "/Users/" "/home/" "/var/folders/" "/private/tmp/" "/Volumes/" "$HOME" "/$me/" "$me@"
    # A real name, or a Mac named after its owner. Skipped when it's only the account name, which may be an ordinary word.
    for name in "$(id -F)" "$(scutil --get ComputerName 2>/dev/null)" "$(scutil --get LocalHostName 2>/dev/null)" "$(hostname -s)"; do
        [ ${#name} -ge 5 ] && ! grep -qixF -- "$me" <<<"$name" && echo "$name"
    done
    # The name and email address from the Git settings, which commits would show.
    sed -nE 's/^[[:space:]]*(name|email)[[:space:]]*=[[:space:]]*"?([^"]*)"?[[:space:]]*$/\2/p' \
        "$HOME/.gitconfig" "$HOME/.config/git/config" "$scripts/../.git/config" 2>/dev/null | awk 'length > 4'
    tr ',' '\n' <<<"${PRIVATE_WORDS:-}"
} | grep -v '^[[:space:]]*$' | sort -u > "$work/words"
email='[[:alnum:]._%+-]+@[[:alnum:]-]+(\.[[:alnum:]-]+)*\.[[:alpha:]]{2,}'
leaks=0
while IFS= read -r -d '' file; do
    short=${file#"$app"/}
    # The second pass removes zero bytes, so that UTF-16 text is found too.
    for text in "$file" "$work/narrow"; do
        [ "$text" = "$file" ] || LC_ALL=C tr -d '\0' < "$file" > "$text"
        hit=$(LC_ALL=C grep -aoiF -f "$work/words" "$text" | first)
        [ -z "$hit" ] || { bad "$short contains \"$hit\""; leaks=1; break; }
    done
    [ "$short" != Contents/Resources/Sparkle-license.txt ] || continue     # names its authors
    hit=$(LC_ALL=C grep -aoE "$email" "$file" | grep -vE '@[23]x\.' | first)
    [ -z "$hit" ] || { bad "$short contains an email address: $hit"; leaks=1; }
done < <(find "$app" -type f -print0)
names=$(find "$app" | sed "s|^$app||" | grep -iF -f "$work/words" | first)
[ -z "$names" ] || { bad "file name: $names"; leaks=1; }
[ $leaks -eq 0 ] && good "none of $(wc -l < "$work/words" | tr -d ' ') private words or paths, and no email addresses"
marks=$(find "$app" -exec xattr {} + 2>/dev/null | grep -v 'com.apple.provenance' | first)
[ -z "$marks" ] && good "no hidden file notes" || bad "has a hidden file note: $marks"

echo
if [ $problems -eq 0 ]; then echo "All checks passed."; else echo "$problems problem(s) found."; exit 1; fi
