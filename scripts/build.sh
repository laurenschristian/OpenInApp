#!/bin/bash
set -euo pipefail

# Builds build/OpenIn.app with swiftc only (Command Line Tools are enough, no Xcode).
# Usage: ./scripts/build.sh [version]

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-$(sed -n 's/.*MARKETING_VERSION = \([0-9.]*\);/\1/p' "$ROOT/OpenIn.xcodeproj/project.pbxproj" | head -1)}"
APP="$ROOT/build/OpenIn.app"
RES="$ROOT/OpenIn/Resources"

"$ROOT/scripts/bootstrap.sh" >/dev/null
# macOS 27 SDK turns @State into a macro whose plugin ships only with Xcode; 26.x SDKs build fine with CLT
SDK="${SDK:-$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.*.sdk 2>/dev/null | tail -1)}"
SDK="${SDK:-macosx}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

xcrun --sdk "$SDK" swiftc -O -wmo -swift-version 5 -target arm64-apple-macos14.0 \
    -F "$RES" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    -o "$APP/Contents/MacOS/OpenIn" "$ROOT"/OpenIn/Sources/*.swift

sed -e 's/$(EXECUTABLE_NAME)/OpenIn/' -e 's/$(PRODUCT_BUNDLE_IDENTIFIER)/com.lgn.openin/' \
    -e "s/\$(MARKETING_VERSION)/$VERSION/" -e "s/\$(CURRENT_PROJECT_VERSION)/$VERSION/" \
    -e 's/$(MACOSX_DEPLOYMENT_TARGET)/14.0/' "$ROOT/OpenIn/Info.plist" > "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "$RES/AppIcon.icns" "$APP/Contents/Resources/"
cp -R "$RES/Sparkle.framework" "$APP/Contents/Frameworks/"

codesign --force --deep --sign - --entitlements "$ROOT/OpenIn/OpenIn.entitlements" "$APP" >/dev/null
echo "$APP ($VERSION)"
