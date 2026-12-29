import CoreGraphics

/// Crop rectangles are 0..1 in the upright picture, with the origin at the top left.
enum Crop {
    static let full = CGRect(x: 0, y: 0, width: 1, height: 1)
    static let minimum = 0.1

    enum Shape: String, Codable, CaseIterable, Identifiable {
        case wide = "16:9", free = "Free", square = "1:1", tall = "9:16"
        var id: Self { self }
        var ratio: Double? {
            switch self { case .wide: 16.0 / 9; case .free: nil; case .square: 1; case .tall: 9.0 / 16 }
        }
    }

    /// The largest rectangle of a shape around the same center, no bigger than `rect` where possible.
    static func shaped(_ rect: CGRect, _ shape: Shape, pictureAspect: Double) -> CGRect {
        guard let ratio = shape.ratio else { return rect }
        let k = ratio / pictureAspect // width / height in 0..1 units
        var w = min(rect.width, rect.height * k)
        w = min(max(w, minimum, minimum * k), 1, k)
        return moved(CGRect(x: rect.midX - w / 2, y: rect.midY - w / k / 2, width: w, height: w / k), dx: 0, dy: 0)
    }

    static func moved(_ rect: CGRect, dx: Double, dy: Double) -> CGRect {
        CGRect(x: min(max(rect.minX + dx, 0), 1 - rect.width), y: min(max(rect.minY + dy, 0), 1 - rect.height),
               width: rect.width, height: rect.height)
    }

    /// Drags one corner while the opposite corner stays put.
    static func resized(_ rect: CGRect, right: Bool, bottom: Bool, dx: Double, dy: Double,
                        shape: Shape, pictureAspect: Double) -> CGRect {
        let anchorX = right ? rect.minX : rect.maxX, anchorY = bottom ? rect.minY : rect.maxY
        let roomX = right ? 1 - anchorX : anchorX, roomY = bottom ? 1 - anchorY : anchorY
        var w = rect.width + (right ? dx : -dx), h = rect.height + (bottom ? dy : -dy)
        if let ratio = shape.ratio {
            let k = ratio / pictureAspect
            w = min(max(w, h * k, minimum, minimum * k), roomX, roomY * k)
            h = w / k
        } else {
            w = min(max(w, minimum), roomX)
            h = min(max(h, minimum), roomY)
        }
        return CGRect(x: right ? anchorX : anchorX - w, y: bottom ? anchorY : anchorY - h, width: w, height: h)
    }

    /// The crop in whole pixels, on even boundaries as 4:2:0 video requires.
    static func pixels(_ rect: CGRect, width: Int, height: Int) -> (x: Int, y: Int, width: Int, height: Int) {
        let w = max(2, min(Int((rect.width * Double(width)).rounded()) & ~1, width))
        let h = max(2, min(Int((rect.height * Double(height)).rounded()) & ~1, height))
        let x = min(max(Int((rect.minX * Double(width)).rounded()) & ~1, 0), width - w)
        let y = min(max(Int((rect.minY * Double(height)).rounded()) & ~1, 0), height - h)
        return (x, y, w, h)
    }
}
