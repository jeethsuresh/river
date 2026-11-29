#!/usr/bin/env bash
set -euo pipefail

: "${IOS_DISTRIBUTION_P12_BASE64:?Set IOS_DISTRIBUTION_P12_BASE64 in the ios-release environment}"
: "${IOS_DISTRIBUTION_P12_PASSWORD:?Set IOS_DISTRIBUTION_P12_PASSWORD in the ios-release environment}"
: "${IOS_PROVISIONING_PROFILE_BASE64:?Set IOS_PROVISIONING_PROFILE_BASE64 in the ios-release environment}"
: "${IOS_NOTIFICATION_PROVISIONING_PROFILE_BASE64:?Set IOS_NOTIFICATION_PROVISIONING_PROFILE_BASE64 in the ios-release environment}"
: "${RIVER_IOS_VERSION:?Expected the release version}"
: "${RIVER_IOS_BUILD:?Expected the release build number}"

bundle=cool.gravitas.river
umask 077
work=$(mktemp -d "$RUNNER_TEMP/river-ios.XXXXXX")
keychain="$work/signing.keychain-db"
project=client/ios/Runner.xcodeproj/project.pbxproj
profile_to_remove=
notification_profile_to_remove=
original_keychains=()
while IFS='"' read -r _ path _; do
  original_keychains+=("$path")
done < <(security list-keychains -d user)

cleanup() {
  if [[ -f "$work/project.pbxproj" ]]; then
    cp "$work/project.pbxproj" "$project"
  fi
  if [[ -n "$profile_to_remove" ]]; then
    rm -f "$profile_to_remove"
  fi
  if [[ -n "$notification_profile_to_remove" ]]; then
    rm -f "$notification_profile_to_remove"
  fi
  if [[ -f "$keychain" ]]; then
    security list-keychains -d user -s "${original_keychains[@]}"
    security delete-keychain "$keychain"
  fi
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '%s' "$IOS_PROVISIONING_PROFILE_BASE64" | base64 --decode > "$work/river.mobileprovision"
printf '%s' "$IOS_DISTRIBUTION_P12_BASE64" | base64 --decode > "$work/distribution.p12"
printf '%s' "$IOS_NOTIFICATION_PROVISIONING_PROFILE_BASE64" | base64 --decode > "$work/notification.mobileprovision"
unset IOS_PROVISIONING_PROFILE_BASE64 IOS_NOTIFICATION_PROVISIONING_PROFILE_BASE64 IOS_DISTRIBUTION_P12_BASE64
security cms -D -i "$work/river.mobileprovision" -o "$work/profile.plist"
security cms -D -i "$work/notification.mobileprovision" -o "$work/notification-profile.plist"

team=$(plutil -extract TeamIdentifier.0 raw "$work/profile.plist")
uuid=$(plutil -extract UUID raw "$work/profile.plist")
[[ "$team" =~ ^[A-Z0-9]{10}$ && "$uuid" =~ ^[A-Fa-f0-9-]{36}$ ]]
notification_uuid=$(plutil -extract UUID raw "$work/notification-profile.plist")
[[ "$notification_uuid" =~ ^[A-Fa-f0-9-]{36}$ ]]
python3 - "$team" "$work/profile.plist" "$work/notification-profile.plist" <<'PYPROFILES'
import datetime
import fnmatch
import plistlib
import sys
team = sys.argv[1]
certificates = []
for path, bundle in zip(sys.argv[2:], ['cool.gravitas.river', 'cool.gravitas.river.NotificationService']):
    with open(path, 'rb') as source:
        profile = plistlib.load(source)
    entitlements = profile['Entitlements']
    certificates.append(set(profile['DeveloperCertificates']))
    assert 'iOS' in profile.get('Platform', []), 'Use iOS profiles'
    assert profile['TeamIdentifier'] == [team], 'Use the same team for both profiles'
    assert entitlements['application-identifier'] == team + '.' + bundle, 'Incorrect profile bundle ID'
    assert 'ProvisionedDevices' not in profile and not profile.get('ProvisionsAllDevices'), 'Use App Store distribution profiles'
    assert profile['ExpirationDate'] > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None), 'Expired profile'
    assert 'group.cool.gravitas.river' in entitlements.get('com.apple.security.application-groups', []), 'Assign the River App Group to both profiles'
    assert any(fnmatch.fnmatchcase(team + '.cool.gravitas.river', group)
               for group in entitlements.get('keychain-access-groups', [])), 'The profile must allow River shared Keychain access'
assert certificates[0] & certificates[1], 'Use the same distribution certificate for both targets'
PYPROFILES
plist_buddy=/usr/libexec/PlistBuddy
if [[ $("$plist_buddy" -c 'Print :Entitlements:application-identifier' "$work/profile.plist") != "$team.$bundle" ||
      $(plutil -extract Entitlements.aps-environment raw "$work/profile.plist") != production ]] ||
      plutil -extract ProvisionedDevices xml1 -o /dev/null "$work/profile.plist" 2>/dev/null ||
      [[ $(plutil -extract ProvisionsAllDevices raw "$work/profile.plist" 2>/dev/null || true) == true ]]; then
  echo 'Use a River App Store provisioning profile with production APNs.' >&2
  exit 1
fi

password=$(openssl rand -hex 32)
security create-keychain -p "$password" "$keychain"
security set-keychain-settings -lut 3600 "$keychain"
security unlock-keychain -p "$password" "$keychain"
security import "$work/distribution.p12" -k "$keychain" -P "$IOS_DISTRIBUTION_P12_PASSWORD" -T /usr/bin/codesign
unset IOS_DISTRIBUTION_P12_PASSWORD
rm -f "$work/distribution.p12"
security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain"
security find-identity -v -p codesigning "$keychain" | grep -F '"Apple Distribution:'
security list-keychains -d user -s "$keychain" "${original_keychains[@]}"

profile_dir="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
mkdir -p "$profile_dir"
profile_path="$profile_dir/$uuid.mobileprovision"
if [[ ! -e "$profile_path" ]]; then
  profile_to_remove=$profile_path
  cp "$work/river.mobileprovision" "$profile_path"
else
  cmp "$work/river.mobileprovision" "$profile_path"
fi

notification_profile_path="$profile_dir/$notification_uuid.mobileprovision"
if [[ ! -e "$notification_profile_path" ]]; then
  notification_profile_to_remove=$notification_profile_path
  cp "$work/notification.mobileprovision" "$notification_profile_path"
else
  cmp "$work/notification.mobileprovision" "$notification_profile_path"
fi

# Sign the app and extension with the original permanent distribution key.
# Pods and Swift packages retain their own signing settings.
cp "$project" "$work/project.pbxproj"
ruby -rxcodeproj - "$team" "$uuid" "$notification_uuid" <<'RUBY'
team, profile, notification_profile = ARGV
project = Xcodeproj::Project.open('client/ios/Runner.xcodeproj')
{'Runner' => profile, 'NotificationService' => notification_profile}.each do |name, identifier|
  target = project.targets.find { |candidate| candidate.name == name }
  raise "Missing signing target #{name}" unless target
  release = target.build_configurations.find { |config| config.name == 'Release' }
  release.build_settings.update(
    'CODE_SIGN_STYLE' => 'Manual',
    'CODE_SIGN_IDENTITY[sdk=iphoneos*]' => 'Apple Distribution',
    'DEVELOPMENT_TEAM' => team,
    'PROVISIONING_PROFILE_SPECIFIER' => identifier
  )
end
project.save
RUBY

env -i PATH="$PATH" HOME="$HOME" USER="$USER" TMPDIR="$TMPDIR" LANG=en_US.UTF-8 \
  xcodebuild -workspace client/ios/Runner.xcworkspace -scheme Runner -configuration Release \
  -destination 'generic/platform=iOS' -archivePath "$work/River.xcarchive" \
  -derivedDataPath "$work/derived" -clonedSourcePackagesDirPath "$PWD/client/build/ios/SourcePackages" \
  -disableAutomaticPackageResolution archive

python3 - "$work/export.plist" "$bundle" "$team" "$uuid" "$notification_uuid" <<'PY'
import plistlib
import sys

path, bundle, team, profile, notification_profile = sys.argv[1:]
with open(path, 'wb') as destination:
    plistlib.dump({
        'method': 'app-store-connect',
        'destination': 'export',
        'signingStyle': 'manual',
        'signingCertificate': 'Apple Distribution',
        'provisioningProfiles': {bundle: profile, bundle + '.NotificationService': notification_profile},
        'teamID': team,
        'manageAppVersionAndBuildNumber': False,
    }, destination)
PY
xcodebuild -exportArchive -archivePath "$work/River.xcarchive" \
  -exportOptionsPlist "$work/export.plist" -exportPath "$work/export"

set -- "$work/export/"*.ipa
[[ $# == 1 && -f "$1" ]]
ditto -x -k "$1" "$work/ipa"
app="$work/ipa/Payload/Runner.app"
info="$app/Info.plist"
[[ $(plutil -extract CFBundleIdentifier raw "$info") == "$bundle" ]]
[[ $(plutil -extract CFBundleShortVersionString raw "$info") == "$RIVER_IOS_VERSION" ]]
[[ $(plutil -extract CFBundleVersion raw "$info") == "$RIVER_IOS_BUILD" ]]
[[ $(plutil -extract ITSAppUsesNonExemptEncryption raw -expect bool "$info") == false ]]
codesign --verify --deep --strict "$app"
codesign --display --xml --entitlements - "$app" > "$work/entitlements.plist"
[[ $(plutil -extract aps-environment raw "$work/entitlements.plist") == production ]]
extension="$app/PlugIns/NotificationService.appex"
[[ -d "$extension" ]]
[[ $(plutil -extract CFBundleIdentifier raw "$extension/Info.plist") == "$bundle.NotificationService" ]]
[[ $(plutil -extract CFBundleShortVersionString raw "$extension/Info.plist") == "$RIVER_IOS_VERSION" ]]
[[ $(plutil -extract CFBundleVersion raw "$extension/Info.plist") == "$RIVER_IOS_BUILD" ]]
codesign --display --xml --entitlements - "$extension" > "$work/extension-entitlements.plist"
python3 - "$team" "$work/entitlements.plist" "$work/extension-entitlements.plist" <<'PYVERIFY'
import plistlib
import sys
team = sys.argv[1]
for path in sys.argv[2:]:
    with open(path, 'rb') as source:
        entitlements = plistlib.load(source)
    assert 'group.cool.gravitas.river' in entitlements['com.apple.security.application-groups']
    assert team + '.cool.gravitas.river' in entitlements['keychain-access-groups']
PYVERIFY
mv "$1" "$RUNNER_TEMP/river-testflight.ipa"
