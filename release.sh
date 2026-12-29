#!/bin/zsh
# Builds the files people download, into dist/. Installs and publishes nothing.
#   NOTARY_PROFILE=name ./release.sh
#
# Needs, besides what setup.sh needs:
#   - a "Developer ID Application" certificate in the keychain
#   - a notarytool keychain profile: xcrun notarytool store-credentials <name>
#   - android/keystore.properties with storeFile, storePassword, keyAlias and keyPassword
# Keep a safe copy of the Android key: phones refuse updates signed with a different one.
set -euo pipefail
cd "${0:A:h}"

fail() { print -u2 "error: $1"; exit 1 }
: "${NOTARY_PROFILE:?Set it to the name of your notarytool keychain profile}"
[[ -f android/keystore.properties ]] || fail "android/keystore.properties is missing."
command -v xcodegen >/dev/null || fail "xcodegen is missing. Run: brew install xcodegen"
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
version=$(awk -F'"' '/MARKETING_VERSION:/ {print $2}' mac/project.yml)
team=${TEAM_ID:-$(awk '/DEVELOPMENT_TEAM:/ {print $2}' mac/project.yml)}
rm -rf dist
mkdir -p dist mac/Bundled mac/build

print "Building the phone app…"
(cd android && ./gradlew -q :app:assembleRelease)
cp android/app/build/outputs/apk/release/app-release.apk dist/TetherCam.apk
"$(ls -d $ANDROID_HOME/build-tools/*(/n) | tail -1)/apksigner" verify dist/TetherCam.apk

print "Building the Mac app…"
cp dist/TetherCam.apk mac/Bundled/TetherCam.apk
cp $ANDROID_HOME/platform-tools/adb mac/Bundled/adb
cp $ANDROID_HOME/platform-tools/NOTICE.txt mac/Bundled/adb-NOTICE.txt
(cd mac && xcodegen -q)
archive=mac/build/TetherCam.xcarchive
rm -rf $archive mac/build/export
xcodebuild -quiet -project mac/TetherCam.xcodeproj -scheme TetherCam -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath mac/build/release \
  -archivePath $archive -allowProvisioningUpdates DEVELOPMENT_TEAM=$team archive
cat > mac/build/export.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>developer-id</string>
<key>teamID</key><string>$team</string>
<key>signingStyle</key><string>automatic</string>
</dict></plist>
PLIST
xcodebuild -quiet -exportArchive -archivePath $archive -exportPath mac/build/export \
  -exportOptionsPlist mac/build/export.plist -allowProvisioningUpdates
app=mac/build/export/TetherCam.app
codesign --verify --deep --strict $app

notarize() {
  xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait | tee mac/build/notary.log
  grep -q "status: Accepted" mac/build/notary.log || fail "Apple didn't accept $1. See: xcrun notarytool log <id>"
}
print "Notarizing the Mac app…"
ditto -c -k --keepParent $app mac/build/TetherCam.zip
notarize mac/build/TetherCam.zip
xcrun stapler staple -q $app

print "Building the disk image…"
stage=mac/build/dmg
rm -rf $stage; mkdir -p $stage
ditto $app $stage/TetherCam.app
ln -s /Applications $stage/Applications
hdiutil create -quiet -volname TetherCam -srcfolder $stage -ov -format UDZO dist/TetherCam.dmg
codesign --force --timestamp --sign "Developer ID Application" dist/TetherCam.dmg
notarize dist/TetherCam.dmg
xcrun stapler staple -q dist/TetherCam.dmg

spctl -a -t exec -vv $app
spctl -a -t open --context context:primary-signature -vv dist/TetherCam.dmg
(cd dist && shasum -a 256 TetherCam.dmg TetherCam.apk > SHA256SUMS.txt)
print "Done: TetherCam $version is in dist/"
