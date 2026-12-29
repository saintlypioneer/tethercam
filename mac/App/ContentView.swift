import AVFoundation
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: PhoneModel
    @ObservedObject var virtualCamera: VirtualCamera

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black
                if model.status == .connected {
                    preview
                } else {
                    ConnectionView(model: model)
                }
            }
            Divider()
            Form {
                VirtualCameraSection(camera: virtualCamera)
                if model.status == .connected, let camera = model.camera {
                    controls(camera)
                } else {
                    SettingsSection(model: model)
                }
            }
            .formStyle(.grouped)
            .frame(width: 330)
        }
        .background(WindowWatcher { model.windowVisible = $0 })
    }

    private var preview: some View {
        VStack(spacing: 0) {
            PreviewView(model: model)
                .overlay { if model.cropDraft != nil { CropEditor(model: model) } }
            HStack(spacing: 16) {
                if let error = model.streamError {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    Button("Try Again") { model.startStream() }
                } else {
                    Text(model.phoneName)
                    Spacer()
                    Text("\(model.measuredFps, specifier: "%.0f") fps")
                    Text("\(model.measuredMbps, specifier: "%.0f") Mb/s")
                    Text("ISO \(model.stats.iso)")
                    if model.stats.exposureNs > 0 { Text(shutter(model.stats.exposureNs)) }
                }
            }
            .font(.callout.monospacedDigit())
            .foregroundStyle(.white)
            .padding(10)
        }
    }

    @ViewBuilder private func controls(_ camera: Camera) -> some View {
        Section("Camera") {
            Picker("Lens", selection: $model.cameraKey) {
                ForEach(model.cameras, id: \.key) { Text("\($0.name) (\($0.focal) mm)").tag($0.key) }
            }
            LabeledSlider("Zoom", value: Binding { log(model.controls.zoom) } set: { model.setZoom(exp($0)) },
                          in: log(camera.zoomMin)...log(max(camera.zoomMax, camera.zoomMin + 0.01)),
                          text: String(format: "%.1f×", model.controls.zoom))
            HStack {
                ForEach([0.6, 1, 2, 3, 5, 10].filter { $0 >= camera.zoomMin - 0.01 && $0 <= camera.zoomMax }, id: \.self) { z in
                    Button("\(z.formatted())×") { model.setZoom(z) }
                }
            }
            .controlSize(.small)
        }
        Section("Crop") {
            if model.cropDraft != nil {
                Picker("Shape", selection: $model.cropShape) {
                    ForEach(Crop.Shape.allCases) { Text($0.rawValue).tag($0) }
                }
                HStack {
                    Button("Done") { model.finishCrop() }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    Button("Cancel") { model.cancelCrop() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Reset") { model.resetCrop() }
                }
                Text("Drag the box or its corners. Other apps see the change when you click Done.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    Button(model.crop == Crop.full ? "Crop Picture…" : "Edit Crop…") { model.editCrop() }
                    if model.crop != Crop.full { Button("Reset") { model.resetCrop() } }
                }
                if model.crop != Crop.full, let size = croppedSize {
                    Text("Using \(size) pixels of the picture.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        Section("Quality") {
            Picker("Resolution", selection: $model.size) {
                ForEach(camera.formats, id: \.self) { Text($0.label).tag("\($0.width)x\($0.height)") }
            }
            Picker("Frame rate", selection: $model.fps) {
                ForEach(model.format?.fps ?? [], id: \.self) { Text("\($0) fps").tag($0) }
            }
            Picker("Transfer", selection: $model.quality) {
                ForEach(PhoneModel.Quality.allCases) { Text($0.rawValue).tag($0) }
            }
            if let note = qualityNote { Text(note).font(.caption).foregroundStyle(.secondary) }
            Toggle("Stabilization", isOn: $model.controls.stabilization)
        }
        ExposureSection(model: model, camera: camera)
        FocusSection(model: model, camera: camera)
        if let low = camera.kelvinMin, let high = camera.kelvinMax {
            Section("White balance") {
                Toggle("Automatic", isOn: Binding { model.controls.kelvin == nil } set: { model.controls.kelvin = $0 ? nil : 5000 })
                if let kelvin = model.controls.kelvin {
                    LabeledSlider("Temperature", value: Binding { Double(kelvin) } set: { model.controls.kelvin = Int($0) },
                                  in: Double(low)...Double(high), text: "\(kelvin) K")
                } else {
                    Toggle("Lock", isOn: $model.controls.awbLock)
                }
            }
        }
        Section("Picture") {
            Picker("Rotation", selection: $model.rotationOverride) {
                Text("Follow phone").tag(Int?.none)
                ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag(Int?.some($0)) }
            }
            Toggle("Mirror", isOn: $model.mirror)
            Toggle("Crop to fill 16:9", isOn: $model.fill)
            if camera.torch { Toggle("Phone light", isOn: $model.controls.torch) }
        }
        SettingsSection(model: model)
    }

    private var croppedSize: String? {
        guard let format = model.format else { return nil }
        let upright = (model.pictureAspect > 1) == (format.width > format.height)
        let r = Crop.pixels(model.crop, width: upright ? format.width : format.height,
                            height: upright ? format.height : format.width)
        return "\(r.width) × \(r.height)"
    }

    private var qualityNote: String? {
        guard let format = model.format else { return nil }
        if model.quality == .raw {
            let needed = Double(format.width * format.height * 12 * model.fps) / 1e6
            if model.measuredFps > 1, model.measuredFps < Double(model.fps) * 0.9 {
                return String(format: "This USB connection is too slow for uncompressed video at this size, which needs %.0f Mb/s. Use a USB 3 cable plugged straight into the Mac, or choose HEVC.", needed)
            }
            return String(format: "Needs %.0f Mb/s.", needed)
        }
        guard let own = format.recorderBitrate else { return nil }
        return "The phone's own recording profile uses \(own / 1_000_000) Mb/s at this size."
    }
}

private struct SettingsSection: View {
    @ObservedObject var model: PhoneModel
    @State private var confirming = false

    var body: some View {
        Section("Settings") {
            Toggle("Connect only in webcam USB mode", isOn: $model.onlyInWebcamMode)
            Button("Reset to Defaults…") { confirming = true }
                .confirmationDialog("Reset all TetherCam settings?", isPresented: $confirming) {
                    Button("Reset", role: .destructive) { model.resetToDefaults() }
                } message: {
                    Text("This clears your lens, zoom, crop, quality and picture settings.")
                }
            Text("Your settings are saved on this Mac.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

func shutter(_ ns: Int64) -> String { "1/\(Int((1e9 / Double(ns)).rounded())) s" }

private struct ExposureSection: View {
    @ObservedObject var model: PhoneModel
    let camera: Camera

    var body: some View {
        Section("Exposure") {
            if let isoMin = camera.isoMin, let isoMax = camera.isoMax, let fastest = camera.exposureMinNs {
                Toggle("Automatic", isOn: Binding { model.controls.iso == nil } set: { auto in
                    // Start manual mode from what the camera is doing now, so the picture doesn't jump.
                    model.controls.iso = auto ? nil : min(max(model.stats.iso, isoMin), isoMax)
                    model.controls.exposureNs = auto ? nil : max(model.stats.exposureNs, fastest)
                })
                if let iso = model.controls.iso, let exposure = model.controls.exposureNs {
                    LabeledSlider("ISO", value: Binding { log(Double(iso)) } set: { model.controls.iso = Int(exp($0).rounded()) },
                                  in: log(Double(isoMin))...log(Double(isoMax)), text: "\(iso)")
                    LabeledSlider("Shutter", value: Binding { log(Double(exposure)) } set: { model.controls.exposureNs = Int64(exp($0)) },
                                  in: log(Double(max(fastest, 100_000)))...log(1e9 / Double(model.fps)), text: shutter(exposure))
                }
            }
            if model.controls.iso == nil {
                if camera.evMax > camera.evMin {
                    LabeledSlider("Brightness", value: $model.controls.ev, in: camera.evMin...camera.evMax,
                                  text: String(format: "%+.1f EV", model.controls.ev))
                }
                Toggle("Lock", isOn: $model.controls.aeLock)
            }
        }
    }
}

private struct FocusSection: View {
    @ObservedObject var model: PhoneModel
    let camera: Camera

    var body: some View {
        if camera.minFocusDistance > 0 {
            Section("Focus") {
                Toggle("Automatic", isOn: Binding { model.controls.focusDistance == nil } set: { auto in
                    if auto { model.autoFocus() } else { model.controls.focusDistance = model.stats.focusDistance }
                })
                if let distance = model.controls.focusDistance {
                    LabeledSlider("Distance", value: Binding { distance } set: { model.controls.focusDistance = $0 },
                                  in: 0...camera.minFocusDistance,
                                  text: distance < 0.05 ? "∞" : String(format: "%.0f cm", 100 / distance))
                } else {
                    LabeledContent("Click the picture to focus") {
                        Button("Reset") { model.autoFocus() }.controlSize(.small)
                    }
                }
            }
        }
    }
}

private struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let text: String

    init(_ title: String, value: Binding<Double>, in range: ClosedRange<Double>, text: String) {
        self.title = title; _value = value; self.range = range; self.text = text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack { Text(title); Spacer(); Text(text).monospacedDigit().foregroundStyle(.secondary) }
            Slider(value: $value, in: range) { Text(title) }.labelsHidden()
        }
    }
}

private struct VirtualCameraSection: View {
    @ObservedObject var camera: VirtualCamera

    var body: some View {
        Section("Camera for other apps") {
            switch camera.state {
            case .ready:
                Label("Choose “\(Shared.cameraName)” in any app", systemImage: "checkmark.circle.fill")
            case .notInstalled:
                Text("Install the virtual camera to use your phone in other apps.")
                Button("Install Virtual Camera") { camera.install() }
            case .installing:
                ProgressView("Installing…").controlSize(.small)
            case .needsApproval:
                Text("Allow TetherCam in System Settings to finish.")
                Button("Open System Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!)
                }
            case .needsReboot:
                Text("Restart your Mac to finish installing.")
            case .failed(let reason):
                Text(reason).textSelection(.enabled)
                Button("Try Again") { camera.install() }
            }
        }
    }
}

private struct ConnectionView: View {
    @ObservedObject var model: PhoneModel

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "cable.connector").font(.system(size: 44)).foregroundStyle(.secondary)
            switch model.status {
            case .noPhone: Text("Connect your Android phone by USB, with USB debugging turned on.")
            case .unauthorized: Text("Unlock your phone and allow USB debugging for this Mac.")
            case .waitingForWebcamMode:
                Text("On your phone, open the USB notification and choose Webcam.")
                Button("Connect Without Webcam Mode") { model.connectAnyway() }
            case .needsInstall:
                Text("Your phone needs the TetherCam app.")
                Button("Install on Phone") { model.installPhoneApp() }.buttonStyle(.borderedProminent)
            case .installing: ProgressView("Installing on your phone…")
            case .connecting: Text("Starting the camera. If your phone asks for camera access, allow it.")
            case .problem(let text): Text(text).textSelection(.enabled)
            case .connected: EmptyView()
            }
        }
        .multilineTextAlignment(.center)
        .foregroundStyle(.white)
        .padding(40)
        .environment(\.colorScheme, .dark)
    }
}

/// Reports whether any part of the window can be seen.
private struct WindowWatcher: NSViewRepresentable {
    let onChange: (Bool) -> Void

    final class Watcher: NSView {
        var onChange: (Bool) -> Void = { _ in }
        private var token: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let token { NotificationCenter.default.removeObserver(token) }
            token = nil
            guard let window else { return report(false) }
            token = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] note in
                self?.report((note.object as? NSWindow)?.occlusionState.contains(.visible) == true)
            }
            report(window.occlusionState.contains(.visible))
        }

        private func report(_ visible: Bool) { DispatchQueue.main.async { self.onChange(visible) } }
    }

    func makeNSView(context: Context) -> Watcher {
        let view = Watcher()
        view.onChange = onChange
        return view
    }
    func updateNSView(_ view: Watcher, context: Context) {}
}

/// Click to focus; scroll or pinch to zoom.
private struct PreviewView: NSViewRepresentable {
    let model: PhoneModel
    func makeNSView(context: Context) -> PreviewNSView { PreviewNSView(model: model) }
    func updateNSView(_ view: PreviewNSView, context: Context) {}
}

final class PreviewNSView: NSView {
    private let model: PhoneModel

    init(model: PhoneModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(model.preview)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        model.preview.frame = bounds
        CATransaction.commit()
    }

    override func mouseDown(with event: NSEvent) {
        let picture = AVMakeRect(aspectRatio: CGSize(width: 16, height: 9), insideRect: bounds)
        let p = convert(event.locationInWindow, from: nil)
        guard picture.contains(p) else { return }
        model.focus(at: CGPoint(x: (p.x - picture.minX) / picture.width, y: 1 - (p.y - picture.minY) / picture.height))
    }

    override func magnify(with event: NSEvent) { model.setZoom(model.controls.zoom * (1 + event.magnification)) }
    override func scrollWheel(with event: NSEvent) {
        model.setZoom(model.controls.zoom * exp(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.05)))
    }
}
