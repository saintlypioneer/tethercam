import AppKit
import AVFoundation
import Combine
import Foundation

@MainActor
final class PhoneModel: ObservableObject {
    enum Status: Equatable {
        case noPhone, unauthorized, waitingForWebcamMode, needsInstall, installing, connecting, connected
        case problem(String)
    }
    typealias Quality = Settings.Quality

    @Published private(set) var status = Status.noPhone
    @Published private(set) var phoneName = ""
    @Published private(set) var cameras: [Camera] = []
    @Published private(set) var stats = Stats()
    @Published private(set) var measuredFps = 0.0
    @Published private(set) var measuredMbps = 0.0
    @Published private(set) var streamError: String?

    @Published var cameraKey = "" { didSet { if cameraKey != oldValue { cameraChanged() } } }
    @Published var size = "3840x2160" { didSet { if size != oldValue { formatChanged() } } }
    @Published var fps = 30 { didSet { if fps != oldValue { startStream() } } }
    @Published var quality = Quality.high { didSet { if quality != oldValue { startStream() } } }
    @Published var controls = Controls() { didSet { if controls != oldValue { scheduleControls() } } }
    /// nil follows the phone's own orientation sensor.
    @Published var rotationOverride: Int? { didSet { updateLayout() } }
    @Published var mirror = false { didSet { updateLayout() } }
    @Published var fill = false { didSet { updateLayout() } }
    @Published private var crops: [String: CGRect] = [:] { didSet { updateLayout() } }
    private(set) var crop: CGRect {
        get { crops[Settings.cropKey(pictureAspect)] ?? Crop.full }
        set { crops[Settings.cropKey(pictureAspect)] = newValue == Crop.full ? nil : newValue }
    }
    /// The box being edited; nil when the crop editor is closed.
    @Published var cropDraft: CGRect? { didSet { pipeline.editingCrop = cropDraft != nil } }
    @Published var cropShape = Crop.Shape.wide {
        didSet { if let cropDraft { self.cropDraft = Crop.shaped(cropDraft, cropShape, pictureAspect: pictureAspect) } }
    }
    /// Width / height of the upright, uncropped picture.
    @Published private(set) var pictureAspect = 16.0 / 9
    @Published var onlyInWebcamMode = true

    /// Whether the phone's camera is running. It only runs while something needs the picture.
    @Published private(set) var cameraOn = false
    var windowVisible = false { didSet { if windowVisible != oldValue { demandChanged() } } }
    private var needed: Bool { windowVisible || virtualCamera.isWatched }
    private var stopTask: Task<Void, Never>?
    private var watching: AnyCancellable?
    private let activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Responding when an app opens the camera")

    let virtualCamera = VirtualCamera()
    let preview = AVSampleBufferDisplayLayer()

    private let pipeline = VideoPipeline()
    private let meter = Meter()
    private let work = DispatchQueue(label: "phone.connect")
    private var link: PhoneLink?
    private var serial: String?
    private var orientation = 270
    private var connectNow = false
    private var controlsPending = false
    private var batchingChanges = false
    private var resetFocus = false
    private var saved = Settings.load()

    var camera: Camera? { cameras.first { $0.key == cameraKey } }
    var format: VideoFormat? { camera?.formats.first { "\($0.width)x\($0.height)" == size } }

    init() {
        preview.videoGravity = .resizeAspect
        pipeline.onFrame = { [virtualCamera, meter] sample in
            meter.frame()
            virtualCamera.send(sample)
        }
        pipeline.onPreview = { [preview] sample in
            // The preview shows each frame on arrival; the virtual camera keeps the real timestamps.
            if let image = sample.imageBuffer, let shown = CMSampleBuffer.make(image, pts: sample.presentationTimeStamp) {
                if let list = CMSampleBufferGetSampleAttachmentsArray(shown, createIfNecessary: true) as? [NSMutableDictionary] {
                    list.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
                }
                let renderer = preview.sampleBufferRenderer
                if renderer.status == .failed { renderer.flush() }
                renderer.enqueue(shown)
            }
        }
        settings = saved
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveIfChanged() }
        }
        // @Published announces the value before storing it, so look again on the next pass.
        watching = virtualCamera.$isWatched.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.demandChanged() }
        virtualCamera.connectIfInstalled()
        Task { while !Task.isCancelled { await tick(); try? await Task.sleep(for: .seconds(1)) } }
    }

    // MARK: Settings

    private var settings: Settings {
        get {
            var s = Settings(
                cameraKey: cameraKey, size: size, fps: fps, quality: quality, controls: controls,
                rotationOverride: rotationOverride, mirror: mirror, fill: fill, cropShape: cropShape,
                crops: crops, onlyInWebcamMode: onlyInWebcamMode)
            // Don't switch the phone's light on by surprise at the next start.
            s.controls.torch = false
            return s
        }
        set {
            batchingChanges = true
            cropDraft = nil
            cameraKey = newValue.cameraKey
            size = newValue.size
            fps = newValue.fps
            quality = newValue.quality
            controls = newValue.controls
            rotationOverride = newValue.rotationOverride
            mirror = newValue.mirror
            fill = newValue.fill
            cropShape = newValue.cropShape
            crops = newValue.crops
            onlyInWebcamMode = newValue.onlyInWebcamMode
            batchingChanges = false
        }
    }

    private func saveIfChanged() {
        let current = settings
        guard current != saved else { return }
        saved = current
        current.save()
    }

    func resetToDefaults() {
        settings = Settings(cameraKey: cameras.first?.key ?? "")
        chooseValidFormat()
        startStream()
    }

    // MARK: Connection

    private func tick() async {
        (measuredFps, measuredMbps) = meter.read()
        saveIfChanged()
        guard link == nil, status != .installing else { return }
        let onlyWebcam = onlyInWebcamMode && !connectNow
        let result: (Status, String?, PhoneLink?) = await withCheckedContinuation { done in
            work.async { done.resume(returning: Self.attempt(onlyWebcam: onlyWebcam)) }
        }
        serial = result.1
        status = result.0
        if let link = result.2 { adopt(link) }
    }

    nonisolated private static func attempt(onlyWebcam: Bool) -> (Status, String?, PhoneLink?) {
        do {
            let devices = try Adb.devices()
            guard let device = devices.first(where: { $0.state == "device" }) ?? devices.first else {
                return (.noPhone, nil, nil)
            }
            let serial = device.serial
            guard device.state == "device" else { return (.unauthorized, serial, nil) }
            if onlyWebcam, !(try Adb.shell(serial, "getprop sys.usb.config")).contains("uvc") {
                return (.waitingForWebcamMode, serial, nil)
            }
            guard try Adb.shell(serial, "pm path dev.tethercam.android").hasPrefix("package:") else {
                return (.needsInstall, serial, nil)
            }
            if let link = try? PhoneLink(serial: serial) { return (.connected, serial, link) }
            // Retried on every pass: a launch that lands while the app is being replaced gets lost.
            _ = try Adb.shell(serial, "am start -n dev.tethercam.android/.MainActivity")
            for _ in 0..<12 {
                Thread.sleep(forTimeInterval: 0.25)
                if let link = try? PhoneLink(serial: serial) { return (.connected, serial, link) }
            }
            return (.connecting, serial, nil)
        } catch {
            return (.problem(error.localizedDescription), nil, nil)
        }
    }

    /// Connects even if the phone isn't in webcam mode.
    func connectAnyway() { connectNow = true }

    func installPhoneApp() {
        guard let serial, let apk = Bundle.main.url(forResource: "TetherCam", withExtension: "apk") else {
            status = .problem("The phone app is missing from this build. Build it with setup.sh.")
            return
        }
        status = .installing
        Task {
            let failure: String? = await withCheckedContinuation { done in
                work.async {
                    do { try Adb.install(serial, apk: apk); done.resume(returning: nil) }
                    catch { done.resume(returning: error.localizedDescription) }
                }
            }
            status = failure.map(Status.problem) ?? .connecting
        }
    }

    private func adopt(_ new: PhoneLink) {
        link = new
        new.onVideo = { [pipeline, meter] in meter.packet($0); pipeline.handle($0) }
        new.onHello = { name, cameras in Task { @MainActor in self.hello(name, cameras) } }
        new.onStats = { stats in Task { @MainActor in self.stats = stats } }
        new.onOrientation = { degrees in Task { @MainActor in self.orientation = degrees; self.updateLayout() } }
        new.onStarted = { Task { @MainActor in self.streamError = nil } }
        new.onError = { text in Task { @MainActor in self.streamError = text; self.cameraOn = false } }
        new.onClosed = { [pipeline] in
            pipeline.reset()
            Task { @MainActor in
                guard self.link === new else { return }
                self.link = nil
                self.cameraOn = false
                self.connectNow = false
                self.cropDraft = nil
                self.status = .noPhone
                self.preview.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            }
        }
        pipeline.needsKeyframe = { [weak new] in new?.send("keyframe") }
        new.run()
    }

    private func hello(_ name: String, _ list: [Camera]) {
        phoneName = name
        cameras = list
        if camera == nil {
            cameraKey = list.first?.key ?? ""
        } else {
            chooseValidFormat()
            startStream()
        }
    }

    // MARK: Stream

    private func demandChanged() {
        stopTask?.cancel()
        if needed {
            if !cameraOn { startStream() }
        } else if cameraOn {
            // A short grace period, so switching windows or apps doesn't restart the camera.
            stopTask = Task {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, !needed else { return }
                link?.send("stop")
                cameraOn = false
                preview.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            }
        }
    }

    private func cameraChanged() {
        guard !batchingChanges else { return }
        batchingChanges = true
        // Manual values rarely make sense on a different lens, so start from automatic.
        controls = Controls(stabilization: controls.stabilization)
        batchingChanges = false
        chooseValidFormat()
        startStream()
    }

    /// Keeps the chosen size and frame rate if this lens has them, and otherwise picks the closest thing.
    private func chooseValidFormat() {
        guard let camera else { return }
        batchingChanges = true
        defer { batchingChanges = false }
        if format == nil, let best = camera.formats.first(where: { $0.width * 9 == $0.height * 16 }) ?? camera.formats.first {
            size = "\(best.width)x\(best.height)"
        }
        if let format, !format.fps.contains(fps) { fps = format.fps.last { $0 <= 30 } ?? format.fps[0] }
    }

    private func formatChanged() {
        guard !batchingChanges else { return }
        chooseValidFormat()
        startStream()
    }

    func startStream() {
        guard !batchingChanges, let link, let camera, let format else { return }
        updateLayout()
        guard needed else { return }
        cameraOn = true
        streamError = nil
        var message: [String: Any] = [
            "id": camera.id, "width": format.width, "height": format.height, "fps": fps,
            "codec": quality == .raw ? "raw" : "hevc", "bitrate": quality.bitrate, "controls": controlFields(),
        ]
        message["physicalId"] = camera.physicalId
        link.send("start", message)
    }

    private func controlFields() -> [String: Any] {
        guard let data = try? JSONEncoder().encode(controls),
              var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        if resetFocus { fields["resetFocus"] = true; resetFocus = false }
        return fields
    }

    /// Sliders change far faster than the camera can follow, so send at most 30 updates a second.
    private func scheduleControls() {
        guard !batchingChanges, !controlsPending else { return }
        controlsPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 30) { [self] in
            controlsPending = false
            link?.send("controls", controlFields())
        }
    }

    func setZoom(_ value: Double) {
        guard let camera else { return }
        controls.zoom = min(max(value, camera.zoomMin), camera.zoomMax)
    }

    func autoFocus() {
        resetFocus = true
        controls.focusDistance = nil
        scheduleControls()
    }

    func editCrop() { cropDraft = Crop.shaped(crop, cropShape, pictureAspect: pictureAspect) }
    func finishCrop() { if let cropDraft { crop = cropDraft }; cropDraft = nil }
    func cancelCrop() { cropDraft = nil }
    func resetCrop() { cropDraft = nil; crop = Crop.full }

    /// `point` is 0..1 in the 16:9 picture as shown.
    func focus(at point: CGPoint) {
        controls.focusDistance = nil
        let layout = pipeline.layout
        let aspect = pictureAspect * layout.crop.width / layout.crop.height
        // Undo the fit or fill onto the 16:9 canvas.
        var x = point.x - 0.5, y = point.y - 0.5
        let relative = (16.0 / 9) / aspect
        if (relative > 1) == (layout.fit == .fit) { x *= relative } else { y /= relative }
        guard abs(x) <= 0.5, abs(y) <= 0.5 else { return }
        x = layout.crop.midX + x * layout.crop.width - 0.5
        y = layout.crop.midY + y * layout.crop.height - 0.5
        if layout.mirror { x = -x }
        let (sx, sy) = switch layout.rotation {
        case 90: (y, -x)
        case 180: (-x, -y)
        case 270: (-y, x)
        default: (x, y)
        }
        link?.send("focusAt", ["x": sx + 0.5, "y": sy + 0.5])
    }

    private func updateLayout() {
        guard let camera else { return }
        let auto = camera.front ? camera.sensorOrientation - orientation : camera.sensorOrientation + orientation
        let rotation = rotationOverride ?? (auto + 360) % 360
        if let format {
            let landscape = Double(format.width) / Double(format.height)
            let aspect = rotation % 180 == 0 ? landscape : 1 / landscape
            if abs(aspect - pictureAspect) > 0.01 {
                // The picture changed shape, so a box being drawn on the old one no longer fits.
                pictureAspect = aspect
                cropDraft = nil
            }
        }
        pipeline.layout = Layout(rotation: rotation, mirror: mirror, fit: fill ? .fill : .fit, crop: crop)
    }
}

/// Counts frames and bytes between reads. Used from the reader thread and the main actor.
final class Meter {
    private let lock = NSLock()
    private var frames = 0, bytes = 0
    private var since = Date()

    func frame() { lock.withLock { frames += 1 } }
    func packet(_ packet: VideoPacket) {
        let count = switch packet { case .config(let d): d.count; case .hevc(_, _, let d): d.count; case .raw(_, _, _, let d): d.count }
        lock.withLock { bytes += count }
    }
    func read() -> (Double, Double) {
        lock.withLock {
            let t = max(Date().timeIntervalSince(since), 0.001)
            defer { frames = 0; bytes = 0; since = Date() }
            return (Double(frames) / t, Double(bytes) * 8 / t / 1e6)
        }
    }
}
