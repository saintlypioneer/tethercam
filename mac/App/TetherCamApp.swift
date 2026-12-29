import SwiftUI

@main
struct TetherCamApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var model = PhoneModel()

    private static let offIcon = NSImage(systemSymbolName: "web.camera", accessibilityDescription: nil)!
    /// Green while the phone's camera is on.
    private static let onIcon: NSImage = {
        let icon = NSImage(systemSymbolName: "web.camera.fill", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(paletteColors: [.systemGreen]))!
        icon.isTemplate = false
        return icon
    }()

    var body: some Scene {
        Window("TetherCam", id: "main") {
            ContentView(model: model, virtualCamera: model.virtualCamera)
                .frame(minWidth: 860, minHeight: 520)
        }
        .defaultSize(width: 1180, height: 680)
        MenuBarExtra {
            MenuContent(model: model, virtualCamera: model.virtualCamera)
        } label: {
            Image(nsImage: model.cameraOn ? Self.onIcon : Self.offIcon)
                .accessibilityLabel(model.cameraOn ? "TetherCam, phone camera on" : "TetherCam, phone camera off")
        }
    }
}

/// Closing the window keeps the camera running for other apps; quit from the menu bar.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

private struct MenuContent: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var virtualCamera: VirtualCamera
    @Environment(\.openWindow) private var openWindow

    private var status: String {
        guard model.cameraOn else { return "Phone camera is off" }
        return virtualCamera.isWatched ? "Phone camera is on: another app is using it" : "Phone camera is on: showing the preview"
    }

    var body: some View {
        Text(status)
        Button("Show Controls") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        Divider()
        Button("Quit TetherCam") { NSApp.terminate(nil) }
    }
}
