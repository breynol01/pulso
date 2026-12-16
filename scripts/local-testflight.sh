#!/usr/bin/env bash
# Fork: build Pulso on this Mac and upload it to TestFlight under our own team.
#
# Upstream ships from CI (.github/workflows/testflight.yml) with its own bundle id and signing
# bundle. This fork is public, so nothing team-specific lives in the repo: the team, bundle id and
# App Store Connect API key come from the environment. The archive uses automatic signing; the
# export re-signs manually with the local Apple Distribution identity and an installed App Store
# profile, because an App Manager key cannot use Apple's cloud-managed distribution certificate.
#
# Needs, from the environment:
#   ASC_KEY_ID, ASC_ISSUER_ID   App Store Connect API key (App Manager or above)
#   ASC_KEY_PATH                its .p8 (default ~/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8)
#   PULSO_TEAM_ID               Apple team id
#   PULSO_BUNDLE_ID             registered bundle id with an App Store Connect app record
#   PULSO_PROFILE               App Store profile name (default "Pulso App Store"), installed in
#                               ~/Library/Developer/Xcode/UserData/Provisioning Profiles
# plus the "Apple Distribution" identity in the login keychain.
#
#   SKIP_UPLOAD=1               archive and export only (the .ipa lands in the work folder)
#   MARKETING_VERSION=x.y.z     override the version shown in TestFlight
set -euo pipefail

cd "$(dirname "$0")/.."
: "${ASC_KEY_ID:?set ASC_KEY_ID}" "${ASC_ISSUER_ID:?set ASC_ISSUER_ID}"
: "${PULSO_TEAM_ID:?set PULSO_TEAM_ID}" "${PULSO_BUNDLE_ID:?set PULSO_BUNDLE_ID}"
key_path="${ASC_KEY_PATH:-$HOME/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8}"

fail() { echo "✗ $*" >&2; exit 1; }
pass() { echo "✓ $*"; }

[ -f "$key_path" ] || fail "No API key at $key_path."
security find-identity -v -p codesigning | grep -q "Apple Distribution" \
  || fail "No Apple Distribution identity in the keychain."

work="${WORK_DIR:-$(mktemp -d -t pulso-testflight)}"
mkdir -p "$work"
archive="$work/Pulso.xcarchive"
log="$work/xcodebuild.log"
echo "Work folder: $work"

# Build number: UTC minute stamp. Always increases, so no TestFlight lookup is needed.
build_number=$(date -u +%Y%m%d%H%M)

auth=(-allowProvisioningUpdates
      -authenticationKeyPath "$key_path"
      -authenticationKeyID "$ASC_KEY_ID"
      -authenticationKeyIssuerID "$ASC_ISSUER_ID")

overrides=(DEVELOPMENT_TEAM="$PULSO_TEAM_ID"
           PRODUCT_BUNDLE_IDENTIFIER="$PULSO_BUNDLE_ID"
           CURRENT_PROJECT_VERSION="$build_number"
           CODE_SIGN_STYLE=Automatic)
[ -n "${MARKETING_VERSION:-}" ] && overrides+=(MARKETING_VERSION="$MARKETING_VERSION")

xcodebuild archive -project Pulso.xcodeproj -scheme Pulso -configuration Release \
  -destination "generic/platform=iOS" -archivePath "$archive" \
  "${auth[@]}" "${overrides[@]}" >"$log" 2>&1 \
  || { grep -E 'error:' "$log" | sort -u | head -20 >&2; fail "archive failed; log: $log"; }
pass "Archived build $build_number."

# The shipped app must carry HealthKit, or Pulso reads nothing.
codesign -d --entitlements :- "$archive/Products/Applications/Pulso.app" 2>/dev/null \
  | grep -q "com.apple.developer.healthkit" || fail "Archive is missing the HealthKit entitlement."
pass "HealthKit entitlement present."

profile="${PULSO_PROFILE:-Pulso App Store}"
destination=upload
[ -n "${SKIP_UPLOAD:-}" ] && destination=export
cat >"$work/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>$destination</string>
  <key>teamID</key><string>$PULSO_TEAM_ID</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Apple Distribution</string>
  <key>provisioningProfiles</key><dict>
    <key>$PULSO_BUNDLE_ID</key><string>$profile</string>
  </dict>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict></plist>
EOF

xcodebuild -exportArchive -archivePath "$archive" -exportPath "$work/export" \
  -exportOptionsPlist "$work/ExportOptions.plist" "${auth[@]}" >>"$log" 2>&1 \
  || { grep -E 'error:' "$log" | sort -u | head -20 >&2; fail "export failed; log: $log"; }

if [ -n "${SKIP_UPLOAD:-}" ]; then
  pass "Exported (no upload): $work/export"
else
  pass "Uploaded build $build_number. TestFlight shows it once Apple finishes processing (~5-15 min)."
fi
