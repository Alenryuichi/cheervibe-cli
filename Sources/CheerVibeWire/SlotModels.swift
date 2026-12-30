import Foundation

// MARK: - Core Slot Binary Types

public enum ActionType: UInt8, Sendable, Equatable, Hashable, Codable {
    case none = 0
    case hid = 1
    case host = 2
    case voice = 3

    public var label: String {
        switch self {
        case .none: return "ACT_NONE"
        case .hid: return "ACT_HID"
        case .host: return "ACT_HOST"
        case .voice: return "ACT_VOICE"
        }
    }
}

public enum SlotTriggerState: String, CaseIterable, Sendable, Equatable, Hashable, Codable {
    case click
    case double
    case long
}

public struct SlotCaps1: OptionSet, Sendable, Equatable, Hashable, Codable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let enabled  = SlotCaps1(rawValue: 0x01)
    public static let doubleOn = SlotCaps1(rawValue: 0x02)
    public static let longOn   = SlotCaps1(rawValue: 0x04)

    public static let reservedMask: UInt8 = 0xF8
}

public struct SlotCaps2: OptionSet, Sendable, Equatable, Hashable, Codable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let clickAppleFn  = SlotCaps2(rawValue: 0x01)
    public static let doubleAppleFn = SlotCaps2(rawValue: 0x02)

    public static let reservedMask: UInt8 = 0xFC
}

public struct SlotStateAction: Sendable, Equatable, Hashable, Codable {
    public let type: ActionType
    public let code: UInt8
    public let param1: UInt8
    public let param2: UInt8
    public let appleFn: Bool

    public static let none = SlotStateAction(type: .none, code: 0, param1: 0, param2: 0, appleFn: false)

    public init(
        type: ActionType,
        code: UInt8,
        param1: UInt8 = 0,
        param2: UInt8 = 0,
        appleFn: Bool = false
    ) {
        self.type = type
        self.code = code
        self.param1 = param1
        self.param2 = param2
        self.appleFn = appleFn
    }
}

/// 13-byte hardware slot configuration record (`SlotConfig`).
public struct SlotConfig: Sendable, Equatable, Hashable, Codable {
    public let slotID: UInt8
    public let click: SlotStateAction
    public let double: SlotStateAction
    public let long: SlotStateAction
    public let caps1: SlotCaps1
    public let caps2: SlotCaps2

    public init(
        slotID: UInt8,
        click: SlotStateAction = .none,
        double: SlotStateAction = .none,
        long: SlotStateAction = .none,
        caps1: SlotCaps1? = nil,
        caps2: SlotCaps2? = nil
    ) {
        self.slotID = slotID
        self.click = click
        self.double = double
        self.long = long

        if let caps1 {
            self.caps1 = caps1
        } else {
            var computed: SlotCaps1 = []
            if click.type != .none { computed.insert(.enabled) }
            if double.type != .none { computed.insert(.doubleOn) }
            if long.type != .none { computed.insert(.longOn) }
            self.caps1 = computed
        }

        if let caps2 {
            self.caps2 = caps2
        } else {
            var computed: SlotCaps2 = []
            if click.appleFn { computed.insert(.clickAppleFn) }
            if double.appleFn { computed.insert(.doubleAppleFn) }
            self.caps2 = computed
        }
    }

    public static func emptySlot(_ slotID: UInt8) -> SlotConfig {
        SlotConfig(slotID: slotID, click: .none, double: .none, long: .none, caps1: [], caps2: [])
    }

    /// Returns ascending `1...slotCount` slots, filling omitted IDs (especially 16..34) with `emptySlot`.
    public static func padFullTable(
        _ slots: [SlotConfig],
        slotCount: Int = ProtocolConstants.defaultSlotCount
    ) -> [SlotConfig] {
        var byID: [UInt8: SlotConfig] = [:]
        byID.reserveCapacity(slots.count)
        for slot in slots {
            byID[slot.slotID] = slot
        }
        return (1...slotCount).map { sid in
            let id = UInt8(sid)
            return byID[id] ?? emptySlot(id)
        }
    }

    public func encode() -> [UInt8] {
        let typeByte: UInt8 =
            (click.type.rawValue & 0x03)
            | ((double.type.rawValue & 0x03) << 2)
            | ((long.type.rawValue & 0x03) << 4)
        return [
            slotID,
            typeByte,
            click.code, click.param1, click.param2,
            double.code, double.param1, double.param2,
            long.code, long.param1, long.param2,
            caps1.rawValue,
            caps2.rawValue,
        ]
    }

    public static func decode(_ bytes: [UInt8]) throws -> SlotConfig {
        guard bytes.count == ProtocolConstants.slotPayloadLength else {
            throw CLIError.bleIO(
                subtype: "invalid_slot_length",
                message: "Expected 13-byte SlotConfig, got \(bytes.count) bytes."
            )
        }
        let slotID = bytes[0]
        let typeByte = bytes[1]
        let c1 = SlotCaps1(rawValue: bytes[11])
        let c2 = SlotCaps2(rawValue: bytes[12])

        let clickType = ActionType(rawValue: typeByte & 0x03) ?? .none
        let doubleType = ActionType(rawValue: (typeByte >> 2) & 0x03) ?? .none
        let longType = ActionType(rawValue: (typeByte >> 4) & 0x03) ?? .none

        let click = SlotStateAction(
            type: clickType,
            code: bytes[2], param1: bytes[3], param2: bytes[4],
            appleFn: c2.contains(.clickAppleFn)
        )
        let double = SlotStateAction(
            type: doubleType,
            code: bytes[5], param1: bytes[6], param2: bytes[7],
            appleFn: c2.contains(.doubleAppleFn)
        )
        let long = SlotStateAction(
            type: longType,
            code: bytes[8], param1: bytes[9], param2: bytes[10],
            appleFn: false
        )
        return SlotConfig(slotID: slotID, click: click, double: double, long: long, caps1: c1, caps2: c2)
    }

    /// Validates `SlotConfig` against protocol invariants (`C1`, `C2` Apple Fn, state counts, device caps).
    public func validate(
        deviceCaps: DeviceCapabilities? = nil,
        allowLongPress: Bool = true,
        slotCount: Int = ProtocolConstants.defaultSlotCount
    ) throws {
        guard slotID >= 1 && Int(slotID) <= slotCount else {
            throw CLIError.validation(
                subtype: "invalid_slot_id",
                message: "Slot ID \(slotID) is out of range (1..\(slotCount))."
            )
        }
        guard (caps1.rawValue & SlotCaps1.reservedMask) == 0 else {
            throw CLIError.validation(
                subtype: "reserved_caps1_nonzero",
                message: "Slot \(slotID) C1 reserved bits (3..7) must be zero, got 0x\(String(format: "%02X", caps1.rawValue))."
            )
        }
        guard (caps2.rawValue & SlotCaps2.reservedMask) == 0 else {
            throw CLIError.validation(
                subtype: "reserved_caps2_nonzero",
                message: "Slot \(slotID) C2 reserved bits (2..7) must be zero, got 0x\(String(format: "%02X", caps2.rawValue))."
            )
        }

        if let def = SlotRegistry.byID(slotID) {
            if def.stateCount == 1 {
                guard double.type == .none && long.type == .none && !caps1.contains(.doubleOn) && !caps1.contains(.longOn) && !caps2.contains(.doubleAppleFn) else {
                    throw CLIError.validation(
                        subtype: "unsupported_slot_state",
                        message: "Slot \(slotID) (\(def.path)) only supports single 'click' state."
                    )
                }
            }
            for (state, act) in [(SlotTriggerState.click, click), (.double, double), (.long, long)] {
                guard def.allowedActionTypes.contains(act.type) else {
                    throw CLIError.validation(
                        subtype: "unsupported_action_type",
                        message: "Slot \(slotID) (\(def.path).\(state.rawValue)) does not allow \(act.type.label)."
                    )
                }
            }
        }

        try validateStateConsistency(state: .click, action: click, enabled: caps1.contains(.enabled))
        try validateStateConsistency(state: .double, action: double, enabled: caps1.contains(.doubleOn))
        try validateStateConsistency(state: .long, action: long, enabled: caps1.contains(.longOn))

        if (caps1.contains(.longOn) || long.type != .none) && !allowLongPress {
            throw CLIError.validation(
                subtype: "long_press_disabled",
                message: "Slot \(slotID) configures 'long' press while compile_policy.allow_long_press is false.",
                hint: "Set compile_policy.allow_long_press: true in the profile to explicitly enable long press."
            )
        }

        if long.appleFn {
            throw CLIError.validation(
                subtype: "invalid_apple_fn_state",
                message: "Slot \(slotID) 'long' state does not have a C2 Apple Fn bit."
            )
        }

        if caps2.rawValue != 0 {
            if let deviceCaps, !deviceCaps.contains(.appleFn) {
                throw CLIError.capabilityUnsupported(
                    capability: "CAP_D_APPLE_FN",
                    message: "Slot \(slotID) requires Apple Fn (C2=0x\(String(format: "%02X", caps2.rawValue))), but device does not advertise CAP_D_APPLE_FN."
                )
            }
            if caps2.contains(.clickAppleFn) {
                try validateAppleFnAction(state: .click, action: click)
            }
            if caps2.contains(.doubleAppleFn) {
                try validateAppleFnAction(state: .double, action: double)
            }
        }
    }

    private func validateStateConsistency(state: SlotTriggerState, action: SlotStateAction, enabled: Bool) throws {
        if enabled {
            guard action.type != .none else {
                throw CLIError.validation(
                    subtype: "caps_state_mismatch",
                    message: "Slot \(slotID) \(state.rawValue) has C1 bit set but action type is ACT_NONE."
                )
            }
        } else {
            guard action.type == .none && action.code == 0 && action.param1 == 0 && action.param2 == 0 else {
                throw CLIError.validation(
                    subtype: "caps_state_mismatch",
                    message: "Slot \(slotID) \(state.rawValue) is disabled in C1 but has non-zero action bytes."
                )
            }
        }
        if action.type == .voice && action.code == 3 {
            guard action.param1 == 0 && action.param2 == 0 && !action.appleFn else {
                throw CLIError.validation(
                    subtype: "invalid_voice_asr",
                    message: "Slot \(slotID) \(state.rawValue) voice:asr (code=3) must not carry hotkey params or Apple Fn."
                )
            }
        }
    }

    private func validateAppleFnAction(state: SlotTriggerState, action: SlotStateAction) throws {
        let validHID = action.type == .hid && action.code == HIDKeyTable.customHotkeyCode
        let validVoice = action.type == .voice && (action.code == 1 || action.code == 2)
        guard validHID || validVoice else {
            throw CLIError.validation(
                subtype: "invalid_apple_fn_combo",
                message: "Slot \(slotID) \(state.rawValue) sets C2 Apple Fn, which is only legal for ACT_HID(0x24) or ACT_VOICE(1|2)."
            )
        }
    }
}

// MARK: - Logical Slot Registry (1..15)

public struct SlotDefinition: Sendable, Equatable, Hashable, Codable {
    public let slotID: UInt8
    public let path: String
    public let aliases: [String]
    public let physicalName: String
    public let stateCount: Int
    public let allowedActionTypes: [ActionType]

    public var group: String {
        String(path.split(separator: ".").first ?? "")
    }

    public var keyName: String {
        String(path.split(separator: ".").last ?? "")
    }
}

public enum SlotRegistry {
    private static let keyAllowed: [ActionType] = [.none, .hid, .host, .voice]
    private static let gestureAllowed: [ActionType] = [.none, .hid, .host]

    public static let activeSlots: [SlotDefinition] = [
        SlotDefinition(slotID: 1, path: "keys.z1", aliases: ["z1", "press.top"], physicalName: "上部按压（空中正面）", stateCount: 3, allowedActionTypes: keyAllowed),
        SlotDefinition(slotID: 2, path: "keys.z2", aliases: ["z2", "press.mid"], physicalName: "中部按压（空中正面）", stateCount: 3, allowedActionTypes: keyAllowed),
        SlotDefinition(slotID: 3, path: "keys.z3", aliases: ["z3", "press.bottom"], physicalName: "下部按压（空中正面）", stateCount: 3, allowedActionTypes: keyAllowed),
        SlotDefinition(slotID: 4, path: "keys.side_left", aliases: ["key4", "side.left"], physicalName: "左侧按键（实体侧键）", stateCount: 3, allowedActionTypes: keyAllowed),
        SlotDefinition(slotID: 5, path: "keys.side_top_right", aliases: ["key5", "side.top_right"], physicalName: "右上角按键（实体侧键）", stateCount: 3, allowedActionTypes: keyAllowed),
        SlotDefinition(slotID: 6, path: "air_gestures.top_left", aliases: ["air.top_left", "t1"], physicalName: "空中触摸·顶部左滑", stateCount: 1, allowedActionTypes: gestureAllowed),
        SlotDefinition(slotID: 7, path: "air_gestures.top_right", aliases: ["air.top_right", "t2"], physicalName: "空中触摸·顶部右滑", stateCount: 1, allowedActionTypes: gestureAllowed),
        SlotDefinition(slotID: 8, path: "air_gestures.left_up", aliases: ["air.left_up", "t3"], physicalName: "空中触摸·左侧上滑", stateCount: 1, allowedActionTypes: gestureAllowed),
        SlotDefinition(slotID: 9, path: "air_gestures.left_down", aliases: ["air.left_down", "t4"], physicalName: "空中触摸·左侧下滑", stateCount: 1, allowedActionTypes: gestureAllowed),
        SlotDefinition(slotID: 10, path: "ground_gestures.swipe_left", aliases: ["ground.swipe_left", "g1"], physicalName: "地面手势 1（单指上部左滑）", stateCount: 1, allowedActionTypes: gestureAllowed),
        SlotDefinition(slotID: 11, path: "ground_gestures.swipe_right", aliases: ["ground.swipe_right", "g2"], physicalName: "地面手势 2（单指上部右滑）", stateCount: 1, allowedActionTypes: gestureAllowed),
        SlotDefinition(slotID: 12, path: "ground_gestures.two_up", aliases: ["ground.two_up", "g3"], physicalName: "地面手势 3（双指上滑）", stateCount: 1, allowedActionTypes: gestureAllowed),
        SlotDefinition(slotID: 13, path: "ground_gestures.two_down", aliases: ["ground.two_down", "g4"], physicalName: "地面手势 4（双指下滑）", stateCount: 1, allowedActionTypes: gestureAllowed),
        SlotDefinition(slotID: 14, path: "ground_gestures.two_left", aliases: ["ground.two_left", "g5"], physicalName: "地面手势 5（双指左滑）", stateCount: 1, allowedActionTypes: gestureAllowed),
        SlotDefinition(slotID: 15, path: "ground_gestures.two_right", aliases: ["ground.two_right", "g6"], physicalName: "地面手势 6（双指右滑）", stateCount: 1, allowedActionTypes: gestureAllowed),
    ]

    private static let byIDMap: [UInt8: SlotDefinition] = Dictionary(
        uniqueKeysWithValues: activeSlots.map { ($0.slotID, $0) }
    )

    private static let byNameMap: [String: SlotDefinition] = {
        var map: [String: SlotDefinition] = [:]
        for def in activeSlots {
            map[def.path.lowercased()] = def
            for alias in def.aliases {
                map[alias.lowercased()] = def
            }
        }
        return map
    }()

    public static func byID(_ id: UInt8) -> SlotDefinition? {
        byIDMap[id]
    }

    public static func resolve(_ pathOrAlias: String) -> SlotDefinition? {
        byNameMap[pathOrAlias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
    }

    /// Parses a slot path that may include an optional trigger state suffix (e.g. `keys.z1.double`, `z1.click`, `air.top_left`).
    public static func resolveTarget(_ target: String) throws -> (slot: SlotDefinition, state: SlotTriggerState) {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = resolve(trimmed) {
            return (direct, .click)
        }
        if let dotIdx = trimmed.lastIndex(of: ".") {
            let prefix = String(trimmed[..<dotIdx])
            let suffix = String(trimmed[trimmed.index(after: dotIdx)...]).lowercased()
            if let def = resolve(prefix), let state = SlotTriggerState(rawValue: suffix) {
                if def.stateCount == 1 && state != .click {
                    throw CLIError.validation(
                        subtype: "unsupported_slot_state",
                        message: "Slot '\(def.path)' only supports the 'click' state (cannot target '.\(state.rawValue)')."
                    )
                }
                return (def, state)
            }
        }
        throw CLIError.validation(
            subtype: "unknown_slot",
            message: "Unknown slot path '\(target)'."
        )
    }
}

// MARK: - HID Modifiers, Hotkeys & Key Tables

public struct HIDModifierMask: OptionSet, Sendable, Equatable, Hashable, Codable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let lctrl  = HIDModifierMask(rawValue: 0x01)
    public static let lshift = HIDModifierMask(rawValue: 0x02)
    public static let lalt   = HIDModifierMask(rawValue: 0x04)
    public static let lcmd   = HIDModifierMask(rawValue: 0x08)
    public static let rctrl  = HIDModifierMask(rawValue: 0x10)
    public static let rshift = HIDModifierMask(rawValue: 0x20)
    public static let ralt   = HIDModifierMask(rawValue: 0x40)
    public static let rcmd   = HIDModifierMask(rawValue: 0x80)
}

public struct HotkeyCombo: Sendable, Equatable, Hashable, Codable {
    public let modifiers: HIDModifierMask
    public let usage: UInt8
    public let appleFn: Bool

    public init(modifiers: HIDModifierMask = [], usage: UInt8 = 0, appleFn: Bool = false) {
        self.modifiers = modifiers
        self.usage = usage
        self.appleFn = appleFn
    }

    public static func parse(_ raw: String) throws -> HotkeyCombo {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CLIError.validation(subtype: "invalid_hotkey", message: "Hotkey combination cannot be empty.")
        }

        // Preserve literal `+` key only when written as alias `plus` or `=`; split on `+`.
        let tokens = trimmed.split(separator: "+", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        guard !tokens.contains(where: { $0.isEmpty }) else {
            throw CLIError.validation(subtype: "invalid_hotkey", message: "Invalid hotkey syntax '\(raw)'.")
        }

        var mods: HIDModifierMask = []
        var usage: UInt8 = 0
        var hasKey = false
        var appleFn = false

        for token in tokens {
            if token == "fn" || token == "globe" {
                appleFn = true
                continue
            }
            if let mod = HIDKeyTable.modifier(for: token) {
                mods.insert(mod)
                continue
            }
            if let keyUsage = HIDKeyTable.usage(for: token) {
                guard !hasKey else {
                    throw CLIError.validation(
                        subtype: "invalid_hotkey",
                        message: "Hotkey '\(raw)' may contain at most one non-modifier key."
                    )
                }
                usage = keyUsage
                hasKey = true
                continue
            }
            throw CLIError.validation(
                subtype: "unknown_key",
                message: "Unknown key or modifier '\(token)' in hotkey '\(raw)'."
            )
        }

        guard mods.rawValue != 0 || usage != 0 || appleFn else {
            throw CLIError.validation(subtype: "invalid_hotkey", message: "Hotkey '\(raw)' resolved to no key or modifier.")
        }
        return HotkeyCombo(modifiers: mods, usage: usage, appleFn: appleFn)
    }

    public func formatted() -> String {
        var parts: [String] = []
        if appleFn { parts.append("fn") }
        let modNames: [(HIDModifierMask, String)] = [
            (.lctrl, "ctrl"),
            (.lshift, "shift"),
            (.lalt, "alt"),
            (.lcmd, "cmd"),
            (.rctrl, "rctrl"),
            (.rshift, "rshift"),
            (.ralt, "ralt"),
            (.rcmd, "rcmd"),
        ]
        for (bit, name) in modNames where modifiers.contains(bit) {
            parts.append(name)
        }
        if usage != 0 {
            if let name = HIDKeyTable.keyName(for: usage) {
                parts.append(name)
            } else {
                parts.append(String(format: "0x%02x", usage))
            }
        }
        return parts.joined(separator: "+")
    }
}

public enum VoiceMode: String, Sendable, Equatable, Hashable, Codable {
    case ptt
    case hold
    case asr

    public var actionCode: UInt8 {
        switch self {
        case .ptt: return 1
        case .hold: return 2
        case .asr: return 3
        }
    }

    public init?(actionCode: UInt8) {
        switch actionCode {
        case 1: self = .ptt
        case 2: self = .hold
        case 3: self = .asr
        default: return nil
        }
    }
}

public enum HostActionKind: String, CaseIterable, Sendable, Equatable, Hashable, Codable {
    case launchApp = "launch_app"
    case switchPreset = "switch_preset"
    case macro = "macro"
    case runCommand = "run_command"
    case openSettings = "open_settings"
    case launchpad = "launchpad"
    case screenshot = "screenshot"

    public var actionCode: UInt8 {
        switch self {
        case .launchApp: return 65      // 0x41
        case .switchPreset: return 66   // 0x42
        case .macro: return 67          // 0x43
        case .runCommand: return 68     // 0x44
        case .openSettings: return 69   // 0x45
        case .launchpad: return 71      // 0x47
        case .screenshot: return 74     // 0x4A
        }
    }

    public init?(actionCode: UInt8) {
        guard let found = Self.allCases.first(where: { $0.actionCode == actionCode }) else {
            return nil
        }
        self = found
    }
}

public struct HostActionSpec: Sendable, Equatable, Hashable, Codable {
    public let kind: HostActionKind
    public let app: String?
    public let command: String?
    public let preset: String?
    public let requiresHost: Bool?

    public init(
        kind: HostActionKind,
        app: String? = nil,
        command: String? = nil,
        preset: String? = nil,
        requiresHost: Bool? = nil
    ) {
        self.kind = kind
        self.app = app
        self.command = command
        self.preset = preset
        self.requiresHost = requiresHost
    }

    public var hasMetadata: Bool {
        app != nil || command != nil || preset != nil || requiresHost != nil
    }
}

// MARK: - Action DSL (`none` | `hid:...` | `hotkey:...` | `voice:...` | `host:...`)

public enum ActionSpec: Sendable, Equatable, Hashable {
    case none
    case hid(String)
    case hotkey(HotkeyCombo)
    case voice(mode: VoiceMode, combo: HotkeyCombo?)
    case host(HostActionSpec)

    public static func parse(_ raw: String) throws -> ActionSpec {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        if lower == "none" {
            return .none
        }

        if lower.hasPrefix("hid:") {
            let symbol = String(lower.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard HIDKeyTable.isKnownHIDSymbol(symbol) else {
                throw CLIError.validation(
                    subtype: "unknown_hid_action",
                    message: "Unknown HID action symbol 'hid:\(symbol)'."
                )
            }
            return .hid(symbol)
        }

        if lower.hasPrefix("hotkey:") {
            let comboStr = String(trimmed.dropFirst(7))
            let combo = try HotkeyCombo.parse(comboStr)
            return .hotkey(combo)
        }

        if lower.hasPrefix("voice:") {
            let body = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
            if let openParen = body.firstIndex(of: "("), body.hasSuffix(")") {
                let modeStr = String(body[..<openParen]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let innerStart = body.index(after: openParen)
                let innerEnd = body.index(before: body.endIndex)
                let comboStr = String(body[innerStart..<innerEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let mode = VoiceMode(rawValue: modeStr) else {
                    throw CLIError.validation(subtype: "unknown_voice_mode", message: "Unknown voice mode '\(modeStr)'.")
                }
                guard mode != .asr else {
                    throw CLIError.validation(subtype: "invalid_voice_asr", message: "voice:asr does not accept a hotkey combination.")
                }
                let combo = try HotkeyCombo.parse(comboStr)
                return .voice(mode: mode, combo: combo)
            } else {
                guard let mode = VoiceMode(rawValue: body.lowercased()) else {
                    throw CLIError.validation(subtype: "unknown_voice_mode", message: "Unknown voice mode '\(body)'.")
                }
                return .voice(mode: mode, combo: nil)
            }
        }

        if lower.hasPrefix("host:") {
            let kindStr = String(lower.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let kind = HostActionKind(rawValue: kindStr) else {
                throw CLIError.validation(
                    subtype: "unknown_host_action",
                    message: "Unknown host action 'host:\(kindStr)'."
                )
            }
            return .host(HostActionSpec(kind: kind))
        }

        throw CLIError.validation(
            subtype: "invalid_action_dsl",
            message: "Invalid action DSL '\(raw)'. Expected one of: none, hid:<symbol>, hotkey:<combo>, voice:<mode>[(<combo>)], host:<action>."
        )
    }

    public var dslString: String {
        switch self {
        case .none:
            return "none"
        case .hid(let symbol):
            return "hid:\(symbol)"
        case .hotkey(let combo):
            return "hotkey:\(combo.formatted())"
        case .voice(let mode, let combo):
            if let combo {
                return "voice:\(mode.rawValue)(\(combo.formatted()))"
            }
            return "voice:\(mode.rawValue)"
        case .host(let spec):
            return "host:\(spec.kind.rawValue)"
        }
    }

    public var requiresHost: Bool {
        if case .host = self { return true }
        return false
    }

    public func compile(
        platform: ProfilePlatform = .macos,
        preferCustomHID: Bool = true
    ) throws -> SlotStateAction {
        switch self {
        case .none:
            return .none
        case .hid(let symbol):
            return try HIDKeyTable.compileHIDSymbol(symbol, platform: platform, preferCustomHID: preferCustomHID)
        case .hotkey(let combo):
            return SlotStateAction(
                type: .hid,
                code: HIDKeyTable.customHotkeyCode,
                param1: combo.modifiers.rawValue,
                param2: combo.usage,
                appleFn: combo.appleFn
            )
        case .voice(let mode, let combo):
            if mode == .asr {
                return SlotStateAction(type: .voice, code: mode.actionCode, param1: 0, param2: 0, appleFn: false)
            }
            return SlotStateAction(
                type: .voice,
                code: mode.actionCode,
                param1: combo?.modifiers.rawValue ?? 0,
                param2: combo?.usage ?? 0,
                appleFn: combo?.appleFn ?? false
            )
        case .host(let spec):
            return SlotStateAction(type: .host, code: spec.kind.actionCode, param1: 0, param2: 0, appleFn: false)
        }
    }

    public static func decompile(
        _ action: SlotStateAction,
        platform: ProfilePlatform = .macos
    ) -> ActionSpec {
        switch action.type {
        case .none:
            return .none
        case .hid:
            if action.code == HIDKeyTable.customHotkeyCode {
                if platform == .macos,
                   let symbol = HIDKeyTable.macOSSymbol(
                       modifiers: action.param1,
                       usage: action.param2,
                       appleFn: action.appleFn
                   )
                {
                    return .hid(symbol)
                }
                return .hotkey(HotkeyCombo(
                    modifiers: HIDModifierMask(rawValue: action.param1),
                    usage: action.param2,
                    appleFn: action.appleFn
                ))
            }
            if let symbol = HIDKeyTable.nativeSymbol(for: action.code) {
                return .hid(symbol)
            }
            return .hotkey(HotkeyCombo(modifiers: [], usage: action.code, appleFn: action.appleFn))
        case .voice:
            let mode = VoiceMode(actionCode: action.code) ?? .ptt
            if mode == .asr || (action.param1 == 0 && action.param2 == 0 && !action.appleFn) {
                return .voice(mode: mode, combo: nil)
            }
            return .voice(
                mode: mode,
                combo: HotkeyCombo(
                    modifiers: HIDModifierMask(rawValue: action.param1),
                    usage: action.param2,
                    appleFn: action.appleFn
                )
            )
        case .host:
            let kind = HostActionKind(actionCode: action.code) ?? .launchApp
            return .host(HostActionSpec(kind: kind))
        }
    }
}

// MARK: - USB HID Usage & macOS 0x24 Compilation Table

public enum HIDKeyTable {
    public static let customHotkeyCode: UInt8 = 0x24

    public struct MacOSCustomMapping: Sendable, Equatable, Hashable {
        public let symbol: String
        public let modifiers: UInt8
        public let usage: UInt8
        public let appleFn: Bool
        public let semanticFallbackCode: UInt8?
        public let shortcutLabel: String
    }

    /// `cli-spec.md` §6.2: Platform-dependent gestures/shortcuts compiled to `0x24` on macOS
    /// to bypass `0xC5` RAM amnesia and firmware semantic bugs (`code=30` F13, `code=40` Ctrl+Cmd+N, `code=12..15`).
    public static let macOSCustomMappings: [MacOSCustomMapping] = [
        MacOSCustomMapping(symbol: "mission_control", modifiers: 0x01, usage: 0x52, appleFn: false, semanticFallbackCode: 37, shortcutLabel: "Ctrl+Up"),
        MacOSCustomMapping(symbol: "app_expose",      modifiers: 0x01, usage: 0x51, appleFn: false, semanticFallbackCode: nil, shortcutLabel: "Ctrl+Down"),
        MacOSCustomMapping(symbol: "show_desktop",    modifiers: 0x00, usage: 0x44, appleFn: false, semanticFallbackCode: 30, shortcutLabel: "F11"),
        MacOSCustomMapping(symbol: "space_prev",      modifiers: 0x01, usage: 0x50, appleFn: false, semanticFallbackCode: 38, shortcutLabel: "Ctrl+Left"),
        MacOSCustomMapping(symbol: "space_next",      modifiers: 0x01, usage: 0x4F, appleFn: false, semanticFallbackCode: 39, shortcutLabel: "Ctrl+Right"),
        MacOSCustomMapping(symbol: "app_switch",      modifiers: 0x08, usage: 0x2B, appleFn: false, semanticFallbackCode: 11, shortcutLabel: "Cmd+Tab"),
        MacOSCustomMapping(symbol: "window_next",     modifiers: 0x08, usage: 0x35, appleFn: false, semanticFallbackCode: nil, shortcutLabel: "Cmd+`"),
        MacOSCustomMapping(symbol: "browser_back",    modifiers: 0x08, usage: 0x2F, appleFn: false, semanticFallbackCode: 42, shortcutLabel: "Cmd+["),
        MacOSCustomMapping(symbol: "browser_forward", modifiers: 0x08, usage: 0x30, appleFn: false, semanticFallbackCode: 41, shortcutLabel: "Cmd+]"),
        MacOSCustomMapping(symbol: "zoom_in",         modifiers: 0x08, usage: 0x2E, appleFn: false, semanticFallbackCode: 28, shortcutLabel: "Cmd+="),
        MacOSCustomMapping(symbol: "zoom_out",        modifiers: 0x08, usage: 0x2D, appleFn: false, semanticFallbackCode: 29, shortcutLabel: "Cmd+-"),
        MacOSCustomMapping(symbol: "lock_screen",     modifiers: 0x09, usage: 0x14, appleFn: false, semanticFallbackCode: 40, shortcutLabel: "Ctrl+Cmd+Q"),
        MacOSCustomMapping(symbol: "copy",            modifiers: 0x08, usage: 0x06, appleFn: false, semanticFallbackCode: 6,  shortcutLabel: "Cmd+C"),
        MacOSCustomMapping(symbol: "paste",           modifiers: 0x08, usage: 0x19, appleFn: false, semanticFallbackCode: 7,  shortcutLabel: "Cmd+V"),
        MacOSCustomMapping(symbol: "cut",             modifiers: 0x08, usage: 0x1B, appleFn: false, semanticFallbackCode: 8,  shortcutLabel: "Cmd+X"),
        MacOSCustomMapping(symbol: "undo",            modifiers: 0x08, usage: 0x1D, appleFn: false, semanticFallbackCode: 9,  shortcutLabel: "Cmd+Z"),
        MacOSCustomMapping(symbol: "select_all",      modifiers: 0x08, usage: 0x04, appleFn: false, semanticFallbackCode: 10, shortcutLabel: "Cmd+A"),
        MacOSCustomMapping(symbol: "quick_note",      modifiers: 0x00, usage: 0x14, appleFn: true,  semanticFallbackCode: nil, shortcutLabel: "Fn+Q"),
    ]

    /// `cli-spec.md` §6.3: Platform-independent hardware native `ACT_HID` codes.
    public static let nativeHIDCodes: [(symbol: String, code: UInt8)] = [
        ("mouse_left",    0x01),
        ("mouse_right",   0x02),
        ("mouse_middle",  0x03),
        ("mouse_back",    0x04),
        ("mouse_forward", 0x05),
        ("window_left",   0x0C),
        ("window_right",  0x0D),
        ("window_max",    0x0E),
        ("window_min",    0x0F),
        ("vol_up",        0x10),
        ("vol_down",      0x11),
        ("media_prev",    0x12),
        ("media_next",    0x13),
        ("play_pause",    0x14),
        ("page_up",       0x15),
        ("page_down",     0x16),
        ("enter",         0x17),
        ("backspace",     0x18),
        ("esc",           0x19),
        ("space",         0x1A),
        ("tab",           0x1B),
        ("mute",          0x1F),
        ("hscroll_right", 0x20),
        ("hscroll_left",  0x21),
        ("scroll_down",   0x22),
        ("scroll_up",     0x23),
        ("arrow_up",      0x2B),
        ("arrow_down",    0x2C),
        ("arrow_left",    0x2D),
        ("arrow_right",   0x2E),
    ]

    private static let macOSBySymbol: [String: MacOSCustomMapping] = Dictionary(
        uniqueKeysWithValues: macOSCustomMappings.map { ($0.symbol, $0) }
    )

    private struct ComboKey: Hashable {
        let modifiers: UInt8
        let usage: UInt8
        let appleFn: Bool
    }

    private static let macOSByCombo: [ComboKey: String] = Dictionary(
        uniqueKeysWithValues: macOSCustomMappings.map {
            (ComboKey(modifiers: $0.modifiers, usage: $0.usage, appleFn: $0.appleFn), $0.symbol)
        }
    )

    private static let nativeBySymbol: [String: UInt8] = Dictionary(
        uniqueKeysWithValues: nativeHIDCodes.map { ($0.symbol, $0.code) }
    )

    private static let nativeByCode: [UInt8: String] = {
        var map: [UInt8: String] = [:]
        for (sym, code) in nativeHIDCodes {
            map[code] = sym
        }
        for item in macOSCustomMappings {
            if let fallback = item.semanticFallbackCode, map[fallback] == nil {
                map[fallback] = item.symbol
            }
        }
        return map
    }()

    public static func isKnownHIDSymbol(_ symbol: String) -> Bool {
        macOSBySymbol[symbol] != nil || nativeBySymbol[symbol] != nil
    }

    public static func compileHIDSymbol(
        _ symbol: String,
        platform: ProfilePlatform = .macos,
        preferCustomHID: Bool = true
    ) throws -> SlotStateAction {
        if let mapping = macOSBySymbol[symbol] {
            if platform == .macos && preferCustomHID {
                return SlotStateAction(
                    type: .hid,
                    code: customHotkeyCode,
                    param1: mapping.modifiers,
                    param2: mapping.usage,
                    appleFn: mapping.appleFn
                )
            }
            if let fallback = mapping.semanticFallbackCode {
                return SlotStateAction(type: .hid, code: fallback, param1: 0, param2: 0, appleFn: false)
            }
            if platform == .macos {
                // macOS-only symbols without a native firmware code still compile via 0x24.
                return SlotStateAction(
                    type: .hid,
                    code: customHotkeyCode,
                    param1: mapping.modifiers,
                    param2: mapping.usage,
                    appleFn: mapping.appleFn
                )
            }
            throw CLIError.validation(
                subtype: "platform_unsupported_action",
                message: "Action 'hid:\(symbol)' has no native semantic code on platform '\(platform.rawValue)'."
            )
        }

        if let code = nativeBySymbol[symbol] {
            return SlotStateAction(type: .hid, code: code, param1: 0, param2: 0, appleFn: false)
        }

        throw CLIError.validation(
            subtype: "unknown_hid_action",
            message: "Unknown HID action symbol 'hid:\(symbol)'."
        )
    }

    public static func macOSSymbol(modifiers: UInt8, usage: UInt8, appleFn: Bool) -> String? {
        macOSByCombo[ComboKey(modifiers: modifiers, usage: usage, appleFn: appleFn)]
    }

    public static func nativeSymbol(for code: UInt8) -> String? {
        nativeByCode[code]
    }

    // MARK: Modifier & USB HID Usage (Page 0x07) Lookup

    private static let modifierAliases: [String: HIDModifierMask] = [
        "lctrl": .lctrl, "ctrl": .lctrl, "control": .lctrl,
        "lshift": .lshift, "shift": .lshift,
        "lalt": .lalt, "alt": .lalt, "opt": .lalt, "option": .lalt,
        "lcmd": .lcmd, "cmd": .lcmd, "command": .lcmd, "lgui": .lcmd, "lwin": .lcmd, "super": .lcmd,
        "rctrl": .rctrl,
        "rshift": .rshift,
        "ralt": .ralt, "ropt": .ralt,
        "rcmd": .rcmd, "rgui": .rcmd, "rwin": .rcmd,
    ]

    private static let canonicalKeyUsages: [(name: String, usage: UInt8, aliases: [String])] = {
        var list: [(String, UInt8, [String])] = []
        // a..z: 0x04..0x1D
        for (i, scalar) in (UnicodeScalar("a").value...UnicodeScalar("z").value).enumerated() {
            let letter = String(UnicodeScalar(scalar)!)
            list.append((letter, UInt8(0x04 + i), []))
        }
        // 1..9: 0x1E..0x26, 0: 0x27
        for digit in 1...9 {
            list.append(("\(digit)", UInt8(0x1D + digit), []))
        }
        list.append(("0", 0x27, []))

        list.append(contentsOf: [
            ("enter", 0x28, ["return"]),
            ("esc", 0x29, ["escape"]),
            ("backspace", 0x2A, ["bs"]),
            ("tab", 0x2B, []),
            ("space", 0x2C, []),
            ("-", 0x2D, ["minus"]),
            ("=", 0x2E, ["equal", "plus"]),
            ("[", 0x2F, ["lbracket"]),
            ("]", 0x30, ["rbracket"]),
            ("\\", 0x31, ["backslash"]),
            (";", 0x33, ["semicolon"]),
            ("'", 0x34, ["quote"]),
            ("`", 0x35, ["grave", "backtick"]),
            (",", 0x36, ["comma"]),
            (".", 0x37, ["period", "dot"]),
            ("/", 0x38, ["slash"]),
            ("caps", 0x39, ["capslock"]),
        ])

        // F1..F12: 0x3A..0x45
        for n in 1...12 {
            list.append(("f\(n)", UInt8(0x39 + n), []))
        }
        // F13..F20: 0x68..0x6F
        for n in 13...20 {
            list.append(("f\(n)", UInt8(0x68 + (n - 13)), []))
        }

        list.append(contentsOf: [
            ("insert", 0x49, ["ins"]),
            ("home", 0x4A, []),
            ("pageup", 0x4B, ["pgup", "page_up"]),
            ("delete", 0x4C, ["del"]),
            ("end", 0x4D, []),
            ("pagedown", 0x4E, ["pgdn", "page_down"]),
            ("right", 0x4F, ["arrow_right"]),
            ("left", 0x50, ["arrow_left"]),
            ("down", 0x51, ["arrow_down"]),
            ("up", 0x52, ["arrow_up"]),
        ])
        return list
    }()

    private static let usageByName: [String: UInt8] = {
        var map: [String: UInt8] = [:]
        for item in canonicalKeyUsages {
            map[item.name] = item.usage
            for alias in item.aliases {
                map[alias] = item.usage
            }
        }
        return map
    }()

    private static let nameByUsage: [UInt8: String] = Dictionary(
        uniqueKeysWithValues: canonicalKeyUsages.map { ($0.usage, $0.name) }
    )

    public static func modifier(for token: String) -> HIDModifierMask? {
        modifierAliases[token.lowercased()]
    }

    public static func usage(for token: String) -> UInt8? {
        usageByName[token.lowercased()]
    }

    public static func keyName(for usage: UInt8) -> String? {
        nameByUsage[usage]
    }
}
