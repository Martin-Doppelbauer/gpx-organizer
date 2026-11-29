#!/bin/zsh
# Builds the Mac App Store package of GPX Organizer (App Sandbox) and checks it.
#
#   TEAM_ID="ABCDE12345" \
#   APP_SIGN="Apple Distribution: Your Name (ABCDE12345)" \
#   INSTALLER_SIGN="3rd Party Mac Developer Installer: Your Name (ABCDE12345)" \
#   PROFILE="$HOME/Downloads/GPX_Organizer_MacAppStore.provisionprofile" \
#   ./appstore.sh
#
# Needs (developer.apple.com → Certificates, Identifiers & Profiles): an App ID with the bundle id (BUNDLE_ID, default
# org.gpxorganizer.GPXOrganizer), the certificates "Apple Distribution" (or "Mac App Distribution") and "Mac Installer Distribution",
# and a "Mac App Store" provisioning profile for the App ID. See APPSTORE.md.
set -euo pipefail
cd "$(dirname "$0")"
for v in TEAM_ID APP_SIGN INSTALLER_SIGN PROFILE; do
  if [[ -z "${(P)v:-}" ]]; then echo "Set $v (see the top of this script and APPSTORE.md). Signing identities found:"; security find-identity -v | grep -i "distribution\|installer\|3rd" || echo "  none"; exit 1; fi
done
VERSION="$(cat VERSION)"
export APPSTORE=1
./build_app.sh
APP="dist/appstore/GPX Organizer.app"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -d --entitlements - "$APP" 2>&1 | grep -E "app-sandbox|application-identifier|device.usb" || true
PKG="dist/appstore/GPX-Organizer-$VERSION.pkg"
productbuild --component "$APP" /Applications --sign "$INSTALLER_SIGN" "$PKG"
echo "Done: $PKG"
echo "Check:  xcrun altool --validate-app -f \"$PKG\" -t macos -u <apple-id> -p <app-specific-password>"
echo "Upload: with the Transporter app (App Store), or xcrun altool --upload-app … (same options)"
