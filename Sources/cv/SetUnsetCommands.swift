import ArgumentParser
import CheerVibeBLE
import CheerVibeCore
import Foundation

// MARK: - `cv set <path> <value>`

struct SetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Atomically update a single hardware parameter or slot trigger state with readback verification. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Target path (e.g. params.dpi, keys.z1.double, air.top_left).")
    var path: String

    @Argument(help: "New value (e.g. 40, true, hid:space_next, hotkey:ctrl+left, voice:ptt(fn)).")
    var value: String

    @Flag(name: .long, help: "Preview diff without writing to hardware.")
    var dryRun: Bool = false

    @Flag(name: .long, help: "Allow writing ACT_HOST actions that require Phase 2 cvd daemon.")
    var allowHostActions: Bool = false

    @Flag(name: .long, help: "Skip mandatory read-after-write verification.")
    var noVerify: Bool = false

    @Flag(name: .long, help: "Prefer firmware semantic codes instead of macOS 0x24 custom HID compilation.")
    var forceSemantic: Bool = false

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        let normalized = path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Validate input before opening BLE connection.
        let targetProfile = try buildSingleChangeProfile(path: normalized, value: value, forceSemantic: forceSemantic)

        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        do {
            if !dryRun {
                try await session.checkOfficialAppWritePreflight()
            }
            let dumpRes = try await session.dump()
            let diff = try ProfileDiffEngine.diff(
                current: dumpRes.snapshot,
                target: targetProfile,
                partial: true,
                deviceCaps: dumpRes.handshake.devInfo.capabilities,
                dpiMax: dumpRes.dpiMax
            )
            let result = try await session.applyDiff(
                diff,
                currentSnapshot: dumpRes.snapshot,
                options: ApplyOptions(
                    dryRun: dryRun,
                    forcedMode: .singleSlot,
                    allowHostActions: allowHostActions,
                    backup: true,
                    backupDirectory: store.backupsURL,
                    verify: !noVerify
                )
            )
            await session.close()

            try OutputWriter.emitSuccess(
                command: "set",
                format: global.effectiveFormat,
                device: dumpRes.handshake.deviceSummary,
                data: result,
                startedAt: started,
                transport: transportLabel,
                prettyRenderer: {
                    if result.dryRun {
                        return "Dry-run: would update \(path) -> \(value) (params=\(result.changedParams), slots=\(result.changedSlots))"
                    }
                    return "Updated \(path) -> \(value) (verified=\(result.verified))"
                }
            )
        } catch {
            await session.close()
            throw error
        }
    }
}

// MARK: - `cv unset <slot-path>`

struct UnsetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "unset",
        abstract: "Set a slot or trigger state (e.g. air.top_left or keys.z1.long) to 'none'. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Slot path or trigger state (e.g. air.top_left, keys.z1.double, keys.z1).")
    var slotPath: String

    @Flag(name: .long, help: "Preview diff without writing to hardware.")
    var dryRun: Bool = false

    @Flag(name: .long, help: "Skip mandatory read-after-write verification.")
    var noVerify: Bool = false

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        let trimmed = slotPath.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetProfile = try buildUnsetProfile(slotPath: trimmed)

        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        do {
            if !dryRun {
                try await session.checkOfficialAppWritePreflight()
            }
            let dumpRes = try await session.dump()
            let diff = try ProfileDiffEngine.diff(
                current: dumpRes.snapshot,
                target: targetProfile,
                partial: true,
                deviceCaps: dumpRes.handshake.devInfo.capabilities,
                dpiMax: dumpRes.dpiMax
            )
            let result = try await session.applyDiff(
                diff,
                currentSnapshot: dumpRes.snapshot,
                options: ApplyOptions(
                    dryRun: dryRun,
                    forcedMode: .singleSlot,
                    allowHostActions: true,
                    backup: true,
                    backupDirectory: store.backupsURL,
                    verify: !noVerify
                )
            )
            await session.close()

            try OutputWriter.emitSuccess(
                command: "unset",
                format: global.effectiveFormat,
                device: dumpRes.handshake.deviceSummary,
                data: result,
                startedAt: started,
                transport: transportLabel,
                prettyRenderer: {
                    if result.dryRun {
                        return "Dry-run: would unset \(slotPath) (slots=\(result.changedSlots))"
                    }
                    return "Unset \(slotPath) -> none (verified=\(result.verified))"
                }
            )
        } catch {
            await session.close()
            throw error
        }
    }
}

// MARK: - Single-Path Partial Profile Builders

private func parseBoolArg(_ raw: String, path: String) throws -> Bool {
    switch raw.lowercased() {
    case "true", "1", "yes", "on": return true
    case "false", "0", "no", "off": return false
    default:
        throw CLIError.validation(
            subtype: "invalid_bool",
            message: "Parameter '\(path)' expects a boolean (true/false), got '\(raw)'."
        )
    }
}

private func parseIntArg(_ raw: String, path: String) throws -> Int {
    guard let v = Int(raw) else {
        throw CLIError.validation(
            subtype: "invalid_int",
            message: "Parameter '\(path)' expects an integer, got '\(raw)'."
        )
    }
    return v
}

private func buildSingleChangeProfile(path: String, value: String, forceSemantic: Bool) throws -> Profile {
    if path.hasPrefix("params.") {
        var params = ProfileParams()
        switch path {
        case "params.dpi":
            params.dpi = try parseIntArg(value, path: path)
        case "params.wheel.reverse":
            params.wheel = WheelParams(reverse: try parseBoolArg(value, path: path))
        case "params.wheel.speed":
            params.wheel = WheelParams(speed: try parseIntArg(value, path: path))
        case "params.wheel.fast_scroll":
            params.wheel = WheelParams(fastScroll: try parseBoolArg(value, path: path))
        case "params.touch.zoom":
            params.touch = TouchParams(zoom: try parseBoolArg(value, path: path))
        case "params.touch.edge_touch":
            params.touch = TouchParams(edgeTouch: try parseBoolArg(value, path: path))
        case "params.air.sensitivity":
            params.air = AirParams(sensitivity: try parseIntArg(value, path: path))
        case "params.air.inertia":
            params.air = AirParams(inertia: try parseBoolArg(value, path: path))
        case "params.timing.double_click_ms":
            params.timing = TimingParams(doubleClickMs: try parseIntArg(value, path: path))
        case "params.timing.long_press_ms":
            params.timing = TimingParams(longPressMs: try parseIntArg(value, path: path))
        case "params.timing.repeat_ms":
            params.timing = TimingParams(repeatMs: try parseIntArg(value, path: path))
        case "params.timing.tap_max_duration":
            params.timing = TimingParams(tapMaxDuration: try parseIntArg(value, path: path))
        case "params.timing.swipe_start_offset":
            params.timing = TimingParams(swipeStartOffset: try parseIntArg(value, path: path))
        case "params.timing.move_throttle_ms":
            params.timing = TimingParams(moveThrottleMs: try parseIntArg(value, path: path))
        default:
            throw CLIError.validation(subtype: "unknown_param", message: "Unknown parameter path '\(path)'.")
        }
        let profile = Profile(name: "inline-set", platform: .macos, params: params)
        // Eagerly validate range offline.
        _ = try profile.compile(partial: true)
        return profile
    }

    let (slotDef, triggerState) = try SlotRegistry.resolveTarget(path)
    _ = try ActionSpec.parse(value)
    let actionVal = ActionValue(action: value)
    let allowLong = triggerState == .long
    let profile = makeSlotPatchProfile(
        slotID: slotDef.slotID,
        state: triggerState,
        value: actionVal,
        preferCustomHID: !forceSemantic,
        allowLongPress: allowLong
    )
    _ = try profile.compile(partial: true)
    return profile
}

private func buildUnsetProfile(slotPath: String) throws -> Profile {
    // If user targets a whole 3-state slot (e.g. `keys.z1`), clear all 3 states;
    // if user targets a specific state (e.g. `keys.z1.double`), clear only that state.
    if let direct = SlotRegistry.resolve(slotPath) {
        if direct.stateCount == 3 {
            let cleared = ThreeStateSlotConfig(
                click: ActionValue(action: "none"),
                double: ActionValue(action: "none"),
                long: ActionValue(action: "none")
            )
            var keys = KeySlotsConfig()
            switch direct.slotID {
            case 1: keys.z1 = cleared
            case 2: keys.z2 = cleared
            case 3: keys.z3 = cleared
            case 4: keys.sideLeft = cleared
            case 5: keys.sideTopRight = cleared
            default: break
            }
            return Profile(name: "inline-unset", platform: .macos, keys: keys)
        }
        return makeSlotPatchProfile(slotID: direct.slotID, state: .click, value: ActionValue(action: "none"), preferCustomHID: true, allowLongPress: false)
    }

    let (slotDef, triggerState) = try SlotRegistry.resolveTarget(slotPath)
    return makeSlotPatchProfile(slotID: slotDef.slotID, state: triggerState, value: ActionValue(action: "none"), preferCustomHID: true, allowLongPress: true)
}

private func makeSlotPatchProfile(
    slotID: UInt8,
    state: SlotTriggerState,
    value: ActionValue,
    preferCustomHID: Bool,
    allowLongPress: Bool
) -> Profile {
    let policy = CompilePolicy(preferCustomHID: preferCustomHID, allowLongPress: allowLongPress)
    if slotID <= 5 {
        var three = ThreeStateSlotConfig()
        switch state {
        case .click: three.click = value
        case .double: three.double = value
        case .long: three.long = value
        }
        var keys = KeySlotsConfig()
        switch slotID {
        case 1: keys.z1 = three
        case 2: keys.z2 = three
        case 3: keys.z3 = three
        case 4: keys.sideLeft = three
        case 5: keys.sideTopRight = three
        default: break
        }
        return Profile(name: "inline-set", platform: .macos, compilePolicy: policy, keys: keys)
    }

    if slotID <= 9 {
        var air = AirGesturesConfig()
        switch slotID {
        case 6: air.topLeft = value
        case 7: air.topRight = value
        case 8: air.leftUp = value
        case 9: air.leftDown = value
        default: break
        }
        return Profile(name: "inline-set", platform: .macos, compilePolicy: policy, airGestures: air)
    }

    var ground = GroundGesturesConfig()
    switch slotID {
    case 10: ground.swipeLeft = value
    case 11: ground.swipeRight = value
    case 12: ground.twoUp = value
    case 13: ground.twoDown = value
    case 14: ground.twoLeft = value
    case 15: ground.twoRight = value
    default: break
    }
    return Profile(name: "inline-set", platform: .macos, compilePolicy: policy, groundGestures: ground)
}
