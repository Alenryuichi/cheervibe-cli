import CheerVibeWire
import Darwin
import Dispatch
import Foundation

public enum UDSServerError: Error, LocalizedError, Sendable {
    case pathTooLong(path: String, maxBytes: Int)
    case socketFailed(operation: String, errnoValue: Int32)

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let path, let maxBytes):
            return "Unix Domain Socket path '\(path)' exceeds \(maxBytes) bytes."
        case .socketFailed(let op, let err):
            return "UDS \(op) failed with errno=\(err) (\(String(cString: strerror(err))))."
        }
    }
}

// MARK: - Zero-ObjC-Bridge UTF-8 JSON Writer (for Hot-Path `daemon.status`, `ping`, and Error Responses)

/// Appends strict RFC 8259 JSON directly into a reusable `[UInt8]` UTF-8 buffer with ZERO
/// `NSDictionary`/`NSArray`/`NSString` ObjC bridging or `JSONSerialization` allocations.
public struct FastJSONWriter {
    public var bytes: [UInt8]
    private var needsComma: [Bool] = []

    public init(capacity: Int = 1024) {
        self.bytes = []
        self.bytes.reserveCapacity(capacity)
    }

    public mutating func reset() {
        bytes.removeAll(keepingCapacity: true)
        needsComma.removeAll(keepingCapacity: true)
    }

    public mutating func beginObject() {
        appendCommaIfNeeded()
        bytes.append(0x7B) // '{'
        needsComma.append(false)
    }

    public mutating func endObject() {
        _ = needsComma.popLast()
        bytes.append(0x7D) // '}'
        markElementWritten()
    }

    public mutating func writeKey(_ key: String) {
        appendCommaIfNeeded()
        writeEscapedString(key)
        bytes.append(0x3A) // ':'
        if !needsComma.isEmpty {
            needsComma[needsComma.count - 1] = false
        }
    }

    public mutating func field(_ key: String, _ value: String) {
        writeKey(key)
        writeEscapedString(value)
        markElementWritten()
    }

    public mutating func field(_ key: String, _ value: Int) {
        writeKey(key)
        appendASCII(String(value))
        markElementWritten()
    }

    public mutating func field(_ key: String, _ value: Bool) {
        writeKey(key)
        appendASCII(value ? "true" : "false")
        markElementWritten()
    }

    public mutating func field(_ key: String, _ value: Double) {
        writeKey(key)
        if value.isFinite {
            if value == 0.0 {
                bytes.append(0x30) // '0'
            } else {
                appendASCII(String(format: "%.6g", value))
            }
        } else {
            appendASCII("0")
        }
        markElementWritten()
    }

    public mutating func beginObjectField(_ key: String) {
        writeKey(key)
        bytes.append(0x7B) // '{'
        needsComma.append(false)
    }

    public mutating func appendNewline() {
        bytes.append(0x0A) // '\n'
    }

    private mutating func appendCommaIfNeeded() {
        if let last = needsComma.last, last {
            bytes.append(0x2C) // ','
        }
    }

    private mutating func markElementWritten() {
        if !needsComma.isEmpty {
            needsComma[needsComma.count - 1] = true
        }
    }

    @inline(__always)
    private mutating func appendASCII(_ s: String) {
        bytes.append(contentsOf: s.utf8)
    }

    private mutating func writeEscapedString(_ s: String) {
        bytes.append(0x22) // '"'
        for b in s.utf8 {
            switch b {
            case 0x22: // '"'
                bytes.append(0x5C); bytes.append(0x22)
            case 0x5C: // '\\'
                bytes.append(0x5C); bytes.append(0x5C)
            case 0x0A: // '\n'
                bytes.append(0x5C); bytes.append(0x6E)
            case 0x0D: // '\r'
                bytes.append(0x5C); bytes.append(0x72)
            case 0x09: // '\t'
                bytes.append(0x5C); bytes.append(0x74)
            case 0x00..<0x20:
                let hex = Array("0123456789abcdef".utf8)
                bytes.append(0x5C); bytes.append(0x75)
                bytes.append(0x30); bytes.append(0x30)
                bytes.append(hex[Int(b >> 4)])
                bytes.append(hex[Int(b & 0x0F)])
            default:
                bytes.append(b)
            }
        }
        bytes.append(0x22) // '"'
    }
}

/// Lightweight NDJSON request.
public struct UDSServerRequest: @unchecked Sendable {
    public let id: Int
    public let method: String
    public let params: [String: Any]

    public init(id: Int, method: String, params: [String: Any] = [:]) {
        self.id = id
        self.method = method
        self.params = params
    }
}

/// Lightweight NDJSON response wire-identical to `UDSProxyClient`'s `UDSRPCResponse`.
/// Supports zero-ObjC-bridge pre-encoded UTF-8 JSON bytes on hot paths (`daemon.status`, `ping`, errors).
public struct UDSServerResponse: @unchecked Sendable {
    public let id: Int?
    public let ok: Bool
    public let data: Any?
    public let error: [String: Any]?
    public let preEncodedUTF8: [UInt8]?

    public init(
        id: Int?,
        ok: Bool,
        data: Any? = nil,
        error: [String: Any]? = nil,
        preEncodedUTF8: [UInt8]? = nil
    ) {
        self.id = id
        self.ok = ok
        self.data = data
        self.error = error
        self.preEncodedUTF8 = preEncodedUTF8
    }

    public static func rawUTF8(_ bytes: [UInt8], id: Int? = nil, ok: Bool = true) -> UDSServerResponse {
        UDSServerResponse(id: id, ok: ok, data: nil, error: nil, preEncodedUTF8: bytes)
    }

    public static func success(id: Int?, data: Any) -> UDSServerResponse {
        UDSServerResponse(id: id, ok: true, data: data, error: nil)
    }

    public static func failure(
        id: Int?,
        type: String,
        subtype: String? = nil,
        code: Int,
        message: String,
        hint: String? = nil
    ) -> UDSServerResponse {
        var w = FastJSONWriter(capacity: 256)
        w.beginObject()
        w.beginObjectField("error")
        w.field("code", code)
        if let hint { w.field("hint", hint) }
        w.field("message", message)
        if let subtype { w.field("subtype", subtype) }
        w.field("type", type)
        w.endObject()
        if let id { w.field("id", id) }
        w.field("ok", false)
        w.endObject()
        w.appendNewline()
        return UDSServerResponse(id: id, ok: false, data: nil, error: nil, preEncodedUTF8: w.bytes)
    }

    public static func fromCLIError(id: Int?, _ cliErr: CLIError) -> UDSServerResponse {
        failure(
            id: id,
            type: cliErr.type,
            subtype: cliErr.subtype,
            code: cliErr.code,
            message: cliErr.message,
            hint: cliErr.hint
        )
    }

    public func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = ["ok": ok]
        if let id { obj["id"] = id }
        if let data { obj["data"] = data }
        if let error { obj["error"] = error }
        return obj
    }
}

/// Zero-thread, event-driven `DispatchSourceRead` Unix Domain Socket NDJSON RPC server.
///
/// Stage 2B + Latency-Squeeze optimizations:
/// - Zero dedicated `acceptQueue` / `poll()` thread / self-pipe (runs directly on `bleQueue`).
/// - **Zero-ObjC-bridge fast path** for parameterless hot RPCs (`daemon.status`, `ping`) and all error
///   responses: parses `id`/`method` directly from UTF-8 bytes and writes responses via `FastJSONWriter`
///   without touching `JSONSerialization` / `NSDictionary` (targeting `< 100 µs` bare RTT!).
/// - 100% wire-compatible with `UDSProxyClient` (`0700` dir, `0600` socket, `\n`-delimited NDJSON).
public final class UDSProxyServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (UDSServerRequest, @escaping @Sendable (UDSServerResponse) -> Void) -> Void
    public typealias Logger = @Sendable (String) -> Void

    public static var defaultSocketPath: String {
        if let env = ProcessInfo.processInfo.environment["CV_SOCKET_PATH"], !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        return (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Application Support/cheervibe/cvd.sock")
    }

    public let socketPath: String
    private let queue: DispatchQueue
    private let handler: RequestHandler
    private let logger: Logger?

    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var running = false

    // Single reusable 4 KB receive scratch buffer on `queue` (eliminates per-request 4 KB stack/heap allocs).
    private var recvScratch = [UInt8](repeating: 0, count: 4096)

    public init(
        socketPath: String = UDSProxyServer.defaultSocketPath,
        queue: DispatchQueue,
        logger: Logger? = nil,
        handler: @escaping RequestHandler
    ) {
        self.socketPath = (socketPath as NSString).expandingTildeInPath
        self.queue = queue
        self.logger = logger
        self.handler = handler
    }

    deinit {
        stop()
    }

    public func start() throws {
        if running { return }

        Darwin.signal(SIGPIPE, SIG_IGN)

        let fm = FileManager.default
        let parentDir = (socketPath as NSString).deletingLastPathComponent
        if !fm.fileExists(atPath: parentDir) {
            try fm.createDirectory(
                atPath: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } else {
            _ = Darwin.chmod(parentDir, 0o700)
        }

        if fm.fileExists(atPath: socketPath) {
            try fm.removeItem(atPath: socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw UDSServerError.socketFailed(operation: "socket", errnoValue: errno)
        }

        var noSigPipe: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw UDSServerError.pathTooLong(path: socketPath, maxBytes: maxLen)
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
            }
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw UDSServerError.socketFailed(operation: "bind(\(socketPath))", errnoValue: err)
        }

        if Darwin.chmod(socketPath, 0o600) != 0 {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw UDSServerError.socketFailed(operation: "chmod(0600)", errnoValue: err)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw UDSServerError.socketFailed(operation: "listen", errnoValue: err)
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections()
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }

        self.listenFD = fd
        self.acceptSource = source
        self.running = true
        source.resume()

        logger?("UDS DispatchSourceRead server listening on \(socketPath) (mode 0600, 0 dedicated threads)")
    }

    public func stop() {
        guard running else { return }
        running = false
        if let src = acceptSource {
            src.cancel()
            acceptSource = nil
        } else if listenFD >= 0 {
            Darwin.close(listenFD)
        }
        listenFD = -1
        _ = Darwin.unlink(socketPath)
        logger?("UDS server stopped and unlinked \(socketPath)")
    }

    // Runs on `queue`
    private func acceptPendingConnections() {
        guard running, listenFD >= 0 else { return }
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                if errno == EINTR { continue }
                break
            }

            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            let flags = Darwin.fcntl(clientFD, F_GETFL, 0)
            if flags >= 0 {
                _ = Darwin.fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)
            }

            // Optimistic immediate non-blocking read: local AF_UNIX clients almost always have
            // the request line already in the kernel socket buffer -> skip DispatchSourceRead + timer creation!
            let n = recvScratch.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(clientFD, base, raw.count, 0)
            }
            if n > 0, let nlIdx = recvScratch[0..<n].firstIndex(of: 0x0A) {
                dispatchClientLineBytes(fd: clientFD, bytes: ArraySlice(recvScratch[0..<nlIdx]))
                continue
            } else if n == 0 {
                // Probe connection (`UDSProxyClient.probe()` connected and immediately closed)
                Darwin.close(clientFD)
                continue
            } else if n > 0 {
                attachClientReader(fd: clientFD, initial: Data(recvScratch[0..<n]))
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                attachClientReader(fd: clientFD, initial: Data())
                continue
            } else {
                Darwin.close(clientFD)
            }
        }
    }

    private func attachClientReader(fd: Int32, initial: Data) {
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let timeoutTimer = DispatchSource.makeTimerSource(queue: queue)
        var buffer = initial
        var completed = false

        let cleanupAndClose: () -> Void = {
            if !completed {
                completed = true
                timeoutTimer.cancel()
                reader.cancel()
                Darwin.close(fd)
            }
        }

        timeoutTimer.schedule(deadline: .now() + .seconds(5))
        timeoutTimer.setEventHandler { cleanupAndClose() }

        reader.setEventHandler { [weak self] in
            guard !completed, let self else { return }
            while true {
                let n = self.recvScratch.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.recv(fd, base, raw.count, 0)
                }
                if n > 0 {
                    if let nlIdx = self.recvScratch[0..<n].firstIndex(of: 0x0A) {
                        buffer.append(contentsOf: self.recvScratch[0..<nlIdx])
                        completed = true
                        timeoutTimer.cancel()
                        reader.cancel()
                        buffer.withUnsafeBytes { raw in
                            let slice = Array(raw)
                            self.dispatchClientLineBytes(fd: fd, bytes: slice[...])
                        }
                        return
                    }
                    buffer.append(contentsOf: self.recvScratch[0..<n])
                    if buffer.count > 4 * 1024 * 1024 {
                        cleanupAndClose()
                        return
                    }
                } else if n == 0 {
                    completed = true
                    timeoutTimer.cancel()
                    reader.cancel()
                    if buffer.isEmpty {
                        Darwin.close(fd)
                    } else {
                        buffer.withUnsafeBytes { raw in
                            let slice = Array(raw)
                            self.dispatchClientLineBytes(fd: fd, bytes: slice[...])
                        }
                    }
                    return
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    cleanupAndClose()
                    return
                }
            }
        }

        timeoutTimer.resume()
        reader.resume()
    }

    /// Attempts zero-ObjC-bridge parsing for hot parameterless requests (`daemon.status`, `ping`, `ble.status`),
    /// falling back to `JSONSerialization` when non-empty `params` are present.
    private static func tryFastParseSimpleRequest(_ bytes: ArraySlice<UInt8>) -> UDSServerRequest? {
        guard bytes.count >= 14 && bytes.count <= 256 else { return nil }
        guard let str = String(bytes: bytes, encoding: .utf8) else { return nil }
        // Only take fast path if params is absent or `{}` (empty object)
        if let pRange = str.range(of: "\"params\"") {
            let after = str[pRange.upperBound...].trimmingCharacters(in: .whitespaces)
            guard after.hasPrefix(":") else { return nil }
            let val = after.dropFirst().trimmingCharacters(in: .whitespaces)
            guard val.hasPrefix("{}") else { return nil }
        }
        // Extract `"method":"..."`
        guard let mRange = str.range(of: "\"method\"") else { return nil }
        let afterM = str[mRange.upperBound...].trimmingCharacters(in: .whitespaces)
        guard afterM.hasPrefix(":") else { return nil }
        let mVal = afterM.dropFirst().trimmingCharacters(in: .whitespaces)
        guard mVal.hasPrefix("\"") else { return nil }
        let restM = mVal.dropFirst()
        guard let endQuote = restM.firstIndex(of: "\"") else { return nil }
        let method = String(restM[..<endQuote])
        guard !method.isEmpty, !method.contains("\\") else { return nil }

        // Extract optional `"id":<int>`
        var reqID = 1
        if let idRange = str.range(of: "\"id\"") {
            let afterID = str[idRange.upperBound...].trimmingCharacters(in: .whitespaces)
            if afterID.hasPrefix(":") {
                let digits = afterID.dropFirst().trimmingCharacters(in: .whitespaces).prefix { $0.isNumber || $0 == "-" }
                if let parsed = Int(digits) { reqID = parsed }
            }
        }
        return UDSServerRequest(id: reqID, method: method, params: [:])
    }

    private func dispatchClientLineBytes(fd: Int32, bytes: ArraySlice<UInt8>) {
        let sendAndClose: @Sendable (UDSServerResponse) -> Void = { [logger] response in
            Self.writeResponseAndClose(fd: fd, response: response, logger: logger)
        }

        // Hot fast path (zero JSONSerialization / zero NSDictionary!)
        if let fastReq = Self.tryFastParseSimpleRequest(bytes) {
            handler(fastReq, sendAndClose)
            return
        }

        // General path for RPCs with structured `params`
        do {
            let lineData = Data(bytes)
            guard let jsonObj = try JSONSerialization.jsonObject(with: lineData, options: []) as? [String: Any],
                  let method = jsonObj["method"] as? String
            else {
                sendAndClose(.failure(
                    id: nil,
                    type: "validation",
                    subtype: "invalid_json",
                    code: 2001,
                    message: "Invalid JSON RPC request: missing 'method'."
                ))
                return
            }
            let id = (jsonObj["id"] as? Int) ?? 1
            let params = (jsonObj["params"] as? [String: Any]) ?? [:]
            handler(UDSServerRequest(id: id, method: method, params: params), sendAndClose)
        } catch {
            logger?("UDS invalid JSON request: \(error.localizedDescription)")
            sendAndClose(.failure(
                id: nil,
                type: "validation",
                subtype: "invalid_json",
                code: 2001,
                message: "Invalid JSON RPC request: \(error.localizedDescription)"
            ))
        }
    }

    private static func writeResponseAndClose(
        fd: Int32,
        response: UDSServerResponse,
        logger: Logger?
    ) {
        defer { Darwin.close(fd) }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
        var tv = timeval(tv_sec: 5, tv_usec: 0)
        withUnsafePointer(to: &tv) { ptr in
            _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        if let rawBytes = response.preEncodedUTF8 {
            sendAll(fd: fd, bytes: rawBytes)
            return
        }

        do {
            var payload = try JSONSerialization.data(
                withJSONObject: response.toJSONObject(),
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
            payload.append(0x0A) // '\n'
            payload.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var totalSent = 0
                while totalSent < payload.count {
                    let sent = Darwin.send(fd, base.advanced(by: totalSent), payload.count - totalSent, 0)
                    if sent <= 0 { break }
                    totalSent += sent
                }
            }
        } catch {
            logger?("UDS failed to serialize response: \(error.localizedDescription)")
        }
    }

    private static func sendAll(fd: Int32, bytes: [UInt8]) {
        bytes.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < bytes.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), bytes.count - totalSent, 0)
                if sent <= 0 { break }
                totalSent += sent
            }
        }
    }
}
