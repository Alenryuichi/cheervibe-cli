@_exported import CheerVibeWire
import Foundation
import Yams

// MARK: - Profile v1 Schema Models

public struct CompilePolicy: Sendable, Equatable, Hashable, Codable {
    public var preferCustomHID: Bool?
    public var allowLongPress: Bool?

    public init(preferCustomHID: Bool? = nil, allowLongPress: Bool? = nil) {
        self.preferCustomHID = preferCustomHID
        self.allowLongPress = allowLongPress
    }

    enum CodingKeys: String, CodingKey {
        case preferCustomHID = "prefer_custom_hid"
        case allowLongPress = "allow_long_press"
    }

    public func effectivePreferCustomHID(for platform: ProfilePlatform) -> Bool {
        preferCustomHID ?? (platform == .macos)
    }

    public var effectiveAllowLongPress: Bool {
        allowLongPress ?? false
    }

    public func merged(over base: CompilePolicy?) -> CompilePolicy {
        CompilePolicy(
            preferCustomHID: preferCustomHID ?? base?.preferCustomHID,
            allowLongPress: allowLongPress ?? base?.allowLongPress
        )
    }
}

/// YAML action value: accepts compact DSL string (`hid:enter`, `voice:ptt(fn)`)
/// or structured object (`{ action: host:launch_app, app: "...", requires_host: true }`).
public struct ActionValue: Sendable, Equatable, Hashable, Codable {
    public let action: String
    public let app: String?
    public let command: String?
    public let preset: String?
    public let requiresHost: Bool?

    public init(
        action: String,
        app: String? = nil,
        command: String? = nil,
        preset: String? = nil,
        requiresHost: Bool? = nil
    ) {
        self.action = action
        self.app = app
        self.command = command
        self.preset = preset
        self.requiresHost = requiresHost
    }

    public init(_ spec: ActionSpec) {
        switch spec {
        case .host(let hostSpec):
            self.action = spec.dslString
            self.app = hostSpec.app
            self.command = hostSpec.command
            self.preset = hostSpec.preset
            self.requiresHost = hostSpec.requiresHost
        default:
            self.action = spec.dslString
            self.app = nil
            self.command = nil
            self.preset = nil
            self.requiresHost = nil
        }
    }

    public var hasObjectMetadata: Bool {
        app != nil || command != nil || preset != nil || requiresHost != nil
    }

    public func parseSpec() throws -> ActionSpec {
        let base = try ActionSpec.parse(action)
        if case .host(let hostSpec) = base, hasObjectMetadata {
            return .host(HostActionSpec(
                kind: hostSpec.kind,
                app: app ?? hostSpec.app,
                command: command ?? hostSpec.command,
                preset: preset ?? hostSpec.preset,
                requiresHost: requiresHost ?? hostSpec.requiresHost
            ))
        }
        return base
    }

    enum CodingKeys: String, CodingKey {
        case action
        case app
        case command
        case preset
        case requiresHost = "requires_host"
    }

    public init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let str = try? single.decode(String.self)
        {
            self.init(action: str)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let action = try container.decode(String.self, forKey: .action)
        let app = try container.decodeIfPresent(String.self, forKey: .app)
        let command = try container.decodeIfPresent(String.self, forKey: .command)
        let preset = try container.decodeIfPresent(String.self, forKey: .preset)
        let requiresHost = try container.decodeIfPresent(Bool.self, forKey: .requiresHost)
        self.init(action: action, app: app, command: command, preset: preset, requiresHost: requiresHost)
    }

    public func encode(to encoder: Encoder) throws {
        if !hasObjectMetadata {
            var single = encoder.singleValueContainer()
            try single.encode(action)
        } else {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(action, forKey: .action)
            try container.encodeIfPresent(app, forKey: .app)
            try container.encodeIfPresent(command, forKey: .command)
            try container.encodeIfPresent(preset, forKey: .preset)
            try container.encodeIfPresent(requiresHost, forKey: .requiresHost)
        }
    }
}

public struct WheelParams: Sendable, Equatable, Hashable, Codable {
    public var reverse: Bool?
    public var speed: Int?
    public var fastScroll: Bool?

    public init(reverse: Bool? = nil, speed: Int? = nil, fastScroll: Bool? = nil) {
        self.reverse = reverse
        self.speed = speed
        self.fastScroll = fastScroll
    }

    enum CodingKeys: String, CodingKey {
        case reverse
        case speed
        case fastScroll = "fast_scroll"
    }

    func merged(over base: WheelParams?) -> WheelParams {
        WheelParams(
            reverse: reverse ?? base?.reverse,
            speed: speed ?? base?.speed,
            fastScroll: fastScroll ?? base?.fastScroll
        )
    }
}

public struct TouchParams: Sendable, Equatable, Hashable, Codable {
    public var zoom: Bool?
    public var edgeTouch: Bool?

    public init(zoom: Bool? = nil, edgeTouch: Bool? = nil) {
        self.zoom = zoom
        self.edgeTouch = edgeTouch
    }

    enum CodingKeys: String, CodingKey {
        case zoom
        case edgeTouch = "edge_touch"
    }

    func merged(over base: TouchParams?) -> TouchParams {
        TouchParams(
            zoom: zoom ?? base?.zoom,
            edgeTouch: edgeTouch ?? base?.edgeTouch
        )
    }
}

public struct AirParams: Sendable, Equatable, Hashable, Codable {
    public var sensitivity: Int?
    public var inertia: Bool?

    public init(sensitivity: Int? = nil, inertia: Bool? = nil) {
        self.sensitivity = sensitivity
        self.inertia = inertia
    }

    func merged(over base: AirParams?) -> AirParams {
        AirParams(
            sensitivity: sensitivity ?? base?.sensitivity,
            inertia: inertia ?? base?.inertia
        )
    }
}

public struct TimingParams: Sendable, Equatable, Hashable, Codable {
    public var doubleClickMs: Int?
    public var longPressMs: Int?
    public var repeatMs: Int?
    public var tapMaxDuration: Int?
    public var swipeStartOffset: Int?
    public var moveThrottleMs: Int?

    public init(
        doubleClickMs: Int? = nil,
        longPressMs: Int? = nil,
        repeatMs: Int? = nil,
        tapMaxDuration: Int? = nil,
        swipeStartOffset: Int? = nil,
        moveThrottleMs: Int? = nil
    ) {
        self.doubleClickMs = doubleClickMs
        self.longPressMs = longPressMs
        self.repeatMs = repeatMs
        self.tapMaxDuration = tapMaxDuration
        self.swipeStartOffset = swipeStartOffset
        self.moveThrottleMs = moveThrottleMs
    }

    enum CodingKeys: String, CodingKey {
        case doubleClickMs = "double_click_ms"
        case longPressMs = "long_press_ms"
        case repeatMs = "repeat_ms"
        case tapMaxDuration = "tap_max_duration"
        case swipeStartOffset = "swipe_start_offset"
        case moveThrottleMs = "move_throttle_ms"
    }

    func merged(over base: TimingParams?) -> TimingParams {
        TimingParams(
            doubleClickMs: doubleClickMs ?? base?.doubleClickMs,
            longPressMs: longPressMs ?? base?.longPressMs,
            repeatMs: repeatMs ?? base?.repeatMs,
            tapMaxDuration: tapMaxDuration ?? base?.tapMaxDuration,
            swipeStartOffset: swipeStartOffset ?? base?.swipeStartOffset,
            moveThrottleMs: moveThrottleMs ?? base?.moveThrottleMs
        )
    }
}

public struct ProfileParams: Sendable, Equatable, Hashable, Codable {
    public var dpi: Int?
    public var wheel: WheelParams?
    public var touch: TouchParams?
    public var air: AirParams?
    public var timing: TimingParams?

    public init(
        dpi: Int? = nil,
        wheel: WheelParams? = nil,
        touch: TouchParams? = nil,
        air: AirParams? = nil,
        timing: TimingParams? = nil
    ) {
        self.dpi = dpi
        self.wheel = wheel
        self.touch = touch
        self.air = air
        self.timing = timing
    }

    func merged(over base: ProfileParams?) -> ProfileParams {
        ProfileParams(
            dpi: dpi ?? base?.dpi,
            wheel: wheel?.merged(over: base?.wheel) ?? base?.wheel,
            touch: touch?.merged(over: base?.touch) ?? base?.touch,
            air: air?.merged(over: base?.air) ?? base?.air,
            timing: timing?.merged(over: base?.timing) ?? base?.timing
        )
    }
}

public struct ThreeStateSlotConfig: Sendable, Equatable, Hashable, Codable {
    public var click: ActionValue?
    public var double: ActionValue?
    public var long: ActionValue?

    public init(click: ActionValue? = nil, double: ActionValue? = nil, long: ActionValue? = nil) {
        self.click = click
        self.double = double
        self.long = long
    }

    func merged(over base: ThreeStateSlotConfig?) -> ThreeStateSlotConfig {
        ThreeStateSlotConfig(
            click: click ?? base?.click,
            double: double ?? base?.double,
            long: long ?? base?.long
        )
    }
}

public struct KeySlotsConfig: Sendable, Equatable, Hashable, Codable {
    public var z1: ThreeStateSlotConfig?
    public var z2: ThreeStateSlotConfig?
    public var z3: ThreeStateSlotConfig?
    public var sideLeft: ThreeStateSlotConfig?
    public var sideTopRight: ThreeStateSlotConfig?

    public init(
        z1: ThreeStateSlotConfig? = nil,
        z2: ThreeStateSlotConfig? = nil,
        z3: ThreeStateSlotConfig? = nil,
        sideLeft: ThreeStateSlotConfig? = nil,
        sideTopRight: ThreeStateSlotConfig? = nil
    ) {
        self.z1 = z1
        self.z2 = z2
        self.z3 = z3
        self.sideLeft = sideLeft
        self.sideTopRight = sideTopRight
    }

    enum CodingKeys: String, CodingKey {
        case z1, z2, z3
        case sideLeft = "side_left"
        case sideTopRight = "side_top_right"
    }

    func merged(over base: KeySlotsConfig?) -> KeySlotsConfig {
        KeySlotsConfig(
            z1: z1?.merged(over: base?.z1) ?? base?.z1,
            z2: z2?.merged(over: base?.z2) ?? base?.z2,
            z3: z3?.merged(over: base?.z3) ?? base?.z3,
            sideLeft: sideLeft?.merged(over: base?.sideLeft) ?? base?.sideLeft,
            sideTopRight: sideTopRight?.merged(over: base?.sideTopRight) ?? base?.sideTopRight
        )
    }
}

public struct AirGesturesConfig: Sendable, Equatable, Hashable, Codable {
    public var topLeft: ActionValue?
    public var topRight: ActionValue?
    public var leftUp: ActionValue?
    public var leftDown: ActionValue?

    public init(
        topLeft: ActionValue? = nil,
        topRight: ActionValue? = nil,
        leftUp: ActionValue? = nil,
        leftDown: ActionValue? = nil
    ) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.leftUp = leftUp
        self.leftDown = leftDown
    }

    enum CodingKeys: String, CodingKey {
        case topLeft = "top_left"
        case topRight = "top_right"
        case leftUp = "left_up"
        case leftDown = "left_down"
    }

    func merged(over base: AirGesturesConfig?) -> AirGesturesConfig {
        AirGesturesConfig(
            topLeft: topLeft ?? base?.topLeft,
            topRight: topRight ?? base?.topRight,
            leftUp: leftUp ?? base?.leftUp,
            leftDown: leftDown ?? base?.leftDown
        )
    }
}

public struct GroundGesturesConfig: Sendable, Equatable, Hashable, Codable {
    public var swipeLeft: ActionValue?
    public var swipeRight: ActionValue?
    public var twoUp: ActionValue?
    public var twoDown: ActionValue?
    public var twoLeft: ActionValue?
    public var twoRight: ActionValue?

    public init(
        swipeLeft: ActionValue? = nil,
        swipeRight: ActionValue? = nil,
        twoUp: ActionValue? = nil,
        twoDown: ActionValue? = nil,
        twoLeft: ActionValue? = nil,
        twoRight: ActionValue? = nil
    ) {
        self.swipeLeft = swipeLeft
        self.swipeRight = swipeRight
        self.twoUp = twoUp
        self.twoDown = twoDown
        self.twoLeft = twoLeft
        self.twoRight = twoRight
    }

    enum CodingKeys: String, CodingKey {
        case swipeLeft = "swipe_left"
        case swipeRight = "swipe_right"
        case twoUp = "two_up"
        case twoDown = "two_down"
        case twoLeft = "two_left"
        case twoRight = "two_right"
    }

    func merged(over base: GroundGesturesConfig?) -> GroundGesturesConfig {
        GroundGesturesConfig(
            swipeLeft: swipeLeft ?? base?.swipeLeft,
            swipeRight: swipeRight ?? base?.swipeRight,
            twoUp: twoUp ?? base?.twoUp,
            twoDown: twoDown ?? base?.twoDown,
            twoLeft: twoLeft ?? base?.twoLeft,
            twoRight: twoRight ?? base?.twoRight
        )
    }
}

public struct Profile: Sendable, Equatable, Hashable, Codable {
    public var schemaVersion: Int
    public var name: String
    public var description: String?
    public var extends: String?
    public var platform: ProfilePlatform?
    public var compilePolicy: CompilePolicy?
    public var params: ProfileParams?
    public var keys: KeySlotsConfig?
    public var airGestures: AirGesturesConfig?
    public var groundGestures: GroundGesturesConfig?

    public init(
        schemaVersion: Int = 1,
        name: String,
        description: String? = nil,
        extends: String? = nil,
        platform: ProfilePlatform? = .macos,
        compilePolicy: CompilePolicy? = nil,
        params: ProfileParams? = nil,
        keys: KeySlotsConfig? = nil,
        airGestures: AirGesturesConfig? = nil,
        groundGestures: GroundGesturesConfig? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.name = name
        self.description = description
        self.extends = extends
        self.platform = platform
        self.compilePolicy = compilePolicy
        self.params = params
        self.keys = keys
        self.airGestures = airGestures
        self.groundGestures = groundGestures
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case name
        case description
        case extends
        case platform
        case compilePolicy = "compile_policy"
        case params
        case keys
        case airGestures = "air_gestures"
        case groundGestures = "ground_gestures"
    }

    public var effectivePlatform: ProfilePlatform {
        platform ?? .macos
    }

    public var effectiveCompilePolicy: CompilePolicy {
        compilePolicy ?? CompilePolicy()
    }

    // MARK: YAML Load / Dump

    public static func load(fromYAML yaml: String) throws -> Profile {
        do {
            let profile = try YAMLDecoder().decode(Profile.self, from: yaml)
            try profile.validateMetadata()
            return profile
        } catch let error as CLIError {
            throw error
        } catch {
            throw CLIError.validation(
                subtype: "invalid_schema",
                message: "Failed to decode Profile YAML: \(error.localizedDescription)"
            )
        }
    }

    public static func load(fromFile url: URL) throws -> Profile {
        let yaml: String
        do {
            yaml = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw CLIError.validation(
                subtype: "profile_not_found",
                message: "Unable to read profile file '\(url.path)': \(error.localizedDescription)"
            )
        }
        return try load(fromYAML: yaml)
    }

    public func toYAML() throws -> String {
        do {
            return try YAMLEncoder().encode(self)
        } catch {
            throw CLIError.internalError(message: "Failed to encode Profile YAML: \(error.localizedDescription)")
        }
    }

    public func validateMetadata() throws {
        guard schemaVersion == 1 else {
            throw CLIError.validation(
                subtype: "invalid_schema",
                message: "Unsupported schema_version '\(schemaVersion)'. Only schema_version: 1 is supported."
            )
        }
        guard Self.isValidName(name) else {
            throw CLIError.validation(
                subtype: "invalid_schema",
                message: "Invalid profile name '\(name)'. Must match ^[a-z0-9][a-z0-9_-]*$."
            )
        }
    }

    private static func isValidName(_ name: String) -> Bool {
        guard let first = name.first, first.isASCII && (first.isLowercase || first.isNumber) else {
            return false
        }
        return name.allSatisfy { ch in
            ch.isASCII && (ch.isLowercase || ch.isNumber || ch == "_" || ch == "-")
        }
    }

    // MARK: Inheritance (`extends`) Resolution

    public func resolveExtends(in directory: URL) throws -> Profile {
        try resolveExtends { parentName in
            let url = directory.appendingPathComponent("\(parentName).yaml")
            return try Profile.load(fromFile: url)
        }
    }

    public func resolveExtends(loader: (String) throws -> Profile) throws -> Profile {
        try resolveExtends(visited: [], loader: loader)
    }

    private func resolveExtends(visited: Set<String>, loader: (String) throws -> Profile) throws -> Profile {
        try validateMetadata()
        guard let parentName = extends else {
            return self
        }
        var nextVisited = visited
        guard nextVisited.insert(name).inserted else {
            throw CLIError.validation(
                subtype: "extends_cycle",
                message: "Cyclic profile inheritance detected at '\(name)'."
            )
        }
        guard !nextVisited.contains(parentName) else {
            throw CLIError.validation(
                subtype: "extends_cycle",
                message: "Cyclic profile inheritance: '\(name)' extends '\(parentName)'."
            )
        }
        let parent = try loader(parentName).resolveExtends(visited: nextVisited, loader: loader)
        return Profile(
            schemaVersion: schemaVersion,
            name: name,
            description: description ?? parent.description,
            extends: nil,
            platform: platform ?? parent.platform,
            compilePolicy: compilePolicy?.merged(over: parent.compilePolicy) ?? parent.compilePolicy,
            params: params?.merged(over: parent.params) ?? parent.params,
            keys: keys?.merged(over: parent.keys) ?? parent.keys,
            airGestures: airGestures?.merged(over: parent.airGestures) ?? parent.airGestures,
            groundGestures: groundGestures?.merged(over: parent.groundGestures) ?? parent.groundGestures
        )
    }

    // MARK: Compilation to Hardware State

    public func compile(
        partial: Bool = false,
        deviceCaps: DeviceCapabilities? = nil,
        dpiMax: Int? = nil
    ) throws -> CompiledProfile {
        try validateMetadata()
        try validateParams(dpiMax: dpiMax)

        let plat = effectivePlatform
        let policy = effectiveCompilePolicy
        let preferCustom = policy.effectivePreferCustomHID(for: plat)
        let allowLong = policy.effectiveAllowLongPress

        var compiledSlots: [UInt8: SlotConfig] = [:]
        var partialKeyStates: [UInt8: PartialKeyStates] = [:]
        var hostActions: [HostActionRequirement] = []
        var requiresAppleFn = false

        let keyEntries: [(UInt8, ThreeStateSlotConfig?)] = [
            (1, keys?.z1),
            (2, keys?.z2),
            (3, keys?.z3),
            (4, keys?.sideLeft),
            (5, keys?.sideTopRight),
        ]

        for (sid, cfg) in keyEntries {
            let def = SlotRegistry.byID(sid)!
            if partial {
                guard let cfg else { continue }
                let clickAct = try cfg.click.map { try compileSingle(value: $0, slot: def, state: .click, platform: plat, preferCustom: preferCustom, hostActions: &hostActions, requiresAppleFn: &requiresAppleFn) }
                let doubleAct = try cfg.double.map { try compileSingle(value: $0, slot: def, state: .double, platform: plat, preferCustom: preferCustom, hostActions: &hostActions, requiresAppleFn: &requiresAppleFn) }
                let longAct = try cfg.long.map { try compileSingle(value: $0, slot: def, state: .long, platform: plat, preferCustom: preferCustom, hostActions: &hostActions, requiresAppleFn: &requiresAppleFn) }

                if let longAct, longAct.type != .none && !allowLong {
                    throw CLIError.validation(
                        subtype: "long_press_disabled",
                        message: "Slot \(sid) (\(def.path).long) is configured while compile_policy.allow_long_press is false."
                    )
                }
                partialKeyStates[sid] = PartialKeyStates(click: clickAct, double: doubleAct, long: longAct)
                let previewSlot = SlotConfig(
                    slotID: sid,
                    click: clickAct ?? .none,
                    double: doubleAct ?? .none,
                    long: longAct ?? .none
                )
                try previewSlot.validate(deviceCaps: deviceCaps, allowLongPress: allowLong)
                compiledSlots[sid] = previewSlot
            } else {
                let clickAct = try cfg?.click.map { try compileSingle(value: $0, slot: def, state: .click, platform: plat, preferCustom: preferCustom, hostActions: &hostActions, requiresAppleFn: &requiresAppleFn) } ?? .none
                let doubleAct = try cfg?.double.map { try compileSingle(value: $0, slot: def, state: .double, platform: plat, preferCustom: preferCustom, hostActions: &hostActions, requiresAppleFn: &requiresAppleFn) } ?? .none
                let longAct = try cfg?.long.map { try compileSingle(value: $0, slot: def, state: .long, platform: plat, preferCustom: preferCustom, hostActions: &hostActions, requiresAppleFn: &requiresAppleFn) } ?? .none

                let slot = SlotConfig(slotID: sid, click: clickAct, double: doubleAct, long: longAct)
                try slot.validate(deviceCaps: deviceCaps, allowLongPress: allowLong)
                compiledSlots[sid] = slot
            }
        }

        let singleStateEntries: [(UInt8, ActionValue?)] = [
            (6, airGestures?.topLeft),
            (7, airGestures?.topRight),
            (8, airGestures?.leftUp),
            (9, airGestures?.leftDown),
            (10, groundGestures?.swipeLeft),
            (11, groundGestures?.swipeRight),
            (12, groundGestures?.twoUp),
            (13, groundGestures?.twoDown),
            (14, groundGestures?.twoLeft),
            (15, groundGestures?.twoRight),
        ]

        for (sid, value) in singleStateEntries {
            let def = SlotRegistry.byID(sid)!
            if partial && value == nil {
                continue
            }
            let clickAct = try value.map {
                try compileSingle(value: $0, slot: def, state: .click, platform: plat, preferCustom: preferCustom, hostActions: &hostActions, requiresAppleFn: &requiresAppleFn)
            } ?? .none
            let slot = SlotConfig(slotID: sid, click: clickAct)
            try slot.validate(deviceCaps: deviceCaps, allowLongPress: allowLong)
            compiledSlots[sid] = slot
        }

        return CompiledProfile(
            profileName: name,
            platform: plat,
            partial: partial,
            params: params,
            slots: compiledSlots,
            partialKeyStates: partialKeyStates,
            hostActions: hostActions,
            requiresAppleFn: requiresAppleFn
        )
    }

    private func compileSingle(
        value: ActionValue,
        slot: SlotDefinition,
        state: SlotTriggerState,
        platform: ProfilePlatform,
        preferCustom: Bool,
        hostActions: inout [HostActionRequirement],
        requiresAppleFn: inout Bool
    ) throws -> SlotStateAction {
        let spec = try value.parseSpec()
        let compiled = try spec.compile(platform: platform, preferCustomHID: preferCustom)
        if compiled.appleFn {
            requiresAppleFn = true
        }
        if case .host(let hostSpec) = spec {
            hostActions.append(HostActionRequirement(
                slotID: slot.slotID,
                path: "\(slot.path).\(state.rawValue)",
                state: state,
                action: spec.dslString,
                app: hostSpec.app
            ))
        }
        return compiled
    }

    private func validateParams(dpiMax: Int?) throws {
        guard let params else { return }
        if let dpi = params.dpi {
            let upper = dpiMax ?? 80
            guard dpi >= 0 && dpi <= upper else {
                throw CLIError.validation(
                    subtype: "param_out_of_range",
                    message: "params.dpi=\(dpi) is out of range (0..\(upper))."
                )
            }
        }
        if let speed = params.wheel?.speed {
            guard (1...10).contains(speed) else {
                throw CLIError.validation(
                    subtype: "param_out_of_range",
                    message: "params.wheel.speed=\(speed) is out of range (1..10)."
                )
            }
        }
        if let sens = params.air?.sensitivity {
            guard (1...100).contains(sens) else {
                throw CLIError.validation(
                    subtype: "param_out_of_range",
                    message: "params.air.sensitivity=\(sens) is out of range (1..100)."
                )
            }
        }
        if let timing = params.timing {
            let checks: [(String, Int?)] = [
                ("params.timing.double_click_ms", timing.doubleClickMs),
                ("params.timing.long_press_ms", timing.longPressMs),
                ("params.timing.repeat_ms", timing.repeatMs),
                ("params.timing.tap_max_duration", timing.tapMaxDuration),
                ("params.timing.swipe_start_offset", timing.swipeStartOffset),
                ("params.timing.move_throttle_ms", timing.moveThrottleMs),
            ]
            for (path, val) in checks {
                if let val, !(0...255).contains(val) {
                    throw CLIError.validation(
                        subtype: "param_out_of_range",
                        message: "\(path)=\(val) is out of range (0..255)."
                    )
                }
            }
        }
    }

    // MARK: Reverse Rendering from Device State (`cv dump` / `cv profile save`)

    public static func fromDeviceState(
        name: String,
        description: String? = nil,
        state: DeviceStateSnapshot,
        platform: ProfilePlatform = .macos
    ) -> Profile {
        func threeState(_ sid: UInt8) -> ThreeStateSlotConfig {
            let slot = state.slots[sid] ?? SlotConfig.emptySlot(sid)
            return ThreeStateSlotConfig(
                click: ActionValue(ActionSpec.decompile(slot.click, platform: platform)),
                double: ActionValue(ActionSpec.decompile(slot.double, platform: platform)),
                long: ActionValue(ActionSpec.decompile(slot.long, platform: platform))
            )
        }
        func oneState(_ sid: UInt8) -> ActionValue {
            let slot = state.slots[sid] ?? SlotConfig.emptySlot(sid)
            return ActionValue(ActionSpec.decompile(slot.click, platform: platform))
        }

        let p = state.params
        let wheel = (p.wheelReverse != nil || p.wheelSpeed != nil || p.fastScroll != nil)
            ? WheelParams(reverse: p.wheelReverse, speed: p.wheelSpeed, fastScroll: p.fastScroll)
            : nil
        let touch = (p.zoom != nil || p.edgeTouch != nil)
            ? TouchParams(zoom: p.zoom, edgeTouch: p.edgeTouch)
            : nil
        let air = (p.airSensitivity != nil || p.airInertia != nil)
            ? AirParams(sensitivity: p.airSensitivity, inertia: p.airInertia)
            : nil
        let timing = (p.doubleClickMs != nil || p.longPressMs != nil || p.repeatMs != nil || p.tapMaxDuration != nil || p.swipeStartOffset != nil || p.moveThrottleMs != nil)
            ? TimingParams(
                doubleClickMs: p.doubleClickMs,
                longPressMs: p.longPressMs,
                repeatMs: p.repeatMs,
                tapMaxDuration: p.tapMaxDuration,
                swipeStartOffset: p.swipeStartOffset,
                moveThrottleMs: p.moveThrottleMs
            )
            : nil
        let profileParams = (p.dpi != nil || wheel != nil || touch != nil || air != nil || timing != nil)
            ? ProfileParams(dpi: p.dpi, wheel: wheel, touch: touch, air: air, timing: timing)
            : nil

        let hasLong = (1...5).contains { sid in
            (state.slots[UInt8(sid)]?.long.type ?? .none) != .none
        }

        return Profile(
            schemaVersion: 1,
            name: name,
            description: description,
            extends: nil,
            platform: platform,
            compilePolicy: CompilePolicy(
                preferCustomHID: platform == .macos,
                allowLongPress: hasLong
            ),
            params: profileParams,
            keys: KeySlotsConfig(
                z1: threeState(1),
                z2: threeState(2),
                z3: threeState(3),
                sideLeft: threeState(4),
                sideTopRight: threeState(5)
            ),
            airGestures: AirGesturesConfig(
                topLeft: oneState(6),
                topRight: oneState(7),
                leftUp: oneState(8),
                leftDown: oneState(9)
            ),
            groundGestures: GroundGesturesConfig(
                swipeLeft: oneState(10),
                swipeRight: oneState(11),
                twoUp: oneState(12),
                twoDown: oneState(13),
                twoLeft: oneState(14),
                twoRight: oneState(15)
            )
        )
    }
}

// MARK: - Compiled Profile & Diff Engine

public struct PartialKeyStates: Sendable, Equatable, Hashable {
    public let click: SlotStateAction?
    public let double: SlotStateAction?
    public let long: SlotStateAction?
}

public struct HostActionRequirement: Sendable, Equatable, Hashable, Codable {
    public let slotID: UInt8
    public let path: String
    public let state: SlotTriggerState
    public let action: String
    public let app: String?

    enum CodingKeys: String, CodingKey {
        case slotID = "slot_id"
        case path
        case state
        case action
        case app
    }
}

public struct CompiledProfile: Sendable, Equatable {
    public let profileName: String
    public let platform: ProfilePlatform
    public let partial: Bool
    public let params: ProfileParams?
    public let slots: [UInt8: SlotConfig]
    public let partialKeyStates: [UInt8: PartialKeyStates]
    public let hostActions: [HostActionRequirement]
    public let requiresAppleFn: Bool
}

public struct DeviceParamsSnapshot: Sendable, Equatable, Hashable, Codable {
    public var dpi: Int?
    public var wheelReverse: Bool?
    public var wheelSpeed: Int?
    public var fastScroll: Bool?
    public var zoom: Bool?
    public var edgeTouch: Bool?
    public var airSensitivity: Int?
    public var airInertia: Bool?
    public var doubleClickMs: Int?
    public var longPressMs: Int?
    public var repeatMs: Int?
    public var tapMaxDuration: Int?
    public var swipeStartOffset: Int?
    public var moveThrottleMs: Int?

    public init(
        dpi: Int? = nil,
        wheelReverse: Bool? = nil,
        wheelSpeed: Int? = nil,
        fastScroll: Bool? = nil,
        zoom: Bool? = nil,
        edgeTouch: Bool? = nil,
        airSensitivity: Int? = nil,
        airInertia: Bool? = nil,
        doubleClickMs: Int? = nil,
        longPressMs: Int? = nil,
        repeatMs: Int? = nil,
        tapMaxDuration: Int? = nil,
        swipeStartOffset: Int? = nil,
        moveThrottleMs: Int? = nil
    ) {
        self.dpi = dpi
        self.wheelReverse = wheelReverse
        self.wheelSpeed = wheelSpeed
        self.fastScroll = fastScroll
        self.zoom = zoom
        self.edgeTouch = edgeTouch
        self.airSensitivity = airSensitivity
        self.airInertia = airInertia
        self.doubleClickMs = doubleClickMs
        self.longPressMs = longPressMs
        self.repeatMs = repeatMs
        self.tapMaxDuration = tapMaxDuration
        self.swipeStartOffset = swipeStartOffset
        self.moveThrottleMs = moveThrottleMs
    }
}

public struct DeviceStateSnapshot: Sendable, Equatable {
    public var params: DeviceParamsSnapshot
    public var slots: [UInt8: SlotConfig]

    public init(params: DeviceParamsSnapshot = DeviceParamsSnapshot(), slots: [UInt8: SlotConfig] = [:]) {
        self.params = params
        self.slots = slots
    }
}

public enum ParamWriteCommand: Sendable, Equatable, Hashable, Codable {
    case dpi(UInt8)
    case wheelReverse(Bool)
    case fastScroll(Bool)
    case zoom(Bool)
    case edgeTouch(Bool)
    case airInertia(Bool)
    case field(fid: UInt8, value: UInt8)

    public func encodeFrame() -> [UInt8] {
        switch self {
        case .dpi(let index):
            return FrameBuilder.setDPI(index)
        case .wheelReverse(let on):
            return FrameBuilder.setWheelReverse(on)
        case .fastScroll(let on):
            return FrameBuilder.setGroundInertia(on)
        case .zoom(let on):
            return FrameBuilder.setTwoFingerZoom(on)
        case .edgeTouch(let on):
            return FrameBuilder.setEdgeTouch(on)
        case .airInertia(let on):
            return FrameBuilder.setAirInertia(on)
        case .field(let fid, let value):
            return FrameBuilder.writeField(fid, value: value)
        }
    }

    public var isFlashFieldWrite: Bool {
        if case .field = self { return true }
        return false
    }
}

public struct ParamChange: Sendable, Equatable, Hashable, Codable {
    public let path: String
    public let from: JSONValue
    public let to: JSONValue
    public let command: ParamWriteCommand
}

public struct SlotChange: Sendable, Equatable, Hashable, Codable {
    public let slotID: UInt8
    public let path: String
    public let from: SlotConfig
    public let to: SlotConfig
    public let fromHex: String
    public let toHex: String

    enum CodingKeys: String, CodingKey {
        case slotID = "slot_id"
        case path
        case from
        case to
        case fromHex = "from_hex"
        case toHex = "to_hex"
    }
}

public enum SlotWriteMode: String, Sendable, Equatable, Hashable, Codable {
    case singleSlot = "single_slot"
    case transaction = "transaction"
}

public struct ProfileDiff: Sendable, Equatable {
    public let paramChanges: [ParamChange]
    public let slotChanges: [SlotChange]
    public let hostRequired: [HostActionRequirement]
    public let requiresAppleFn: Bool
    public let targetSlots: [UInt8: SlotConfig]

    public var hasChanges: Bool {
        !paramChanges.isEmpty || !slotChanges.isEmpty
    }

    /// Per `cli-spec.md` §2.2 & §8 Step 5: < 6 changed slots uses `0xE6`, >= 6 uses atomic transaction.
    public var recommendedWriteMode: SlotWriteMode {
        slotChanges.count >= 6 ? .transaction : .singleSlot
    }
}

public enum ProfileDiffEngine {
    public static func diff(
        current: DeviceStateSnapshot,
        target: Profile,
        partial: Bool = false,
        deviceCaps: DeviceCapabilities? = nil,
        dpiMax: Int? = nil
    ) throws -> ProfileDiff {
        let compiled = try target.compile(partial: partial, deviceCaps: deviceCaps, dpiMax: dpiMax)
        var paramChanges: [ParamChange] = []

        if let p = compiled.params {
            if let dpi = p.dpi, current.params.dpi != dpi {
                paramChanges.append(ParamChange(
                    path: "params.dpi",
                    from: current.params.dpi.map(JSONValue.int) ?? .null,
                    to: .int(dpi),
                    command: .dpi(UInt8(dpi))
                ))
            }
            if let rev = p.wheel?.reverse, current.params.wheelReverse != rev {
                paramChanges.append(ParamChange(
                    path: "params.wheel.reverse",
                    from: current.params.wheelReverse.map(JSONValue.bool) ?? .null,
                    to: .bool(rev),
                    command: .wheelReverse(rev)
                ))
            }
            if let spd = p.wheel?.speed, current.params.wheelSpeed != spd {
                paramChanges.append(ParamChange(
                    path: "params.wheel.speed",
                    from: current.params.wheelSpeed.map(JSONValue.int) ?? .null,
                    to: .int(spd),
                    command: .field(fid: FieldID.wheelSpeed.rawValue, value: UInt8(spd))
                ))
            }
            if let fast = p.wheel?.fastScroll, current.params.fastScroll != fast {
                paramChanges.append(ParamChange(
                    path: "params.wheel.fast_scroll",
                    from: current.params.fastScroll.map(JSONValue.bool) ?? .null,
                    to: .bool(fast),
                    command: .fastScroll(fast)
                ))
            }
            if let zoom = p.touch?.zoom, current.params.zoom != zoom {
                paramChanges.append(ParamChange(
                    path: "params.touch.zoom",
                    from: current.params.zoom.map(JSONValue.bool) ?? .null,
                    to: .bool(zoom),
                    command: .zoom(zoom)
                ))
            }
            if let edge = p.touch?.edgeTouch, current.params.edgeTouch != edge {
                paramChanges.append(ParamChange(
                    path: "params.touch.edge_touch",
                    from: current.params.edgeTouch.map(JSONValue.bool) ?? .null,
                    to: .bool(edge),
                    command: .edgeTouch(edge)
                ))
            }
            if let sens = p.air?.sensitivity, current.params.airSensitivity != sens {
                paramChanges.append(ParamChange(
                    path: "params.air.sensitivity",
                    from: current.params.airSensitivity.map(JSONValue.int) ?? .null,
                    to: .int(sens),
                    command: .field(fid: FieldID.airSensitivity.rawValue, value: UInt8(sens))
                ))
            }
            if let inertia = p.air?.inertia, current.params.airInertia != inertia {
                paramChanges.append(ParamChange(
                    path: "params.air.inertia",
                    from: current.params.airInertia.map(JSONValue.bool) ?? .null,
                    to: .bool(inertia),
                    command: .airInertia(inertia)
                ))
            }

            let timingDiffs: [(String, Int?, Int?, FieldID)] = [
                ("params.timing.double_click_ms", current.params.doubleClickMs, p.timing?.doubleClickMs, .doubleClickMaxGap),
                ("params.timing.long_press_ms", current.params.longPressMs, p.timing?.longPressMs, .longPressThreshold),
                ("params.timing.repeat_ms", current.params.repeatMs, p.timing?.repeatMs, .longPressRepeatMs),
                ("params.timing.tap_max_duration", current.params.tapMaxDuration, p.timing?.tapMaxDuration, .tapMaxDuration),
                ("params.timing.swipe_start_offset", current.params.swipeStartOffset, p.timing?.swipeStartOffset, .swipeStartOffset),
                ("params.timing.move_throttle_ms", current.params.moveThrottleMs, p.timing?.moveThrottleMs, .moveThrottleMs),
            ]
            for (path, curVal, newVal, fid) in timingDiffs {
                if let newVal, curVal != newVal {
                    paramChanges.append(ParamChange(
                        path: path,
                        from: curVal.map(JSONValue.int) ?? .null,
                        to: .int(newVal),
                        command: .field(fid: fid.rawValue, value: UInt8(newVal))
                    ))
                }
            }
        }

        var slotChanges: [SlotChange] = []
        var mergedTargetSlots: [UInt8: SlotConfig] = current.slots

        for def in SlotRegistry.activeSlots {
            let sid = def.slotID
            let curSlot = current.slots[sid] ?? SlotConfig.emptySlot(sid)
            let desiredSlot: SlotConfig

            if partial {
                if let partialStates = compiled.partialKeyStates[sid] {
                    let merged = SlotConfig(
                        slotID: sid,
                        click: partialStates.click ?? curSlot.click,
                        double: partialStates.double ?? curSlot.double,
                        long: partialStates.long ?? curSlot.long
                    )
                    try merged.validate(
                        deviceCaps: deviceCaps,
                        allowLongPress: target.effectiveCompilePolicy.effectiveAllowLongPress || (partialStates.long == nil && curSlot.long.type != .none)
                    )
                    desiredSlot = merged
                } else if let direct = compiled.slots[sid] {
                    desiredSlot = direct
                } else {
                    continue
                }
            } else {
                desiredSlot = compiled.slots[sid] ?? SlotConfig.emptySlot(sid)
            }

            mergedTargetSlots[sid] = desiredSlot
            let curBytes = curSlot.encode()
            let newBytes = desiredSlot.encode()
            if curBytes != newBytes {
                slotChanges.append(SlotChange(
                    slotID: sid,
                    path: def.path,
                    from: curSlot,
                    to: desiredSlot,
                    fromHex: HexCodec.encode(curBytes),
                    toHex: HexCodec.encode(newBytes)
                ))
            }
        }

        return ProfileDiff(
            paramChanges: paramChanges,
            slotChanges: slotChanges,
            hostRequired: compiled.hostActions,
            requiresAppleFn: compiled.requiresAppleFn,
            targetSlots: mergedTargetSlots
        )
    }
}
