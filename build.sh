#!/bin/zsh
# Derler, paketler ve /Applications'a kurar.
# Masaüstündeki xattr'lar codesign'ı bozduğu için paket önce geçici klasörde hazırlanır.
# Kullanım: ./build.sh [--test] [--universal] [--sign <kimlik>] [--no-install <yol.app>]
set -eu
HERE="${0:A:h}"
APP_NAME="Küçült"

TEST_MODE=0
UNIVERSAL=0
NO_INSTALL=""
SIGN_ID="${KU_SIGN_IDENTITY:--}"

while (( $# > 0 )); do
  case "$1" in
    --test)
      TEST_MODE=1
      shift
      ;;
    --universal)
      UNIVERSAL=1
      shift
      ;;
    --sign)
      (( $# >= 2 )) || { echo "Hata: --sign için kimlik bekleniyor" >&2; exit 2; }
      SIGN_ID="$2"
      shift 2
      ;;
    --no-install)
      (( $# >= 2 )) && [[ -n "$2" ]] || { echo "Hata: --no-install için hedef yol bekleniyor" >&2; exit 2; }
      NO_INSTALL="$2"
      shift 2
      ;;
    *)
      echo "Bilinmeyen seçenek: $1" >&2
      exit 2
      ;;
  esac
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/$APP_NAME.app"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

SWIFT_FLAGS=(-O -swift-version 5 -parse-as-library)
if (( TEST_MODE )); then
  SWIFT_FLAGS+=(-DTEST_HOOKS)
fi

if (( UNIVERSAL )); then
  swiftc "${SWIFT_FLAGS[@]}" -target arm64-apple-macos14 "$HERE"/Sources/*.swift -o "$WORK/kucult-arm64"
  swiftc "${SWIFT_FLAGS[@]}" -target x86_64-apple-macos14 "$HERE"/Sources/*.swift -o "$WORK/kucult-x86_64"
  lipo -create -output "$APP/Contents/MacOS/kucult" "$WORK/kucult-arm64" "$WORK/kucult-x86_64"
else
  ARCH="$(uname -m)"
  swiftc "${SWIFT_FLAGS[@]}" -target "${ARCH}-apple-macos14" "$HERE"/Sources/*.swift -o "$APP/Contents/MacOS/kucult"
fi

cp "$HERE/Info.plist" "$APP/Contents/Info.plist"

swiftc -swift-version 5 "$HERE/icon.swift" -o "$WORK/icon"
"$WORK/icon" "$WORK/AppIcon.iconset"
iconutil -c icns "$WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"

xattr -cr "$APP"
codesign --force --deep --sign "$SIGN_ID" "$APP"

if [[ -n "$NO_INSTALL" ]]; then
  mkdir -p "${NO_INSTALL:h}"
  rm -rf "$NO_INSTALL"
  ditto "$APP" "$NO_INSTALL"
else
  rm -rf "/Applications/$APP_NAME.app"
  ditto "$APP" "/Applications/$APP_NAME.app"
  # Finder ve Dock yeni simgeyi hemen görsün
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "/Applications/$APP_NAME.app"
  echo "Kuruldu: /Applications/$APP_NAME.app"
fi
