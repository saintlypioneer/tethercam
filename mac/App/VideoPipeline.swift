import CoreMedia
import Foundation
import VideoToolbox

struct Layout: Equatable {
    enum Fit { case fit, fill }
    var rotation = 0        // clockwise degrees
    var mirror = false
    var fit = Fit.fit
    var crop = Crop.full
}

/// Turns packets from the phone into upright, correctly timed pixel buffers.
/// Everything runs on the phone reader thread except the `layout` setter.
final class VideoPipeline {
    /// The finished picture, for other apps.
    var onFrame: (CMSampleBuffer) -> Void = { _ in }
    /// The same picture, or the whole uncropped one while the crop is being edited.
    var onPreview: (CMSampleBuffer) -> Void = { _ in }
    var needsKeyframe: () -> Void = {}

    private let lock = NSLock()
    private var _layout = Layout()
    var layout: Layout {
        get { lock.withLock { _layout } }
        set { lock.withLock { _layout = newValue } }
    }
    private var _editingCrop = false
    var editingCrop: Bool {
        get { lock.withLock { _editingCrop } }
        set { lock.withLock { _editingCrop = newValue } }
    }

    private var format: CMVideoFormatDescription?
    private var decoder: VTDecompressionSession?
    private var clockOffset: Int64?

    private var rotator: VTPixelRotationSession?
    private var scaler: VTPixelTransferSession?
    private let rawPool = BufferPool(), rotatePool = BufferPool(), cropPool = BufferPool(), canvasPool = BufferPool(), previewPool = BufferPool()

    init() {
        VTPixelRotationSessionCreate(nil, &rotator)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &scaler)
        VTSessionSetProperty(scaler!, key: kVTPixelTransferPropertyKey_RealTime, value: kCFBooleanTrue)
    }

    func reset() {
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
        format = nil
        clockOffset = nil
    }

    func handle(_ packet: VideoPacket) {
        switch packet {
        case .config(let data): configure(data)
        case .hevc(let pts, let isKey, let data): decode(data, pts: hostTime(pts), isKey: isKey)
        case .raw(let pts, let w, let h, let data):
            if let image = unpack(data, width: w, height: h) { output(image, pts: hostTime(pts)) }
        }
    }

    /// Maps the phone's clock onto the Mac's. Following the fastest-arriving frames keeps the camera's
    /// even spacing instead of USB jitter; the slow creep absorbs drift between the two clocks.
    private func hostTime(_ phoneNs: Int64) -> CMTime {
        let now = Int64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * 1e9)
        let latest = now - phoneNs
        // HEVC and uncompressed frames are stamped by different phone clocks, so a jump means a new stream.
        if let old = clockOffset, abs(latest - old) > 1_000_000_000 { clockOffset = nil }
        let offset = min((clockOffset ?? latest) + 10_000, latest)
        clockOffset = offset
        return CMTime(value: phoneNs + offset, timescale: 1_000_000_000)
    }

    // MARK: HEVC

    private func configure(_ annexB: Data) {
        let sets = nalUnits(annexB).map { [UInt8]($0) }
            .filter { !$0.isEmpty && (32...34).contains(($0[0] >> 1) & 0x3F) }
        guard sets.count >= 3 else { return }
        let storage = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            p.initialize(from: set, count: set.count)
            return p
        }
        defer { storage.forEach { $0.deallocate() } }
        var new: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: nil, parameterSetCount: sets.count, parameterSetPointers: storage.map { UnsafePointer($0) },
            parameterSetSizes: sets.map(\.count), nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &new)
        guard status == noErr, let new else { return }

        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
        format = new
        VTDecompressionSessionCreate(
            allocator: nil, formatDescription: new,
            decoderSpecification: [
                kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary,
            imageBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey: Shared.pixelFormat,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &decoder)
        if let decoder {
            VTSessionSetProperty(decoder, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        }
    }

    private func decode(_ annexB: Data, pts: CMTime, isKey: Bool) {
        // Some encoders repeat the parameter sets in front of keyframes instead of sending them separately.
        if format == nil, isKey { configure(annexB) }
        guard let format, let decoder else { return }

        var avcc = Data(capacity: annexB.count + 16)
        for unit in nalUnits(annexB) where !(32...35).contains((unit.first! >> 1) & 0x3F) {
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { avcc.append(contentsOf: $0) }
            avcc.append(unit)
        }
        guard !avcc.isEmpty else { return }

        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: avcc.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { return }
        _ = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard let sample else { return }

        // Without the asynchronous flag the handler runs before this call returns.
        let status = VTDecompressionSessionDecodeFrame(
            decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { [weak self] status, _, image, pts, _ in
            if status == noErr, let image { self?.output(image, pts: pts) }
        }
        if status != noErr {
            // The session is dead or lost its reference frames: rebuild it and start from a new keyframe.
            if status == kVTInvalidSessionErr { self.format = nil }
            needsKeyframe()
        }
    }

    private func nalUnits(_ data: Data) -> [Data] {
        var starts: [(code: Int, payload: Int)] = []
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            guard let base = p.baseAddress else { return }
            var i = 0
            // Start codes are rare, so jump from one 0x01 byte to the next.
            while i < p.count, let hit = memchr(base + i, 1, p.count - i) {
                let at = base.distance(to: UnsafeRawPointer(hit))
                if at >= 2, p[at - 1] == 0, p[at - 2] == 0 {
                    starts.append((at >= 3 && p[at - 3] == 0 ? at - 3 : at - 2, at + 1))
                }
                i = at + 1
            }
        }
        return starts.indices.compactMap { n in
            let end = n + 1 < starts.count ? starts[n + 1].code : data.count
            guard end > starts[n].payload else { return nil }
            return data[(data.startIndex + starts[n].payload)..<(data.startIndex + end)]
        }
    }

    // MARK: Raw

    private func unpack(_ data: Data, width: Int, height: Int) -> CVPixelBuffer? {
        guard let image = rawPool.buffer(width: width, height: height) else { return nil }
        CVPixelBufferLockBaseAddress(image, [])
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        data.withUnsafeBytes { src in
            var offset = 0
            for (plane, rows) in [(0, height), (1, height / 2)] {
                let dst = CVPixelBufferGetBaseAddressOfPlane(image, plane)!
                let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                for y in 0..<rows {
                    memcpy(dst + y * stride, src.baseAddress! + offset, width)
                    offset += width
                }
            }
        }
        return image
    }

    // MARK: Layout

    private func output(_ image: CVPixelBuffer, pts: CMTime) {
        let layout = layout
        guard let upright = rotate(image, layout), let final = place(upright, layout),
              let sample = CMSampleBuffer.make(final, pts: pts) else { return }
        onFrame(sample)
        var shown = final
        if editingCrop {
            var whole = layout
            whole.crop = Crop.full
            whole.fit = .fit
            shown = place(upright, whole) ?? final
        }
        // The preview gets its own copy. Displaying a buffer changes its metadata, and if that happens
        // while macOS is passing the same buffer to the camera extension, the frame is lost.
        if let copy = previewPool.buffer(width: CVPixelBufferGetWidth(shown), height: CVPixelBufferGetHeight(shown)),
           VTPixelTransferSessionTransferImage(scaler!, from: shown, to: copy) == noErr,
           let sample = CMSampleBuffer.make(copy, pts: pts) { onPreview(sample) }
    }

    private func rotate(_ image: CVPixelBuffer, _ layout: Layout) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image)
        let sideways = layout.rotation % 180 != 0
        if layout.rotation != 0 || layout.mirror {
            let rotation: CFString = switch layout.rotation {
            case 90: kVTRotation_CW90
            case 180: kVTRotation_180
            case 270: kVTRotation_CCW90
            default: kVTRotation_0
            }
            VTSessionSetProperty(rotator!, key: kVTPixelRotationPropertyKey_Rotation, value: rotation)
            VTSessionSetProperty(rotator!, key: kVTPixelRotationPropertyKey_FlipHorizontalOrientation,
                                 value: layout.mirror ? kCFBooleanTrue : kCFBooleanFalse)
            guard let out = rotatePool.buffer(width: sideways ? h : w, height: sideways ? w : h),
                  VTPixelRotationSessionRotateImage(rotator!, image, out) == noErr else { return nil }
            return out
        }
        return image
    }

    private func place(_ image: CVPixelBuffer, _ layout: Layout) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image)
        guard let current = layout.crop == Crop.full ? image : crop(image, layout.crop) else { return nil }
        // Apps expect a landscape 16:9 camera, so portrait and 4:3 pictures are placed on one.
        let canvasW = max(w, h), canvasH = canvasW * 9 / 16 & ~1
        if CVPixelBufferGetWidth(current) == canvasW, CVPixelBufferGetHeight(current) == canvasH { return current }
        VTSessionSetProperty(scaler!, key: kVTPixelTransferPropertyKey_ScalingMode,
                             value: layout.fit == .fit ? kVTScalingMode_Letterbox : kVTScalingMode_Trim)
        guard let canvas = canvasPool.buffer(width: canvasW, height: canvasH),
              VTPixelTransferSessionTransferImage(scaler!, from: current, to: canvas) == noErr else { return nil }
        return canvas
    }

    private func crop(_ image: CVPixelBuffer, _ rect: CGRect) -> CVPixelBuffer? {
        let r = Crop.pixels(rect, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        guard let out = cropPool.buffer(width: r.width, height: r.height) else { return nil }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        CVPixelBufferLockBaseAddress(out, [])
        defer {
            CVPixelBufferUnlockBaseAddress(out, [])
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
        }
        // In NV12 both planes have the same bytes per pixel column; the chroma plane has half the rows.
        for (plane, top, rows) in [(0, r.y, r.height), (1, r.y / 2, r.height / 2)] {
            let src = CVPixelBufferGetBaseAddressOfPlane(image, plane)!, dst = CVPixelBufferGetBaseAddressOfPlane(out, plane)!
            let from = CVPixelBufferGetBytesPerRowOfPlane(image, plane), to = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
            for y in 0..<rows { memcpy(dst + y * to, src + (top + y) * from + r.x, r.width) }
        }
        return out
    }
}
