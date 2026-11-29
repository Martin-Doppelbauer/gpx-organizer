#!/bin/zsh
# Builds GPX Organizer.app (Apple Silicon, ad-hoc signed) into ./dist
# With APPSTORE=1 (see appstore.sh) the Mac App Store variant: App Sandbox, compiled with -DAPPSTORE, into ./dist/appstore
set -e
cd "$(dirname "$0")"
if [[ -n "${APPSTORE:-}" ]]; then
  OUT="dist/appstore"; SWIFTFLAGS=(-Xswiftc -DAPPSTORE --scratch-path .build-appstore)
  BUNDLE_ID="${BUNDLE_ID:-org.gpxorganizer.GPXOrganizer}"
else
  OUT="dist"; SWIFTFLAGS=()
  BUNDLE_ID="org.gpxorganizer.GPXOrganizer"
fi
VERSION="$(cat VERSION 2>/dev/null || echo 0.1.0)"
swift build -c release --arch arm64 $SWIFTFLAGS
APP="$OUT/GPX Organizer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --arch arm64 $SWIFTFLAGS --show-bin-path)/GPXOrganizer" "$APP/Contents/MacOS/GPXOrganizer"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp LICENSE "$APP/Contents/Resources/LICENSE"
# texts per language: Resources/Localization/<language>.lproj/ (Localizable.strings, and README.md / UserGuide.md in that language)
LANGS=("en")
for d in Resources/Localization/*.lproj(N); do
  l="${d:t:r}"
  cp -R "$d" "$APP/Contents/Resources/"
  [[ "$l" != "en" ]] && LANGS+=("$l")
done
# English: the help texts of the project are the English ones
mkdir -p "$APP/Contents/Resources/en.lproj"
cp README.md Resources/UserGuide.md "$APP/Contents/Resources/en.lproj/"
LOCALIZATIONS=""
for l in $LANGS; do LOCALIZATIONS="$LOCALIZATIONS<string>$l</string>"; done
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
 <key>CFBundleDevelopmentRegion</key><string>en</string>
 <key>CFBundleLocalizations</key><array>$LOCALIZATIONS</array>
 <key>CFBundleName</key><string>GPX Organizer</string>
 <key>CFBundleDisplayName</key><string>GPX Organizer</string>
 <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
 <key>CFBundleIconFile</key><string>AppIcon</string>
 <key>CFBundleExecutable</key><string>GPXOrganizer</string>
 <key>CFBundlePackageType</key><string>APPL</string>
 <key>CFBundleShortVersionString</key><string>$VERSION</string>
 <key>CFBundleVersion</key><string>$VERSION</string>
 <key>NSHumanReadableCopyright</key><string>© 2026 Martin Doppelbauer</string>
 <key>LSApplicationCategoryType</key><string>public.app-category.navigation</string>
 <key>ITSAppUsesNonExemptEncryption</key><false/>
 <key>LSMinimumSystemVersion</key><string>14.0</string>
 <key>NSHighResolutionCapable</key><true/>
 <key>NSPrincipalClass</key><string>NSApplication</string>
 <key>CFBundleDocumentTypes</key><array><dict>
   <key>CFBundleTypeName</key><string>GPX</string><key>CFBundleTypeRole</key><string>Viewer</string>
   <key>LSHandlerRank</key><string>Alternate</string>
   <key>CFBundleTypeExtensions</key><array><string>gpx</string></array></dict></array>
</dict></plist>
PLIST
# A fixed signing identity (when the Developer ID certificate is in the keychain) keeps the keychain entries of the program readable
# across builds; an ad-hoc signature changes with every build, and macOS then asks for the keychain password again each time.
ID="${SIGN_ID:-$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)}"
if [[ -n "${APPSTORE:-}" ]]; then
  # Mac App Store: App Sandbox. With a provisioning profile (PROFILE) and the team (TEAM_ID) the signature carries the identifiers that the
  # store needs; without them the app is only signed for a local sandbox test.
  ENT="$OUT/GPXOrganizer.entitlements"
  cp GPXOrganizer.entitlements "$ENT"
  if [[ -n "${PROFILE:-}" && -n "${TEAM_ID:-}" ]]; then
    cp "$PROFILE" "$APP/Contents/embedded.provisionprofile"
    xattr -cr "$APP"                                    # the downloaded profile carries com.apple.quarantine, which the store refuses
    /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $TEAM_ID.$BUNDLE_ID" -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$ENT"
  fi
  codesign --force --sign "${APP_SIGN:-${ID:--}}" --entitlements "$ENT" "$APP"
else
  codesign --force --deep --sign "${ID:--}" "$APP"
fi
# make Finder / Launch Services pick up the (new) icon instead of a cached generic one
touch "$APP/Contents/Resources/AppIcon.icns" "$APP/Contents/Info.plist" "$APP"
LSR=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
[ -x "$LSR" ] && "$LSR" -f -R -trusted "$APP" >/dev/null 2>&1
echo "Built: $APP"
