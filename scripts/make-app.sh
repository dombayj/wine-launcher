#!/bin/bash
# Builds build/Dombay.app, signed only for this Mac (ad hoc).
#
#   scripts/make-app.sh [path to the compiled webhelper.exe]
#
# The helper (helper/webhelper.c, compiled) is not in the repository. Without it the app opens,
# but says that the helper is missing when Steam is set up or opened.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
helper="${1:-}"
if [[ -n "$helper" && ! -f "$helper" ]]; then
  echo "There is no helper file at: $helper" >&2
  exit 1
fi

swift build --package-path "$root" -c release --product Dombay
bin="$(swift build --package-path "$root" -c release --show-bin-path)"

mkdir -p "$root/build"
work="$(mktemp -d "$root/build/work.XXXXXX")"
trap 'rm -rf "$work"' EXIT
app="$work/Dombay.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/Dombay" "$app/Contents/MacOS/Dombay"

swift "$root/scripts/make-icon.swift" "$work/Dombay.iconset"
iconutil -c icns "$work/Dombay.iconset" -o "$app/Contents/Resources/Dombay.icns"

if [[ -n "$helper" ]]; then
  cp "$helper" "$app/Contents/Resources/webhelper.exe"
else
  echo "Note: built without the Steam window helper; Steam cannot be set up or opened with this app."
fi

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Dombay</string>
  <key>CFBundleDisplayName</key><string>Dombay</string>
  <key>CFBundleIdentifier</key><string>local.dombay.Dombay</string>
  <key>CFBundleExecutable</key><string>Dombay</string>
  <key>CFBundleIconFile</key><string>Dombay</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleShortVersionString</key><string>0.1.1</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
plutil -lint -s "$app/Contents/Info.plist"

codesign --force --sign - "$app"
codesign --verify --strict "$app"

rm -rf "$root/build/Dombay.app"
mv "$app" "$root/build/Dombay.app"
echo "Built $root/build/Dombay.app"
