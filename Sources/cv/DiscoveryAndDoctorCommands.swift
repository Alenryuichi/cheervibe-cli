import ArgumentParser
import CheerVibeBLE
import CheerVibeCore
import Foundation

// MARK: - `cv scan`

struct ScanCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "scan",
        abstract: "Discover connected or advertising CheerVibe devices. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Option(name: .long, help: "Fallback BLE advertising scan duration in seconds.")
    var duration: Double = 3.0

    @Flag(name: .long, help: "Also scan for advertising BLE peripherals even if connected devices are found.")
    var includeAdvertising: Bool = false

    struct OutputData: Encodable, Sendable {
        let count: Int
        let devices: [DiscoveredDevice]
    }

    func run() async throws {
        let started = Date()
        try global.validateChannel()
        var devices = try await CoreBluetoothTransport.scan(
            duration: duration,
            includeAdvertising: includeAdvertising,
            timeout: global.timeout,
            logger: global.makeLogger()
        )
        if let channel = global.channel {
            devices = devices.filter { $0.channel == channel }
        }
        let data = OutputData(count: devices.count, devices: devices)
        try OutputWriter.emitSuccess(
            command: "scan",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "direct_ble",
            prettyRenderer: {
                if devices.isEmpty {
                    return "No CheerVibe devices found."
                }
                var lines = ["Found \(devices.count) CheerVibe device(s):"]
                for dev in devices {
                    let ch = dev.channel.map { " ch\($0)" } ?? ""
                    let src = dev.isConnectedToSystem ? "connected(HID)" : "advertising"
                    let rssi = dev.rssi.map { " rssi=\($0)" } ?? ""
                    lines.append("  - \(dev.name)\(ch)  \(dev.uuid)  [\(src)\(rssi)]")
                }
                return lines.joined(separator: "\n")
            }
        )
    }
}

// MARK: - `cv doctor`

struct DoctorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Run read-only environment, Bluetooth TCC, conflict, hotkey, and optional BLE checks. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Run offline checks only (do not scan or connect over Bluetooth).")
    var offline: Bool = false

    enum CheckStatus: String, Encodable, Sendable {
        case pass
        case warn
        case fail
        case info
    }

    struct CheckItem: Encodable, Sendable {
        let name: String
        let status: CheckStatus
        let message: String
        let hint: String?
        let details: [String: JSONValue]?
    }

    struct OutputData: Encodable, Sendable {
        let offline: Bool
        let healthy: Bool
        let summary: [String: Int]
        let checks: [CheckItem]
    }

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        var checks: [CheckItem] = []

        // 1. config_dir
        checks.append(checkConfigDir(store: store))

        // 2. bluetooth_tcc
        let auth = CoreBluetoothEnvironment.authorizationStatus()
        checks.append(checkBluetoothTCC(auth: auth))

        // 3. bluetooth_power
        let powerCheck = await checkBluetoothPower(auth: auth, offline: offline)
        checks.append(powerCheck)

        // 4. official_app_conflict
        let officialStatus = SystemOfficialAppChecker().inspect()
        checks.append(checkOfficialApp(officialStatus))

        // 5. daemon_socket
        let udsProbe = UDSProxyClient().probe(timeout: 0.3)
        checks.append(checkDaemonSocket(udsProbe))

        // 6. macos_hotkeys
        checks.append(checkMacOSHotkeys())

        var deviceSummary: DeviceSummary? = nil
        var transportLabel = "offline"

        // 7..9 Online checks
        if !offline {
            let canAttemptBLE = (auth == .allowedAlways || auth == .notDetermined)
                && powerCheck.status != .fail
            if !canAttemptBLE && udsProbe.status != .running {
                transportLabel = "direct_ble"
                checks.append(CheckItem(
                    name: "device_discovery",
                    status: .fail,
                    message: "Skipped online BLE checks because Bluetooth TCC or power state failed.",
                    hint: "Resolve bluetooth_tcc / bluetooth_power first.",
                    details: nil
                ))
            } else {
                let (onlineChecks, summary, activeTransport) = await runOnlineChecks(store: store)
                checks.append(contentsOf: onlineChecks)
                deviceSummary = summary
                transportLabel = activeTransport
            }
        }

        let passCount = checks.filter { $0.status == .pass }.count
        let warnCount = checks.filter { $0.status == .warn }.count
        let failCount = checks.filter { $0.status == .fail }.count
        let infoCount = checks.filter { $0.status == .info }.count

        let output = OutputData(
            offline: offline,
            healthy: failCount == 0,
            summary: [
                "pass": passCount,
                "warn": warnCount,
                "fail": failCount,
                "info": infoCount,
            ],
            checks: checks
        )

        try OutputWriter.emitSuccess(
            command: "doctor",
            format: global.effectiveFormat,
            device: deviceSummary,
            data: output,
            startedAt: started,
            transport: transportLabel,
            prettyRenderer: {
                var lines = ["CheerVibe Doctor (\(offline ? "offline" : "online")):"]
                for item in checks {
                    let badge = item.status.rawValue.uppercased().padding(toLength: 4, withPad: " ", startingAt: 0)
                    lines.append("  [\(badge)] \(item.name): \(item.message)")
                    if let hint = item.hint {
                        lines.append("         hint: \(hint)")
                    }
                }
                lines.append("Summary: pass=\(passCount) warn=\(warnCount) fail=\(failCount)")
                return lines.joined(separator: "\n")
            }
        )
    }

    private func checkConfigDir(store: ConfigStore) -> CheckItem {
        let fm = FileManager.default
        let exists = fm.fileExists(atPath: store.baseURL.path)
        var invalidProfiles: [String] = []
        var profileCount = 0

        if exists {
            if fm.fileExists(atPath: store.stateURL.path) {
                do {
                    _ = try store.loadState()
                } catch {
                    return CheckItem(
                        name: "config_dir",
                        status: .fail,
                        message: "state.json is invalid: \(error.localizedDescription)",
                        hint: "Fix or remove \(store.stateURL.path).",
                        details: ["config_dir": .string(store.baseURL.path)]
                    )
                }
            }
            let files = store.listSavedProfiles()
            profileCount = files.count
            for url in files {
                if (try? Profile.load(fromFile: url)) == nil {
                    invalidProfiles.append(url.lastPathComponent)
                }
            }
        }

        if !invalidProfiles.isEmpty {
            return CheckItem(
                name: "config_dir",
                status: .warn,
                message: "Config directory has \(invalidProfiles.count) invalid profile(s): \(invalidProfiles.joined(separator: ", ")).",
                hint: "Validate YAML files in \(store.profilesURL.path) with 'cv profile show <name>'.",
                details: [
                    "config_dir": .string(store.baseURL.path),
                    "invalid_profiles": .array(invalidProfiles.map(JSONValue.string)),
                ]
            )
        }

        return CheckItem(
            name: "config_dir",
            status: .pass,
            message: exists
                ? "Config directory OK (\(store.baseURL.path), \(profileCount) saved profile(s))."
                : "Config directory not yet initialized (\(store.baseURL.path)); will be created on first write.",
            hint: nil,
            details: [
                "config_dir": .string(store.baseURL.path),
                "exists": .bool(exists),
                "profile_count": .int(profileCount),
            ]
        )
    }

    private func checkBluetoothTCC(auth: BLEAuthorizationStatus) -> CheckItem {
        switch auth {
        case .allowedAlways:
            return CheckItem(
                name: "bluetooth_tcc",
                status: .pass,
                message: "Bluetooth TCC authorization is allowed_always.",
                hint: nil,
                details: ["authorization": .string(auth.rawValue)]
            )
        case .notDetermined:
            return CheckItem(
                name: "bluetooth_tcc",
                status: .warn,
                message: "Bluetooth TCC authorization is not_determined (macOS will prompt on first BLE command).",
                hint: "Run an online command (e.g. 'cv scan') in an interactive session to grant Bluetooth access.",
                details: ["authorization": .string(auth.rawValue)]
            )
        case .denied, .restricted:
            return CheckItem(
                name: "bluetooth_tcc",
                status: .fail,
                message: "Bluetooth TCC authorization is \(auth.rawValue).",
                hint: "Grant Bluetooth access to your terminal or cv in System Settings -> Privacy & Security -> Bluetooth.",
                details: ["authorization": .string(auth.rawValue)]
            )
        case .unknown:
            return CheckItem(
                name: "bluetooth_tcc",
                status: .warn,
                message: "Bluetooth TCC authorization status is unknown.",
                hint: nil,
                details: ["authorization": .string(auth.rawValue)]
            )
        }
    }

    private func checkBluetoothPower(auth: BLEAuthorizationStatus, offline: Bool) async -> CheckItem {
        if auth == .denied || auth == .restricted {
            return CheckItem(
                name: "bluetooth_power",
                status: .fail,
                message: "Cannot verify Bluetooth power while TCC authorization is \(auth.rawValue).",
                hint: "Grant Bluetooth permission first.",
                details: ["state": .string(BLEPowerState.unauthorized.rawValue)]
            )
        }
        // In offline mode, avoid instantiating CBCentralManager when TCC is not_determined so we never pop a GUI prompt.
        if offline && auth == .notDetermined {
            return CheckItem(
                name: "bluetooth_power",
                status: .warn,
                message: "Skipped live CoreBluetooth power probe in --offline mode because TCC is not_determined.",
                hint: "Run 'cv doctor' without --offline after granting Bluetooth access.",
                details: ["state": .string(BLEPowerState.unknown.rawValue)]
            )
        }
        let state = await CoreBluetoothTransport.probePowerState(timeout: min(global.timeout, 2.0))
        switch state {
        case .poweredOn:
            return CheckItem(
                name: "bluetooth_power",
                status: .pass,
                message: "macOS Bluetooth radio is powered_on.",
                hint: nil,
                details: ["state": .string(state.rawValue)]
            )
        case .poweredOff:
            return CheckItem(
                name: "bluetooth_power",
                status: .fail,
                message: "macOS Bluetooth radio is powered_off.",
                hint: "Turn on Bluetooth in System Settings or Control Center.",
                details: ["state": .string(state.rawValue)]
            )
        case .unauthorized:
            return CheckItem(
                name: "bluetooth_power",
                status: .fail,
                message: "CoreBluetooth reported state=unauthorized.",
                hint: "Grant Bluetooth permission in System Settings -> Privacy & Security -> Bluetooth.",
                details: ["state": .string(state.rawValue)]
            )
        default:
            return CheckItem(
                name: "bluetooth_power",
                status: .warn,
                message: "Bluetooth power state is \(state.rawValue).",
                hint: nil,
                details: ["state": .string(state.rawValue)]
            )
        }
    }

    private func checkOfficialApp(_ status: OfficialAppStatus) -> CheckItem {
        if status.isRunning {
            let pidStr = status.pid.map { " (pid \($0))" } ?? ""
            return CheckItem(
                name: "official_app_conflict",
                status: .fail,
                message: "Official CheerVibe.app is running or holds app.lock\(pidStr); write commands will be blocked (exit 3).",
                hint: "Quit CheerVibe.app before running write commands to avoid GATT channel contention.",
                details: [
                    "is_running": .bool(status.isRunning),
                    "lock_file_exists": .bool(status.lockFileExists),
                    "lock_file_path": .string(status.lockFilePath),
                    "pid": status.pid.map(JSONValue.int) ?? .null,
                ]
            )
        }
        return CheckItem(
            name: "official_app_conflict",
            status: .pass,
            message: "No official CheerVibe.app process or lock file detected.",
            hint: nil,
            details: [
                "is_running": .bool(false),
                "lock_file_path": .string(status.lockFilePath),
            ]
        )
    }

    private func checkDaemonSocket(_ probe: UDSProbeResult) -> CheckItem {
        switch probe.status {
        case .running:
            var details: [String: JSONValue] = [
                "socket_path": .string(probe.socketPath),
                "status": .string(probe.status.rawValue),
            ]
            var micSuffix = ""
            if let live = try? UDSProxyClient(socketPath: probe.socketPath).callData(method: "daemon.status", timeout: 1.5),
               case .object(let obj) = live
            {
                if case .string(let drv)? = obj["mic_driver"] {
                    details["mic_driver"] = .string(drv)
                    micSuffix = " (mic: \(drv)"
                }
                if case .string(let uid)? = obj["mic_uid"] {
                    details["mic_uid"] = .string(uid)
                    if micSuffix.isEmpty {
                        micSuffix = " (mic_uid: \(uid))"
                    } else {
                        micSuffix += ", uid: \(uid))"
                    }
                } else if !micSuffix.isEmpty {
                    micSuffix += ")"
                }
                if case .bool(let ready)? = obj["mic_ready"] {
                    details["mic_ready"] = .bool(ready)
                }
            }
            return CheckItem(
                name: "daemon_socket",
                status: .pass,
                message: "Phase 2 cvd daemon is running at \(probe.socketPath)\(micSuffix).",
                hint: nil,
                details: details
            )
        case .notRunning:
            let installedDriver = Self.detectInstalledVirtualMicBundle()
            var details: [String: JSONValue] = [
                "socket_path": .string(probe.socketPath),
                "status": .string(probe.status.rawValue),
            ]
            if let installedDriver {
                details["mic_driver"] = .string(installedDriver.driver)
                details["mic_uid"] = .string(installedDriver.uid)
            }
            return CheckItem(
                name: "daemon_socket",
                status: .pass,
                message: "No cvd daemon running (Phase 1 direct CoreBluetooth mode).",
                hint: nil,
                details: details
            )
        case .staleSocket:
            return CheckItem(
                name: "daemon_socket",
                status: .warn,
                message: "Stale cvd socket file detected at \(probe.socketPath).",
                hint: "Remove stale socket file or restart cvd ('cv daemon restart').",
                details: [
                    "socket_path": .string(probe.socketPath),
                    "status": .string(probe.status.rawValue),
                ]
            )
        }
    }

    private static func detectInstalledVirtualMicBundle() -> (driver: String, uid: String)? {
        let candidates: [(driver: String, uid: String, path: String)] = [
            ("CVMic.driver", "com.cheervibe.virtualmic.device", "/Library/Audio/Plug-Ins/HAL/CVMic.driver"),
            ("CheerVibeMic.driver", "com.cheerdots.cheervibe.virtualmic.device", "/Library/Audio/Plug-Ins/HAL/CheerVibeMic.driver"),
            ("BlackHole 2ch", "BlackHole2ch_UID", "/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver"),
        ]
        let fm = FileManager.default
        for c in candidates where fm.fileExists(atPath: c.path) {
            return (c.driver, c.uid)
        }
        return nil
    }

    private func checkMacOSHotkeys() -> CheckItem {
        let plistPath = (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Preferences/com.apple.symbolichotkeys.plist")
        let watched: [(id: String, label: String)] = [
            ("32", "Mission Control (Ctrl+Up)"),
            ("33", "App Expose (Ctrl+Down)"),
            ("36", "Show Desktop (F11)"),
            ("79", "Move Left a Space (Ctrl+Left)"),
            ("81", "Move Right a Space (Ctrl+Right)"),
        ]

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let hotkeys = root["AppleSymbolicHotKeys"] as? [String: Any]
        else {
            return CheckItem(
                name: "macos_hotkeys",
                status: .warn,
                message: "Unable to read macOS symbolic hotkeys plist (\(plistPath)).",
                hint: "Verify Mission Control & Spaces shortcuts in System Settings -> Keyboard -> Keyboard Shortcuts.",
                details: nil
            )
        }

        var disabled: [String] = []
        var statuses: [String: JSONValue] = [:]
        for item in watched {
            if let entry = hotkeys[item.id] as? [String: Any],
               let enabled = entry["enabled"] as? Bool
            {
                statuses["#\(item.id)"] = .bool(enabled)
                if !enabled {
                    disabled.append("#\(item.id) \(item.label)")
                }
            } else {
                // Absent entry in macOS plist usually means system default (enabled for 32/33/36/79/81).
                statuses["#\(item.id)"] = .string("default")
            }
        }

        if !disabled.isEmpty {
            return CheckItem(
                name: "macos_hotkeys",
                status: .warn,
                message: "Some macOS symbolic hotkeys are disabled: \(disabled.joined(separator: ", ")).",
                hint: "Enable these shortcuts in System Settings -> Keyboard -> Keyboard Shortcuts -> Mission Control so mouse gestures trigger.",
                details: statuses
            )
        }
        return CheckItem(
            name: "macos_hotkeys",
            status: .pass,
            message: "All checked macOS symbolic hotkeys (#32, #33, #36, #79, #81) are enabled or default.",
            hint: nil,
            details: statuses
        )
    }

    private func runOnlineChecks(store: ConfigStore) async -> ([CheckItem], DeviceSummary?, String) {
        var items: [CheckItem] = []
        do {
            let (session, activeTransport) = try await BLEClientFactory.openSession(global: global, store: store)
            items.append(CheckItem(
                name: "device_discovery",
                status: .pass,
                message: activeTransport == "uds_daemon"
                    ? "Connected to CheerVibe peripheral via Phase 2 cvd UDS proxy."
                    : "Connected to CheerVibe peripheral.",
                hint: nil,
                details: ["transport": .string(activeTransport)]
            ))
            do {
                let hs = try await session.handshake()
                let fields = try? await session.readField(FieldID.dpiMax.rawValue)
                await session.close()

                items.append(CheckItem(
                    name: "ble_handshake",
                    status: .pass,
                    message: "Handshake 0xA0 -> 0xC5(macOS) -> 0xE7/0xE8 -> 0xE9 succeeded.",
                    hint: nil,
                    details: [
                        "battery": hs.status.battery.map { .int(Int($0)) } ?? .null,
                        "mac": .string(hs.status.mac),
                        "snapshot_slots": .int(hs.slotSnapshots.count),
                    ]
                ))

                let caps = hs.devInfo.capabilities
                let hasCoreCaps = caps.contains(.slotProto) && caps.contains(.slotReadback) && caps.contains(.singleSlot)
                items.append(CheckItem(
                    name: "firmware_capabilities",
                    status: hasCoreCaps ? .pass : .warn,
                    message: "Model=\(hs.deviceSummary.model ?? "unknown") FW=\(hs.deviceSummary.firmware ?? "unknown") Proto=\(hs.deviceSummary.protocolVersion ?? "unknown") Slots=\(hs.devInfo.slotCount) Caps=0x\(String(format: "%08X", caps.rawValue))",
                    hint: hasCoreCaps ? nil : "Device lacks one of CAP_D_SLOT_PROTO / CAP_SLOT_READBACK / CAP_SINGLE_SLOT.",
                    details: [
                        "model": hs.deviceSummary.model.map(JSONValue.string) ?? .null,
                        "firmware": hs.deviceSummary.firmware.map(JSONValue.string) ?? .null,
                        "protocol": hs.deviceSummary.protocolVersion.map(JSONValue.string) ?? .null,
                        "slot_count": .int(Int(hs.devInfo.slotCount)),
                        "caps_hex": .string(String(format: "0x%08X", caps.rawValue)),
                        "capabilities": .array(caps.names.map(JSONValue.string)),
                        "dpi_max": fields.map { .int(Int($0.value)) } ?? .null,
                    ]
                ))
                return (items, hs.deviceSummary, activeTransport)
            } catch {
                await session.close()
                let cliErr = BLEErrorClassifier.mapError(error, context: "BLE handshake failed")
                items.append(CheckItem(
                    name: "ble_handshake",
                    status: .fail,
                    message: cliErr.message,
                    hint: cliErr.hint,
                    details: ["error_type": .string(cliErr.type), "subtype": .string(cliErr.subtype)]
                ))
                return (items, nil, activeTransport)
            }
        } catch {
            let cliErr = BLEErrorClassifier.mapError(error, context: "Device discovery failed")
            items.append(CheckItem(
                name: "device_discovery",
                status: .fail,
                message: cliErr.message,
                hint: cliErr.hint,
                details: ["error_type": .string(cliErr.type), "subtype": .string(cliErr.subtype)]
            ))
            return (items, nil, "direct_ble")
        }
    }
}

// MARK: - `cv status`

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Connect, perform handshake, and show live device status and capabilities. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    struct OutputData: Encodable, Sendable {
        let battery: UInt8?
        let mode: String
        let dpiRaw: UInt8
        let wheelReverse: Bool
        let zoom: Bool
        let edgeTouch: Bool
        let mac: String
        let slotCount: UInt8
        let capabilitiesHex: String
        let capabilities: [String]
        let activeProfile: String?
        let previousProfile: String?

        enum CodingKeys: String, CodingKey {
            case battery, mode
            case dpiRaw = "dpi_raw"
            case wheelReverse = "wheel_reverse"
            case zoom
            case edgeTouch = "edge_touch"
            case mac
            case slotCount = "slot_count"
            case capabilitiesHex = "capabilities_hex"
            case capabilities
            case activeProfile = "active_profile"
            case previousProfile = "previous_profile"
        }
    }

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        let state = (try? store.loadState()) ?? LocalState()
        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        let hs: HandshakeResult
        do {
            hs = try await session.handshake()
            await session.close()
        } catch {
            await session.close()
            throw error
        }

        let data = OutputData(
            battery: hs.status.battery ?? hs.metadata.batteryLevel,
            mode: hs.status.isAirMode ? "air" : "ground",
            dpiRaw: hs.status.dpiRaw,
            wheelReverse: hs.status.wheelReverseEnabled,
            zoom: hs.status.zoomEnabled,
            edgeTouch: hs.status.edgeTouchEnabled,
            mac: hs.status.mac,
            slotCount: hs.devInfo.slotCount,
            capabilitiesHex: String(format: "0x%08X", hs.devInfo.capabilities.rawValue),
            capabilities: hs.devInfo.capabilities.names,
            activeProfile: state.activeProfile,
            previousProfile: state.previousProfile
        )

        try OutputWriter.emitSuccess(
            command: "status",
            format: global.effectiveFormat,
            device: hs.deviceSummary,
            data: data,
            startedAt: started,
            transport: transportLabel,
            prettyRenderer: {
                let batt = data.battery.map { "\($0)%" } ?? "unknown"
                return """
                Device:   \(hs.deviceSummary.name) (\(hs.deviceSummary.uuid))
                Model:    \(hs.deviceSummary.model ?? "unknown")  FW: \(hs.deviceSummary.firmware ?? "unknown")  Proto: \(hs.deviceSummary.protocolVersion ?? "unknown")
                MAC:      \(data.mac)  Battery: \(batt)  Mode: \(data.mode)
                DPI:      \(data.dpiRaw)  WheelRev: \(data.wheelReverse)  Zoom: \(data.zoom)  EdgeTouch: \(data.edgeTouch)
                Slots:    \(data.slotCount)  Caps: \(data.capabilitiesHex)
                Profile:  \(data.activeProfile ?? "(none)")
                """
            }
        )
    }
}

// MARK: - `cv device (list | use | alias)`

struct DeviceCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "device",
        abstract: "Manage saved device aliases and default target device. [Risk: read/write]",
        subcommands: [
            DeviceListCommand.self,
            DeviceUseCommand.self,
            DeviceAliasCommand.self,
        ]
    )
}

struct DeviceListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List recorded device aliases, UUIDs, channels, and default target. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    struct OutputData: Encodable, Sendable {
        let defaultDevice: String?
        let defaultChannel: Int?
        let aliases: [String: DeviceAliasRecord]

        enum CodingKeys: String, CodingKey {
            case defaultDevice = "default_device"
            case defaultChannel = "default_channel"
            case aliases
        }
    }

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        let state = try store.loadState()
        let data = OutputData(
            defaultDevice: state.defaultDevice,
            defaultChannel: state.defaultChannel,
            aliases: state.aliases
        )
        try OutputWriter.emitSuccess(
            command: "device list",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: {
                var lines = [
                    "Default device:  \(state.defaultDevice ?? "(auto)")",
                    "Default channel: \(state.defaultChannel.map(String.init) ?? "(any)")",
                ]
                if state.aliases.isEmpty {
                    lines.append("Aliases:         (none)")
                } else {
                    lines.append("Aliases:")
                    for (name, rec) in state.aliases.sorted(by: { $0.key < $1.key }) {
                        let ch = rec.channel.map { " ch\($0)" } ?? ""
                        lines.append("  - \(name) -> \(rec.uuid)\(ch)")
                    }
                }
                return lines.joined(separator: "\n")
            }
        )
    }
}

struct DeviceUseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "use",
        abstract: "Set the default target device UUID or alias in state.json. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Device alias or CoreBluetooth UUID.")
    var target: String

    struct OutputData: Encodable, Sendable {
        let defaultDevice: String
        let defaultChannel: Int?
        let statePath: String

        enum CodingKeys: String, CodingKey {
            case defaultDevice = "default_device"
            case defaultChannel = "default_channel"
            case statePath = "state_path"
        }
    }

    func run() async throws {
        let started = Date()
        try global.validateChannel()
        let store = ConfigStore()
        var state = try store.loadState()
        state.defaultDevice = target
        if let channel = global.channel {
            state.defaultChannel = channel
        }
        try store.saveState(state)
        let data = OutputData(
            defaultDevice: target,
            defaultChannel: state.defaultChannel,
            statePath: store.stateURL.path
        )
        try OutputWriter.emitSuccess(
            command: "device use",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: { "Default device set to '\(target)'." }
        )
    }
}

struct DeviceAliasCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "alias",
        abstract: "Bind a human-readable alias to a CoreBluetooth device UUID. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Alias name (e.g. work-ch1).")
    var name: String

    @Argument(help: "CoreBluetooth peripheral UUID.")
    var uuid: String

    struct OutputData: Encodable, Sendable {
        let alias: String
        let record: DeviceAliasRecord
        let statePath: String

        enum CodingKeys: String, CodingKey {
            case alias, record
            case statePath = "state_path"
        }
    }

    func run() async throws {
        let started = Date()
        try global.validateChannel()
        guard UUID(uuidString: uuid) != nil else {
            throw CLIError.validation(
                subtype: "invalid_uuid",
                message: "'\(uuid)' is not a valid CoreBluetooth UUID."
            )
        }
        let store = ConfigStore()
        var state = try store.loadState()
        let record = DeviceAliasRecord(uuid: uuid.uppercased(), channel: global.channel)
        state.aliases[name] = record
        try store.saveState(state)

        let data = OutputData(alias: name, record: record, statePath: store.stateURL.path)
        try OutputWriter.emitSuccess(
            command: "device alias",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: { "Aliased '\(name)' -> \(record.uuid)" }
        )
    }
}
