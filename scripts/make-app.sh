#!/bin/bash
# Builds Yawn.app for Apple Silicon.
#   scripts/make-app.sh
# The app lands in .build/package/Yawn.app. Set SIGN_AS to a certificate name to use that instead of ad-hoc signing.
set -euo pipefail
umask 022

root=$(cd "$(dirname "$0")/.." && pwd -P)
scripts=$root/scripts
source "$scripts/app.conf"
out=$root/.build/package
app=$out/Yawn.app
sign_as=${SIGN_AS:--}

fail() { echo "make-app: $*" >&2; exit 1; }
[ $# -eq 0 ] || fail "usage: scripts/make-app.sh"
[ "$(uname -m)" = arm64 ] || fail "needs an Apple Silicon Mac"
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "VERSION in app.conf must look like 1.2.3"

# Debug info is left out, because it would make the result depend on the name of this folder. The two --disable switches
# keep Swift from asking for the keychain. It has nothing to download, but might still ask.
export YAWN_UPDATES=1
build=(swift build --disable-keychain --disable-netrc --package-path "$root" --scratch-path "$out/swift" -c release --arch arm64 -debug-info-format none)
built=$("${build[@]}" --show-bin-path)
# Arguments: the identifier, any more options, and last the file to sign.
sign() { codesign --force --sign "$sign_as" --options runtime --timestamp=none --identifier "$@"; }

rm -rf "$app" "$out/Yawn.iconset"
rm -f "$out"/helper-*
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
"$scripts/get-sparkle.sh"

# Builds one program and puts it in the app, ready to be signed. Anything after the name is passed on to Swift.
add() {
    local name=$1 binary=$app/Contents/MacOS/$1; shift
    "${build[@]}" --product "$name" "$@"
    cp "$built/$name" "$binary"
    strip -S -x "$binary"
    # Swift's libraries are part of macOS 15, so the program must not look for them inside Xcode.
    otool -l "$binary" | awk '/LC_RPATH/ {r = 1} r && $1 == "path" {print $2; r = 0}' | while read -r path; do
        case $path in /usr/lib/swift) ;; *) install_name_tool -delete_rpath "$path" "$binary" 2>/dev/null ;; esac
    done
    chmod 755 "$binary"
    xattr -c "$binary"
}

add YawnHook
sign "$BUNDLE_ID.hook" "$app/Contents/MacOS/YawnHook"

# Yawn only installs the exact helper whose SHA-256 is inside its own code, so the helper is finished and signed first.
# Nothing below may change it. The hash is in the file's name too, so a new helper always makes Swift link Yawn again.
add YawnHelper
sign "$HELPER_ID" "$app/Contents/MacOS/YawnHelper"
hash=$(shasum -a 256 < "$app/Contents/MacOS/YawnHelper" | cut -d ' ' -f 1)
printf '%s' "$hash" > "$out/helper-$hash"
add Yawn -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __yawn_helper -Xlinker "$out/helper-$hash"

install_name_tool -add_rpath @executable_path/../Frameworks "$app/Contents/MacOS/Yawn" 2>/dev/null

# Sparkle without the parts for developers and for sandboxed apps. Its programs stay exactly as Sparkle published them.
sparkle=$app/Contents/Frameworks/Sparkle.framework
ditto "$root/.build/sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$sparkle"
for part in Headers PrivateHeaders Modules XPCServices; do rm -r "$sparkle/$part" "$sparkle/Versions/B/$part"; done
xattr -cr "$sparkle"
sign org.sparkle-project.Sparkle "$sparkle"
cp "$root/.build/sparkle/LICENSE" "$app/Contents/Resources/Sparkle-license.txt"

# The Wake Mac shortcut as text. Placeholders stand where Yawn fills in the server and the user's own key.
python3 -I "$root/iphone/make-shortcuts.py" --template "$app/Contents/Resources/Wake Mac.xml"

cp "$root/design/logo/agents/Antigravity.png" "$app/Contents/Resources/Antigravity.png"

swift "$scripts/render-icon.swift" "$out/Yawn.iconset"
iconutil -c icns "$out/Yawn.iconset" -o "$app/Contents/Resources/Yawn.icns"

updates=
if [ -n "$UPDATE_KEY" ]; then
    # New versions are looked for and installed silently. The feed and the zip must both be signed, and be for this app.
    updates="
	<key>SUFeedURL</key><string>$UPDATE_FEED</string>
	<key>SUPublicEDKey</key><string>$UPDATE_KEY</string>
	<key>SUEnableAutomaticChecks</key><true/>
	<key>SUAutomaticallyUpdate</key><true/>
	<key>SURequireSignedFeed</key><true/>
	<key>SURequireFeedBundleIdentifier</key><true/>
	<key>SUSignedFeedFailureExpirationInterval</key><integer>0</integer>
	<key>SUVerifyUpdateBeforeExtraction</key><true/>
	<key>SUAllowsPackageUpdates</key><false/>"
fi

# The page where an agent signs in opens Yawn. Without an agent, no web page can.
links=
offers=$("$scripts/offers-agents.sh")
[ "$offers" = no ] || links="
	<key>CFBundleURLTypes</key><array><dict><key>CFBundleURLName</key><string>$BUNDLE_ID</string><key>CFBundleURLSchemes</key><array><string>$BUNDLE_ID</string></array></dict></array>"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleDisplayName</key><string>Yawn</string>
	<key>CFBundleExecutable</key><string>Yawn</string>
	<key>CFBundleIconFile</key><string>Yawn</string>
	<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>Yawn</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
	<key>CFBundleVersion</key><string>$VERSION</string>
	<key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
	<key>LSMinimumSystemVersion</key><string>$MIN_MACOS</string>
	<key>LSUIElement</key><true/>
	<key>NSHighResolutionCapable</key><true/>$links$updates
</dict>
</plist>
PLIST

# The app is signed last, which seals everything else. The two commands and Sparkle are already signed and stay as they are.
find "$app" -type d -exec chmod 755 {} +
find "$app" -type f ! -path '*/MacOS/*' ! -path '*/Frameworks/*' -exec chmod 644 {} +
xattr -cr "$app"
sign "$BUNDLE_ID" --entitlements "$scripts/yawn.entitlements" "$app"

"$scripts/check-app.sh" --test "$app"
echo "Built $app"
