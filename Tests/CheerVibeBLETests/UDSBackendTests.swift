import CheerVibeBLE
import CheerVibeCore
import Darwin
import Foundation
import Testing

// MARK: - Lightweight Local AF_UNIX Mock cvd Server for End-to-End UDS Tests

private final class LocalMockUDSServer: @unchecked Sendable {
    let socketPath: String
    private let stateQueue = DispatchQueue(label: "com.cheervibe.test.uds.state")
    private let acceptQueue = DispatchQueue(label: "com.cheervibe.test.uds.accept")

    private var listenFD: Int32 = -1
    private var running = false

    // Recorded RPC calls & simulated hardware state (isolated to stateQueue)
    private var recordedMethods: [String] = []
    private var lastApplyMode: String?
    private var lastApplySlotCount: Int?
    private var forcedError: UDSRPCError?
    private var corruptReadSlotID: UInt8?
    private var corruptReadRemaining: Int = 0

    private var dpiRaw: Int = 40
    private var wheelReverse: Bool = true
    private var zoom: Bool = true
    private var edgeTouch: Bool = false
    private var fields: [UInt8: UInt8] = [
        0x01: 60,
        0x07: 80,
        0x1E: 5,
    ]
    private var slots: [UInt8: SlotConfig] = {
        var map: [UInt8: SlotConfig] = [:]
        for sid in 1...15 {
            map[UInt8(sid)] = SlotConfig.emptySlot(UInt8(sid))
        }
        map[1] = SlotConfig(slotID: 1, click: SlotStateAction(type: .hid, code: 0x17))
        return map
    }()

    init() {
        self.socketPath = "/tmp/cv-uds-test-\(UUID().uuidString.prefix(8)).sock"
    }

    deinit {
        stop()
    }

    func setForcedError(_ err: UDSRPCError?) {
        stateQueue.sync { self.forcedError = err }
    }

    func setCorruptReadback(slotID: UInt8, count: Int) {
        stateQueue.sync {
            self.corruptReadSlotID = slotID
            self.corruptReadRemaining = count
        }
    }

    func snapshotStats() -> (methods: [String], lastApplyMode: String?, lastApplySlotCount: Int?, dpi: Int, field01: UInt8?, slot6: SlotConfig?) {
        stateQueue.sync {
            (recordedMethods, lastApplyMode, lastApplySlotCount, dpiRaw, fields[0x01], slots[6])
        }
    }

    func start() throws {
        Darwin.signal(SIGPIPE, SIG_IGN)
        _ = Darwin.unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dest in
                for i in 0..<bytes.count { dest[i] = bytes[i] }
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
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        _ = Darwin.chmod(socketPath, 0o600)
        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        stateQueue.sync {
            self.listenFD = fd
            self.running = true
        }

        acceptQueue.async { [weak self] in
            self?.loop(fd: fd)
        }
    }

    func stop() {
        var fdToClose: Int32 = -1
        stateQueue.sync {
            guard running else { return }
            running = false
            fdToClose = listenFD
            listenFD = -1
        }
        if fdToClose >= 0 {
            Darwin.shutdown(fdToClose, SHUT_RDWR)
            Darwin.close(fdToClose)
        }
        _ = Darwin.unlink(socketPath)
    }

    private func loop(fd: Int32) {
        while true {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = Darwin.poll(&pfd, 1, 100)
            let alive = stateQueue.sync { self.running }
            if !alive { break }
            if r <= 0 { continue }
            let clientFD = Darwin.accept(fd, nil, nil)
            if clientFD < 0 { continue }
            handleClient(fd: clientFD)
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            if let nl = chunk[0..<n].firstIndex(of: 0x0A) {
                buf.append(contentsOf: chunk[0..<nl])
                break
            }
            buf.append(contentsOf: chunk[0..<n])
        }
        guard !buf.isEmpty else { return } // probe() disconnect
        guard let req = try? JSONDecoder().decode(UDSRPCRequest.self, from: buf) else { return }
        let resp = stateQueue.sync { self.dispatch(req) }
        guard var out = try? JSONEncoder().encode(resp) else { return }
        out.append(0x0A)
        out.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < out.count {
                let n = Darwin.send(fd, base.advanced(by: sent), out.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    private func buildStatusPayload() -> JSONValue {
        var features: UInt8 = 0x01 // air mode
        if zoom { features |= 0x04 }
        if edgeTouch { features |= 0x08 }
        if wheelReverse { features |= 0x20 }
        let caps = DeviceCapabilities(rawValue: 0x0007_0FBF)
        return .object([
            "connected": .bool(true),
            "name": .string("CheerVibe_1"),
            "gap_name": .string("CheerVibe_1"),
            "uuid": .string("11111111-2222-3333-4444-555555555555"),
            "channel": .int(1),
            "model": .string("CHP04003"),
            "serial": .string("SN-UDS-1"),
            "firmware": .string("V1.0.6"),
            "software_revision": .string("V0.3.3"),
            "protocol": .string("V3.3"),
            "battery": .int(92),
            "battery_level": .int(92),
            "features": .int(Int(features)),
            "dpi_raw": .int(dpiRaw),
            "mode": .string("air"),
            "wheel_reverse": .bool(wheelReverse),
            "zoom": .bool(zoom),
            "edge_touch": .bool(edgeTouch),
            "mac": .string("AABBCC112233"),
            "cfg_layout_version": .int(6),
            "model_raw": .int(1),
            "version_major": .int(0),
            "version_minor": .int(3),
            "version_patch": .int(3),
            "slot_count": .int(34),
            "capabilities_raw": .int(Int(caps.rawValue)),
            "capabilities_hex": .string("0x00070FBF"),
            "capabilities": .array(caps.names.map(JSONValue.string)),
            "slot_snapshots": .array([
                .object(["slot_id": .int(1), "click_code": .int(0x17), "flags": .int(0x01)]),
            ]),
        ])
    }

    private func encodeSlot(_ s: SlotConfig) -> JSONValue {
        .object([
            "slot_id": .int(Int(s.slotID)),
            "raw_hex": .string(HexCodec.encode(s.encode())),
            "click": .string(ActionSpec.decompile(s.click, platform: .macos).dslString),
            "double": .string(ActionSpec.decompile(s.double, platform: .macos).dslString),
            "long": .string(ActionSpec.decompile(s.long, platform: .macos).dslString),
        ])
    }

    private func dispatch(_ req: UDSRPCRequest) -> UDSRPCResponse {
        recordedMethods.append(req.method)
        if let err = forcedError {
            return UDSRPCResponse(id: req.id, ok: false, data: nil, error: err)
        }

        switch req.method {
        case "daemon.status":
            return UDSRPCResponse(id: req.id, ok: true, data: .object([
                "ble_state": .string("connected"),
                "connected": .bool(true),
                "needs_repair": .bool(false),
                "mic_ready": .bool(true),
                "mic_uid": .string("com.cheerdots.cheervibe.virtualmic.device"),
                "uptime_seconds": .int(42),
                "device_name": .string("CheerVibe_1"),
                "voice": .object(["phase": .string("idle")]),
            ]), error: nil)

        case "ble.status":
            return UDSRPCResponse(id: req.id, ok: true, data: buildStatusPayload(), error: nil)

        case "ble.dump", "ble.read_slots":
            var fieldDict: [String: JSONValue] = [:]
            var details: [JSONValue] = []
            for (fid, val) in fields.sorted(by: { $0.key < $1.key }) {
                fieldDict[String(format: "0x%02X", fid)] = .int(Int(val))
                details.append(.object([
                    "fid": .int(Int(fid)),
                    "value": .int(Int(val)),
                    "result": .int(0),
                    "layout_version": .int(6),
                ]))
            }
            let slotArr: [JSONValue] = (1...15).map { sid in
                encodeSlot(slots[UInt8(sid)] ?? SlotConfig.emptySlot(UInt8(sid)))
            }
            return UDSRPCResponse(id: req.id, ok: true, data: .object([
                "status": buildStatusPayload(),
                "fields": .object(fieldDict),
                "fields_detail": .array(details),
                "slots": .array(slotArr),
            ]), error: nil)

        case "ble.read_fields", "ble.read_field":
            if case .int(let fidInt)? = req.params["fid"] {
                let fid = UInt8(clamping: fidInt)
                return UDSRPCResponse(id: req.id, ok: true, data: .object([
                    "fid": .int(Int(fid)),
                    "value": .int(Int(fields[fid] ?? 0)),
                    "result": .int(0),
                    "layout_version": .int(6),
                ]), error: nil)
            }
            return UDSRPCResponse(id: req.id, ok: true, data: .object(["fields": .object([:])]), error: nil)

        case "ble.read_slot":
            guard case .int(let sidInt)? = req.params["slot_id"] else {
                return UDSRPCResponse(id: req.id, ok: false, data: nil, error: UDSRPCError(type: "validation", subtype: "invalid_slot_id", code: 2001, message: "Missing slot_id"))
            }
            let sid = UInt8(clamping: sidInt)
            if corruptReadSlotID == sid && corruptReadRemaining > 0 {
                corruptReadRemaining -= 1
                return UDSRPCResponse(id: req.id, ok: true, data: encodeSlot(SlotConfig.emptySlot(sid)), error: nil)
            }
            return UDSRPCResponse(id: req.id, ok: true, data: encodeSlot(slots[sid] ?? SlotConfig.emptySlot(sid)), error: nil)

        case "ble.write_field":
            if case .int(let fidInt)? = req.params["fid"], case .int(let valInt)? = req.params["value"] {
                fields[UInt8(clamping: fidInt)] = UInt8(clamping: valInt)
                return UDSRPCResponse(id: req.id, ok: true, data: .object(["ok": .bool(true)]), error: nil)
            }
            if case .string(let param)? = req.params["param"] {
                switch param {
                case "dpi":
                    if case .int(let v)? = req.params["value"] { dpiRaw = v }
                case "wheel_reverse":
                    if case .bool(let b)? = req.params["value"] { wheelReverse = b }
                case "zoom":
                    if case .bool(let b)? = req.params["value"] { zoom = b }
                case "edge_touch":
                    if case .bool(let b)? = req.params["value"] { edgeTouch = b }
                default:
                    break
                }
                return UDSRPCResponse(id: req.id, ok: true, data: .object(["ok": .bool(true)]), error: nil)
            }
            return UDSRPCResponse(id: req.id, ok: false, data: nil, error: UDSRPCError(type: "validation", subtype: "missing_param", code: 2001, message: "Bad write_field params"))

        case "ble.write_slot":
            if case .string(let hex)? = req.params["slot_hex"],
               let bytes = try? HexCodec.decode(hex),
               let slot = try? SlotConfig.decode(bytes)
            {
                slots[slot.slotID] = slot
                return UDSRPCResponse(id: req.id, ok: true, data: encodeSlot(slot), error: nil)
            }
            return UDSRPCResponse(id: req.id, ok: false, data: nil, error: UDSRPCError(type: "validation", subtype: "invalid_slot", code: 2001, message: "Invalid slot_hex"))

        case "ble.apply_profile":
            guard case .array(let arr)? = req.params["slots"] else {
                return UDSRPCResponse(id: req.id, ok: false, data: nil, error: UDSRPCError(type: "validation", subtype: "missing_param", code: 2001, message: "Missing slots"))
            }
            let mode: String
            if case .string(let m)? = req.params["mode"] { mode = m } else { mode = "single_slot" }
            lastApplyMode = mode
            lastApplySlotCount = arr.count
            if mode == "transaction" {
                // Mirror cvd's real behavior: omitted slots are wiped to emptySlot!
                for sid in 1...15 { slots[UInt8(sid)] = SlotConfig.emptySlot(UInt8(sid)) }
            }
            for item in arr {
                if case .string(let hex) = item,
                   let bytes = try? HexCodec.decode(hex),
                   let slot = try? SlotConfig.decode(bytes)
                {
                    slots[slot.slotID] = slot
                }
            }
            return UDSRPCResponse(id: req.id, ok: true, data: .object([
                "mode": .string(mode),
                "written_slots": .int(arr.count),
            ]), error: nil)

        case "ble.reset_fields":
            fields[0x01] = 50
            fields[0x1E] = 5
            return UDSRPCResponse(id: req.id, ok: true, data: .object(["ok": .bool(true)]), error: nil)

        case "ble.raw":
            let sentHex: String
            if case .string(let h)? = req.params["hex"] { sentHex = h } else { sentHex = "" }
            // Reply with a valid R01 DeviceStatus frame
            let replyHex = "0a 25 dc 64 28 00 00 02 f2 06 aa bb cc 11 22 33"
            return UDSRPCResponse(id: req.id, ok: true, data: .object([
                "sent_hex": .string(sentHex),
                "received_hex": .array([.string(replyHex)]),
            ]), error: nil)

        default:
            return UDSRPCResponse(id: req.id, ok: false, data: nil, error: UDSRPCError(type: "validation", subtype: "unknown_method", code: 2001, message: "Unknown method \(req.method)"))
        }
    }
}

// MARK: - UDS End-to-End & Official-App Guard Tests

@Suite("UDSDeviceBackend AF_UNIX Integration & OfficialAppGuard Tests")
struct UDSBackendTests {
    @Test("UDSDeviceBackend end-to-end: ble.status, ble.dump, write_field, write_slot, apply_profile (15-slot txn), ble.raw")
    func udsEndToEndLifecycle() async throws {
        let server = LocalMockUDSServer()
        try server.start()
        defer { server.stop() }

        let client = UDSProxyClient(socketPath: server.socketPath)
        #expect(client.probe().status == .running)

        let backend = UDSDeviceBackend(client: client, timeout: 5.0)
        #expect(backend.transportLabel == "uds_daemon")

        // 1. Handshake (`ble.status`) reconstructs full DeviceSummary & capabilities_raw
        let hs = try await backend.handshake()
        #expect(hs.deviceSummary.name == "CheerVibe_1")
        #expect(hs.deviceSummary.model == "CHP04003")
        #expect(hs.deviceSummary.firmware == "V1.0.6")
        #expect(hs.deviceSummary.protocolVersion == "V3.3")
        #expect(hs.deviceSummary.channel == 1)
        #expect(hs.devInfo.capabilities.contains(.slotProto))
        #expect(hs.devInfo.capabilities.contains(.appleFn))
        #expect(hs.devInfo.capabilities.contains(.singleSlot))
        #expect(hs.slotSnapshots.count == 1)

        // 2. Single-RPC `ble.dump` assembles complete DeviceStateSnapshot
        let dump = try await backend.dump()
        #expect(dump.snapshot.params.dpi == 40)
        #expect(dump.snapshot.params.wheelSpeed == 5)
        #expect(dump.snapshot.params.airSensitivity == 60)
        #expect(dump.dpiMax == 80)
        #expect(dump.snapshot.slots[1]?.click.code == 0x17)

        // 3. Single-slot write (`ble.write_slot`) + `ble.write_field` + Read-After-Write verify
        let singleTarget = Profile(
            name: "uds-single",
            platform: .macos,
            params: ProfileParams(dpi: 53, air: AirParams(sensitivity: 75)),
            airGestures: AirGesturesConfig(topLeft: ActionValue(action: "hid:space_prev"))
        )
        let singleDiff = try ProfileDiffEngine.diff(
            current: dump.snapshot,
            target: singleTarget,
            partial: true,
            deviceCaps: hs.devInfo.capabilities,
            dpiMax: dump.dpiMax
        )
        let singleRes = try await backend.applyDiff(
            singleDiff,
            currentSnapshot: dump.snapshot,
            options: ApplyOptions(backup: false, verify: true)
        )
        #expect(singleRes.mode == .singleSlot)
        #expect(singleRes.verified == true)
        #expect(singleRes.changedSlots == [6])

        // 4. Transaction mode (`ble.apply_profile`) MUST send all 15 active slots (preserving unchanged slot 1!)
        let dump2 = try await backend.dump()
        let txnTarget = Profile(
            name: "uds-txn",
            platform: .macos,
            keys: KeySlotsConfig(
                z2: ThreeStateSlotConfig(click: ActionValue(action: "hid:app_switch")),
                z3: ThreeStateSlotConfig(click: ActionValue(action: "hid:backspace")),
                sideLeft: ThreeStateSlotConfig(click: ActionValue(action: "hid:mission_control")),
                sideTopRight: ThreeStateSlotConfig(click: ActionValue(action: "voice:ptt(fn)"))
            ),
            airGestures: AirGesturesConfig(
                topRight: ActionValue(action: "hid:space_next"),
                leftUp: ActionValue(action: "hid:scroll_up")
            ),
            groundGestures: GroundGesturesConfig(
                twoDown: ActionValue(action: "hid:show_desktop")
            )
        )
        let txnDiff = try ProfileDiffEngine.diff(
            current: dump2.snapshot,
            target: txnTarget,
            partial: true,
            deviceCaps: hs.devInfo.capabilities,
            dpiMax: dump2.dpiMax
        )
        #expect(txnDiff.slotChanges.count >= 6)
        #expect(txnDiff.recommendedWriteMode == .transaction)

        let txnRes = try await backend.applyDiff(
            txnDiff,
            currentSnapshot: dump2.snapshot,
            options: ApplyOptions(backup: false, verify: true)
        )
        #expect(txnRes.mode == .transaction)
        #expect(txnRes.verified == true)

        // Confirm all 15 active slots were transmitted and untouched slot 1 & slot 6 survived!
        let stats = server.snapshotStats()
        #expect(stats.lastApplyMode == "transaction")
        #expect(stats.lastApplySlotCount == 15)
        #expect(stats.dpi == 53)
        #expect(stats.field01 == 75)
        #expect(stats.slot6?.click.param2 == 0x50) // Ctrl+Left preserved across transaction!

        let preservedSlot1 = try await backend.readSlot(1)
        #expect(preservedSlot1.click.code == 0x17)

        // 5. `ble.raw` parses uplink frames
        let rawReplies = try await backend.rawSend(FrameBuilder.statusQuery(), waitMs: 50)
        #expect(rawReplies.count == 1)
        if case .deviceStatus(let st) = rawReplies[0] {
            #expect(st.mac == "AABBCC112233")
        } else {
            Issue.record("Expected parsed DeviceStatusFrame from ble.raw.")
        }

        // Verify expected RPC method coverage
        let finalStats = server.snapshotStats()
        #expect(finalStats.methods.contains("ble.status"))
        #expect(finalStats.methods.contains("ble.dump"))
        #expect(finalStats.methods.contains("ble.write_field"))
        #expect(finalStats.methods.contains("ble.write_slot"))
        #expect(finalStats.methods.contains("ble.apply_profile"))
        #expect(finalStats.methods.contains("ble.raw"))
    }

    @Test("UDS RPC error codes map cleanly to semantic CLI exit codes (2/3/4/5/10 including MIC 3031)")
    func udsErrorCodeMapping() async throws {
        let server = LocalMockUDSServer()
        try server.start()
        defer { server.stop() }

        let client = UDSProxyClient(socketPath: server.socketPath)
        let backend = UDSDeviceBackend(client: client, timeout: 5.0)

        let cases: [(UDSRPCError, CLIExitCode)] = [
            (UDSRPCError(type: "validation", subtype: "invalid_slot", code: 2001, message: "bad slot"), .validationError),
            (UDSRPCError(type: "ble_pairing_mic_failure", subtype: "mic_failure_code_31", code: 3031, message: "MIC failure"), .environmentError),
            (UDSRPCError(type: "firmware_rejected", subtype: "busy", code: 4002, message: "busy"), .ioOrVerifyError),
            (UDSRPCError(type: "not_implemented", subtype: "not_implemented_phase2", code: 5002, message: "not impl"), .incompatibleOrUnimplemented),
            (UDSRPCError(type: "confirmation", subtype: "confirmation_required", code: 10001, message: "need --yes"), .confirmationRequired),
        ]

        for (rpcErr, expectedExit) in cases {
            server.setForcedError(rpcErr)
            do {
                _ = try await backend.handshake(force: true)
                Issue.record("Expected error for code \(rpcErr.code)")
            } catch let cliErr as CLIError {
                #expect(cliErr.exitCode == expectedExit)
                if rpcErr.code == 3031 {
                    #expect(cliErr.type == "ble_pairing_mic_failure")
                    #expect(cliErr.hint?.lowercased().contains("pair") == true)
                }
            }
        }
    }

    @Test("P0-2 OfficialAppChecker excludes com.cheervibe.daemon, com.cheervibe.cvd, and com.cheervibe.cli")
    func officialAppGuardExcludesOwnDaemons() {
        #expect(SystemOfficialAppChecker.matchesOfficialApp(
            bundleIdentifier: "com.cheervibe.daemon",
            localizedName: "cvd",
            executableName: "cvd"
        ) == false)
        #expect(SystemOfficialAppChecker.matchesOfficialApp(
            bundleIdentifier: "com.cheervibe.cvd",
            localizedName: "cvd",
            executableName: "cvd"
        ) == false)
        #expect(SystemOfficialAppChecker.matchesOfficialApp(
            bundleIdentifier: "com.cheervibe.cli",
            localizedName: "cv",
            executableName: "cv"
        ) == false)
        #expect(SystemOfficialAppChecker.matchesOfficialApp(
            bundleIdentifier: "com.cheerdots.cheervibe",
            localizedName: "CheerVibe",
            executableName: "CheerVibe"
        ) == true)
    }
}
