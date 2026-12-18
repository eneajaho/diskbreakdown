#!/bin/bash
# Build a notarized DiskBreakdown DMG (app and DMG both notarized and stapled) that opens on any Mac without warnings (no App Store needed).
#
#   bash scripts/release.sh          # archive -> Developer ID export -> notarize + staple the app -> DMG -> notarize + staple the DMG -> check
#   SKIP_NOTARIZE=1 bash scripts/release.sh   # everything except Apple's check (the DMG will warn on other Macs)
#   ALLOW_DIRTY=1 bash scripts/release.sh     # build even with uncommitted changes (never for a published release)
#   SKIP_LAYOUT_AUDIT=1 bash scripts/release.sh   # skip scripts/layout-audit.sh (pages that grow the window past the screen)
#
# One-time setup (only the account holder can do these):
#   0. Copy Config/Local.xcconfig.example to Config/Local.xcconfig and set your team ID and bundle ID prefix.
#   1. Xcode > Settings > Accounts > (your team) > Manage Certificates > + > "Developer ID Application".
#   2. Save notarization credentials in the keychain under the profile name "diskbreakdown-notary":
#        xcrun notarytool store-credentials diskbreakdown-notary --apple-id <apple id> --team-id <team id>
#      It asks for an app-specific password (make one at account.apple.com > Sign-In and Security).
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
cd "$HERE"
PROFILE="${NOTARY_PROFILE:-diskbreakdown-notary}"

# A release is built from one commit and nothing else, so the DMG matches the tagged source.
if [[ -n "$(git status --porcelain --untracked-files=normal)" && "${ALLOW_DIRTY:-0}" != "1" ]]; then
  echo "error: the working tree has uncommitted or untracked changes; commit or stash them (or ALLOW_DIRTY=1 for a test build)" >&2
  git status --short >&2
  exit 2
fi
COMMIT="$(git rev-parse HEAD)"

# A page that asks for more room than the window has grows it past the screen (three times in 0.2.x): check first.
if [[ "${SKIP_LAYOUT_AUDIT:-0}" != "1" ]]; then
  echo "== layout audit"
  bash scripts/layout-audit.sh
fi
echo "== building from commit $COMMIT$([[ -n "$(git status --porcelain)" ]] && echo " (with uncommitted changes)")"

TEAM_ID="$(sed -nE 's/^DEVELOPMENT_TEAM *= *([A-Z0-9]{10}).*/\1/p' Config/Local.xcconfig 2>/dev/null | head -1)"
VERSION="$(sed -nE 's/^    MARKETING_VERSION: *"?([0-9.]+)"?.*/\1/p' project.yml | head -1)"
[[ -n "$TEAM_ID" ]] || { echo "error: no DEVELOPMENT_TEAM in Config/Local.xcconfig (copy Config/Local.xcconfig.example)" >&2; exit 2; }
[[ -n "$VERSION" ]] || { echo "error: MARKETING_VERSION missing in project.yml" >&2; exit 2; }

IDENTITY="$(security find-identity -v -p codesigning | grep "Developer ID Application" | grep "($TEAM_ID)" | head -1 | sed -E 's/.*"(.*)"/\1/' || true)"
if [[ -z "$IDENTITY" ]]; then
  echo "error: no 'Developer ID Application' certificate for team $TEAM_ID in the keychain." >&2
  echo "       Create it in Xcode > Settings > Accounts > Manage Certificates > + > Developer ID Application." >&2
  exit 2
fi
if [[ "${SKIP_NOTARIZE:-0}" != "1" ]] && ! xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null 2>&1; then
  echo "error: no notarization credentials saved as '$PROFILE'. Run:" >&2
  echo "       xcrun notarytool store-credentials $PROFILE --apple-id <apple id> --team-id $TEAM_ID" >&2
  exit 2
fi

OUT="build/release/$VERSION"
ARCHIVE="$OUT/DiskBreakdown.xcarchive"
rm -rf "$OUT"
mkdir -p "$OUT"

echo "== generate project"
xcodegen generate -q

echo "== archive $VERSION"
xcodebuild archive -project DiskBreakdown.xcodeproj -scheme DiskBreakdown -configuration Release \
  -destination 'generic/platform=macOS' -archivePath "$ARCHIVE" -allowProvisioningUpdates -quiet

echo "== export (Developer ID)"
cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
</dict></plist>
PLIST
xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportOptionsPlist "$OUT/ExportOptions.plist" \
  -exportPath "$OUT/export" -allowProvisioningUpdates -quiet
APP="$OUT/export/DiskBreakdown.app"
codesign --verify --deep --strict "$APP"
SIGNATURE="$(codesign -dvv "$APP" 2>&1)"
grep -q "Authority=Developer ID Application" <<<"$SIGNATURE" && grep -Eq "flags=.*runtime" <<<"$SIGNATURE" \
  || { echo "error: the app is not signed with Developer ID and the hardened runtime" >&2; exit 1; }

if [[ "${SKIP_NOTARIZE:-0}" != "1" ]]; then
  # The app gets its own ticket, so a copy dragged out of the DMG also opens on a Mac with no internet.
  echo "== notarize the app (Apple scans it; usually a few minutes)"
  ditto -c -k --keepParent "$APP" "$OUT/DiskBreakdown-app.zip"
  xcrun notarytool submit "$OUT/DiskBreakdown-app.zip" --keychain-profile "$PROFILE" --wait
  xcrun stapler staple "$APP"
  spctl --assess --type execute -v "$APP"
  rm "$OUT/DiskBreakdown-app.zip"
fi

echo "== DMG"
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
# ditto keeps the signature's extended attributes and the stapled ticket exactly; cp -R may not.
ditto "$APP" "$STAGE/DiskBreakdown.app"
codesign --verify --deep --strict "$STAGE/DiskBreakdown.app"
if [[ "${SKIP_NOTARIZE:-0}" != "1" ]]; then
  xcrun stapler validate "$STAGE/DiskBreakdown.app"
fi
ln -s /Applications "$STAGE/Applications"
DMG="$OUT/DiskBreakdown-$VERSION.dmg"
hdiutil create -volname "DiskBreakdown $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" -quiet
codesign --sign "$IDENTITY" --timestamp "$DMG"

if [[ "${SKIP_NOTARIZE:-0}" != "1" ]]; then
  echo "== notarize the DMG"
  xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
  xcrun stapler staple "$DMG"
  echo "== Gatekeeper check"
  spctl --assess --type open --context context:primary-signature -v "$DMG"
fi

# The website links to releases/latest/download/DiskBreakdown.dmg, so every release also carries that name.
cp "$DMG" "$OUT/DiskBreakdown.dmg"

echo "done: $HERE/$DMG (and $HERE/$OUT/DiskBreakdown.dmg) from commit $COMMIT"
echo "publish with (a full commit hash; GitHub rejects a short one):"
echo "  gh release create v$VERSION --target $COMMIT --title \"DiskBreakdown $VERSION\" \\"
echo "    \"$OUT/DiskBreakdown-$VERSION.dmg\" \"$OUT/DiskBreakdown.dmg\""
