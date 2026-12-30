import ArgumentParser
import CheerVibeBLE
import CheerVibeCore
import Darwin
import Foundation
import Yams

// MARK: - Output Format & Global Options

public enum OutputFormat: String, ExpressibleByArgument, CaseIterable, Sendable {
    case pretty
    case json
    case yaml
}

public struct GlobalOptions: ParsableArguments, Sendable {
    @Option(name: .long, help: "Target device CoreBluetooth UUID or alias (overrides state.json / CV_DEVICE).")
    public var device: String?

    @Option(name: .long, help: "Filter target device by Bluetooth channel (1, 2, or 3).")
    public var channel: Int?

    @Option(name: .long, help: "Output format: pretty, json, or yaml (defaults to pretty on TTY, json on non-TTY).")
    public var format: OutputFormat?

    @Flag(name: .long, help: "Shortcut for --format json (machine-readable stdout/stderr envelopes).")
    public var json: Bool = false

    @Option(name: .long, help: "BLE connect and per-step timeout in seconds.")
    public var timeout: Double = 10.0

    @Flag(name: .long, help: "Bypass Phase 2 cvd UDS proxy and connect directly via CoreBluetooth.")
    public var noDaemon: Bool = false

    @Flag(name: [.short, .long], help: "Emit BLE frame and state-machine debug logs to stderr.")
    public var verbose: Bool = false

    public init() {}

    public var effectiveFormat: OutputFormat {
        if json { return .json }
        if let format { return format }
        if let env = ProcessInfo.processInfo.environment["CV_FORMAT"]?.lowercased(),
           let parsed = OutputFormat(rawValue: env)
        {
            return parsed
        }
        return isatty(STDOUT_FILENO) != 0 ? .pretty : .json
    }

    public func validateChannel() throws {
        if let channel, !(1...3).contains(channel) {
            throw CLIError.validation(
                subtype: "invalid_channel",
                message: "Invalid --channel '\(channel)'. Must be 1, 2, or 3."
            )
        }
    }

    public func makeLogger() -> (@Sendable (String) -> Void)? {
        guard verbose else { return nil }
        return { line in
            let msg = "[cv] \(line)\n"
            if let data = msg.data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
        }
    }
}

// MARK: - Output Formatting (stdout = success envelope, stderr = error envelope)

public enum OutputWriter {
    public static func writeStdout(_ text: String) {
        let out = text.hasSuffix("\n") ? text : text + "\n"
        if let data = out.data(using: .utf8) {
            FileHandle.standardOutput.write(data)
        }
    }

    public static func writeStderr(_ text: String) {
        let out = text.hasSuffix("\n") ? text : text + "\n"
        if let data = out.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }

    public static func emitSuccess<T: Encodable & Sendable>(
        command: String,
        format: OutputFormat,
        device: DeviceSummary? = nil,
        data: T,
        startedAt: Date? = nil,
        transport: String = "offline",
        prettyRenderer: (() -> String)? = nil,
        yamlRenderer: (() throws -> String)? = nil
    ) throws {
        switch format {
        case .json:
            let meta: EnvelopeMeta? = startedAt.map {
                EnvelopeMeta(
                    durationMs: max(0, Int(Date().timeIntervalSince($0) * 1000.0)),
                    transport: transport
                )
            }
            let envelope = SuccessEnvelope(
                command: command,
                device: device,
                data: data,
                meta: meta
            )
            writeStdout(try EnvelopeCodec.encodeJSON(envelope, pretty: true))

        case .yaml:
            if let yamlRenderer {
                writeStdout(try yamlRenderer())
            } else {
                let yaml = try YAMLEncoder().encode(data)
                writeStdout(yaml)
            }

        case .pretty:
            if let prettyRenderer {
                writeStdout(prettyRenderer())
            } else {
                let meta: EnvelopeMeta? = startedAt.map {
                    EnvelopeMeta(
                        durationMs: max(0, Int(Date().timeIntervalSince($0) * 1000.0)),
                        transport: transport
                    )
                }
                let envelope = SuccessEnvelope(command: command, device: device, data: data, meta: meta)
                writeStdout(try EnvelopeCodec.encodeJSON(envelope, pretty: true))
            }
        }
    }

    public static func emitError(_ error: CLIError, command: String, format: OutputFormat) {
        switch format {
        case .json, .yaml:
            let envelope = error.toEnvelope(command: command)
            if let json = try? EnvelopeCodec.encodeJSON(envelope, pretty: true) {
                writeStderr(json)
            } else {
                writeStderr("{\"ok\":false,\"command\":\"\(command)\",\"error\":{\"type\":\"\(error.type)\",\"message\":\"\(error.message)\"}}")
            }
        case .pretty:
            var lines: [String] = []
            lines.append("Error [\(error.type)/\(error.subtype)] (exit \(error.exitCode.rawValue)): \(error.message)")
            if let hint = error.hint {
                lines.append("Hint: \(hint)")
            }
            writeStderr(lines.joined(separator: "\n"))
        }
    }
}

// MARK: - Local Config & State Store (`~/.config/cheervibe`)

public struct DeviceAliasRecord: Sendable, Equatable, Codable {
    public var uuid: String
    public var channel: Int?
    public var name: String?

    public init(uuid: String, channel: Int? = nil, name: String? = nil) {
        self.uuid = uuid
        self.channel = channel
        self.name = name
    }
}

public struct LocalState: Sendable, Equatable, Codable {
    public var defaultDevice: String?
    public var defaultChannel: Int?
    public var aliases: [String: DeviceAliasRecord]
    public var activeProfile: String?
    public var previousProfile: String?

    public init(
        defaultDevice: String? = nil,
        defaultChannel: Int? = nil,
        aliases: [String: DeviceAliasRecord] = [:],
        activeProfile: String? = nil,
        previousProfile: String? = nil
    ) {
        self.defaultDevice = defaultDevice
        self.defaultChannel = defaultChannel
        self.aliases = aliases
        self.activeProfile = activeProfile
        self.previousProfile = previousProfile
    }

    enum CodingKeys: String, CodingKey {
        case defaultDevice = "default_device"
        case defaultChannel = "default_channel"
        case aliases
        case activeProfile = "active_profile"
        case previousProfile = "previous_profile"
    }
}

public struct ConfigStore: Sendable {
    public let baseURL: URL
    public var stateURL: URL { baseURL.appendingPathComponent("state.json") }
    public var profilesURL: URL { baseURL.appendingPathComponent("profiles", isDirectory: true) }
    public var backupsURL: URL { baseURL.appendingPathComponent("backups", isDirectory: true) }

    public init(basePath: String? = nil) {
        let resolved: String
        if let basePath {
            resolved = (basePath as NSString).expandingTildeInPath
        } else if let env = ProcessInfo.processInfo.environment["CV_CONFIG_DIR"], !env.isEmpty {
            resolved = (env as NSString).expandingTildeInPath
        } else {
            resolved = (NSHomeDirectory() as NSString).appendingPathComponent(".config/cheervibe")
        }
        self.baseURL = URL(fileURLWithPath: resolved, isDirectory: true)
    }

    public func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: baseURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: profilesURL, withIntermediateDirectories: true)
        try fm.createDirectory(at: backupsURL, withIntermediateDirectories: true)
    }

    public func loadState() throws -> LocalState {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stateURL.path) else {
            return LocalState()
        }
        do {
            let data = try Data(contentsOf: stateURL)
            return try JSONDecoder().decode(LocalState.self, from: data)
        } catch {
            throw CLIError.validation(
                subtype: "invalid_state_file",
                message: "Failed to parse \(stateURL.path): \(error.localizedDescription)"
            )
        }
    }

    public func saveState(_ state: LocalState) throws {
        try ensureDirectories()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(state)
        try data.write(to: stateURL, options: .atomic)
    }

    public func resolveDeviceTarget(global: GlobalOptions) throws -> (uuid: String?, channel: Int?) {
        try global.validateChannel()
        let state = (try? loadState()) ?? LocalState()
        let rawDevice = global.device
            ?? ProcessInfo.processInfo.environment["CV_DEVICE"]
            ?? state.defaultDevice

        if let rawDevice, !rawDevice.isEmpty {
            if let alias = state.aliases[rawDevice] {
                return (alias.uuid, global.channel ?? alias.channel ?? state.defaultChannel)
            }
            return (rawDevice, global.channel ?? state.defaultChannel)
        }
        return (nil, global.channel ?? state.defaultChannel)
    }

    /// Resolves a profile argument (direct file path or named profile under `~/.config/cheervibe/profiles/`).
    public func resolveProfileURL(_ nameOrFile: String) throws -> (url: URL, searchDir: URL) {
        let fm = FileManager.default
        let expanded = (nameOrFile as NSString).expandingTildeInPath
        let directURL = URL(fileURLWithPath: expanded)
        if fm.fileExists(atPath: directURL.path) {
            return (directURL, directURL.deletingLastPathComponent())
        }

        let inProfiles = profilesURL.appendingPathComponent(
            nameOrFile.hasSuffix(".yaml") || nameOrFile.hasSuffix(".yml") ? nameOrFile : "\(nameOrFile).yaml"
        )
        if fm.fileExists(atPath: inProfiles.path) {
            return (inProfiles, profilesURL)
        }

        let ymlFallback = profilesURL.appendingPathComponent("\(nameOrFile).yml")
        if fm.fileExists(atPath: ymlFallback.path) {
            return (ymlFallback, profilesURL)
        }

        throw CLIError.validation(
            subtype: "profile_not_found",
            message: "Profile '\(nameOrFile)' not found as a file or in \(profilesURL.path).",
            hint: "Pass a valid YAML file path or run 'cv profile list' to see saved profiles."
        )
    }

    public func loadProfile(_ nameOrFile: String, resolveExtends: Bool = true) throws -> (profile: Profile, url: URL) {
        let (url, searchDir) = try resolveProfileURL(nameOrFile)
        var profile = try Profile.load(fromFile: url)
        if resolveExtends {
            profile = try profile.resolveExtends { parentName in
                let parentInSame = searchDir.appendingPathComponent("\(parentName).yaml")
                if FileManager.default.fileExists(atPath: parentInSame.path) {
                    return try Profile.load(fromFile: parentInSame)
                }
                let parentInConfig = self.profilesURL.appendingPathComponent("\(parentName).yaml")
                return try Profile.load(fromFile: parentInConfig)
            }
        }
        return (profile, url)
    }

    public func listSavedProfiles() -> [URL] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: profilesURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return items
            .filter { $0.pathExtension == "yaml" || $0.pathExtension == "yml" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func resolveBackupURL(_ backupID: String) throws -> URL {
        let fm = FileManager.default
        let expanded = (backupID as NSString).expandingTildeInPath
        if fm.fileExists(atPath: expanded) {
            return URL(fileURLWithPath: expanded)
        }
        let fileName = backupID.hasSuffix(".yaml") ? backupID : "\(backupID).yaml"
        let url = backupsURL.appendingPathComponent(fileName)
        guard fm.fileExists(atPath: url.path) else {
            throw CLIError.validation(
                subtype: "backup_not_found",
                message: "Backup '\(backupID)' not found in \(backupsURL.path)."
            )
        }
        return url
    }
}

// MARK: - BLE Session Factory (Transparent UDS Proxy + Direct CoreBluetooth Fallback)

public enum BLEClientFactory {
    public static func openSession(
        global: GlobalOptions,
        store: ConfigStore = ConfigStore()
    ) async throws -> (session: any CheerVibeBackend, transportLabel: String) {
        let logger = global.makeLogger()

        // Transparently route through Phase 2 `cvd` UDS proxy whenever running and `--no-daemon` is false.
        if !global.noDaemon {
            let uds = UDSProxyClient()
            let probe = uds.probe(timeout: 0.3)
            if probe.status == .running {
                logger?("Routing BLE command via Phase 2 cvd UDS proxy at \(probe.socketPath)")
                let backend = UDSDeviceBackend(
                    client: uds,
                    timeout: max(global.timeout, 15.0),
                    logger: logger
                )
                return (backend, backend.transportLabel)
            } else {
                logger?("cvd daemon not running (\(probe.status.rawValue)); falling back to direct CoreBluetooth.")
            }
        }

        let target = try store.resolveDeviceTarget(global: global)
        let transport = try await CoreBluetoothTransport.connect(
            deviceUUID: target.uuid,
            channel: target.channel,
            timeout: global.timeout,
            logger: logger
        )
        let session = DeviceSession(
            transport: transport,
            timing: .production,
            officialAppChecker: SystemOfficialAppChecker(),
            logger: logger
        )
        return (session, session.transportLabel)
    }
}
