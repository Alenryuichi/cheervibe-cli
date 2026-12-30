import ArgumentParser
import CheerVibeBLE
import CheerVibeCore
import Foundation

// MARK: - `cv dump`

struct DumpCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dump",
        abstract: "Read all 15 active slots and scalar parameters from hardware as a YAML Profile v1. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Option(name: [.short, .long], help: "Write the exported YAML profile to a file path.")
    var output: String?

    @Flag(name: .long, help: "Include raw 13-byte slot hex and scalar field readback values.")
    var includeRaw: Bool = false

    struct OutputData: Encodable, Sendable {
        let profile: Profile
        let yaml: String
        let outputPath: String?
        let rawSlotsHex: [String: String]?
        let rawFields: [String: Int]?

        enum CodingKeys: String, CodingKey {
            case profile, yaml
            case outputPath = "output_path"
            case rawSlotsHex = "raw_slots_hex"
            case rawFields = "raw_fields"
        }
    }

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        let dumpRes: DeviceDumpResult
        do {
            dumpRes = try await session.dump()
            await session.close()
        } catch {
            await session.close()
            throw error
        }

        let profile = Profile.fromDeviceState(
            name: "device-dump",
            description: "Exported from \(dumpRes.handshake.deviceSummary.name)",
            state: dumpRes.snapshot,
            platform: .macos
        )
        let yaml = try profile.toYAML()

        var writtenPath: String? = nil
        if let output {
            let url = URL(fileURLWithPath: (output as NSString).expandingTildeInPath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try yaml.write(to: url, atomically: true, encoding: .utf8)
            writtenPath = url.path
        }

        let rawSlots: [String: String]? = includeRaw
            ? Dictionary(uniqueKeysWithValues: dumpRes.snapshot.slots.map {
                (String($0.key), HexCodec.encode($0.value.encode()))
            })
            : nil
        let rawFields: [String: Int]? = includeRaw
            ? Dictionary(uniqueKeysWithValues: dumpRes.rawFields.map {
                (String(format: "0x%02X", $0.key), Int($0.value.value))
            })
            : nil

        let data = OutputData(
            profile: profile,
            yaml: yaml,
            outputPath: writtenPath,
            rawSlotsHex: rawSlots,
            rawFields: rawFields
        )

        try OutputWriter.emitSuccess(
            command: "dump",
            format: global.effectiveFormat,
            device: dumpRes.handshake.deviceSummary,
            data: data,
            startedAt: started,
            transport: transportLabel,
            prettyRenderer: {
                if let writtenPath {
                    return "Exported device configuration to \(writtenPath)"
                }
                return yaml
            },
            yamlRenderer: { yaml }
        )
    }
}

// MARK: - `cv get <path>`

struct GetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Read a single parameter, slot, group, or 'all' from live hardware. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Path to read (e.g. params.dpi, keys.z2, keys.z1.double, air.top_left, ground, all).")
    var path: String

    struct OutputData: Encodable, Sendable {
        let path: String
        let value: JSONValue
    }

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        let dumpRes: DeviceDumpResult
        do {
            dumpRes = try await session.dump()
            await session.close()
        } catch {
            await session.close()
            throw error
        }

        let value = try extractValue(for: path, from: dumpRes.snapshot)
        let data = OutputData(path: path, value: value)

        try OutputWriter.emitSuccess(
            command: "get",
            format: global.effectiveFormat,
            device: dumpRes.handshake.deviceSummary,
            data: data,
            startedAt: started,
            transport: transportLabel,
            prettyRenderer: {
                let encoded = (try? EnvelopeCodec.encodeJSON(value, pretty: true)) ?? "\(value)"
                return "\(path) = \(encoded)"
            }
        )
    }

    private func extractValue(for rawPath: String, from state: DeviceStateSnapshot) throws -> JSONValue {
        let normalized = rawPath.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if normalized == "all" {
            let profile = Profile.fromDeviceState(name: "live", state: state, platform: .macos)
            let encoded = try JSONEncoder().encode(profile)
            return try JSONDecoder().decode(JSONValue.self, from: encoded)
        }

        if normalized == "params" {
            let encoded = try JSONEncoder().encode(state.params)
            return try JSONDecoder().decode(JSONValue.self, from: encoded)
        }

        if normalized.hasPrefix("params.") {
            let p = state.params
            switch normalized {
            case "params.dpi": return p.dpi.map(JSONValue.int) ?? .null
            case "params.wheel.reverse": return p.wheelReverse.map(JSONValue.bool) ?? .null
            case "params.wheel.speed": return p.wheelSpeed.map(JSONValue.int) ?? .null
            case "params.wheel.fast_scroll": return p.fastScroll.map(JSONValue.bool) ?? .null
            case "params.touch.zoom": return p.zoom.map(JSONValue.bool) ?? .null
            case "params.touch.edge_touch": return p.edgeTouch.map(JSONValue.bool) ?? .null
            case "params.air.sensitivity": return p.airSensitivity.map(JSONValue.int) ?? .null
            case "params.air.inertia": return p.airInertia.map(JSONValue.bool) ?? .null
            case "params.timing.double_click_ms": return p.doubleClickMs.map(JSONValue.int) ?? .null
            case "params.timing.long_press_ms": return p.longPressMs.map(JSONValue.int) ?? .null
            case "params.timing.repeat_ms": return p.repeatMs.map(JSONValue.int) ?? .null
            case "params.timing.tap_max_duration": return p.tapMaxDuration.map(JSONValue.int) ?? .null
            case "params.timing.swipe_start_offset": return p.swipeStartOffset.map(JSONValue.int) ?? .null
            case "params.timing.move_throttle_ms": return p.moveThrottleMs.map(JSONValue.int) ?? .null
            default:
                throw CLIError.validation(subtype: "unknown_param", message: "Unknown parameter path '\(rawPath)'.")
            }
        }

        if normalized == "keys" || normalized == "air" || normalized == "air_gestures"
            || normalized == "ground" || normalized == "ground_gestures"
        {
            let targetGroup: String
            switch normalized {
            case "keys": targetGroup = "keys"
            case "air", "air_gestures": targetGroup = "air_gestures"
            default: targetGroup = "ground_gestures"
            }
            var obj: [String: JSONValue] = [:]
            for def in SlotRegistry.activeSlots where def.group == targetGroup {
                let slot = state.slots[def.slotID] ?? SlotConfig.emptySlot(def.slotID)
                obj[def.keyName] = slotToJSON(slot, stateCount: def.stateCount)
            }
            return .object(obj)
        }

        // Direct slot or slot.state target
        if let directDef = SlotRegistry.resolve(normalized) {
            let slot = state.slots[directDef.slotID] ?? SlotConfig.emptySlot(directDef.slotID)
            return slotToJSON(slot, stateCount: directDef.stateCount)
        }

        let (def, triggerState) = try SlotRegistry.resolveTarget(normalized)
        let slot = state.slots[def.slotID] ?? SlotConfig.emptySlot(def.slotID)
        let action: SlotStateAction
        switch triggerState {
        case .click: action = slot.click
        case .double: action = slot.double
        case .long: action = slot.long
        }
        return .string(ActionSpec.decompile(action, platform: .macos).dslString)
    }

    private func slotToJSON(_ slot: SlotConfig, stateCount: Int) -> JSONValue {
        if stateCount == 1 {
            return .object([
                "slot_id": .int(Int(slot.slotID)),
                "action": .string(ActionSpec.decompile(slot.click, platform: .macos).dslString),
                "raw_hex": .string(HexCodec.encode(slot.encode())),
            ])
        }
        return .object([
            "slot_id": .int(Int(slot.slotID)),
            "click": .string(ActionSpec.decompile(slot.click, platform: .macos).dslString),
            "double": .string(ActionSpec.decompile(slot.double, platform: .macos).dslString),
            "long": .string(ActionSpec.decompile(slot.long, platform: .macos).dslString),
            "raw_hex": .string(HexCodec.encode(slot.encode())),
        ])
    }
}

// MARK: - `cv schema [slots|actions|params|profile]`

struct SchemaCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "schema",
        abstract: "Output machine-readable catalog of slots, actions, parameters, or Profile v1 schema (offline). [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Optional schema section: slots, actions, params, or profile (omit for full catalog).")
    var section: String?

    func run() async throws {
        let started = Date()
        let format = global.effectiveFormat

        guard let section else {
            let full = SchemaCatalog.full
            try OutputWriter.emitSuccess(
                command: "schema",
                format: format,
                data: full,
                startedAt: started,
                transport: "offline",
                prettyRenderer: {
                    """
                    CheerVibe Schema v1:
                      slots:   \(full.slots.count) active logical slots (1..15)
                      actions: \(full.actions.count) DSL entries
                      params:  \(full.params.count) hardware parameters
                      profile: schema_version=\(full.profile.schemaVersion)
                    Run 'cv schema <slots|actions|params|profile> --json' for full details.
                    """
                }
            )
            return
        }

        guard let parsed = SchemaSection(rawValue: section.lowercased()) else {
            throw CLIError.validation(
                subtype: "invalid_schema_section",
                message: "Unknown schema section '\(section)'. Expected one of: slots, actions, params, profile."
            )
        }

        switch parsed {
        case .slots:
            let slots = SchemaCatalog.slots
            try OutputWriter.emitSuccess(
                command: "schema slots",
                format: format,
                data: slots,
                startedAt: started,
                transport: "offline",
                prettyRenderer: {
                    slots.map { s in
                        let idStr = String(format: "%2d", s.slotID)
                        let pathStr = s.path.padding(toLength: 28, withPad: " ", startingAt: 0)
                        return "  #\(idStr)  \(pathStr)  states=\(s.stateCount)  aliases=[\(s.aliases.joined(separator: ", "))]"
                    }.joined(separator: "\n")
                }
            )
        case .actions:
            let actions = SchemaCatalog.actions
            try OutputWriter.emitSuccess(
                command: "schema actions",
                format: format,
                data: actions,
                startedAt: started,
                transport: "offline",
                prettyRenderer: {
                    actions.map { a in
                        let dsl = a.dsl.padding(toLength: 24, withPad: " ", startingAt: 0)
                        return "  \(dsl)  \(a.actionType)  [\(a.persistence)]  -> \(a.macosCompileTarget)"
                    }.joined(separator: "\n")
                }
            )
        case .params:
            let params = SchemaCatalog.params
            try OutputWriter.emitSuccess(
                command: "schema params",
                format: format,
                data: params,
                startedAt: started,
                transport: "offline",
                prettyRenderer: {
                    params.map { p in
                        let range: String
                        if let lo = p.min, let hi = p.max {
                            range = "\(lo)..\(hi)"
                        } else {
                            range = p.valueType
                        }
                        return "  \(p.path.padding(toLength: 32, withPad: " ", startingAt: 0))  \(range)  (\(p.commandOrFID))"
                    }.joined(separator: "\n")
                }
            )
        case .profile:
            let prof = SchemaCatalog.profile
            try OutputWriter.emitSuccess(
                command: "schema profile",
                format: format,
                data: prof,
                startedAt: started,
                transport: "offline"
            )
        }
    }
}
