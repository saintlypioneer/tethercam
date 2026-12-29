import CoreGraphics
import Foundation

/// Everything the user sets up, saved on this Mac. A new value holds the app's defaults.
struct Settings: Codable, Equatable {
    var cameraKey = ""  // empty means the phone's first camera
    var size = "3840x2160"
    var fps = 30
    var quality = Quality.high
    var controls = Controls()
    var rotationOverride: Int?
    var mirror = false
    var fill = false
    var cropShape = Crop.Shape.wide
    /// One crop per picture shape, so turning the phone or trying 4:3 doesn't lose the one you made.
    var crops: [String: CGRect] = [:]
    var onlyInWebcamMode = true

    enum Quality: String, Codable, CaseIterable, Identifiable {
        case standard = "HEVC, 60 Mb/s", high = "HEVC, 120 Mb/s", max = "HEVC, 200 Mb/s", raw = "Uncompressed"
        var id: Self { self }
        var bitrate: Int {
            switch self { case .standard: 60_000_000; case .high: 120_000_000; case .max: 200_000_000; case .raw: 0 }
        }
    }

    static func cropKey(_ aspect: Double) -> String { String(format: "%.2f", aspect) }

    private static let key = "settings"

    static func load(from defaults: UserDefaults = .standard) -> Settings {
        guard let data = defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return saved
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
