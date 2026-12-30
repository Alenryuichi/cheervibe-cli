@_exported import CheerVibeWire
import Foundation

// MARK: - Profile-Aware CLIError Extension

extension CLIError {
    public static func hostActionBlocked(actions: [HostActionRequirement]) -> CLIError {
        let paths = actions.map(\.path).joined(separator: ", ")
        return CLIError(
            exitCode: .validationError,
            type: "validation",
            subtype: "host_action_blocked",
            code: 2002,
            message: "Profile contains ACT_HOST actions requiring host daemon (cvd): \(paths).",
            hint: "Re-run with --allow-host-actions to acknowledge host dependency, or replace with ACT_HID actions.",
            details: ["paths": .array(actions.map { .string($0.path) })]
        )
    }
}

// MARK: - `cv schema` Catalog (`cli-spec.md` §2.2 B)

public enum SchemaSection: String, CaseIterable, Sendable, Codable {
    case slots
    case actions
    case params
    case profile
}

public struct SchemaActionEntry: Sendable, Equatable, Codable {
    public let dsl: String
    public let actionType: String
    public let persistence: String
    public let macosCompileTarget: String
    public let requiresHost: Bool
    public let requiresAppleFn: Bool

    enum CodingKeys: String, CodingKey {
        case dsl
        case actionType = "action_type"
        case persistence
        case macosCompileTarget = "macos_compile_target"
        case requiresHost = "requires_host"
        case requiresAppleFn = "requires_apple_fn"
    }
}

public struct SchemaParamEntry: Sendable, Equatable, Codable {
    public let path: String
    public let valueType: String
    public let min: Int?
    public let max: Int?
    public let presets: [String: Int]?
    public let commandOrFID: String
    public let persistent: Bool

    enum CodingKeys: String, CodingKey {
        case path
        case valueType = "type"
        case min
        case max
        case presets
        case commandOrFID = "command_or_fid"
        case persistent
    }
}

public struct SchemaProfileDescriptor: Sendable, Equatable, Codable {
    public let schemaVersion: Int
    public let requiredFields: [String]
    public let optionalFields: [String]
    public let namePattern: String
    public let supportedPlatforms: [String]
    public let slotGroups: [String]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case requiredFields = "required_fields"
        case optionalFields = "optional_fields"
        case namePattern = "name_pattern"
        case supportedPlatforms = "supported_platforms"
        case slotGroups = "slot_groups"
    }
}

public struct SchemaCatalogData: Sendable, Equatable, Codable {
    public let slots: [SlotDefinition]
    public let actions: [SchemaActionEntry]
    public let params: [SchemaParamEntry]
    public let profile: SchemaProfileDescriptor
}

public enum SchemaCatalog {
    public static let slots: [SlotDefinition] = SlotRegistry.activeSlots

    public static let actions: [SchemaActionEntry] = {
        var list: [SchemaActionEntry] = [
            SchemaActionEntry(dsl: "none", actionType: "ACT_NONE", persistence: "flash", macosCompileTarget: "none(0x00)", requiresHost: false, requiresAppleFn: false),
        ]
        for item in HIDKeyTable.macOSCustomMappings {
            let target = String(
                format: "0x24(mod=0x%02X,usage=0x%02X%@)",
                item.modifiers,
                item.usage,
                item.appleFn ? ",fn=1" : ""
            )
            list.append(SchemaActionEntry(
                dsl: "hid:\(item.symbol)",
                actionType: "ACT_HID",
                persistence: "flash",
                macosCompileTarget: target,
                requiresHost: false,
                requiresAppleFn: item.appleFn
            ))
        }
        for (sym, code) in HIDKeyTable.nativeHIDCodes {
            list.append(SchemaActionEntry(
                dsl: "hid:\(sym)",
                actionType: "ACT_HID",
                persistence: "flash",
                macosCompileTarget: String(format: "native(0x%02X)", code),
                requiresHost: false,
                requiresAppleFn: false
            ))
        }
        list.append(contentsOf: [
            SchemaActionEntry(dsl: "hotkey:<combo>", actionType: "ACT_HID", persistence: "flash", macosCompileTarget: "0x24(mod,usage[,fn])", requiresHost: false, requiresAppleFn: false),
            SchemaActionEntry(dsl: "hotkey:fn", actionType: "ACT_HID", persistence: "flash", macosCompileTarget: "0x24(0x00,0x00,fn=1)", requiresHost: false, requiresAppleFn: true),
            SchemaActionEntry(dsl: "voice:ptt(<combo>)", actionType: "ACT_VOICE", persistence: "hybrid", macosCompileTarget: "voice(0x01,mod,usage[,fn])", requiresHost: false, requiresAppleFn: false),
            SchemaActionEntry(dsl: "voice:hold(<combo>)", actionType: "ACT_VOICE", persistence: "hybrid", macosCompileTarget: "voice(0x02,mod,usage[,fn])", requiresHost: false, requiresAppleFn: false),
            SchemaActionEntry(dsl: "voice:asr", actionType: "ACT_VOICE", persistence: "hybrid", macosCompileTarget: "voice(0x03)", requiresHost: false, requiresAppleFn: false),
        ])
        for kind in HostActionKind.allCases {
            list.append(SchemaActionEntry(
                dsl: "host:\(kind.rawValue)",
                actionType: "ACT_HOST",
                persistence: "host_daemon",
                macosCompileTarget: String(format: "host(0x%02X)", kind.actionCode),
                requiresHost: true,
                requiresAppleFn: false
            ))
        }
        return list
    }()

    public static let params: [SchemaParamEntry] = [
        SchemaParamEntry(
            path: "params.dpi",
            valueType: "int",
            min: 0,
            max: 80,
            presets: ["800": 26, "1200": 40, "1600": 53, "2000": 66, "2400": 80],
            commandOrFID: "CMD 0x22",
            persistent: true
        ),
        SchemaParamEntry(path: "params.wheel.reverse", valueType: "bool", min: nil, max: nil, presets: nil, commandOrFID: "CMD 0xC6", persistent: true),
        SchemaParamEntry(path: "params.wheel.speed", valueType: "int", min: 1, max: 10, presets: nil, commandOrFID: "FID 0x1E (0xE0)", persistent: true),
        SchemaParamEntry(path: "params.wheel.fast_scroll", valueType: "bool", min: nil, max: nil, presets: nil, commandOrFID: "CMD 0xC3", persistent: true),
        SchemaParamEntry(path: "params.touch.zoom", valueType: "bool", min: nil, max: nil, presets: nil, commandOrFID: "CMD 0xC2", persistent: true),
        SchemaParamEntry(path: "params.touch.edge_touch", valueType: "bool", min: nil, max: nil, presets: nil, commandOrFID: "CMD 0xC4", persistent: true),
        SchemaParamEntry(path: "params.air.sensitivity", valueType: "int", min: 1, max: 100, presets: nil, commandOrFID: "FID 0x01 (0xE0)", persistent: true),
        SchemaParamEntry(path: "params.air.inertia", valueType: "bool", min: nil, max: nil, presets: nil, commandOrFID: "CMD 0xC7", persistent: true),
        SchemaParamEntry(path: "params.timing.double_click_ms", valueType: "int", min: 0, max: 255, presets: nil, commandOrFID: "FID 0x18 (0xE0)", persistent: true),
        SchemaParamEntry(path: "params.timing.long_press_ms", valueType: "int", min: 0, max: 255, presets: nil, commandOrFID: "FID 0x17 (0xE0)", persistent: true),
        SchemaParamEntry(path: "params.timing.repeat_ms", valueType: "int", min: 0, max: 255, presets: nil, commandOrFID: "FID 0x0D (0xE0)", persistent: true),
    ]

    public static let profile = SchemaProfileDescriptor(
        schemaVersion: 1,
        requiredFields: ["schema_version", "name"],
        optionalFields: ["description", "extends", "platform", "compile_policy", "params", "keys", "air_gestures", "ground_gestures"],
        namePattern: "^[a-z0-9][a-z0-9_-]*$",
        supportedPlatforms: ["macos", "windows", "linux"],
        slotGroups: ["keys", "air_gestures", "ground_gestures"]
    )

    public static var full: SchemaCatalogData {
        SchemaCatalogData(slots: slots, actions: actions, params: params, profile: profile)
    }
}
