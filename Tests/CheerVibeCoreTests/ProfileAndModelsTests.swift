import Foundation
import Testing
@testable import CheerVibeCore

@Suite("SlotModels, macOS 0x24 Compilation, ProfileSchema, Diff & Envelope")
struct ProfileAndModelsTests {
    private static let repoRoot: URL = {
        // Tests/CheerVibeCoreTests/ProfileAndModelsTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }()

    // MARK: - macOS 0x24 Compilation & Decompilation

    @Test("macOS 0x24 bypasses firmware code=30(F13) and code=40(Ctrl+Cmd+N) bugs")
    func macOSCustomHIDBypasses() throws {
        // show_desktop -> F11 (0x00, 0x44), NOT firmware code=30 (F13 / 0x68)
        let showDesktop = try ActionSpec.parse("hid:show_desktop").compile(platform: .macos, preferCustomHID: true)
        #expect(showDesktop == SlotStateAction(type: .hid, code: 0x24, param1: 0x00, param2: 0x44, appleFn: false))
        #expect(ActionSpec.decompile(showDesktop, platform: .macos) == .hid("show_desktop"))

        // lock_screen -> Ctrl+Cmd+Q (0x09, 0x14), NOT firmware code=40 (Ctrl+Cmd+N)
        let lockScreen = try ActionSpec.parse("hid:lock_screen").compile(platform: .macos, preferCustomHID: true)
        #expect(lockScreen == SlotStateAction(type: .hid, code: 0x24, param1: 0x09, param2: 0x14, appleFn: false))
        #expect(ActionSpec.decompile(lockScreen, platform: .macos) == .hid("lock_screen"))

        // Air swipe space switch -> Ctrl+Left / Ctrl+Right
        let spacePrev = try ActionSpec.parse("hid:space_prev").compile(platform: .macos, preferCustomHID: true)
        let spaceNext = try ActionSpec.parse("hid:space_next").compile(platform: .macos, preferCustomHID: true)
        #expect(spacePrev == SlotStateAction(type: .hid, code: 0x24, param1: 0x01, param2: 0x50, appleFn: false))
        #expect(spaceNext == SlotStateAction(type: .hid, code: 0x24, param1: 0x01, param2: 0x4F, appleFn: false))
        #expect(ActionSpec.decompile(spacePrev, platform: .macos) == .hid("space_prev"))
        #expect(ActionSpec.decompile(spaceNext, platform: .macos) == .hid("space_next"))

        // Semantic fallback when preferCustomHID == false
        let semanticShowDesktop = try ActionSpec.parse("hid:show_desktop").compile(platform: .macos, preferCustomHID: false)
        #expect(semanticShowDesktop == SlotStateAction(type: .hid, code: 30, param1: 0, param2: 0, appleFn: false))
    }

    @Test("Apple Fn encoding via C2 for hotkey:fn, hid:quick_note, and voice:ptt(fn)")
    func appleFnCompilationAndValidation() throws {
        let capsWithFn = DeviceCapabilities(rawValue: 0x00070FBF)
        let capsNoFn = capsWithFn.subtracting(.appleFn)

        // hotkey:fn -> (ACT_HID, 0x24, 0, 0, appleFn: true)
        let fnAct = try ActionSpec.parse("hotkey:fn").compile()
        #expect(fnAct == SlotStateAction(type: .hid, code: 0x24, param1: 0x00, param2: 0x00, appleFn: true))
        #expect(ActionSpec.decompile(fnAct) == .hotkey(HotkeyCombo(modifiers: [], usage: 0, appleFn: true)))
        #expect(ActionSpec.decompile(fnAct).dslString == "hotkey:fn")

        // hid:quick_note -> Fn+Q (0x24, 0x00, 0x14, appleFn: true)
        let quickNote = try ActionSpec.parse("hid:quick_note").compile()
        #expect(quickNote == SlotStateAction(type: .hid, code: 0x24, param1: 0x00, param2: 0x14, appleFn: true))
        #expect(ActionSpec.decompile(quickNote) == .hid("quick_note"))

        // voice:ptt(fn) -> C2 bit0 = 0x01
        let voiceFn = try ActionSpec.parse("voice:ptt(fn)").compile()
        let slot5 = SlotConfig(slotID: 5, click: voiceFn, double: try ActionSpec.parse("hid:esc").compile())
        #expect(slot5.caps1 == [.enabled, .doubleOn])
        #expect(slot5.caps2 == [.clickAppleFn])
        try slot5.validate(deviceCaps: capsWithFn)

        // Device without CAP_D_APPLE_FN must reject C2 != 0
        #expect(throws: CLIError.self) {
            try slot5.validate(deviceCaps: capsNoFn)
        }

        // Pure modifier voice combo: voice:hold(lctrl+lalt) -> (3, 2, 0x05, 0x00, false)
        let holdMod = try ActionSpec.parse("voice:hold(lctrl+lalt)").compile()
        #expect(holdMod == SlotStateAction(type: .voice, code: 2, param1: 0x05, param2: 0x00, appleFn: false))
        #expect(ActionSpec.decompile(holdMod).dslString == "voice:hold(ctrl+alt)")
    }

    @Test("SlotConfig C1/C2 invariant checks reject reserved bits and invalid states")
    func slotValidationGuards() throws {
        let badC1 = SlotConfig(
            slotID: 1,
            click: SlotStateAction(type: .hid, code: 0x17),
            caps1: SlotCaps1(rawValue: 0x81),
            caps2: []
        )
        #expect(throws: CLIError.self) { try badC1.validate() }

        let badC2Reserved = SlotConfig(
            slotID: 5,
            click: SlotStateAction(type: .voice, code: 1, appleFn: true),
            caps1: [.enabled],
            caps2: SlotCaps2(rawValue: 0x04)
        )
        #expect(throws: CLIError.self) { try badC2Reserved.validate() }

        // Apple Fn on native non-0x24 HID action is illegal
        let badFnNative = SlotConfig(
            slotID: 1,
            click: SlotStateAction(type: .hid, code: 0x17, appleFn: true),
            caps1: [.enabled],
            caps2: [.clickAppleFn]
        )
        #expect(throws: CLIError.self) { try badFnNative.validate() }

        // Single-state gesture slot (6..15) rejects double state and ACT_VOICE
        let badGestureDouble = SlotConfig(
            slotID: 6,
            click: SlotStateAction(type: .hid, code: 0x17),
            double: SlotStateAction(type: .hid, code: 0x18)
        )
        #expect(throws: CLIError.self) { try badGestureDouble.validate() }

        let badGestureVoice = SlotConfig(
            slotID: 6,
            click: SlotStateAction(type: .voice, code: 1)
        )
        #expect(throws: CLIError.self) { try badGestureVoice.validate() }
    }

    @Test("SlotRegistry 1..15 canonical paths and CLI aliases")
    func slotRegistryResolution() throws {
        #expect(SlotRegistry.activeSlots.count == 15)
        #expect(SlotRegistry.resolve("keys.z1")?.slotID == 1)
        #expect(SlotRegistry.resolve("press.top")?.slotID == 1)
        #expect(SlotRegistry.resolve("key4")?.slotID == 4)
        #expect(SlotRegistry.resolve("side.top_right")?.slotID == 5)
        #expect(SlotRegistry.resolve("air.top_left")?.slotID == 6)
        #expect(SlotRegistry.resolve("t4")?.slotID == 9)
        #expect(SlotRegistry.resolve("ground.two_down")?.slotID == 13)
        #expect(SlotRegistry.resolve("g6")?.slotID == 15)

        let target = try SlotRegistry.resolveTarget("keys.z1.double")
        #expect(target.slot.slotID == 1)
        #expect(target.state == .double)

        #expect(throws: CLIError.self) {
            _ = try SlotRegistry.resolveTarget("air.top_left.double")
        }
    }

    // MARK: - profiles/vibe-coding.yaml Parsing & Round-Trip

    @Test("Load, compile, and round-trip profiles/vibe-coding.yaml")
    func vibeCodingProfileRoundTrip() throws {
        let yamlURL = Self.repoRoot
            .appendingPathComponent("profiles")
            .appendingPathComponent("vibe-coding.yaml")

        let profile = try Profile.load(fromFile: yamlURL)
        #expect(profile.schemaVersion == 1)
        #expect(profile.name == "vibe-coding")
        #expect(profile.effectivePlatform == .macos)
        #expect(profile.params?.dpi == 40)
        #expect(profile.params?.wheel?.reverse == true)
        #expect(profile.params?.wheel?.speed == 5)
        #expect(profile.params?.air?.sensitivity == 60)

        let caps = DeviceCapabilities(rawValue: 0x00070FBF)
        let compiled = try profile.compile(partial: false, deviceCaps: caps, dpiMax: 80)
        #expect(compiled.slots.count == 15)
        #expect(compiled.hostActions.isEmpty)
        #expect(compiled.requiresAppleFn == true)

        // Slot 1 matches V09 golden bytes
        let slot1 = try #require(compiled.slots[1])
        #expect(FrameBuilder.writeSingleSlot(slot1) == (try HexCodec.decode("0a 0f e6 01 05 17 00 00 24 01 4f 00 00 00 03 00")))

        // Slot 5: voice:ptt(fn) + hid:esc (native 0x19)
        let slot5 = try #require(compiled.slots[5])
        #expect(slot5.click == SlotStateAction(type: .voice, code: 1, param1: 0, param2: 0, appleFn: true))
        #expect(slot5.double == SlotStateAction(type: .hid, code: 0x19, param1: 0, param2: 0, appleFn: false))
        #expect(slot5.caps1 == [.enabled, .doubleOn])
        #expect(slot5.caps2 == [.clickAppleFn])

        // Slot 6 (air top_left): browser_back -> 0x24 Cmd+[ (0x08, 0x2F, V1.0.6 firmware whitelist)
        let slot6 = try #require(compiled.slots[6])
        #expect(FrameBuilder.writeSingleSlot(slot6) == (try HexCodec.decode("0a 0f e6 06 01 24 08 2f 00 00 00 00 00 00 01 00")))

        // Slot 13 (ground two_down): show_desktop -> 0x24 F11 (0x00, 0x44)
        let slot13 = try #require(compiled.slots[13])
        #expect(slot13.click == SlotStateAction(type: .hid, code: 0x24, param1: 0x00, param2: 0x44, appleFn: false))

        // Full encode -> decode -> fromDeviceState -> YAML -> load -> compile round-trip
        var decodedSlots: [UInt8: SlotConfig] = [:]
        for (sid, slot) in compiled.slots {
            decodedSlots[sid] = try SlotConfig.decode(slot.encode())
        }
        let snapshot = DeviceStateSnapshot(
            params: DeviceParamsSnapshot(
                dpi: profile.params?.dpi,
                wheelReverse: profile.params?.wheel?.reverse,
                wheelSpeed: profile.params?.wheel?.speed,
                fastScroll: profile.params?.wheel?.fastScroll,
                zoom: profile.params?.touch?.zoom,
                edgeTouch: profile.params?.touch?.edgeTouch,
                airSensitivity: profile.params?.air?.sensitivity,
                airInertia: profile.params?.air?.inertia
            ),
            slots: decodedSlots
        )
        let dumped = Profile.fromDeviceState(name: profile.name, description: profile.description, state: snapshot)
        let dumpedYAML = try dumped.toYAML()
        let reloaded = try Profile.load(fromYAML: dumpedYAML)
        let recompiled = try reloaded.compile(partial: false, deviceCaps: caps, dpiMax: 80)

        for sid in UInt8(1)...UInt8(15) {
            #expect(recompiled.slots[sid]?.encode() == compiled.slots[sid]?.encode())
        }
        let zeroDiff = try ProfileDiffEngine.diff(current: snapshot, target: reloaded, deviceCaps: caps, dpiMax: 80)
        #expect(zeroDiff.hasChanges == false)
    }

    @Test("Load, compile, and round-trip left & right Vibe Coding presets")
    func leftAndRightVibeCodingPresetsRoundTrip() throws {
        let caps = DeviceCapabilities(rawValue: 0x00070FBF)

        for (file, expectedName, expectedSideLeftClickCode, expectedAllowLong, expectedDoubleMs, expectedLongSlots) in [
            ("vibe-coding-left.yaml", "vibe-coding-left", UInt8(0x24), true, 20, Set<UInt8>([1, 4])),
            ("vibe-coding-right.yaml", "vibe-coding-right", UInt8(0x02), true, 20, Set<UInt8>([1, 4])),
        ] {
            let yamlURL = Self.repoRoot
                .appendingPathComponent("profiles")
                .appendingPathComponent(file)

            let profile = try Profile.load(fromFile: yamlURL)
            #expect(profile.schemaVersion == 1)
            #expect(profile.name == expectedName)
            #expect(profile.effectivePlatform == .macos)
            #expect(profile.compilePolicy?.allowLongPress == expectedAllowLong)
            #expect(profile.params?.timing?.doubleClickMs == expectedDoubleMs)

            let compiled = try profile.compile(partial: false, deviceCaps: caps, dpiMax: 80)
            #expect(compiled.slots.count == 15)
            #expect(compiled.hostActions.isEmpty)
            #expect(compiled.requiresAppleFn == true)

            for sid in UInt8(1)...UInt8(4) {
                let slot = try #require(compiled.slots[sid])
                let expectedCaps: SlotCaps1 = expectedLongSlots.contains(sid) ? [.enabled, .doubleOn, .longOn] : [.enabled, .doubleOn]
                #expect(slot.caps1 == expectedCaps)
            }
            let slot4 = try #require(compiled.slots[4])
            #expect(slot4.click.code == expectedSideLeftClickCode)

            let slot5 = try #require(compiled.slots[5])
            #expect(slot5.caps1 == [.enabled, .doubleOn])
            #expect(slot5.caps2 == [.clickAppleFn])

            var decodedSlots: [UInt8: SlotConfig] = [:]
            for (sid, slot) in compiled.slots {
                decodedSlots[sid] = try SlotConfig.decode(slot.encode())
            }
            let snapshot = DeviceStateSnapshot(
                params: DeviceParamsSnapshot(
                    dpi: profile.params?.dpi,
                    wheelReverse: profile.params?.wheel?.reverse,
                    wheelSpeed: profile.params?.wheel?.speed,
                    fastScroll: profile.params?.wheel?.fastScroll,
                    zoom: profile.params?.touch?.zoom,
                    edgeTouch: profile.params?.touch?.edgeTouch,
                    airSensitivity: profile.params?.air?.sensitivity,
                    airInertia: profile.params?.air?.inertia,
                    doubleClickMs: profile.params?.timing?.doubleClickMs
                ),
                slots: decodedSlots
            )
            let dumped = Profile.fromDeviceState(name: profile.name, description: profile.description, state: snapshot)
            let reloaded = try Profile.load(fromYAML: try dumped.toYAML())
            let recompiled = try reloaded.compile(partial: false, deviceCaps: caps, dpiMax: 80)
            for sid in UInt8(1)...UInt8(15) {
                #expect(recompiled.slots[sid]?.encode() == compiled.slots[sid]?.encode())
            }
        }
    }

    // MARK: - extends Inheritance & Diff Engine

    @Test("extends deep-merge inheritance and cycle detection")
    func extendsInheritance() throws {
        let baseYAML = """
        schema_version: 1
        name: base
        platform: macos
        params:
          dpi: 40
          wheel:
            reverse: true
            speed: 5
        keys:
          z1:
            click: hid:enter
            double: hid:space_next
        air_gestures:
          top_left: hid:space_prev
        """

        let childYAML = """
        schema_version: 1
        name: browsing
        extends: base
        params:
          dpi: 53
          wheel:
            speed: 7
        keys:
          z1:
            double: hid:browser_forward
        """

        let base = try Profile.load(fromYAML: baseYAML)
        let child = try Profile.load(fromYAML: childYAML)
        let resolved = try child.resolveExtends { name in
            if name == "base" { return base }
            throw CLIError.validation(message: "Missing parent \(name)")
        }

        #expect(resolved.extends == nil)
        #expect(resolved.name == "browsing")
        #expect(resolved.params?.dpi == 53)
        #expect(resolved.params?.wheel?.reverse == true)
        #expect(resolved.params?.wheel?.speed == 7)
        #expect(resolved.keys?.z1?.click?.action == "hid:enter")
        #expect(resolved.keys?.z1?.double?.action == "hid:browser_forward")
        #expect(resolved.airGestures?.topLeft?.action == "hid:space_prev")

        // Cycle detection
        let cyclicA = try Profile.load(fromYAML: "schema_version: 1\nname: a\nextends: b\n")
        let cyclicB = try Profile.load(fromYAML: "schema_version: 1\nname: b\nextends: a\n")
        #expect(throws: CLIError.self) {
            _ = try cyclicA.resolveExtends { $0 == "b" ? cyclicB : cyclicA }
        }
    }

    @Test("Diff engine computes minimal delta, write mode threshold, partial mode, and host_required")
    func diffEngineBehavior() throws {
        let yamlURL = Self.repoRoot
            .appendingPathComponent("profiles")
            .appendingPathComponent("vibe-coding.yaml")
        let vibe = try Profile.load(fromFile: yamlURL)
        let caps = DeviceCapabilities(rawValue: 0x00070FBF)

        // Empty device -> all 15 slots change -> transaction mode (>= 6 slots)
        let fullDiff = try ProfileDiffEngine.diff(current: DeviceStateSnapshot(), target: vibe, deviceCaps: caps, dpiMax: 80)
        #expect(fullDiff.slotChanges.count == 15)
        #expect(fullDiff.recommendedWriteMode == .transaction)
        #expect(fullDiff.paramChanges.count == 8)

        // Partial update with 1 slot + 1 host action -> single_slot mode + hostRequired populated
        let currentState = DeviceStateSnapshot(
            params: DeviceParamsSnapshot(dpi: 40),
            slots: fullDiff.targetSlots
        )
        let partialYAML = """
        schema_version: 1
        name: ide-override
        params:
          dpi: 53
        keys:
          z2:
            click:
              action: host:launch_app
              app: /Applications/Antigravity.app
              requires_host: true
        """
        let partialProfile = try Profile.load(fromYAML: partialYAML)
        let partialDiff = try ProfileDiffEngine.diff(
            current: currentState,
            target: partialProfile,
            partial: true,
            deviceCaps: caps,
            dpiMax: 80
        )
        #expect(partialDiff.paramChanges.count == 1)
        #expect(partialDiff.paramChanges[0].path == "params.dpi")
        #expect(partialDiff.paramChanges[0].command == .dpi(53))
        #expect(partialDiff.slotChanges.count == 1)
        #expect(partialDiff.slotChanges[0].slotID == 2)
        // Double state from currentState (hid:window_next) must be preserved in partial mode!
        #expect(partialDiff.slotChanges[0].to.double == currentState.slots[2]?.double)
        #expect(partialDiff.recommendedWriteMode == .singleSlot)
        #expect(partialDiff.hostRequired.count == 1)
        #expect(partialDiff.hostRequired[0].path == "keys.z2.click")
        #expect(partialDiff.hostRequired[0].app == "/Applications/Antigravity.app")
    }

    // MARK: - Envelope & SchemaCatalog

    @Test("Envelope JSON serialization, exit codes, and SchemaCatalog")
    func envelopeAndSchema() throws {
        #expect(CLIExitCode.success.rawValue == 0)
        #expect(CLIExitCode.internalError.rawValue == 1)
        #expect(CLIExitCode.validationError.rawValue == 2)
        #expect(CLIExitCode.environmentError.rawValue == 3)
        #expect(CLIExitCode.ioOrVerifyError.rawValue == 4)
        #expect(CLIExitCode.incompatibleOrUnimplemented.rawValue == 5)
        #expect(CLIExitCode.confirmationRequired.rawValue == 10)

        let conflictErr = CLIError.deviceBusyByOfficialApp(
            lockFile: "/Users/example/Library/Application Support/CheerVibe/app.lock",
            pid: 61750
        )
        #expect(conflictErr.exitCode == .environmentError)
        let errJSON = try EnvelopeCodec.encodeJSON(conflictErr.toEnvelope(command: "profile apply"))
        #expect(errJSON.contains("\"ok\" : false"))
        #expect(errJSON.contains("\"subtype\" : \"device_busy_by_official_app\""))
        #expect(errJSON.contains("\"code\" : 3002"))

        let confirmErr = CLIError.confirmationRequired(action: "profile reset --factory")
        #expect(confirmErr.exitCode == .confirmationRequired)
        #expect(confirmErr.risk == "high-risk-write")

        let successEnvelope = SuccessEnvelope(
            command: "schema",
            device: nil,
            data: SchemaCatalog.full,
            meta: EnvelopeMeta(durationMs: 2, transport: "offline")
        )
        let okJSON = try EnvelopeCodec.encodeJSON(successEnvelope)
        #expect(okJSON.contains("\"ok\" : true"))
        #expect(SchemaCatalog.slots.count == 15)
        #expect(SchemaCatalog.params.contains(where: { $0.path == "params.dpi" }))
        #expect(SchemaCatalog.actions.contains(where: { $0.dsl == "hid:show_desktop" && $0.macosCompileTarget.contains("0x44") }))
    }
}
