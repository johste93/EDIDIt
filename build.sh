#!/usr/bin/env bash
# Builds EDIDIt.app into ./build and signs it for this Mac only (ad-hoc).
# Run ./build.sh --install to also copy it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

app="build/EDIDIt.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/EDIDIt "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
codesign --force --sign - "$app"
echo "Built $app"

if [[ "${1:-}" == "--install" ]]; then
  mkdir -p ~/Applications
  rm -rf ~/Applications/EDIDIt.app
  cp -R "$app" ~/Applications/
  echo "Installed ~/Applications/EDIDIt.app"
fi
