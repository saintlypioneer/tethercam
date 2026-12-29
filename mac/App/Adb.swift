import Foundation

struct AdbError: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

/// A blocking TCP socket to the local adb server.
final class Socket {
    private let fd: Int32

    init(port: UInt16) throws {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        guard ok else { close(fd); throw AdbError("adb isn't running.") }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        var size: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, 4)
    }

    deinit { close(fd) }

    /// Unblocks any thread waiting in `read`; the descriptor itself is closed on deinit.
    func shutDown() { shutdown(fd, SHUT_RDWR) }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = send(fd, raw.baseAddress! + sent, raw.count - sent, 0)
                guard n > 0 else { throw AdbError("The USB connection was lost.") }
                sent += n
            }
        }
    }

    func read(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
        var got = 0
        while got < count {
            let n = recv(fd, buffer + got, count - got, 0)
            guard n > 0 else { buffer.deallocate(); throw AdbError("The USB connection was lost.") }
            got += n
        }
        return Data(bytesNoCopy: buffer, count: count, deallocator: .custom { p, _ in p.deallocate() })
    }

    func readToEnd() -> Data {
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        while case let n = recv(fd, &chunk, chunk.count, 0), n > 0 { out.append(contentsOf: chunk[..<n]) }
        return out
    }
}

/// Talks to the adb server directly, so video needs no port forwarding or helper process.
enum Adb {
    struct Device: Equatable {
        let serial: String
        let state: String
    }

    static func devices() throws -> [Device] {
        let s = try open()
        try request(s, "host:devices")
        let length = Int(String(decoding: try s.read(4), as: UTF8.self), radix: 16) ?? 0
        return String(decoding: try s.read(length), as: UTF8.self).split(separator: "\n").compactMap {
            let parts = $0.split(separator: "\t")
            // Serials with a colon or "._adb" are wireless; this app is USB only.
            guard parts.count == 2, !parts[0].contains(":"), !parts[0].contains("._adb"),
                  !parts[0].hasPrefix("emulator-") else { return nil }
            return Device(serial: String(parts[0]), state: String(parts[1]))
        }
    }

    static func connect(_ serial: String, _ service: String) throws -> Socket {
        let s = try open()
        try request(s, "host:transport:\(serial)")
        try request(s, service)
        return s
    }

    static func shell(_ serial: String, _ command: String) throws -> String {
        String(decoding: try connect(serial, "shell:\(command)").readToEnd(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func install(_ serial: String, apk: URL) throws {
        guard let adb = binary else { throw AdbError(missingAdb) }
        let (status, output) = try run(adb, ["-s", serial, "install", "-r", apk.path])
        guard status == 0 else { throw AdbError("Couldn't install the phone app: \(output.suffix(200))") }
    }

    private static let missingAdb =
        "adb is missing from this build. Build it with setup.sh, or install Android platform-tools."

    private static func open() throws -> Socket {
        if let s = try? Socket(port: 5037) { return s }
        guard let adb = binary else { throw AdbError(missingAdb) }
        _ = try run(adb, ["start-server"])
        return try Socket(port: 5037)
    }

    private static func request(_ s: Socket, _ text: String) throws {
        try s.write(Data((String(format: "%04x", text.utf8.count) + text).utf8))
        guard String(decoding: try s.read(4), as: UTF8.self) == "OKAY" else {
            throw AdbError("adb refused “\(text)”.")
        }
    }

    /// Prefers a developer's own adb, because two versions keep stopping each other's server.
    private static let binary: URL? = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                Bundle.main.bundlePath + "/Contents/Helpers/adb"]
            .first(where: FileManager.default.isExecutableFile(atPath:)).map(URL.init(fileURLWithPath:))
    }()

    private static func run(_ url: URL, _ args: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = url
        p.arguments = args
        // A file rather than a pipe: the adb server inherits this handle and would hold a pipe open.
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("adb-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: log) }
        let handle = try FileHandle(forWritingTo: log)
        p.standardOutput = handle
        p.standardError = handle
        try p.run()
        p.waitUntilExit()
        return (p.terminationStatus, (try? String(contentsOf: log, encoding: .utf8)) ?? "")
    }
}
