#!/bin/zsh
# Derler, paketler ve /Applications'a kurar.
# Masaüstündeki xattr'lar codesign'ı bozduğu için paket önce geçici klasörde hazırlanır.
# Kullanım: ./build.sh            → /Applications/Küçült.app
#           ./build.sh --no-install <yol.app>
set -e
HERE="${0:A:h}"
APP_NAME="Küçült"
WORK="$(mktemp -d)"
APP="$WORK/$APP_NAME.app"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14 \
  "$HERE"/Sources/*.swift -o "$APP/Contents/MacOS/kucult"
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"

swiftc -swift-version 5 "$HERE/icon.swift" -o "$WORK/icon"
"$WORK/icon" "$WORK/AppIcon.iconset"
iconutil -c icns "$WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

xattr -cr "$APP"
codesign --force --deep --sign - "$APP"

if [[ "$1" == "--no-install" ]]; then
  mkdir -p "${2:h}"
  rm -rf "$2"
  ditto "$APP" "$2"
else
  rm -rf "/Applications/$APP_NAME.app"
  ditto "$APP" "/Applications/$APP_NAME.app"
  # Finder ve Dock yeni simgeyi hemen görsün
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$APP_NAME.app"
  echo "Kuruldu: /Applications/$APP_NAME.app"
fi
rm -rf "$WORK"
