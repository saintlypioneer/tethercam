# Setup and maintenance guide

For a coding agent or a person setting TetherCam up on a new Mac, a new phone or both. Read [README.md](README.md) first for what it does.

## Rules

- Ask before restarting TetherCam: another app may be using the camera, and a restart interrupts its video.
- Never commit signing files, keystores, `android/keystore.properties`, `.env` files or `android/local.properties`.
- `mac/project.yml` is the source of the Xcode project. Never edit `.xcodeproj`; it's generated and ignored.

## Set up a new Mac

Steps marked **(person)** need the owner, because they involve a password, a sign-in or an approval on screen.

1. **(person)** Install Xcode from the App Store and open it once to finish its setup.
2. **(person)** In Xcode > Settings > Accounts, sign in with the Apple ID that belongs to the developer team in `mac/project.yml` (`DEVELOPMENT_TEAM`). A paid membership is required: free accounts can't sign system extensions. Xcode creates the certificate and profiles itself, so nothing needs copying from the old Mac.
3. **(person)** Install Android Studio and open it once, so it installs the Android SDK. Then make sure platform 36 is there:
   ```sh
   export JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
   ls ~/Library/Android/sdk/platforms
   ```
   If `android-36` is missing, add it in Android Studio > Settings > Languages & Frameworks > Android SDK.
4. Install xcodegen: `brew install xcodegen`
5. Set up the phone, below, and connect it.
6. Build and install:
   ```sh
   ./setup.sh
   ```
   This registers the new Mac and the app IDs `dev.tethercam.mac` and `dev.tethercam.mac.camera` with the developer team if needed. Use `./setup.sh --build-only` to check the build without installing.
7. **(person)** In TetherCam, click **Install Virtual Camera**. When macOS blocks it, open System Settings > General > Login Items & Extensions > Camera Extensions and turn TetherCam on.
8. **(person)** Allow camera access if macOS asks.

A different developer team needs its ID: `TEAM_ID=XXXXXXXXXX ./setup.sh`. If the app IDs are already taken by the old team, change the bundle IDs in `mac/project.yml` and `appID` and `extensionID` in `mac/Shared/Shared.swift` to match.

## Set up a new phone

1. **(person)** Turn on developer options: open About phone and tap Build number seven times. On Samsung phones it's under About phone > Software information.
2. **(person)** Turn on USB debugging in Developer options.
3. **(person)** Connect the phone by USB, unlock it and allow USB debugging for this Mac.
4. Check that it's listed as `device`: `~/Library/Android/sdk/platform-tools/adb devices`
5. Run `./setup.sh`, or click **Install on Phone** in TetherCam.
6. **(person)** Allow camera access when the phone app asks.
7. **(person)** Open the USB notification and choose **Webcam**. To connect in any USB mode, turn off "Connect only in webcam USB mode" in TetherCam.

Lenses, sizes and frame rates are read from the phone, so a different model needs no code changes. Only the Samsung SM-S947B with Android 17 has been tested.

## Check that it works

```sh
systemextensionsctl list | grep tethercam        # one line should say: activated enabled
system_profiler SPCameraDataType | grep TetherCam
~/Library/Android/sdk/platform-tools/adb shell dumpsys media.camera | grep -A3 "Active Camera Clients"
```

The last command lists `dev.tethercam.android` while the phone's camera is on. Finally, open Photo Booth or QuickTime Player, choose **TetherCam (Android USB)** and look for live video. A dark picture saying "Open TetherCam and connect your phone" means the extension works but gets no video.

## Change the code

- After changing anything in `mac/CameraExtension` or `mac/Shared`, raise `CURRENT_PROJECT_VERSION` in `mac/project.yml`. macOS keeps running the installed extension otherwise.
- The Mac app updates the extension at launch and reopens itself once, because a running app isn't told about a camera installed after it started.
- After changing the phone app, run `./setup.sh`. The Mac app offers to install the phone app only when it's missing, not when it's old.

### Make a release

1. Raise `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `mac/project.yml`, and `versionCode` and `versionName` in `android/app/build.gradle.kts`.
2. Run `NOTARY_PROFILE=<profile> ./release.sh`. Its first lines list what it needs. The files end up in `dist/`.
3. **(person)** Approve publishing them. Keep the names `TetherCam.dmg` and `TetherCam.apk`, because the download links depend on them.

Builds from `setup.sh` and `release.sh` use different Android keys. To switch a phone from one to the other, run `adb uninstall dev.tethercam.android` first.

### Things that were hard to find out

- `CFBundlePackageType` must be `SYSX` in the extension, or macOS says it doesn't belong to any extension category.
- The extension runs as another user in a sandbox. `client.signingID` reads "unknown" and signature checks fail, so it accepts video only from the program at `/Applications/TetherCam.app`. The app doesn't work from anywhere else or under another name.
- `consumeSampleBuffer` returns at once when no frame is waiting, so the extension has to poll it.
- Never show a pixel buffer in the preview that is also sent to the extension. Displaying it changes its metadata, and frames get lost with error -19649.
- HEVC and uncompressed frames carry timestamps from different phone clocks.
- The phone's socket accepts connections only from adb, because any app on the phone could otherwise open it.

### Protocol

The Mac opens `localabstract:tethercam` through the adb server on port 5037. Each message is a 4-byte big-endian length, a type byte and a body. The length counts the type byte and the body.

| Type | Direction | Body |
|---|---|---|
| 1 | both | JSON. Commands: `start`, `stop`, `controls`, `focusAt`, `keyframe`. Events: `hello`, `started`, `stats`, `orientation`, `error`. |
| 2 | to Mac | HEVC parameter sets, Annex B |
| 3 | to Mac | 8-byte time in ns, 1-byte keyframe flag, HEVC frame |
| 4 | to Mac | 8-byte time in ns, 2-byte width, 2-byte height, NV12 frame |

## Troubleshooting

| Problem | What to do |
|---|---|
| The camera is missing from every app after an update | macOS sometimes starts the new extension before the old one has quit. Raise `CURRENT_PROJECT_VERSION` and run `./setup.sh` again, or restart the Mac. |
| "No profiles found" or a signing error | Sign in to the right account in Xcode > Settings > Accounts, then run `./setup.sh` again. |
| `INSTALL_FAILED_UPDATE_INCOMPATIBLE` on the phone | The installed phone app was signed with another key, for example by a build from another Mac. Remove it with `adb uninstall dev.tethercam.android`, then install again. |
| The phone isn't listed, or says `unauthorized` | Unlock it and accept the prompt, and check that the cable carries data. On Samsung phones, Auto Blocker can block USB debugging. |
| TetherCam waits for webcam mode | Choose Webcam in the phone's USB notification, or click Connect Without Webcam Mode. |
| Uncompressed video is slow | Use a USB 3 cable plugged straight into the Mac, or switch Transfer to HEVC. |
| A new camera doesn't show up in an app | Quit and reopen that app. |

Logs:

```sh
/usr/bin/log show --last 5m --info --predicate 'subsystem BEGINSWITH "dev.tethercam"'
~/Library/Android/sdk/platform-tools/adb logcat -d -s TetherCam
```

## Not in this repository

Settings such as lens and crop are stored on each Mac and aren't copied. Set them once after a new install.
