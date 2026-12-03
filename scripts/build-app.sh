#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
if [[ ! -x .runtime/whisper-cli ]]; then bash scripts/build-whisper.sh; fi
swift build -c release -j 2
APP="$ROOT/dist/LocalScribe.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Licenses"
cp .build/release/LocalScribe "$APP/Contents/MacOS/LocalScribe"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp .runtime/whisper-cli "$APP/Contents/Resources/whisper-cli"
cp .runtime/whisper-version.json "$APP/Contents/Resources/whisper-version.json"
cp -f licenses/* "$APP/Contents/Resources/Licenses/"
if [[ ! -f Resources/AppIcon.icns ]]; then
    swift scripts/make-icon.swift .build/AppIcon.iconset
    iconutil -c icns .build/AppIcon.iconset -o Resources/AppIcon.icns
fi
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP/Contents/Resources/whisper-cli"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
if [[ "${1:-}" == "--install" ]]; then
    mkdir -p "$HOME/Applications"
    if [[ -e "$HOME/Applications/LocalScribe.app" ]]; then
        backup="$HOME/Applications/LocalScribe-previous-$(date +%Y%m%d-%H%M%S).app"
        mv "$HOME/Applications/LocalScribe.app" "$backup"
    fi
    ditto "$APP" "$HOME/Applications/LocalScribe.app"
    printf 'Installed: %s\n' "$HOME/Applications/LocalScribe.app"
else
    printf 'Built: %s\n' "$APP"
fi
