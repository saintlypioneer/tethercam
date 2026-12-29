import Foundation

struct VideoFormat: Codable, Hashable {
    let width: Int
    let height: Int
    let fps: [Int]
    let recorderBitrate: Int?

    /// The everyday name for this size, such as "4K" or "1080p".
    var name: String {
        let base = switch (width, height) {
        case (3840..., _): "4K"
        case (3600..., _): "Almost 4K"
        case (2560, 1440): "2K (1440p)"
        default: "\(height)p"
        }
        return width * 3 == height * 4 ? base + ", 4:3" : base
    }
    var label: String { "\(name) · \(String(width)) × \(String(height))" }
}

struct Camera: Codable, Hashable, Identifiable {
    let id: String
    let physicalId: String?
    let name: String
    let focal: Int
    let front: Bool
    let sensorOrientation: Int
    let zoomMin, zoomMax: Double
    let evMin, evMax: Double
    let minFocusDistance: Double
    let torch: Bool
    let formats: [VideoFormat]
    let isoMin, isoMax: Int?
    let exposureMinNs, exposureMaxNs: Int64?
    let kelvinMin, kelvinMax: Int?

    var key: String { id + "/" + (physicalId ?? "") }
}

struct Stats: Codable {
    var iso = 0
    var exposureNs: Int64 = 0
    var focusDistance = 0.0
    var activeLens = ""
}

struct Controls: Codable, Equatable {
    var zoom = 1.0
    var ev = 0.0
    var aeLock = false
    var iso: Int?
    var exposureNs: Int64?
    var focusDistance: Double?
    var kelvin: Int?
    var awbLock = false
    var stabilization = false
    var torch = false
}

enum VideoPacket {
    case config(Data)
    case hevc(ptsNs: Int64, isKey: Bool, Data)
    case raw(ptsNs: Int64, width: Int, height: Int, Data)
}

/// One connection to the phone app. Callbacks arrive on the reader thread.
final class PhoneLink {
    private struct Event: Codable {
        let event: String
        var model: String?
        var cameras: [Camera]?
        var degrees: Int?
        var message: String?
    }

    private let socket: Socket
    private let writeQueue = DispatchQueue(label: "phone.write")

    var onHello: (String, [Camera]) -> Void = { _, _ in }
    var onStarted: () -> Void = {}
    var onStats: (Stats) -> Void = { _ in }
    var onOrientation: (Int) -> Void = { _ in }
    var onError: (String) -> Void = { _ in }
    var onVideo: (VideoPacket) -> Void = { _ in }
    var onClosed: () -> Void = {}

    init(serial: String) throws {
        socket = try Adb.connect(serial, "localabstract:tethercam")
    }

    func run() {
        let thread = Thread { [self] in
            do { while true { try readMessage() } } catch { onClosed() }
        }
        thread.name = "phone.read"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func close() { socket.shutDown() }

    func send(_ command: String, _ fields: [String: Any] = [:]) {
        var object = fields
        object["cmd"] = command
        guard let body = try? JSONSerialization.data(withJSONObject: object) else { return }
        var message = Data()
        withUnsafeBytes(of: UInt32(body.count + 1).bigEndian) { message.append(contentsOf: $0) }
        message.append(1)
        message.append(body)
        writeQueue.async { [socket] in try? socket.write(message) }
    }

    private func readMessage() throws {
        let header = try socket.read(5)
        let length = Int(header.integer(at: 0, as: UInt32.self)) - 1
        guard length >= 0, length < 64 << 20 else { throw AdbError("Unexpected data from the phone.") }
        let body = try socket.read(length)
        switch header[4] {
        case 1: try handle(body)
        case 2: onVideo(.config(body))
        case 3 where length > 9:
            onVideo(.hevc(ptsNs: body.integer(at: 0, as: Int64.self), isKey: body[8] == 1, body.dropFirst(9)))
        case 4 where length > 12:
            let w = Int(body.integer(at: 8, as: UInt16.self)), h = Int(body.integer(at: 10, as: UInt16.self))
            guard length == 12 + w * h * 3 / 2 else { throw AdbError("Unexpected data from the phone.") }
            onVideo(.raw(ptsNs: body.integer(at: 0, as: Int64.self), width: w, height: h, body.dropFirst(12)))
        default: break
        }
    }

    private func handle(_ body: Data) throws {
        let e = try JSONDecoder().decode(Event.self, from: body)
        switch e.event {
        case "hello": onHello(e.model ?? "Android phone", e.cameras ?? [])
        case "started": onStarted()
        case "stats": onStats(try JSONDecoder().decode(Stats.self, from: body))
        case "orientation": onOrientation(e.degrees ?? 0)
        case "error": onError(e.message ?? "The phone reported an error.")
        default: break
        }
    }
}

extension Data {
    /// Reads a big-endian integer at an offset from the start of this data.
    func integer<T: FixedWidthInteger>(at offset: Int, as type: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
