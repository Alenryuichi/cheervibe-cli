import ArgumentParser
import CheerVibeBLE
import CheerVibeCore
import Foundation

// MARK: - `cv raw (read-field | read-slot | send)`

struct RawCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "raw",
        abstract: "Low-level protocol escape hatch for reading raw fields/slots or sending raw BLE frames. [Risk: read/high-risk-write]",
        subcommands: [
            RawReadFieldCommand.self,
            RawReadSlotCommand.self,
            RawSendCommand.self,
        ]
    )
}

struct RawReadFieldCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read-field",
        abstract: "Send 0xE1 <fid> and print the raw 0x0C scalar field response. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Field ID in decimal or 0x hex (e.g. 0x01, 0x1E, 7).")
    var fid: String

    struct OutputData: Encodable, Sendable {
        let fid: UInt8
        let fidHex: String
        let value: UInt8
        let result: UInt8
        let layoutVersion: UInt8

        enum CodingKeys: String, CodingKey {
            case fid
            case fidHex = "fid_hex"
            case value, result
            case layoutVersion = "layout_version"
        }
    }

    func run() async throws {
        let started = Date()
        let parsedFID = try parseByte(fid, label: "fid")
        let store = ConfigStore()
        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        do {
            let hs = try await session.handshake()
            let field = try await session.readField(parsedFID)
            await session.close()

            let data = OutputData(
                fid: field.fid,
                fidHex: String(format: "0x%02X", field.fid),
                value: field.value,
                result: field.resultRaw,
                layoutVersion: field.layoutVersion
            )
            try OutputWriter.emitSuccess(
                command: "raw read-field",
                format: global.effectiveFormat,
                device: hs.deviceSummary,
                data: data,
                startedAt: started,
                transport: transportLabel,
                prettyRenderer: {
                    "FID \(data.fidHex) = \(data.value) (0x\(String(format: "%02X", data.value)), result=\(data.result), layout_ver=\(data.layoutVersion))"
                }
            )
        } catch {
            await session.close()
            throw error
        }
    }
}

struct RawReadSlotCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "read-slot",
        abstract: "Send 0xED <slot_id> (1..34) and display raw 13-byte SlotConfig and decoded actions. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Slot ID (1..34).")
    var slotID: Int

    struct OutputData: Encodable, Sendable {
        let slotID: UInt8
        let rawHex: String
        let slot: SlotConfig
        let clickDSL: String
        let doubleDSL: String
        let longDSL: String

        enum CodingKeys: String, CodingKey {
            case slotID = "slot_id"
            case rawHex = "raw_hex"
            case slot
            case clickDSL = "click_dsl"
            case doubleDSL = "double_dsl"
            case longDSL = "long_dsl"
        }
    }

    func run() async throws {
        let started = Date()
        guard (1...34).contains(slotID) else {
            throw CLIError.validation(subtype: "invalid_slot_id", message: "slot_id must be in range 1..34, got \(slotID).")
        }
        let store = ConfigStore()
        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        do {
            let hs = try await session.handshake()
            let slot = try await session.readSlot(UInt8(slotID))
            await session.close()

            let data = OutputData(
                slotID: slot.slotID,
                rawHex: HexCodec.encode(slot.encode()),
                slot: slot,
                clickDSL: ActionSpec.decompile(slot.click, platform: .macos).dslString,
                doubleDSL: ActionSpec.decompile(slot.double, platform: .macos).dslString,
                longDSL: ActionSpec.decompile(slot.long, platform: .macos).dslString
            )
            try OutputWriter.emitSuccess(
                command: "raw read-slot",
                format: global.effectiveFormat,
                device: hs.deviceSummary,
                data: data,
                startedAt: started,
                transport: transportLabel,
                prettyRenderer: {
                    "Slot #\(data.slotID): \(data.rawHex)\n  click=\(data.clickDSL) double=\(data.doubleDSL) long=\(data.longDSL)"
                }
            )
        } catch {
            await session.close()
            throw error
        }
    }
}

struct RawSendCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "send",
        abstract: "Send a raw 16-byte (or 4-byte 0xEC) hex frame to 2b11 withoutResponse. [Risk: high-risk-write]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Hex string (16 bytes, or 4 bytes for 0xEC sync window).")
    var hex: String

    @Option(name: .long, help: "Milliseconds to collect uplink notifications after sending.")
    var waitMs: Int = 400

    @Flag(name: .long, help: "Confirm high-risk raw frame transmission (required).")
    var yes: Bool = false

    struct OutputData: Encodable, Sendable {
        let sentHex: String
        let byteCount: Int
        let receivedCount: Int
        let received: [String]

        enum CodingKeys: String, CodingKey {
            case sentHex = "sent_hex"
            case byteCount = "byte_count"
            case receivedCount = "received_count"
            case received
        }
    }

    func run() async throws {
        let started = Date()
        let bytes = try HexCodec.decode(hex)
        guard bytes.count == ProtocolConstants.frameLength || bytes.count == ProtocolConstants.syncFrameLength else {
            throw CLIError.validation(
                subtype: "invalid_frame_length",
                message: "Raw frame must be 16 bytes (or 4 bytes for 0xEC), got \(bytes.count) bytes."
            )
        }
        guard yes else {
            throw CLIError.confirmationRequired(action: "raw send \(HexCodec.encode(bytes))", risk: "high-risk-write")
        }

        let store = ConfigStore()
        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        do {
            let hs = try await session.handshake()
            let replies = try await session.rawSend(bytes, waitMs: waitMs)
            await session.close()

            let data = OutputData(
                sentHex: HexCodec.encode(bytes),
                byteCount: bytes.count,
                receivedCount: replies.count,
                received: replies.map { "\($0)" }
            )
            try OutputWriter.emitSuccess(
                command: "raw send",
                format: global.effectiveFormat,
                device: hs.deviceSummary,
                data: data,
                startedAt: started,
                transport: transportLabel,
                prettyRenderer: {
                    "Sent \(data.byteCount)B: \(data.sentHex)\nReceived \(data.receivedCount) frame(s)."
                }
            )
        } catch {
            await session.close()
            throw error
        }
    }
}

private func parseByte(_ raw: String, label: String) throws -> UInt8 {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let parsed: UInt8?
    if trimmed.hasPrefix("0x") {
        parsed = UInt8(trimmed.dropFirst(2), radix: 16)
    } else {
        parsed = UInt8(trimmed, radix: 10)
    }
    guard let value = parsed else {
        throw CLIError.validation(
            subtype: "invalid_\(label)",
            message: "Invalid \(label) '\(raw)'. Expected 0..255 in decimal or 0x hex."
        )
    }
    return value
}

// MARK: - `cv daemon (status | install | uninstall | start | stop | restart | logs)`

enum DaemonPaths {
    static let label = "com.cheervibe.daemon"

    static var launchAgentURL: URL {
        URL(fileURLWithPath: (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/LaunchAgents/\(label).plist"))
    }

    static var logFileURL: URL {
        URL(fileURLWithPath: (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Logs/cheervibe/cvd.log"))
    }

    static var candidateBinaryPaths: [String] {
        [
            (NSHomeDirectory() as NSString).appendingPathComponent(".local/bin/cvd"),
            "/usr/local/bin/cvd",
            "/opt/homebrew/bin/cvd",
        ]
    }

    static func findInstalledBinary() -> String? {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["CVD_BIN"], fm.isExecutableFile(atPath: env) {
            return env
        }
        // Prefer cvd colocated alongside the running cv executable (works cleanly under $PATH invocation).
        if let execURL = Bundle.main.executableURL {
            let sibling = execURL
                .resolvingSymlinksInPath()
                .deletingLastPathComponent()
                .appendingPathComponent("cvd")
                .path
            if fm.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }
        if let standard = candidateBinaryPaths.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return standard
        }
        if let argv0 = CommandLine.arguments.first {
            let sibling = URL(fileURLWithPath: argv0)
                .resolvingSymlinksInPath()
                .deletingLastPathComponent()
                .appendingPathComponent("cvd")
                .path
            if fm.isExecutableFile(atPath: sibling) {
                return sibling
            }
        }
        return nil
    }
}

struct DaemonCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "daemon",
        abstract: "Manage the Phase 2 cvd background daemon LaunchAgent (voice forwarding & BLE UDS proxy). [Risk: read/write/high-risk-write]",
        subcommands: [
            DaemonStatusCommand.self,
            DaemonInstallCommand.self,
            DaemonUninstallCommand.self,
            DaemonStartCommand.self,
            DaemonStopCommand.self,
            DaemonRestartCommand.self,
            DaemonLogsCommand.self,
        ]
    )
}

struct DaemonStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Inspect Phase 2 cvd LaunchAgent installation and live daemon/BLE/mic/voice status via UDS. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    struct OutputData: Encodable, Sendable {
        let installed: Bool
        let binaryPath: String?
        let launchAgentPath: String
        let launchAgentPresent: Bool
        let running: Bool
        let socketPath: String
        let socketStatus: UDSSocketStatus
        let logPath: String
        let bleState: String?
        let bleConnected: Bool?
        let needsRepair: Bool?
        let micReady: Bool?
        let micUID: String?
        let micDriver: String?
        let uptimeSeconds: Int?
        let deviceName: String?
        let deviceUUID: String?
        let voice: JSONValue?
        let lastError: String?
        let hint: String?

        enum CodingKeys: String, CodingKey {
            case installed
            case binaryPath = "binary_path"
            case launchAgentPath = "launch_agent_path"
            case launchAgentPresent = "launch_agent_present"
            case running
            case socketPath = "socket_path"
            case socketStatus = "socket_status"
            case logPath = "log_path"
            case bleState = "ble_state"
            case bleConnected = "ble_connected"
            case needsRepair = "needs_repair"
            case micReady = "mic_ready"
            case micUID = "mic_uid"
            case micDriver = "mic_driver"
            case uptimeSeconds = "uptime_seconds"
            case deviceName = "device_name"
            case deviceUUID = "device_uuid"
            case voice
            case lastError = "last_error"
            case hint
        }
    }

    func run() async throws {
        let started = Date()
        let fm = FileManager.default
        let binary = DaemonPaths.findInstalledBinary()
        let plistPresent = fm.fileExists(atPath: DaemonPaths.launchAgentURL.path)
        let uds = UDSProxyClient()
        let probe = uds.probe(timeout: 0.3)

        var bleState: String?
        var bleConnected: Bool?
        var needsRepair: Bool?
        var micReady: Bool?
        var micUID: String?
        var micDriver: String?
        var uptimeSeconds: Int?
        var deviceName: String?
        var deviceUUID: String?
        var voice: JSONValue?
        var lastError: String?

        if probe.status == .running {
            if let live = try? uds.callData(method: "daemon.status", timeout: max(global.timeout, 3.0)),
               case .object(let obj) = live
            {
                if case .string(let s)? = obj["ble_state"] { bleState = s }
                if case .bool(let b)? = obj["connected"] { bleConnected = b }
                if case .bool(let b)? = obj["needs_repair"] { needsRepair = b }
                if case .bool(let b)? = obj["mic_ready"] { micReady = b }
                if case .string(let s)? = obj["mic_uid"] { micUID = s }
                if case .string(let s)? = obj["mic_driver"] { micDriver = s }
                if case .int(let i)? = obj["uptime_seconds"] { uptimeSeconds = i }
                if case .string(let s)? = obj["device_name"] { deviceName = s }
                if case .string(let s)? = obj["device_uuid"] { deviceUUID = s }
                voice = obj["voice"]
                if case .string(let s)? = obj["last_error"] { lastError = s }
            }
        }

        let hint: String? = (binary == nil && !plistPresent && probe.status == .notRunning)
            ? "Phase 2 daemon (cvd) is not installed yet. CLI operates in Phase 1 direct CoreBluetooth mode."
            : nil

        let data = OutputData(
            installed: binary != nil && plistPresent,
            binaryPath: binary,
            launchAgentPath: DaemonPaths.launchAgentURL.path,
            launchAgentPresent: plistPresent,
            running: probe.status == .running,
            socketPath: probe.socketPath,
            socketStatus: probe.status,
            logPath: DaemonPaths.logFileURL.path,
            bleState: bleState,
            bleConnected: bleConnected,
            needsRepair: needsRepair,
            micReady: micReady,
            micUID: micUID,
            micDriver: micDriver,
            uptimeSeconds: uptimeSeconds,
            deviceName: deviceName,
            deviceUUID: deviceUUID,
            voice: voice,
            lastError: lastError,
            hint: hint
        )

        try OutputWriter.emitSuccess(
            command: "daemon status",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: probe.status == .running ? "uds_daemon" : "offline",
            prettyRenderer: {
                var lines = [
                    "cvd daemon status:",
                    "  running:       \(data.running)",
                    "  socket:        \(data.socketPath) [\(data.socketStatus.rawValue)]",
                    "  launch_agent:  \(data.launchAgentPath) [\(data.launchAgentPresent ? "present" : "not_installed")]",
                    "  binary:        \(data.binaryPath ?? "(not installed)")",
                ]
                if let bleState = data.bleState {
                    lines.append("  ble_state:     \(bleState)\(data.deviceName.map { " (\($0))" } ?? "")")
                }
                if let micReady = data.micReady {
                    let driverDesc = data.micDriver.map { " [\($0)]" } ?? ""
                    let uidDesc = data.micUID.map { " (\($0))" } ?? ""
                    lines.append("  mic_ready:     \(micReady)\(driverDesc)\(uidDesc)")
                }
                if let voice = data.voice, case .object(let vobj) = voice,
                   case .string(let phase)? = vobj["phase"]
                {
                    lines.append("  voice_phase:   \(phase)")
                }
                if let hint = data.hint {
                    lines.append("  hint:          \(hint)")
                }
                return lines.joined(separator: "\n")
            }
        )
    }
}

struct DaemonInstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Install ~/Library/LaunchAgents/com.cheervibe.daemon.plist for Phase 2 cvd daemon. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Confirm installation without interactive prompt.")
    var yes: Bool = false

    struct OutputData: Encodable, Sendable {
        let launchAgentPath: String
        let binaryPath: String

        enum CodingKeys: String, CodingKey {
            case launchAgentPath = "launch_agent_path"
            case binaryPath = "binary_path"
        }
    }

    func run() async throws {
        let started = Date()
        guard let binaryPath = DaemonPaths.findInstalledBinary() else {
            throw CLIError.notImplementedPhase2(command: "daemon install")
        }

        let fm = FileManager.default
        try fm.createDirectory(at: DaemonPaths.launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: DaemonPaths.logFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let configPath = ConfigStore().baseURL.appendingPathComponent("daemon.yaml").path
        let plist: [String: Any] = [
            "Label": DaemonPaths.label,
            "ProgramArguments": [binaryPath, "--config", configPath],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 10,
            "StandardOutPath": DaemonPaths.logFileURL.path,
            "StandardErrorPath": DaemonPaths.logFileURL.path,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: DaemonPaths.launchAgentURL, options: .atomic)

        let data = OutputData(launchAgentPath: DaemonPaths.launchAgentURL.path, binaryPath: binaryPath)
        try OutputWriter.emitSuccess(
            command: "daemon install",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: { "Installed LaunchAgent at \(data.launchAgentPath)" }
        )
    }
}

struct DaemonUninstallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Stop cvd and remove ~/Library/LaunchAgents/com.cheervibe.daemon.plist. [Risk: high-risk-write]"
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Confirm high-risk LaunchAgent removal (required).")
    var yes: Bool = false

    struct OutputData: Encodable, Sendable {
        let removed: Bool
        let launchAgentPath: String

        enum CodingKeys: String, CodingKey {
            case removed
            case launchAgentPath = "launch_agent_path"
        }
    }

    func run() async throws {
        let started = Date()
        guard yes else {
            throw CLIError.confirmationRequired(action: "daemon uninstall", risk: "high-risk-write")
        }

        let fm = FileManager.default
        let plistPath = DaemonPaths.launchAgentURL.path
        guard fm.fileExists(atPath: plistPath) else {
            throw CLIError.notImplementedPhase2(command: "daemon uninstall")
        }

        _ = runLaunchctl(["bootout", "gui/\(getuid())", plistPath])
        try fm.removeItem(atPath: plistPath)

        let data = OutputData(removed: true, launchAgentPath: plistPath)
        try OutputWriter.emitSuccess(
            command: "daemon uninstall",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: { "Removed LaunchAgent \(plistPath)" }
        )
    }
}

struct DaemonStartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "start",
        abstract: "Start the Phase 2 cvd LaunchAgent. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Run cvd in the foreground (Phase 2).")
    var foreground: Bool = false

    struct OutputData: Encodable, Sendable {
        let started: Bool
        let label: String
    }

    func run() async throws {
        let started = Date()
        let plistPath = DaemonPaths.launchAgentURL.path
        guard FileManager.default.fileExists(atPath: plistPath) else {
            throw CLIError.notImplementedPhase2(command: "daemon start")
        }
        var code = runLaunchctl(["bootstrap", "gui/\(getuid())", plistPath])
        if code != 0 {
            code = runLaunchctl(["kickstart", "-k", "gui/\(getuid())/\(DaemonPaths.label)"])
        }
        guard code == 0 else {
            throw CLIError(
                exitCode: .environmentError,
                type: "environment",
                subtype: "daemon_start_failed",
                code: 3005,
                message: "launchctl failed to start \(DaemonPaths.label) (exit \(code)).",
                hint: "Inspect \(plistPath) or run `cv daemon install --yes`."
            )
        }
        let data = OutputData(started: true, label: DaemonPaths.label)
        try OutputWriter.emitSuccess(
            command: "daemon start",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: { "Started \(DaemonPaths.label)." }
        )
    }
}

struct DaemonStopCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop",
        abstract: "Gracefully stop the Phase 2 cvd LaunchAgent. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Force terminate cvd.")
    var force: Bool = false

    struct OutputData: Encodable, Sendable {
        let stopped: Bool
        let label: String
    }

    func run() async throws {
        let started = Date()
        let plistPath = DaemonPaths.launchAgentURL.path
        guard FileManager.default.fileExists(atPath: plistPath) else {
            throw CLIError.notImplementedPhase2(command: "daemon stop")
        }
        _ = runLaunchctl(["bootout", "gui/\(getuid())", plistPath])
        let data = OutputData(stopped: true, label: DaemonPaths.label)
        try OutputWriter.emitSuccess(
            command: "daemon stop",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: { "Stopped \(DaemonPaths.label)." }
        )
    }
}

struct DaemonRestartCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart",
        abstract: "Restart the Phase 2 cvd LaunchAgent. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    struct OutputData: Encodable, Sendable {
        let restarted: Bool
        let label: String
    }

    func run() async throws {
        let started = Date()
        let plistPath = DaemonPaths.launchAgentURL.path
        guard FileManager.default.fileExists(atPath: plistPath) else {
            throw CLIError.notImplementedPhase2(command: "daemon restart")
        }
        var code = runLaunchctl(["kickstart", "-k", "gui/\(getuid())/\(DaemonPaths.label)"])
        if code != 0 {
            // LaunchAgent may be unloaded (e.g., after `cv daemon stop` or fresh `install`); bootstrap it.
            code = runLaunchctl(["bootstrap", "gui/\(getuid())", plistPath])
        }
        guard code == 0 else {
            throw CLIError(
                exitCode: .environmentError,
                type: "environment",
                subtype: "daemon_restart_failed",
                code: 3006,
                message: "launchctl failed to restart \(DaemonPaths.label) (exit \(code)).",
                hint: "Inspect \(plistPath) or run `cv daemon install --yes`."
            )
        }
        let data = OutputData(restarted: true, label: DaemonPaths.label)
        try OutputWriter.emitSuccess(
            command: "daemon restart",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: { "Restarted \(DaemonPaths.label)." }
        )
    }
}

struct DaemonLogsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "logs",
        abstract: "Show recent Phase 2 cvd daemon logs from ~/Library/Logs/cheervibe/cvd.log. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Option(name: .long, help: "Number of trailing log lines to show.")
    var tail: Int = 50

    struct OutputData: Encodable, Sendable {
        let logPath: String
        let exists: Bool
        let lines: [String]

        enum CodingKeys: String, CodingKey {
            case logPath = "log_path"
            case exists, lines
        }
    }

    func run() async throws {
        let started = Date()
        let logURL = DaemonPaths.logFileURL
        guard FileManager.default.fileExists(atPath: logURL.path) else {
            throw CLIError.notImplementedPhase2(command: "daemon logs")
        }
        let content = try String(contentsOf: logURL, encoding: .utf8)
        let allLines = content.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let slice = Array(allLines.suffix(max(tail, 1)))
        let data = OutputData(logPath: logURL.path, exists: true, lines: slice)
        try OutputWriter.emitSuccess(
            command: "daemon logs",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: { slice.joined(separator: "\n") }
        )
    }
}

@discardableResult
private func runLaunchctl(_ args: [String]) -> Int32 {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    proc.arguments = args
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    do {
        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus
    } catch {
        return -1
    }
}
