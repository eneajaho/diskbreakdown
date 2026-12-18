#!/bin/bash
# Checks that no page, sheet or window asks for more room than the smallest window or a laptop screen has.
# A page that does grows the window past the screen: the sidebar jumps and the top of the page can't be reached.
# The usual cause is `.fixedSize(horizontal: false, vertical: true)` on text outside a List or ScrollView.
#
#   bash scripts/layout-audit.sh     # Debug build, sample data only (no real folders are read); a window opens briefly
#
# Writes build/layout-audit/: audit.txt (one line per page, state and sheet; "!!" marks a problem), layout.txt and
# captures of each page at 1000×680 and 900×600. Exits 1 when anything is marked.
set -euo pipefail
HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"
DD="build/readme/DerivedData"
OUT="$HERE/build/layout-audit"
rm -rf "$OUT"
xcodegen generate -q
xcodebuild build -project DiskBreakdown.xcodeproj -scheme DiskBreakdown -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$DD" -quiet
open -n -W "$DD/Build/Products/Debug/DiskBreakdown.app" --args --export-snapshots "$OUT" --window --pages
[[ -f "$OUT/audit.txt" ]] || { echo "error: the audit wrote no report ($OUT/audit.txt)" >&2; exit 1; }
if grep -q '^!!' "$OUT/audit.txt"; then
  echo "error: these pages or sheets ask for more room than the window or screen has:" >&2
  grep '^!!' "$OUT/audit.txt" | sed 's/ · window: .*//' >&2
  exit 1
fi
echo "layout audit: $(grep -c . "$OUT/audit.txt") checks, all fit ($OUT/audit.txt)"
