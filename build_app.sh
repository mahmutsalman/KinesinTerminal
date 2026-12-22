#!/bin/zsh
# Builds ~/Applications/Kinesin Terminal.app. Takes a few seconds.
#   ./build_app.sh            install into ~/Applications (safe while it runs: the old app is moved aside, not overwritten)
#   ./build_app.sh --to DIR   build somewhere else (tests)
set -e
cd "$(dirname "$0")"
# Your own bundle id and signing identity go in build.local.env (never committed), e.g.
#   BUNDLE_ID=com.yourname.kinesinterminal
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
# Without it the app is ad-hoc signed: it runs, but macOS may ask for permissions again after each rebuild.
[ -f build.local.env ] && . ./build.local.env
BUNDLE_ID="${BUNDLE_ID:-com.kinesinterminal.app}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
DEST="$HOME/Applications"
[ "$1" = "--to" ] && DEST="$2"
NAME="Kinesin Terminal"
STAGE=$(mktemp -d)/"$NAME.app"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
swiftc -O app/main.swift -o "$STAGE/Contents/MacOS/KinesinTerminal" -framework Cocoa -framework WebKit -framework AVFoundation
cp -R web "$STAGE/Contents/Resources/web"
if command -v rsvg-convert >/dev/null && { [ ! -f app/KinesinTerminal.icns ] || [ app/icon.svg -nt app/KinesinTerminal.icns ]; }; then
  SET=$(mktemp -d)/KinesinTerminal.iconset; mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    rsvg-convert -w $s app/icon.svg -o "$SET/icon_${s}x${s}.png"
    rsvg-convert -w $((s*2)) app/icon.svg -o "$SET/icon_${s}x${s}@2x.png"
  done
  iconutil -c icns "$SET" -o app/KinesinTerminal.icns && rm -rf "${SET:h}"
fi
[ -f app/KinesinTerminal.icns ] && cp app/KinesinTerminal.icns "$STAGE/Contents/Resources/KinesinTerminal.icns" \
  || echo "(no icon: brew install librsvg to build it)"
cat > "$STAGE/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundleDisplayName</key><string>$NAME</string>
<key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
<key>CFBundleExecutable</key><string>KinesinTerminal</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>CFBundleVersion</key><string>$(date +%Y%m%d%H%M)</string>
<key>CFBundleIconFile</key><string>KinesinTerminal</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Kinesin Terminal records voice notes for your tabs.</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PL
# one stable identity, so macOS asks for a permission once, not after every rebuild
codesign --force --deep --sign "$SIGN_IDENTITY" "$STAGE" >/dev/null 2>&1 \
  && echo "signed: ${SIGN_IDENTITY/#-/ad-hoc}" || echo "⚠️ codesign failed"
mkdir -p "$DEST"
# 🔴 never overwrite a running app's files (macOS kills it): move the old one aside first
[ -d "$DEST/$NAME.app" ] && mv "$DEST/$NAME.app" "$(mktemp -d)/old.app"
mv "$STAGE" "$DEST/$NAME.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST/$NAME.app" 2>/dev/null || true
du -sh "$DEST/$NAME.app"
