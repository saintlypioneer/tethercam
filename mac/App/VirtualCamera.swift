import AppKit
import AVFoundation
import CoreMediaIO
import Foundation
import SystemExtensions
import os

/// Installs the camera extension and feeds it frames.
final class VirtualCamera: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    enum State: Equatable {
        case notInstalled, installing, needsApproval, needsReboot, ready
        case failed(String)
    }

    @Published private(set) var state = State.notInstalled
    private let log = Logger(subsystem: Shared.appID, category: "camera")

    private let queue = DispatchQueue(label: "virtualcamera")
    private var sink: (device: CMIOObjectID, stream: CMIOStreamID, buffers: CMSimpleQueue)?
    /// True while another app is using the virtual camera.
    @Published private(set) var isWatched = false
    private var watchTimer: DispatchSourceTimer?

    // MARK: Installing

    /// Connects if the camera is already there. Going through activation also updates an older
    /// extension to the one in this app; macOS doesn't ask again when it's already approved.
    func connectIfInstalled() {
        // Remembered, because an update that went wrong can leave the camera installed but not listed.
        if UserDefaults.standard.bool(forKey: "cameraInstalled") { return install() }
        queue.async { [self] in
            if findStreams() != nil { DispatchQueue.main.async { self.install() } }
        }
    }

    func install() {
        guard Bundle.main.bundlePath == Shared.appPath else {
            state = .failed("Move TetherCam to the Applications folder first. The camera only works from there.")
            return
        }
        state = .installing
        let request = OSSystemExtensionRequest.activationRequest(
            forExtensionWithIdentifier: Shared.extensionID, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) { state = .needsApproval }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        UserDefaults.standard.set(true, forKey: "cameraInstalled")
        if result == .willCompleteAfterReboot { state = .needsReboot } else { connect() }
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        state = .failed(error.localizedDescription)
    }

    // MARK: Feeding

    private func connect() {
        AVCaptureDevice.requestAccess(for: .video) { granted in
            guard granted else {
                DispatchQueue.main.async {
                    self.state = .failed("Allow TetherCam under System Settings > Privacy & Security > Camera.")
                }
                return
            }
            self.queue.async { self.openSink(attempts: 20) }
        }
    }

    /// The camera takes a moment to appear after it's installed.
    private func openSink(attempts: Int) {
        closeSink()
        if let (device, stream, video) = findStreams() {
            var buffers: Unmanaged<CMSimpleQueue>?
            let copied = CMIOStreamCopyBufferQueue(stream, { _, _, _ in }, nil, &buffers)
            let started = copied == noErr ? CMIODeviceStartStream(device, stream) : copied
            log.notice("device \(device) stream \(stream): queue \(copied), start \(started)")
            if started == noErr, let buffers {
                sink = (device, stream, buffers.takeRetainedValue())
                watch(video)
                DispatchQueue.main.async { self.state = .ready }
                return
            }
        } else {
            log.notice("camera not listed yet")
            // A running app isn't told about a camera installed or updated after it started, so reopen once.
            if attempts <= 14, !CommandLine.arguments.contains(Self.reopened) {
                DispatchQueue.main.async { self.reopen() }
                return
            }
        }
        guard attempts > 0 else {
            DispatchQueue.main.async { self.state = .failed("The virtual camera is installed but isn't responding. Quit and reopen TetherCam. If that doesn't help, restart your Mac.") }
            return
        }
        queue.asyncAfter(deadline: .now() + 0.5) { self.openSink(attempts: attempts - 1) }
    }

    private static let reopened = "--reopened"

    private func reopen() {
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.arguments = [Self.reopened]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: options) { app, _ in
            DispatchQueue.main.async {
                if app != nil { NSApp.terminate(nil) } else { self.queue.async { self.openSink(attempts: 13) } }
            }
        }
    }

    private func watch(_ video: CMIOStreamID) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.2, leeway: .milliseconds(50))
        var last = false
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let code = Shared.watchedSelector.utf8.reduce(0) { $0 << 8 | Int($1) }
            let watched = string(video, code) == "1"
            guard watched != last else { return }
            last = watched
            DispatchQueue.main.async { self.isWatched = watched }
        }
        timer.resume()
        watchTimer = timer
    }

    private func closeSink() {
        watchTimer?.cancel()
        watchTimer = nil
        if let sink { CMIODeviceStopStream(sink.device, sink.stream) }
        sink = nil
    }

    func send(_ sample: CMSampleBuffer) {
        queue.async { [self] in
            guard let sink, CMSimpleQueueGetCount(sink.buffers) < CMSimpleQueueGetCapacity(sink.buffers) else { return }
            let retained = Unmanaged.passRetained(sample)
            if CMSimpleQueueEnqueue(sink.buffers, element: retained.toOpaque()) != noErr { retained.release() }
        }
    }

    private func findStreams() -> (device: CMIOObjectID, sink: CMIOStreamID, video: CMIOStreamID)? {
        let devices: [CMIOObjectID] = read(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices)
        for device in devices where string(device, kCMIODevicePropertyDeviceUID) == Shared.deviceUID {
            let streams: [CMIOStreamID] = read(device, kCMIODevicePropertyStreams)
            // 0 means output, from the Mac's point of view: the stream that apps write to.
            func stream(direction: UInt32) -> CMIOStreamID? {
                streams.first { (read($0, kCMIOStreamPropertyDirection) as [UInt32]).first == direction }
            }
            if let sink = stream(direction: 0), let video = stream(direction: 1) { return (device, sink, video) }
        }
        return nil
    }

    private func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(selector),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private func read<T: FixedWidthInteger>(_ object: CMIOObjectID, _ selector: Int) -> [T] {
        var address = address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var values = [T](repeating: 0, count: Int(size) / MemoryLayout<T>.size)
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &size, &values) == noErr else { return [] }
        return values
    }

    private func string(_ object: CMIOObjectID, _ selector: Int) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard CMIOObjectGetPropertyData(object, &address, 0, nil, size, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}
