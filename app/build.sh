#!/usr/bin/env bash
# Build WhisperJet.app into app/build/.
#   app/build.sh            release build
#   app/build.sh --install  also copy it to /Applications
set -euo pipefail
cd "$(dirname "$0")"
APP=build/WhisperJet.app
ROOT=$(cd .. && pwd)
VERSION=$(sed -n 's/^__version__ = "\(.*\)"/\1/p' ../whisperjet/__init__.py)

swift build -c release --arch arm64
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --arch arm64 --show-bin-path)/WhisperJet" "$APP/Contents/MacOS/WhisperJet"

# Icon
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
swift scripts/make_icon.swift "$WORK/icon.png"
mkdir "$WORK/AppIcon.iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$WORK/icon.png" --out "$WORK/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$WORK/icon.png" --out "$WORK/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>WhisperJet</string>
  <key>CFBundleDisplayName</key><string>WhisperJet</string>
  <key>CFBundleIdentifier</key><string>com.madpianist.whisperjet</string>
  <key>CFBundleExecutable</key><string>WhisperJet</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>$(git -C .. rev-list --count HEAD 2>/dev/null || echo 1)</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticTermination</key><false/>
  <key>WJEngineRoot</key><string>${ROOT}</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Audio or video</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array><string>public.audio</string><string>public.movie</string><string>public.folder</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Subtitles</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>CFBundleTypeExtensions</key>
      <array><string>srt</string><string>vtt</string></array>
    </dict>
  </array>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "built $(pwd)/$APP (engine: $ROOT)"

if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/WhisperJet.app
  cp -R "$APP" /Applications/
  echo "installed /Applications/WhisperJet.app"
fi
