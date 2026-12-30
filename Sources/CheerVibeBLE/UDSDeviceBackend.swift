import CheerVibeCore
import Foundation

// MARK: - UDS RPC Error Mapping

public extension UDSProxyClient {
    /// Maps a `UDSRPCError` returned by `cvd` into a `CLIError` preserving semantic exit codes (`2/3/4/5/10`).
    static func mapRPCError(_ err: UDSRPCError) -> CLIError {
        if err.code == 3031 || err.type == "ble_pairing_mic_failure" {
            return CLIError.blePairingMICFailure()
        }

        let exitCode: CLIExitCode = {
            switch err.code {
            case 2000..<3000: return .validationError
            case 3000..<4000: return .environmentError
            case 4000..<5000: return .ioOrVerifyError
            case 5000..<6000: return .incompatibleOrUnimplemented
            case 10000..<11000: return .confirmationRequired
            default:
                switch err.type {
                case "validation":
                    return .validationError
                case "ble_permission", "ble_conflict", "device_not_found", "ble_environment", "ble_pairing_mic_failure":
                    return .environmentError
                case "ble_io", "firmware_rejected", "verify_mismatch":
                    return .ioOrVerifyError
                case "protocol_incompatible", "not_implemented":
                    return .incompatibleOrUnimplemented
                case "confirmation":
                    return .confirmationRequired
                default:
                    return .internalError
                }
            }
        }()

        return CLIError(
            exitCode: exitCode,
            type: err.type,
            subtype: err.subtype ?? err.type,
            code: err.code,
            message: err.message,
            hint: err.hint
        )
    }

    /// Calls a `cvd` UDS RPC method and unwraps `data`, throwing a mapped `CLIError` on `ok == false`.
    func callData(
        method: String,
        params: [String: JSONValue] = [:],
        timeout: TimeInterval = 15.0
    ) throws -> JSONValue {
        let response = try call(method: method, params: params, timeout: timeout)
        if !response.ok {
            if let rpcErr = response.error {
                throw Self.mapRPCError(rpcErr)
            }
            throw CLIError.bleIO(
                subtype: "uds_rpc_failed",
                message: "cvd returned ok=false for '\(method)' without an error payload."
            )
        }
        return response.data ?? .object([:])
    }
}

// MARK: - UDSDeviceBackend (`CheerVibeBackend` over Phase 2 `cvd` Single-Connection Proxy)

/// Routes all `cv` CLI BLE operations over `UDSProxyClient` to the running Phase 2 `cvd` daemon,
/// avoiding duplicate CoreBluetooth connections while preserving local dry-run, backup, capability
/// checks, and Read-After-Write verification.
public actor UDSDeviceBackend: CheerVibeBackend {
    public nonisolated let transportLabel = "uds_daemon"

    private let client: UDSProxyClient
    private let timeout: TimeInterval
    private let logger: (@Sendable (String) -> Void)?
    private var cachedHandshake: HandshakeResult?

    public init(
        client: UDSProxyClient = UDSProxyClient(),
        timeout: TimeInterval = 15.0,
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        self.client = client
        self.timeout = max(timeout, 15.0)
        self.logger = logger
    }

    public func checkOfficialAppWritePreflight() async throws {
        // When routing via cvd, cvd already owns the sole BLE link and enforces official-app mutex.
    }

    public func close() async {
        // Each UDS RPC uses a short-lived AF_UNIX connection; cvd retains the persistent BLE link.
    }

    private func rpc(_ method: String, params: [String: JSONValue] = [:]) throws -> JSONValue {
        logger?("UDS -> \(method)")
        return try client.callData(method: method, params: params, timeout: timeout)
    }

    // MARK: Handshake (`ble.status`)

    public func handshake(force: Bool = false) async throws -> HandshakeResult {
        if !force, let cachedHandshake {
            return cachedHandshake
        }
        let data = try rpc("ble.status")
        let result = try parseHandshake(from: data)
        cachedHandshake = result
        return result
    }

    // MARK: Scalar Field & Slot Reads

    public func readField(_ fid: UInt8, retries: Int = 1) async throws -> HostFieldFrame {
        let data = try rpc("ble.read_fields", params: ["fid": .int(Int(fid))])
        guard case .object(let obj) = data else {
            throw CLIError.bleIO(subtype: "uds_invalid_payload", message: "ble.read_fields did not return an object.")
        }
        let outFID = UInt8(clamping: obj.int("fid") ?? Int(fid))
        let val = UInt8(clamping: obj.int("value") ?? 0)
        let res = UInt8(clamping: obj.int("result") ?? 0)
        let layout = UInt8(clamping: obj.int("layout_version") ?? 0)
        return HostFieldFrame(fid: outFID, value: val, resultRaw: res, layoutVersion: layout)
    }

    public func readSlot(_ slotID: UInt8, retries: Int = 2) async throws -> SlotConfig {
        let data = try rpc("ble.read_slot", params: ["slot_id": .int(Int(slotID))])
        return try parseSlotObject(data)
    }

    // MARK: Full Hardware Dump (`ble.dump`)

    public func dump(slotRange: ClosedRange<UInt8> = 1...15) async throws -> DeviceDumpResult {
        var params: [String: JSONValue] = [:]
        if slotRange != 1...15 {
            params["slot_ids"] = .array(slotRange.map { .int(Int($0)) })
        }
        let data = try rpc("ble.dump", params: params)
        guard case .object(let obj) = data else {
            throw CLIError.bleIO(subtype: "uds_invalid_payload", message: "ble.dump did not return an object.")
        }

        // Single-RPC path when cvd embeds `"status"` in `ble.dump`, with fallback to `ble.status`.
        let hs: HandshakeResult
        if let statusObj = obj["status"], case .object = statusObj {
            hs = try parseHandshake(from: statusObj)
            cachedHandshake = hs
        } else {
            hs = try await handshake(force: true)
        }

        var rawFields: [UInt8: HostFieldFrame] = [:]
        if case .array(let details)? = obj["fields_detail"] {
            for item in details {
                guard case .object(let fObj) = item,
                      let fidInt = fObj.int("fid"),
                      let valInt = fObj.int("value")
                else { continue }
                let fid = UInt8(clamping: fidInt)
                rawFields[fid] = HostFieldFrame(
                    fid: fid,
                    value: UInt8(clamping: valInt),
                    resultRaw: UInt8(clamping: fObj.int("result") ?? 0),
                    layoutVersion: UInt8(clamping: fObj.int("layout_version") ?? Int(hs.status.cfgLayoutVersion))
                )
            }
        } else if case .object(let fieldDict)? = obj["fields"] {
            for (key, value) in fieldDict {
                guard let fid = parseHexOrDecimalByte(key), case .int(let intVal) = value else { continue }
                rawFields[fid] = HostFieldFrame(
                    fid: fid,
                    value: UInt8(clamping: intVal),
                    resultRaw: HostFieldResult.ok.rawValue,
                    layoutVersion: hs.status.cfgLayoutVersion
                )
            }
        }

        var slots: [UInt8: SlotConfig] = [:]
        if case .array(let slotArray)? = obj["slots"] {
            for item in slotArray {
                let slot = try parseSlotObject(item)
                slots[slot.slotID] = slot
            }
        }

        let snapshotParams = DeviceParamsSnapshot(
            dpi: Int(hs.status.dpiRaw),
            wheelReverse: hs.status.wheelReverseEnabled,
            wheelSpeed: rawFields[FieldID.wheelSpeed.rawValue].map { Int($0.value) },
            fastScroll: nil,
            zoom: hs.status.zoomEnabled,
            edgeTouch: hs.status.edgeTouchEnabled,
            airSensitivity: rawFields[FieldID.airSensitivity.rawValue].map { Int($0.value) },
            airInertia: nil,
            doubleClickMs: rawFields[FieldID.doubleClickMaxGap.rawValue].map { Int($0.value) },
            longPressMs: rawFields[FieldID.longPressThreshold.rawValue].map { Int($0.value) },
            repeatMs: rawFields[FieldID.longPressRepeatMs.rawValue].map { Int($0.value) },
            tapMaxDuration: rawFields[FieldID.tapMaxDuration.rawValue].map { Int($0.value) },
            swipeStartOffset: rawFields[FieldID.swipeStartOffset.rawValue].map { Int($0.value) },
            moveThrottleMs: rawFields[FieldID.moveThrottleMs.rawValue].map { Int($0.value) }
        )

        let dpiMax = rawFields[FieldID.dpiMax.rawValue].map { Int($0.value) }
        return DeviceDumpResult(
            handshake: hs,
            snapshot: DeviceStateSnapshot(params: snapshotParams, slots: slots),
            rawFields: rawFields,
            dpiMax: dpiMax
        )
    }

    // MARK: Write Pipeline (Guards -> Dry-Run -> Local Backup -> UDS Write -> Read-After-Write Verify)

    public func applyDiff(
        _ diff: ProfileDiff,
        currentSnapshot: DeviceStateSnapshot,
        options: ApplyOptions = ApplyOptions()
    ) async throws -> ApplyResult {
        if !diff.hostRequired.isEmpty && !options.allowHostActions {
            throw CLIError.hostActionBlocked(actions: diff.hostRequired)
        }

        let hs = try await handshake()
        if diff.requiresAppleFn && !hs.devInfo.capabilities.contains(.appleFn) {
            throw CLIError.capabilityUnsupported(
                capability: "CAP_D_APPLE_FN",
                message: "Target configuration uses Apple Fn (C2), but connected device does not advertise CAP_D_APPLE_FN."
            )
        }

        let effectiveMode: SlotWriteMode = {
            if let forced = options.forcedMode { return forced }
            if diff.recommendedWriteMode == .singleSlot && !hs.devInfo.capabilities.contains(.singleSlot) {
                return .transaction
            }
            return diff.recommendedWriteMode
        }()

        let changedParamPaths = diff.paramChanges.map(\.path)
        let changedSlotIDs = diff.slotChanges.map(\.slotID)

        if options.dryRun {
            return ApplyResult(
                mode: effectiveMode,
                dryRun: true,
                backupPath: nil,
                changedParams: changedParamPaths,
                changedSlots: changedSlotIDs,
                verified: false,
                verifyRetriesUsed: 0,
                mismatches: []
            )
        }

        if !diff.hasChanges {
            return ApplyResult(
                mode: effectiveMode,
                dryRun: false,
                backupPath: nil,
                changedParams: [],
                changedSlots: [],
                verified: true,
                verifyRetriesUsed: 0,
                mismatches: []
            )
        }

        let backupPath: String? = options.backup
            ? try BackupStore.saveSnapshot(currentSnapshot, directory: options.backupDirectory)
            : nil

        // Write changed params via `ble.write_field`.
        for paramChange in diff.paramChanges {
            try writeParamViaUDS(paramChange.command)
        }

        // Write changed slots via `ble.write_slot` or `ble.apply_profile`.
        if !diff.slotChanges.isEmpty {
            switch effectiveMode {
            case .singleSlot:
                if diff.slotChanges.count == 1, let only = diff.slotChanges.first {
                    _ = try rpc("ble.write_slot", params: [
                        "slot_hex": .string(HexCodec.encode(only.to.encode())),
                        "verify": .bool(false), // UDSDeviceBackend performs unified Read-After-Write verify with retries below
                    ])
                } else {
                    let slotHexes = diff.slotChanges.map { JSONValue.string(HexCodec.encode($0.to.encode())) }
                    _ = try rpc("ble.apply_profile", params: [
                        "mode": .string("single_slot"),
                        "slots": .array(slotHexes),
                    ])
                }

            case .transaction:
                // CRITICAL: In transaction mode, ALWAYS send the complete 15-slot target table
                // (never only the diff subset), because cvd pads omitted slots as emptySlot.
                let fullActiveSlots: [JSONValue] = (1...15).map { sid in
                    let id = UInt8(sid)
                    let slot = diff.targetSlots[id] ?? currentSnapshot.slots[id] ?? SlotConfig.emptySlot(id)
                    return .string(HexCodec.encode(slot.encode()))
                }
                _ = try rpc("ble.apply_profile", params: [
                    "mode": .string("transaction"),
                    "slots": .array(fullActiveSlots),
                ])
            }
        }

        if !options.verify {
            return ApplyResult(
                mode: effectiveMode,
                dryRun: false,
                backupPath: backupPath,
                changedParams: changedParamPaths,
                changedSlots: changedSlotIDs,
                verified: false,
                verifyRetriesUsed: 0,
                mismatches: []
            )
        }

        let (retriesUsed, remainingMismatches) = try await verifyWithRetries(
            paramChanges: diff.paramChanges,
            slotChanges: diff.slotChanges,
            maxRetries: options.maxVerifyRetries
        )

        if !remainingMismatches.isEmpty {
            let hint: String? = backupPath.map { path in
                let backupID = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
                return "Hardware readback did not match written config. Roll back with: cv profile reset --backup \(backupID) --yes"
            }
            throw CLIError.verifyMismatch(
                message: "Read-after-write verification failed for \(remainingMismatches.count) item(s) after \(retriesUsed) retry attempt(s).",
                details: [
                    "mismatches": .array(remainingMismatches.map { $0.toJSONValue() }),
                    "backup_path": backupPath.map(JSONValue.string) ?? .null,
                ],
                hint: hint
            )
        }

        return ApplyResult(
            mode: effectiveMode,
            dryRun: false,
            backupPath: backupPath,
            changedParams: changedParamPaths,
            changedSlots: changedSlotIDs,
            verified: true,
            verifyRetriesUsed: retriesUsed,
            mismatches: []
        )
    }

    private func writeParamViaUDS(_ command: ParamWriteCommand) throws {
        switch command {
        case .field(let fid, let value):
            _ = try rpc("ble.write_field", params: [
                "fid": .int(Int(fid)),
                "value": .int(Int(value)),
            ])
        case .dpi(let v):
            _ = try rpc("ble.write_field", params: ["param": .string("dpi"), "value": .int(Int(v))])
        case .wheelReverse(let b):
            _ = try rpc("ble.write_field", params: ["param": .string("wheel_reverse"), "value": .bool(b)])
        case .fastScroll(let b):
            _ = try rpc("ble.write_field", params: ["param": .string("fast_scroll"), "value": .bool(b)])
        case .zoom(let b):
            _ = try rpc("ble.write_field", params: ["param": .string("zoom"), "value": .bool(b)])
        case .edgeTouch(let b):
            _ = try rpc("ble.write_field", params: ["param": .string("edge_touch"), "value": .bool(b)])
        case .airInertia(let b):
            _ = try rpc("ble.write_field", params: ["param": .string("air_inertia"), "value": .bool(b)])
        }
    }

    private func verifyWithRetries(
        paramChanges: [ParamChange],
        slotChanges: [SlotChange],
        maxRetries: Int
    ) async throws -> (retriesUsed: Int, mismatches: [VerifyMismatch]) {
        var remainingFields: [(path: String, fid: UInt8, expected: UInt8)] = paramChanges.compactMap { change in
            if case .field(let fid, let value) = change.command {
                return (change.path, fid, value)
            }
            return nil
        }
        var remainingSlots: [SlotChange] = slotChanges
        let statusChecks: [ParamChange] = paramChanges.filter { change in
            switch change.command {
            case .dpi, .wheelReverse, .zoom, .edgeTouch: return true
            default: return false
            }
        }

        var retriesUsed = 0

        for round in 0...maxRetries {
            var failedFields: [(path: String, fid: UInt8, expected: UInt8)] = []
            var failedSlots: [SlotChange] = []
            var mismatches: [VerifyMismatch] = []

            for field in remainingFields {
                let actual = try await readField(field.fid, retries: 1)
                if actual.value != field.expected {
                    failedFields.append(field)
                    mismatches.append(VerifyMismatch(
                        target: field.path,
                        slotID: nil,
                        expected: "\(field.expected)",
                        actual: "\(actual.value)"
                    ))
                }
            }

            if !statusChecks.isEmpty {
                let freshHS = try await handshake(force: true)
                let status = freshHS.status
                for check in statusChecks {
                    switch check.command {
                    case .dpi(let expected) where status.dpiRaw != expected:
                        mismatches.append(VerifyMismatch(target: check.path, expected: "\(expected)", actual: "\(status.dpiRaw)"))
                    case .wheelReverse(let expected) where status.wheelReverseEnabled != expected:
                        mismatches.append(VerifyMismatch(target: check.path, expected: "\(expected)", actual: "\(status.wheelReverseEnabled)"))
                    case .zoom(let expected) where status.zoomEnabled != expected:
                        mismatches.append(VerifyMismatch(target: check.path, expected: "\(expected)", actual: "\(status.zoomEnabled)"))
                    case .edgeTouch(let expected) where status.edgeTouchEnabled != expected:
                        mismatches.append(VerifyMismatch(target: check.path, expected: "\(expected)", actual: "\(status.edgeTouchEnabled)"))
                    default:
                        break
                    }
                }
            }

            for slotChange in remainingSlots {
                let actual = try await readSlot(slotChange.slotID, retries: 1)
                let expectedBytes = slotChange.to.encode()
                let actualBytes = actual.encode()
                if actualBytes != expectedBytes {
                    failedSlots.append(slotChange)
                    mismatches.append(VerifyMismatch(
                        target: slotChange.path,
                        slotID: slotChange.slotID,
                        expected: HexCodec.encode(expectedBytes),
                        actual: HexCodec.encode(actualBytes)
                    ))
                }
            }

            if mismatches.isEmpty {
                return (retriesUsed, [])
            }
            if round == maxRetries {
                return (retriesUsed, mismatches)
            }

            retriesUsed += 1
            for field in failedFields {
                try writeParamViaUDS(.field(fid: field.fid, value: field.expected))
            }
            for check in statusChecks where mismatches.contains(where: { $0.target == check.path }) {
                try writeParamViaUDS(check.command)
            }
            for slotChange in failedSlots {
                _ = try rpc("ble.write_slot", params: [
                    "slot_hex": .string(HexCodec.encode(slotChange.to.encode())),
                    "verify": .bool(false),
                ])
            }

            remainingFields = failedFields
            remainingSlots = failedSlots
        }

        return (retriesUsed, [])
    }

    // MARK: Factory Reset & Raw Escape Hatch

    public func resetFactory(
        dryRun: Bool = false,
        backup: Bool = true,
        backupDirectory: URL? = nil,
        verify: Bool = true
    ) async throws -> ApplyResult {
        let dumpRes = try await dump()
        let emptyProfile = Profile(name: "factory-reset", platform: .macos)
        let resetDiff = try ProfileDiffEngine.diff(
            current: dumpRes.snapshot,
            target: emptyProfile,
            partial: false,
            deviceCaps: dumpRes.handshake.devInfo.capabilities,
            dpiMax: dumpRes.dpiMax
        )
        let slotChanges = resetDiff.slotChanges

        if dryRun {
            return ApplyResult(
                mode: .transaction,
                dryRun: true,
                backupPath: nil,
                changedParams: ["factory_fields(0xE2)"],
                changedSlots: slotChanges.map(\.slotID),
                verified: false,
                verifyRetriesUsed: 0,
                mismatches: []
            )
        }

        let backupPath = backup ? try BackupStore.saveSnapshot(dumpRes.snapshot, directory: backupDirectory) : nil

        // Send 0xE2 reset fields to factory via `ble.reset_fields` (fallback to `ble.raw` if older cvd).
        do {
            _ = try rpc("ble.reset_fields")
        } catch let err as CLIError where err.subtype == "unknown_method" {
            _ = try rpc("ble.raw", params: [
                "hex": .string(HexCodec.encode(FrameBuilder.resetFieldsToFactory())),
                "wait_ms": .int(200),
            ])
        }

        // Clear all active slots atomically via `ble.apply_profile` transaction mode.
        let emptyHexes: [JSONValue] = (1...15).map { .string(HexCodec.encode(SlotConfig.emptySlot(UInt8($0)).encode())) }
        _ = try rpc("ble.apply_profile", params: [
            "mode": .string("transaction"),
            "slots": .array(emptyHexes),
        ])

        if verify && !slotChanges.isEmpty {
            let (retriesUsed, mismatches) = try await verifyWithRetries(
                paramChanges: [],
                slotChanges: slotChanges,
                maxRetries: 2
            )
            if !mismatches.isEmpty {
                throw CLIError.verifyMismatch(
                    message: "Factory reset verification failed for \(mismatches.count) slot(s).",
                    details: ["mismatches": .array(mismatches.map { $0.toJSONValue() })]
                )
            }
            return ApplyResult(
                mode: .transaction,
                dryRun: false,
                backupPath: backupPath,
                changedParams: ["factory_fields(0xE2)"],
                changedSlots: slotChanges.map(\.slotID),
                verified: true,
                verifyRetriesUsed: retriesUsed,
                mismatches: []
            )
        }

        return ApplyResult(
            mode: .transaction,
            dryRun: false,
            backupPath: backupPath,
            changedParams: ["factory_fields(0xE2)"],
            changedSlots: slotChanges.map(\.slotID),
            verified: verify,
            verifyRetriesUsed: 0,
            mismatches: []
        )
    }

    public func rawSend(_ frame: [UInt8], waitMs: Int = 400) async throws -> [UplinkFrame] {
        let data = try rpc("ble.raw", params: [
            "hex": .string(HexCodec.encode(frame)),
            "wait_ms": .int(waitMs),
        ])
        guard case .object(let obj) = data else { return [] }
        guard case .array(let hexes)? = obj["received_hex"] else { return [] }
        var frames: [UplinkFrame] = []
        for item in hexes {
            guard case .string(let hexStr) = item else { continue }
            if let bytes = try? HexCodec.decode(hexStr), let parsed = try? FrameParser.parse(bytes) {
                frames.append(parsed)
            }
        }
        return frames
    }

    // MARK: JSON Decoding Helpers

    private func parseHandshake(from data: JSONValue) throws -> HandshakeResult {
        guard case .object(let obj) = data else {
            throw CLIError.bleIO(subtype: "uds_invalid_payload", message: "ble.status did not return an object.")
        }

        let name = obj.string("name") ?? "CheerVibe"
        let uuid = obj.string("uuid") ?? ""
        let model = obj.string("model")
        let serial = obj.string("serial")
        let firmware = obj.string("firmware")
        let swRev = obj.string("software_revision")
        let proto = obj.string("protocol")
        let gapName = obj.string("gap_name") ?? name
        let channel = obj.int("channel") ?? DiscoveredDevice.inferChannel(from: name)

        let features: UInt8
        if let rawFeatures = obj.int("features") {
            features = UInt8(clamping: rawFeatures)
        } else {
            let isAir = obj.string("mode") == "air"
            let zoom = obj.bool("zoom") ?? false
            let edge = obj.bool("edge_touch") ?? false
            let wheelRev = obj.bool("wheel_reverse") ?? false
            var computed: UInt8 = 0
            if isAir { computed |= 0x01 }
            if zoom { computed |= 0x04 }
            if edge { computed |= 0x08 }
            if wheelRev { computed |= 0x20 }
            features = computed
        }

        let battery = obj.int("battery").map { UInt8(clamping: $0) }
        let batteryLevel = obj.int("battery_level").map { UInt8(clamping: $0) } ?? battery
        let dpiRaw = UInt8(clamping: obj.int("dpi_raw") ?? 0)
        let mac = obj.string("mac") ?? ""
        let layoutVer = UInt8(clamping: obj.int("cfg_layout_version") ?? 6)

        let status = DeviceStatusFrame(
            features: features,
            capabilityHigh: UInt8(clamping: obj.int("capability_high") ?? 0),
            battery: battery,
            dpiRaw: dpiRaw,
            keyRaw: UInt8(clamping: obj.int("key_raw") ?? 0),
            region: UInt8(clamping: obj.int("region") ?? 0),
            deviceType: UInt8(clamping: obj.int("device_type") ?? 0),
            capability: UInt8(clamping: obj.int("capability") ?? 0),
            cfgLayoutVersion: layoutVer,
            mac: mac
        )

        let caps = parseCapabilities(from: obj)
        let slotCount = UInt8(clamping: obj.int("slot_count") ?? ProtocolConstants.defaultSlotCount)

        let devInfo = DeviceInfoFrame(
            modelRaw: UInt8(clamping: obj.int("model_raw") ?? (model == "CHP07002" ? 2 : 1)),
            versionMajor: UInt8(clamping: obj.int("version_major") ?? 0),
            versionMinor: UInt8(clamping: obj.int("version_minor") ?? 3),
            versionPatch: UInt8(clamping: obj.int("version_patch") ?? 3),
            capabilities: caps,
            slotCount: slotCount
        )

        var snapshots: [SlotStatusEntry] = []
        if case .array(let snapArr)? = obj["slot_snapshots"] {
            for item in snapArr {
                guard case .object(let sObj) = item,
                      let sid = sObj.int("slot_id")
                else { continue }
                snapshots.append(SlotStatusEntry(
                    slotID: UInt8(clamping: sid),
                    clickCode: UInt8(clamping: sObj.int("click_code") ?? 0),
                    flags: SlotStatusFlags(rawValue: UInt8(clamping: sObj.int("flags") ?? 0))
                ))
            }
        }

        let summary = DeviceSummary(
            name: gapName,
            uuid: uuid,
            model: model,
            firmware: firmware,
            protocolVersion: proto,
            channel: channel
        )

        let metadata = DeviceInfoMetadata(
            modelNumber: model,
            serialNumber: serial,
            firmwareRevision: firmware,
            softwareRevision: swRev ?? proto,
            gapName: gapName,
            batteryLevel: batteryLevel
        )

        return HandshakeResult(
            deviceSummary: summary,
            metadata: metadata,
            status: status,
            devInfo: devInfo,
            slotSnapshots: snapshots
        )
    }

    private func parseCapabilities(from obj: [String: JSONValue]) -> DeviceCapabilities {
        if let raw = obj.int("capabilities_raw") {
            return DeviceCapabilities(rawValue: UInt32(clamping: raw))
        }
        if let hexStr = obj.string("capabilities_hex") {
            let trimmed = hexStr.lowercased().hasPrefix("0x") ? String(hexStr.dropFirst(2)) : hexStr
            if let parsed = UInt32(trimmed, radix: 16) {
                return DeviceCapabilities(rawValue: parsed)
            }
        }
        // Fallback: reconstruct bitmask from capability name strings.
        if case .array(let names)? = obj["capabilities"] {
            let lookup: [String: DeviceCapabilities] = [
                "CAP_D_VOICE_HOLD": .voiceHold,
                "CAP_D_BUILTIN_ASR": .builtinASR,
                "CAP_D_LOCAL_COMBO": .localCombo,
                "CAP_D_MOBILE_CODES": .mobileCodes,
                "CAP_D_MULTI_SLOT": .multiSlot,
                "CAP_D_SLOT_PROTO": .slotProto,
                "CAP_D_SCREEN": .screen,
                "CAP_D_TOUCH_AREA": .touchArea,
                "CAP_LAUNCHPAD": .launchpad,
                "CAP_SLOT_STATUS": .slotStatus,
                "CAP_SYNC_STATE": .syncState,
                "CAP_D_APPLE_FN": .appleFn,
                "CAP_SLOT_READBACK": .slotReadback,
                "CAP_SINGLE_SLOT": .singleSlot,
            ]
            var mask: DeviceCapabilities = []
            for item in names {
                if case .string(let name) = item, let cap = lookup[name] {
                    mask.insert(cap)
                }
            }
            return mask
        }
        return []
    }

    private func parseSlotObject(_ value: JSONValue) throws -> SlotConfig {
        guard case .object(let obj) = value, let rawHex = obj.string("raw_hex") else {
            throw CLIError.bleIO(subtype: "uds_invalid_slot", message: "UDS slot response missing 'raw_hex'.")
        }
        let bytes = try HexCodec.decode(rawHex)
        return try SlotConfig.decode(bytes)
    }

    private func parseHexOrDecimalByte(_ raw: String) -> UInt8? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("0x") {
            return UInt8(lower.dropFirst(2), radix: 16)
        }
        return UInt8(lower, radix: 10)
    }
}

private extension Dictionary where Key == String, Value == JSONValue {
    func string(_ key: String) -> String? {
        if case .string(let v)? = self[key] { return v }
        return nil
    }

    func int(_ key: String) -> Int? {
        if case .int(let v)? = self[key] { return v }
        return nil
    }

    func bool(_ key: String) -> Bool? {
        if case .bool(let v)? = self[key] { return v }
        return nil
    }
}
