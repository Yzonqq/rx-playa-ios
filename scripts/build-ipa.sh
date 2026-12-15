#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
xcodebuild -version
command -v xcodegen >/dev/null || brew install xcodegen
plutil -lint Info.plist
xcodegen generate --spec project.yml
test -f RXPlaya.xcodeproj/xcshareddata/xcschemes/RXPlaya.xcscheme
python3 scripts/check-project.py
mkdir -p build
work=$(mktemp -d "$PWD/build/ipa.XXXXXX")
trap 'rm -rf "$work"' EXIT
google_scheme="com.rentalx.playa.google-unconfigured"
if [[ -n "${GOOGLE_IOS_CLIENT_ID:-}" ]]; then
  [[ "$GOOGLE_IOS_CLIENT_ID" =~ ^[A-Za-z0-9-]+[.]apps[.]googleusercontent[.]com$ ]] || {
    echo 'Invalid Google iOS client ID' >&2
    exit 1
  }
  google_scheme="com.googleusercontent.apps.${GOOGLE_IOS_CLIENT_ID%.apps.googleusercontent.com}"
fi
backend="${RX_MUSIC_BACKEND:-https://playa-listen-together.onrender.com}"
if [[ -n "$backend" && "$backend" != https://* ]]; then
  echo 'RX_MUSIC_BACKEND must be empty or HTTPS' >&2
  exit 1
fi
xcodebuild build -project RXPlaya.xcodeproj -scheme RXPlaya -configuration Release \
  -destination 'generic/platform=iOS' -sdk iphoneos -derivedDataPath "$PWD/build/Device" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  ONLY_ACTIVE_ARCH=NO ARCHS=arm64 \
  "YOUTUBE_API_KEY=${YOUTUBE_API_KEY:-}" \
  "SPOTIFY_CLIENT_ID=${SPOTIFY_CLIENT_ID:-}" \
  "GOOGLE_IOS_CLIENT_ID=${GOOGLE_IOS_CLIENT_ID:-}" \
  "GOOGLE_REVERSED_CLIENT_ID=$google_scheme" \
  "VK_AUDIO_CLIENT_ID=${VK_AUDIO_CLIENT_ID:-}" \
  "SOUNDCLOUD_PUBLIC_CLIENT_ID=${SOUNDCLOUD_PUBLIC_CLIENT_ID:-}" \
  "YANDEX_MUSIC_OAUTH_CLIENT_ID=${YANDEX_MUSIC_OAUTH_CLIENT_ID:-}" \
  "RX_MUSIC_BACKEND=$backend" \
  "YANDEX_MUSIC_CLIENT=${YANDEX_MUSIC_CLIENT:-YandexMusicAndroid/24023621}"
app="$PWD/build/Device/Build/Products/Release-iphoneos/RXPlaya.app"
test -x "$app/RXPlaya"
xcrun lipo "$app/RXPlaya" -verify_arch arm64
plutil -lint "$app/Info.plist"
python3 scripts/check-project.py "$app" "$PWD/build/Device"
mkdir "$work/Payload"
ditto "$app" "$work/Payload/RXPlaya.app"
(cd "$work" && /usr/bin/zip -qry RXPlaya-iOS.ipa Payload)
unzip -tq "$work/RXPlaya-iOS.ipa"
unzip -Z1 "$work/RXPlaya-iOS.ipa" | grep -Fx 'Payload/RXPlaya.app/RXPlaya'
mv -f "$work/RXPlaya-iOS.ipa" "$PWD/build/RXPlaya-iOS.ipa"
