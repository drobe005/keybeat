#!/bin/zsh
# Builds KeyBeat.app next to this script.
#   ./build.sh           build only
#   ./build.sh install   build, copy to /Applications, and launch it from there
set -e
cd "$(dirname "$0")"
APP=KeyBeat.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macos14.2 \
  Sources/*.swift -o "$APP/Contents/MacOS/KeyBeat"

# Sign with your Apple Development certificate when there is one, so macOS keeps the audio
# permission across rebuilds. Falls back to an ad-hoc signature (permission is asked again per build).
IDENTITY=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
if [[ -n "$IDENTITY" ]] && codesign --force --sign "$IDENTITY" "$APP" 2>/dev/null; then
  echo "Signed with Apple Development certificate"
else
  codesign --force --sign - "$APP"
  echo "Signed ad hoc"
fi
echo "Built $(pwd)/$APP"

if [[ "$1" == "install" ]]; then
  pkill -TERM -x KeyBeat 2>/dev/null && sleep 1 || true
  rm -rf /Applications/KeyBeat.app
  cp -R "$APP" /Applications/KeyBeat.app
  open /Applications/KeyBeat.app
  echo "Installed and launched /Applications/KeyBeat.app"
fi
