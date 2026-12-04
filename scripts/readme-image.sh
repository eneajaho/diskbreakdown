#!/bin/bash
# Rebuilds docs/readme-light.png and docs/readme-dark.png from sample data (no real folders are read):
# a Debug build captures its own windows, then make-readme-image.swift lays them out.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"
DD="build/readme/DerivedData"
SHOTS="build/readme/captures"
rm -rf "$SHOTS"
xcodegen generate -q
xcodebuild build -project DiskBreakdown.xcodeproj -scheme DiskBreakdown -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath "$DD" -quiet
APP="$DD/Build/Products/Debug/DiskBreakdown.app"
open -n -W "$APP" --args --export-snapshots "$HERE/$SHOTS" --window
swift scripts/make-readme-image.swift "$SHOTS" "$APP" docs
