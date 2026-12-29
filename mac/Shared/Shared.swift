import CoreMedia
import Foundation

enum Shared {
    static let appID = "dev.tethercam.mac"
    /// The extension only accepts video from the app at this path.
    static let appPath = "/Applications/TetherCam.app"
    static let extensionID = "dev.tethercam.mac.camera"
    static let cameraName = "TetherCam (Android USB)"
    static let deviceUID = "6E1B7C1D-6C2B-4E0C-9A51-3F6B1E7F4A01"
    static let sourceUID = "6E1B7C1D-6C2B-4E0C-9A51-3F6B1E7F4A02"
    static let sinkUID = "6E1B7C1D-6C2B-4E0C-9A51-3F6B1E7F4A03"
    /// A property on the camera's video stream: "1" while any app is watching, otherwise "0".
    static let watchedSelector = "tcwa"
    static let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    /// 4K comes first, so apps that don't choose a size get full quality.
    static let sizes: [(width: Int32, height: Int32)] = [(3840, 2160), (2560, 1440), (1920, 1080), (1280, 720)]
}

extension CMSampleBuffer {
    static func make(_ pixelBuffer: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: pixelBuffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &out)
        return out
    }
}

/// Reuses pixel buffers of one size at a time.
final class BufferPool {
    private var pool: CVPixelBufferPool?
    private var width = 0, height = 0

    func buffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool == nil || width != self.width || height != self.height {
            pool = nil
            (self.width, self.height) = (width, height)
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: Shared.pixelFormat,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ] as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        if let out {
            for (key, value) in [
                (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
                (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
                (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
            ] { CVBufferSetAttachment(out, key, value, .shouldPropagate) }
        }
        return out
    }
}
