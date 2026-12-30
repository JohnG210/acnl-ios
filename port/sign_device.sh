#!/bin/bash
# Sign device/ACNL.app (made by build_host.py device) with your own Apple Development identity and provisioning profile.
# usage: TEAM_ID=... SIGN_IDENTITY=... PROFILE=path/to/profile.mobileprovision bash port/sign_device.sh
# Run it from a terminal in your logged-in session (codesign cannot reach the login keychain over SSH).
set -euo pipefail
: "${TEAM_ID:?}" "${SIGN_IDENTITY:?}" "${PROFILE:?}"
cd "$(dirname "$0")/.."
APP=device/ACNL.app
cp "$PROFILE" "$APP/embedded.mobileprovision"
cat > device/entitlements.plist <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>application-identifier</key><string>$TEAM_ID.dev.acnlport.dev</string>
  <key>com.apple.developer.team-identifier</key><string>$TEAM_ID</string>
  <key>get-task-allow</key><true/>
</dict></plist>
PL
codesign --force --sign "$SIGN_IDENTITY" --entitlements device/entitlements.plist --generate-entitlement-der "$APP"
codesign --verify --strict "$APP"
echo "signed $APP; install with: xcrun devicectl device install app --device <udid> $APP"
