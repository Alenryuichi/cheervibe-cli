import CheerVibeCore
import Darwin
import Foundation

// MARK: - UDS Proxy Client (`docs/audio-daemon-spec.md` §5.1)

public enum UDSSocketStatus: String, Sendable, Equatable, Hashable, Codable {
    case running
    case notRunning = "not_running"
    case staleSocket = "stale_socket"
}

public struct UDSProbeResult: Sendable, Equatable, Hashable, Codable {
    public let socketPath: String
    public let status: UDSSocketStatus
    public let detail: String

    enum CodingKeys: String, CodingKey {
        case socketPath = "socket_path"
        case status
        case detail
    }
}

public struct UDSRPCRequest: Sendable, Equatable, Codable {
    public let id: Int
    public let method: String
    public let params: [String: JSONValue]

    public init(id: Int = 1, method: String, params: [String: JSONValue] = [:]) {
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct UDSRPCError: Sendable, Equatable, Codable {
    public let type: String
    public let subtype: String?
    public let code: Int
    public let message: String
    public let hint: String?

    public init(
        type: String,
        subtype: String? = nil,
        code: Int,
        message: String,
        hint: String? = nil
    ) {
        self.type = type
        self.subtype = subtype
        self.code = code
        self.message = message
        self.hint = hint
    }
}

public struct UDSRPCResponse: Sendable, Equatable, Codable {
    public let id: Int?
    public let ok: Bool
    public let data: JSONValue?
    public let error: UDSRPCError?

    public init(
        id: Int? = nil,
        ok: Bool,
        data: JSONValue? = nil,
        error: UDSRPCError? = nil
    ) {
        self.id = id
        self.ok = ok
        self.data = data
        self.error = error
    }
}

/// Lightweight Unix Domain Socket client for Phase 2 `cvd` BLE single-connection proxy.
/// When `cvd` is not running, callers transparently fall back to direct CoreBluetooth.
public struct UDSProxyClient: Sendable {
    public let socketPath: String

    public static var defaultSocketPath: String {
        if let env = ProcessInfo.processInfo.environment["CV_SOCKET_PATH"], !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        return (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Application Support/cheervibe/cvd.sock")
    }

    public init(socketPath: String? = nil) {
        self.socketPath = socketPath ?? Self.defaultSocketPath
    }

    /// Checks whether `cvd.sock` exists and accepts local AF_UNIX connections.
    public func probe(timeout: TimeInterval = 0.5) -> UDSProbeResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: socketPath) else {
            return UDSProbeResult(
                socketPath: socketPath,
                status: .notRunning,
                detail: "Phase 2 daemon socket not present; CLI will use direct CoreBluetooth."
            )
        }

        do {
            let fd = try openConnectedSocket(timeout: timeout)
            Darwin.close(fd)
            return UDSProbeResult(
                socketPath: socketPath,
                status: .running,
                detail: "cvd daemon socket is active and accepting connections."
            )
        } catch {
            return UDSProbeResult(
                socketPath: socketPath,
                status: .staleSocket,
                detail: "Socket file exists at \(socketPath) but refused connection (\(error.localizedDescription)). Remove stale socket or restart cvd."
            )
        }
    }

    public var isDaemonAvailable: Bool {
        probe().status == .running
    }

    /// Sends one NDJSON RPC line (`\n`-delimited) to `cvd` and decodes the single-line JSON response.
    public func call(
        method: String,
        params: [String: JSONValue] = [:],
        timeout: TimeInterval = 5.0
    ) throws -> UDSRPCResponse {
        let fd = try openConnectedSocket(timeout: timeout)
        defer { Darwin.close(fd) }

        let request = UDSRPCRequest(id: 1, method: method, params: params)
        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A) // '\n'

        try writeAll(fd: fd, data: payload)
        let responseLine = try readLine(fd: fd)
        do {
            return try JSONDecoder().decode(UDSRPCResponse.self, from: responseLine)
        } catch {
            throw CLIError.bleIO(
                subtype: "uds_decode_error",
                message: "Failed to decode cvd UDS response: \(error.localizedDescription)"
            )
        }
    }

    // MARK: POSIX AF_UNIX Socket Helpers

    private func openConnectedSocket(timeout: TimeInterval) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CLIError.bleIO(subtype: "uds_socket_error", message: "socket(AF_UNIX) failed: errno=\(errno)")
        }

        var tv = timeval(
            tv_sec: Int(timeout),
            tv_usec: Int32((timeout - floor(timeout)) * 1_000_000)
        )
        withUnsafePointer(to: &tv) { ptr in
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw CLIError.validation(subtype: "uds_path_too_long", message: "UDS socket path exceeds \(maxLen) bytes.")
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard connectResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw CLIError.bleIO(
                subtype: "uds_connect_failed",
                message: "connect(\(socketPath)) failed with errno=\(err) (\(String(cString: strerror(err))))"
            )
        }
        return fd
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                if sent <= 0 {
                    throw CLIError.bleIO(subtype: "uds_write_failed", message: "UDS send failed: errno=\(errno)")
                }
                totalSent += sent
            }
        }
    }

    private func readLine(fd: Int32) throws -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                throw CLIError.bleIO(subtype: "uds_read_failed", message: "UDS recv failed: errno=\(errno)")
            }
            if n == 0 {
                break
            }
            if let newlineIdx = chunk[0..<n].firstIndex(of: 0x0A) {
                buffer.append(contentsOf: chunk[0..<newlineIdx])
                break
            }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.count > 4 * 1024 * 1024 {
                throw CLIError.bleIO(subtype: "uds_response_too_large", message: "UDS response exceeded 4 MB limit.")
            }
        }
        guard !buffer.isEmpty else {
            throw CLIError.bleIO(subtype: "uds_empty_response", message: "cvd closed UDS socket without response.")
        }
        return buffer
    }
}
