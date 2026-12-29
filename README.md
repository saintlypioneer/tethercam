# TetherCam

Use every camera on an Android phone as a webcam on a Mac, over USB, with full control from the Mac.

Any macOS app (FaceTime, Photo Booth, QuickTime, OBS, a browser) can pick **TetherCam (Android USB)** as its camera.

## Download

- **[TetherCam for Mac](https://github.com/saintlypioneer/tethercam/releases/latest/download/TetherCam.dmg)**, signed and notarized by Apple
- [TetherCam for Android](https://github.com/saintlypioneer/tethercam/releases/latest/download/TetherCam.apk), only if you don't want the Mac app to install it for you

You need macOS 14 or later and Android 11 or later.

1. Drag TetherCam to Applications and open it. Click **Install Virtual Camera** and allow it in System Settings.
2. On the phone, turn on USB debugging in Developer options. To show Developer options, open About phone and tap Build number seven times.
3. Connect the phone by USB, unlock it and allow USB debugging for your Mac. Only do this on computers you trust.
4. Click **Install on Phone** in TetherCam, then allow camera access on the phone.

[Privacy policy](https://apphealer.ai/privacy?tool=tethercam) · [Terms](https://apphealer.ai/tethercam/terms) · [Support](mailto:ankit@apphealer.ai)

## Features

- **Every lens:** automatic back camera, ultra wide, main, telephoto and front, as the phone provides them
- **Zoom:** slider, presets, scroll or pinch; the automatic back camera switches lenses by itself
- **Crop:** drag a box on the preview (16:9, 1:1, 9:16 or free), with a separate crop for each picture shape
- **Manual controls:** ISO, shutter, brightness, focus, click to focus, white balance, stabilization, phone light
- **Picture:** rotation that follows the phone, mirror, crop to fill
- **Transfer:** hardware HEVC at 60, 120 or 200 Mb/s, or uncompressed
- **Saved settings:** everything comes back at the next start, with Reset to Defaults
- **On only when needed:** the phone's camera runs only while an app is using it or TetherCam's window is visible. The menu bar icon is green while it's on.

TetherCam sends video only, not sound. Video stays on the USB cable and never goes over a network.

## Build from source

You need Xcode, Android Studio, xcodegen and a paid Apple Developer account.

```sh
brew install xcodegen
./setup.sh
```

With your own developer team you also need your own bundle IDs. [AGENTS.md](AGENTS.md) covers every step, and `release.sh` builds the signed downloads.

## Daily use

1. Connect the phone by USB, open the USB notification on the phone and choose **Webcam**.
2. Open TetherCam. It connects by itself.
3. In the other app, choose **TetherCam (Android USB)**. Pick 4K there too if it offers a size.

You can close TetherCam's window while recording, but don't quit it.

## Quality and speed

Measured on a Samsung Galaxy S26+ (SM-S947B) through a USB 2 hub:

| Mode | Result |
|---|---|
| 4K 30 fps, HEVC 200 Mb/s | Steady 30 fps |
| 1080p 60 fps, HEVC 120 Mb/s | Steady 60 fps |
| 720p 30 fps, uncompressed | Steady 30 fps |
| 1080p 30 fps, uncompressed | About 10 fps, because USB 2 is too slow |

- Uncompressed 1080p30 needs about 750 Mb/s and 4K30 about 3,000 Mb/s, so both need a direct USB 3 connection. That hasn't been tested.
- That phone offers other apps 4K at up to 30 fps. 60 fps is available at 1080p and below.
- 120 fps isn't supported.

## How it works

```
Phone                                Mac
Camera2 -> HEVC encoder  -- USB -->  TetherCam app -> decode, rotate, crop -> camera extension -> any app
           or raw NV12      (adb)
```

| Path | What it is |
|---|---|
| `android/` | Phone app (Kotlin, Camera2). Captures, encodes and serves one connection. |
| `mac/App` | Mac app (SwiftUI). Connection, decoding, controls, preview, settings. |
| `mac/CameraExtension` | CoreMediaIO system extension that macOS shows as a camera. |
| `mac/Shared` | Constants and helpers used by both Mac targets. |
| `mac/project.yml` | Source of the Xcode project. Edit this, not the generated `.xcodeproj`. |
| `setup.sh` | Builds and installs everything. |
| `release.sh` | Builds the signed and notarized downloads. |
