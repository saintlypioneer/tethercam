import CoreGraphics
import CoreMediaIO
import CoreText
import Foundation
import IOKit.audio
import os
import VideoToolbox

final class ProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private let device = DeviceSource()

    override init() {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: nil)
        try! provider.addDevice(device.device)
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}
    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }
    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let p = CMIOExtensionProviderProperties(dictionary: [:])
        p.manufacturer = "TetherCam"
        return p
    }
    func setProviderProperties(_ properties: CMIOExtensionProviderProperties) throws {}
}

/// One camera with two streams: apps read from `source`, and the TetherCam app writes into `sink`.
final class DeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private let queue = DispatchQueue(label: "frames", qos: .userInteractive)
    private var source: StreamSource!
    private var sink: StreamSource!

    private var sourceRunning = false
    private var sinkClient: CMIOExtensionClient?
    private var lastPhoneFrame = CMTime.zero
    private var lastPTS = CMTime.invalid
    private var placeholderTimer: DispatchSourceTimer?
    private var placeholder: CVPixelBuffer?
    private var scaler: VTPixelTransferSession?
    private let pool = BufferPool()

    override init() {
        super.init()
        device = CMIOExtensionDevice(
            localizedName: Shared.cameraName, deviceID: UUID(uuidString: Shared.deviceUID)!,
            legacyDeviceID: nil, source: self)

        source = StreamSource(name: "Video", id: Shared.sourceUID, direction: .source)
        sink = StreamSource(name: "Phone input", id: Shared.sinkUID, direction: .sink)
        source.onStart = { [unowned self] _ in queue.async { self.startSource() } }
        source.onStop = { [unowned self] in queue.async { self.stopSource() } }
        sink.onStart = { [unowned self] client in
            guard let client else { return }
            queue.async { self.sinkClient = client; self.consume(client) }
        }
        sink.onStop = { [unowned self] in queue.async { self.sinkClient = nil } }
        try! device.addStream(source.stream)
        try! device.addStream(sink.stream)

        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scaler)
        VTSessionSetProperty(scaler!, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }
    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let p = CMIOExtensionDeviceProperties(dictionary: [:])
        p.transportType = Int(kIOAudioDeviceTransportTypeUSB)
        p.model = "TetherCam"
        return p
    }
    func setDeviceProperties(_ properties: CMIOExtensionDeviceProperties) throws {}

    private func startSource() {
        sourceRunning = true
        lastPTS = .invalid
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 15)
        timer.setEventHandler { [unowned self] in sendPlaceholderIfIdle() }
        timer.resume()
        placeholderTimer = timer
    }

    private func stopSource() {
        sourceRunning = false
        placeholderTimer?.cancel()
        placeholderTimer = nil
        placeholder = nil
    }

    /// Runs on `queue`. macOS answers at once whether or not a frame is waiting, so this has to poll:
    /// quickly while an app is watching, and slowly otherwise.
    private func consume(_ client: CMIOExtensionClient) {
        guard sinkClient == client else { return }
        sink.stream.consumeSampleBuffer(from: client) { [weak self] buffer, sequence, _, _, _ in
            guard let self else { return }
            queue.async {
                guard let buffer else {
                    self.queue.asyncAfter(deadline: .now() + (self.sourceRunning ? 0.003 : 0.1)) { self.consume(client) }
                    return
                }
                self.consume(client)
                self.forward(buffer)
                self.sink.stream.notifyScheduledOutputChanged(CMIOExtensionScheduledOutput(
                    sequenceNumber: sequence,
                    hostTimeInNanoseconds: UInt64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * 1e9)))
            }
        }
    }

    private func forward(_ buffer: CMSampleBuffer) {
        lastPhoneFrame = CMClockGetTime(CMClockGetHostTimeClock())
        guard sourceRunning, let image = buffer.imageBuffer else { return }
        let size = Shared.sizes[source.formatIndex]
        if CVPixelBufferGetWidth(image) == Int(size.width), CVPixelBufferGetHeight(image) == Int(size.height) {
            send(image, pts: buffer.presentationTimeStamp)
        } else if let scaled = pool.buffer(width: Int(size.width), height: Int(size.height)),
                  VTPixelTransferSessionTransferImage(scaler!, from: image, to: scaled) == noErr {
            send(scaled, pts: buffer.presentationTimeStamp)
        }
    }

    private func sendPlaceholderIfIdle() {
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        guard sourceRunning, (now - lastPhoneFrame).seconds > 0.7 else { return }
        let size = Shared.sizes[source.formatIndex]
        if placeholder == nil || CVPixelBufferGetWidth(placeholder!) != Int(size.width) {
            placeholder = drawPlaceholder(width: Int(size.width), height: Int(size.height))
        }
        if let placeholder { send(placeholder, pts: now) }
    }

    private func send(_ image: CVPixelBuffer, pts: CMTime) {
        if lastPTS.isValid, pts <= lastPTS { return }
        lastPTS = pts
        guard let buffer = CMSampleBuffer.make(image, pts: pts) else { return }
        source.stream.send(buffer, discontinuity: [], hostTimeInNanoseconds: UInt64(pts.seconds * 1e9))
    }

    private func drawPlaceholder(width: Int, height: Int) -> CVPixelBuffer? {
        var bgra: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &bgra)
        guard let bgra, let out = pool.buffer(width: width, height: height) else { return nil }
        CVPixelBufferLockBaseAddress(bgra, [])
        if let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(bgra), width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(bgra), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.setFillColor(CGColor(gray: 0.08, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let font = CTFontCreateUIFontForLanguage(.system, CGFloat(height) / 24, nil)!
            let line = CTLineCreateWithAttributedString(NSAttributedString(
                string: "Open TetherCam and connect your phone",
                attributes: [.init(kCTFontAttributeName as String): font,
                             .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.8, alpha: 1)]))
            let bounds = CTLineGetBoundsWithOptions(line, [])
            ctx.textPosition = CGPoint(x: (CGFloat(width) - bounds.width) / 2, y: CGFloat(height) / 2)
            CTLineDraw(line, ctx)
        }
        CVPixelBufferUnlockBaseAddress(bgra, [])
        return VTPixelTransferSessionTransferImage(scaler!, from: bgra, to: out) == noErr ? out : nil
    }
}

final class StreamSource: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    let formats: [CMIOExtensionStreamFormat]
    private(set) var formatIndex = 0
    private var frameDuration = CMTime(value: 1, timescale: 30)
    private let direction: CMIOExtensionStream.Direction
    private var client: CMIOExtensionClient?
    private static let watched = CMIOExtensionProperty(rawValue: "4cc_\(Shared.watchedSelector)_glob_0000")
    private var observation: NSKeyValueObservation?
    private var watchedState: CMIOExtensionPropertyState<AnyObject> {
        CMIOExtensionPropertyState(value: (stream.streamingClients.isEmpty ? "0" : "1") as NSString)
    }
    private let log = Logger(subsystem: Shared.extensionID, category: "sink")
    var onStart: (CMIOExtensionClient?) -> Void = { _ in }
    var onStop: () -> Void = {}

    init(name: String, id: String, direction: CMIOExtensionStream.Direction) {
        self.direction = direction
        formats = Shared.sizes.map { size in
            var description: CMFormatDescription?
            CMVideoFormatDescriptionCreate(
                allocator: nil, codecType: Shared.pixelFormat, width: size.width, height: size.height,
                extensions: nil, formatDescriptionOut: &description)
            return CMIOExtensionStreamFormat(
                formatDescription: description!,
                maxFrameDuration: CMTime(value: 1, timescale: 15),
                minFrameDuration: CMTime(value: 1, timescale: 60),
                validFrameDurations: nil)
        }
        super.init()
        stream = CMIOExtensionStream(
            localizedName: name, streamID: UUID(uuidString: id)!, direction: direction,
            clockType: .hostTime, source: self)
        if direction == .source {
            // Lets the TetherCam app turn the phone's camera on only while someone is watching.
            observation = stream.observe(\.streamingClients) { [weak self] stream, _ in
                guard let self else { return }
                stream.notifyPropertiesChanged([Self.watched: watchedState])
            }
        }
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        var p: Set<CMIOExtensionProperty> = [.streamActiveFormatIndex, .streamFrameDuration]
        if direction == .source { p.insert(Self.watched) }
        if direction == .sink {
            p.formUnion([.streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup])
        }
        return p
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let p = CMIOExtensionStreamProperties(dictionary: [:])
        p.activeFormatIndex = formatIndex
        p.frameDuration = frameDuration
        if direction == .source { p.setPropertyState(watchedState, forProperty: Self.watched) }
        if direction == .sink {
            p.sinkBufferQueueSize = 4
            p.sinkBuffersRequiredForStartup = 1
        }
        return p
    }

    func setStreamProperties(_ properties: CMIOExtensionStreamProperties) throws {
        if let index = properties.activeFormatIndex, formats.indices.contains(index) { formatIndex = index }
        if let duration = properties.frameDuration { frameDuration = duration }
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        // Only the TetherCam app may put pictures into the camera.
        if direction == .sink, !isTetherCam(client.pid) { return false }
        self.client = client
        return true
    }

    /// The sandbox and separate user keep the extension from checking the app's signature, and
    /// `client.signingID` reads "unknown". The kernel does report which program a process is running.
    private func isTetherCam(_ pid: pid_t) -> Bool {
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let found = proc_pidpath(pid, &path, UInt32(path.count)) > 0
        if found, String(cString: path) == Shared.appPath + "/Contents/MacOS/TetherCam" { return true }
        log.error("Refused writer \(pid)")
        return false
    }

    func startStream() throws { onStart(client) }
    func stopStream() throws { onStop() }
}
