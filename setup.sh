#!/bin/zsh
# Builds the phone app and the Mac app, then installs both.
#   ./setup.sh               build and install
#   ./setup.sh --build-only  build without installing or restarting anything
#   TEAM_ID=XXXXXXXXXX ./setup.sh   sign with a different Apple Developer team
set -euo pipefail
cd "${0:A:h}"

build_only=false
[[ "${1:-}" == "--build-only" ]] && build_only=true
fail() { print -u2 "error: $1"; exit 1 }
app=/Applications/TetherCam.app

# Tools
xcodebuild -version >/dev/null 2>&1 || fail "Install Xcode, open it once, then run: sudo xcode-select -s /Applications/Xcode.app"
command -v xcodegen >/dev/null || fail "xcodegen is missing. Run: brew install xcodegen"
export JAVA_HOME="${JAVA_HOME:-/Applications/Android Studio.app/Contents/jbr/Contents/Home}"
[[ -x "$JAVA_HOME/bin/java" ]] || fail "No Java found. Install Android Studio, or set JAVA_HOME to a JDK 17 or newer."
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
[[ -d "$sdk" ]] || fail "No Android SDK at $sdk. Open Android Studio once to install it, or set ANDROID_HOME."
export ANDROID_HOME="$sdk"

# The phone app comes first, because the Mac app carries a copy of it.
print "Building the phone app…"
(cd android && ./gradlew -q :app:assembleDebug)
apk=android/app/build/outputs/apk/debug/app-debug.apk
[[ -f $apk ]] || fail "The phone app wasn't built."

print "Building the Mac app…"
mkdir -p mac/Bundled
cp $apk mac/Bundled/TetherCam.apk
cp "$sdk/platform-tools/adb" mac/Bundled/adb
cp "$sdk/platform-tools/NOTICE.txt" mac/Bundled/adb-NOTICE.txt
(cd mac && xcodegen -q)
log=$(mktemp)
team=()
[[ -n "${TEAM_ID:-}" ]] && team=(DEVELOPMENT_TEAM="$TEAM_ID")
if ! xcodebuild -project mac/TetherCam.xcodeproj -scheme TetherCam -configuration Debug \
    -derivedDataPath mac/build -allowProvisioningUpdates -allowProvisioningDeviceRegistration \
    $team build >$log 2>&1; then
  grep "error:" $log | sort -u >&2 || tail -20 $log >&2
  fail "The Mac app didn't build. Full log: $log"
fi
rm -f $log
built=mac/build/Build/Products/Debug/TetherCam.app
codesign --verify --deep --strict $built
if $build_only; then print "Built $built"; exit 0; fi

print "Installing the Mac app…"
if pgrep -f "$app/Contents/MacOS/TetherCam" >/dev/null; then
  osascript -e 'quit app id "dev.tethercam.mac"'
  for _ in {1..20}; do pgrep -f "$app/Contents/MacOS/TetherCam" >/dev/null || break; sleep 0.5; done
fi
rm -rf "$app"
ditto $built "$app"

adb="$sdk/platform-tools/adb"
phones=()
[[ -x "$adb" ]] && phones=(${(f)"$("$adb" devices | awk '$2 == "device" && $1 !~ /:|^emulator-/ {print $1}')"})
if (( ${#phones} == 1 )); then
  print "Installing the phone app…"
  "$adb" -s $phones[1] install -r $apk || print -u2 "The phone app wasn't installed. See Troubleshooting in AGENTS.md."
else
  print "No single authorized phone found. Connect it and use Install on Phone in TetherCam."
fi

open "$app"
print "Done. On first use, click Install Virtual Camera in TetherCam and approve it in System Settings."
