import CheerVibeBLE
import CheerVibeCore
import Foundation
import Testing

// MARK: - Deterministic Mock BLE Transport & Simulated Firmware

private struct MockAppChecker: OfficialAppChecking {
    let status: OfficialAppStatus

    static let clean = MockAppChecker(status: OfficialAppStatus(
        isRunning: false,
        pid: nil,
        lockFileExists: false,
        lockFilePath: "/tmp/mock-app.lock"
    ))

    static let busy = MockAppChecker(status: OfficialAppStatus(
        isRunning: true,
        pid: 61750,
        lockFileExists: true,
        lockFilePath: "/Users/mock/Library/Application Support/CheerVibe/app.lock"
    ))

    func inspect() -> OfficialAppStatus { status }
}

private actor MockFirmwareState {
    var sentFrames: [[UInt8]] = []
    var metadata = DeviceInfoMetadata(
        modelNumber: "CHP04003",
        serialNumber: "SN001",
        firmwareRevision: "V1.0.6",
        softwareRevision: "V0.3.3",
        gapName: "CheerVibe_1",
        batteryLevel: 95
    )
    var status = DeviceStatusFrame(
        features: 0x25, // air=1, zoom=1, edge=0, wheel_rev=1
        capabilityHigh: 0xDC,
        battery: 95,
        dpiRaw: 40,
        keyRaw: 0,
        region: 0,
        deviceType: 2,
        capability: 0xF2,
        cfgLayoutVersion: 6,
        mac: "AABBCC112233"
    )
    var devInfo = DeviceInfoFrame(
        modelRaw: 1,
        versionMajor: 0,
        versionMinor: 3,
        versionPatch: 3,
        capabilities: DeviceCapabilities(rawValue: 0x0007_0FBF),
        slotCount: 34
    )
    var fields: [UInt8: UInt8] = [
        0x01: 60,   // airSensitivity
        0x07: 80,   // dpiMax
        0x09: 6,    // layoutVersion
        0x0D: 100,  // repeatMs
        0x17: 50,   // longPressMs
        0x18: 40,   // doubleClickMs
        0x1E: 5,    // wheelSpeed (only returned by explicit 0xE1 1E)
    ]
    var slots: [UInt8: SlotConfig] = {
        var map: [UInt8: SlotConfig] = [:]
        for sid in 1...34 {
            map[UInt8(sid)] = SlotConfig.emptySlot(UInt8(sid))
        }
        map[1] = SlotConfig(
            slotID: 1,
            click: SlotStateAction(type: .hid, code: 0x17),
            double: SlotStateAction(type: .hid, code: 0x24, param1: 0x01, param2: 0x4F)
        )
        return map
    }()

    // Transaction staging buffer
    var activeTxID: UInt8?
    var stagedSlots: [UInt8: SlotConfig] = [:]
    var lastCommittedCRC: UInt16?

    // Fault injection knobs
    var dropFirstReadSlotID: UInt8?
    var droppedReadSlotOnce = false
    var corruptReadbackSlotID: UInt8?
    var corruptReadbackRemainingCount = 0
    var failWithMICOnCommand: UInt8?
    var omitDPIMaxFromAllFields = false
    var emitIntermediateReceipts = false
    var disconnected = false

    func configureFaults(
        dropFirstReadSlotID: UInt8? = nil,
        corruptReadbackSlotID: UInt8? = nil,
        corruptReadbackRemainingCount: Int = 0,
        failWithMICOnCommand: UInt8? = nil,
        omitDPIMaxFromAllFields: Bool = false,
        emitIntermediateReceipts: Bool = false
    ) {
        self.dropFirstReadSlotID = dropFirstReadSlotID
        self.corruptReadbackSlotID = corruptReadbackSlotID
        self.corruptReadbackRemainingCount = corruptReadbackRemainingCount
        self.failWithMICOnCommand = failWithMICOnCommand
        self.omitDPIMaxFromAllFields = omitDPIMaxFromAllFields
        self.emitIntermediateReceipts = emitIntermediateReceipts
    }

    func recordAndRespond(
        _ frame: [UInt8],
        continuation: AsyncThrowingStream<UplinkFrame, Error>.Continuation
    ) throws {
        sentFrames.append(frame)

        // 4-byte 0xEC sync window frame
        if frame.count == 4 && frame[0] == 0x0A && frame[2] == 0xEC {
            continuation.yield(.syncAck(SyncAckFrame(active: frame[3] != 0)))
            return
        }

        guard frame.count == 16 && frame[0] == 0x0A else { return }
        let cmd = frame[2]

        if failWithMICOnCommand == cmd {
            let micErr = NSError(
                domain: "CBInternalErrorDomain",
                code: 31,
                userInfo: [NSLocalizedDescriptionKey: "MIC failure"]
            )
            continuation.finish(throwing: micErr)
            throw BLEErrorClassifier.mapError(micErr, context: "Mock MIC failure")
        }

        switch cmd {
        case 0xA0: // Status query -> 0x0A status + 9 frames of 0x12 (34 slots)
            continuation.yield(.deviceStatus(status))
            var start: UInt8 = 1
            while start <= 34 {
                let count = UInt8(min(4, 34 - Int(start) + 1))
                let entries = (0..<Int(count)).map { i -> SlotStatusEntry in
                    let sid = start + UInt8(i)
                    let s = slots[sid] ?? SlotConfig.emptySlot(sid)
                    let flags: SlotStatusFlags = s.click.type != .none ? [.valid] : []
                    return SlotStatusEntry(slotID: sid, clickCode: s.click.code, flags: flags)
                }
                continuation.yield(.slotStatus(SlotStatusFrame(startSlot: start, count: count, entries: entries)))
                start += count
            }

        case 0xC5: // Set OS (RAM-only, no reply)
            break

        case 0xE7: // Probe slot protocol -> 0xE8
            continuation.yield(.deviceInfo(devInfo))

        case 0xE9: // Host info -> 0x0C E9 applied
            continuation.yield(.slotReceipt(SlotReceiptFrame(
                command: 0xE9,
                statusRaw: ReceiptStatus.applied.rawValue,
                errorRaw: ProtocolErrorCode.none.rawValue,
                txID: 0,
                slotID: 0
            )))

        case 0xE1: // Read scalar field(s)
            let fid = frame[3]
            if fid == 0xFF {
                for key in fields.keys.sorted() where key != 0x1E {
                    if omitDPIMaxFromAllFields && key == FieldID.dpiMax.rawValue {
                        continue
                    }
                    continuation.yield(.hostField(HostFieldFrame(
                        fid: key,
                        value: fields[key]!,
                        resultRaw: HostFieldResult.ok.rawValue,
                        layoutVersion: 6
                    )))
                }
            } else {
                let val = fields[fid] ?? 0
                continuation.yield(.hostField(HostFieldFrame(
                    fid: fid,
                    value: val,
                    resultRaw: HostFieldResult.ok.rawValue,
                    layoutVersion: 6
                )))
            }

        case 0xE0: // Write scalar field
            let fid = frame[3]
            let val = frame[4]
            fields[fid] = val
            continuation.yield(.hostField(HostFieldFrame(
                fid: fid,
                value: val,
                resultRaw: HostFieldResult.ok.rawValue,
                layoutVersion: 6
            )))

        case 0x22: // Set DPI
            status = DeviceStatusFrame(
                features: status.features,
                capabilityHigh: status.capabilityHigh,
                battery: status.battery,
                dpiRaw: frame[3],
                keyRaw: status.keyRaw,
                region: status.region,
                deviceType: status.deviceType,
                capability: status.capability,
                cfgLayoutVersion: status.cfgLayoutVersion,
                mac: status.mac
            )

        case 0xC2, 0xC4, 0xC6: // Zoom / Edge / WheelReverse toggles
            var feats = status.features
            let bit: UInt8 = (cmd == 0xC2) ? 0x04 : ((cmd == 0xC4) ? 0x08 : 0x20)
            if frame[3] != 0 { feats |= bit } else { feats &= ~bit }
            status = DeviceStatusFrame(
                features: feats,
                capabilityHigh: status.capabilityHigh,
                battery: status.battery,
                dpiRaw: status.dpiRaw,
                keyRaw: status.keyRaw,
                region: status.region,
                deviceType: status.deviceType,
                capability: status.capability,
                cfgLayoutVersion: status.cfgLayoutVersion,
                mac: status.mac
            )

        case 0xC3, 0xC7:
            break

        case 0xED: // Read slot
            let sid = frame[3]
            if dropFirstReadSlotID == sid && !droppedReadSlotOnce {
                droppedReadSlotOnce = true
                return // Simulate lost packet to test retry
            }
            if corruptReadbackSlotID == sid && corruptReadbackRemainingCount > 0 {
                corruptReadbackRemainingCount -= 1
                // Return stale/wrong slot config to trigger verify mismatch & targeted retry.
                continuation.yield(.slotReadback(SlotConfig.emptySlot(sid)))
                return
            }
            let slot = slots[sid] ?? SlotConfig.emptySlot(sid)
            continuation.yield(.slotReadback(slot))

        case 0xE6: // Single slot write
            let decoded = try SlotConfig.decode(Array(frame[3..<16]))
            slots[decoded.slotID] = decoded
            if emitIntermediateReceipts {
                continuation.yield(.slotReceipt(SlotReceiptFrame(
                    command: 0xE6,
                    statusRaw: ReceiptStatus.received.rawValue,
                    errorRaw: ProtocolErrorCode.none.rawValue,
                    txID: 0,
                    slotID: decoded.slotID
                )))
                continuation.yield(.slotReceipt(SlotReceiptFrame(
                    command: 0xE6,
                    statusRaw: ReceiptStatus.validated.rawValue,
                    errorRaw: ProtocolErrorCode.none.rawValue,
                    txID: 0,
                    slotID: decoded.slotID
                )))
            }
            continuation.yield(.slotReceipt(SlotReceiptFrame(
                command: 0xE6,
                statusRaw: ReceiptStatus.applied.rawValue,
                errorRaw: ProtocolErrorCode.none.rawValue,
                txID: 0,
                slotID: decoded.slotID
            )))

        case 0xEA: // Transaction begin
            activeTxID = frame[3]
            stagedSlots.removeAll()
            if emitIntermediateReceipts {
                continuation.yield(.slotReceipt(SlotReceiptFrame(
                    command: 0xEA,
                    statusRaw: ReceiptStatus.received.rawValue,
                    errorRaw: ProtocolErrorCode.none.rawValue,
                    txID: frame[3],
                    slotID: 0
                )))
            }
            continuation.yield(.slotReceipt(SlotReceiptFrame(
                command: 0xEA,
                statusRaw: ReceiptStatus.applied.rawValue,
                errorRaw: ProtocolErrorCode.none.rawValue,
                txID: frame[3],
                slotID: 0
            )))

        case 0xE5: // Transaction slot write (no ACK on success)
            let decoded = try SlotConfig.decode(Array(frame[3..<16]))
            stagedSlots[decoded.slotID] = decoded

        case 0xEF: // Transaction commit + CRC16 validation
            let txID = frame[3]
            let count = Int(frame[4])
            let receivedCRC = UInt16(frame[5]) | (UInt16(frame[6]) << 8)
            guard activeTxID == txID else {
                continuation.yield(.slotReceipt(SlotReceiptFrame(
                    command: 0xEF,
                    statusRaw: ReceiptStatus.rejected.rawValue,
                    errorRaw: ProtocolErrorCode.txnIdMismatch.rawValue,
                    txID: txID,
                    slotID: 0
                )))
                return
            }
            guard stagedSlots.count == count else {
                continuation.yield(.slotReceipt(SlotReceiptFrame(
                    command: 0xEF,
                    statusRaw: ReceiptStatus.rejected.rawValue,
                    errorRaw: ProtocolErrorCode.slotIncomplete.rawValue,
                    txID: txID,
                    slotID: 0
                )))
                return
            }
            let computedCRC = ProtocolCRC.slotTableCRC16(Array(stagedSlots.values), slotCount: count)
            guard computedCRC == receivedCRC else {
                continuation.yield(.slotReceipt(SlotReceiptFrame(
                    command: 0xEF,
                    statusRaw: ReceiptStatus.rejected.rawValue,
                    errorRaw: ProtocolErrorCode.crcMismatch.rawValue,
                    txID: txID,
                    slotID: 0
                )))
                return
            }
            lastCommittedCRC = receivedCRC
            for (sid, s) in stagedSlots {
                slots[sid] = s
            }
            activeTxID = nil
            if emitIntermediateReceipts {
                continuation.yield(.slotReceipt(SlotReceiptFrame(
                    command: 0xEF,
                    statusRaw: ReceiptStatus.received.rawValue,
                    errorRaw: ProtocolErrorCode.none.rawValue,
                    txID: txID,
                    slotID: 0
                )))
                continuation.yield(.slotReceipt(SlotReceiptFrame(
                    command: 0xEF,
                    statusRaw: ReceiptStatus.validated.rawValue,
                    errorRaw: ProtocolErrorCode.none.rawValue,
                    txID: txID,
                    slotID: 0
                )))
            }
            continuation.yield(.slotReceipt(SlotReceiptFrame(
                command: 0xEF,
                statusRaw: ReceiptStatus.applied.rawValue,
                errorRaw: ProtocolErrorCode.none.rawValue,
                txID: txID,
                slotID: 0
            )))

        default:
            break
        }
    }

    func markDisconnected() {
        disconnected = true
    }
}

private final class MockCheerVibeTransport: CheerVibeTransport, @unchecked Sendable {
    let device: DiscoveredDevice
    let frameStream: AsyncThrowingStream<UplinkFrame, Error>
    let firmware = MockFirmwareState()
    private let continuation: AsyncThrowingStream<UplinkFrame, Error>.Continuation

    init(name: String = "CheerVibe_1", uuid: String = "11111111-2222-3333-4444-555555555555") {
        self.device = DiscoveredDevice(uuid: uuid, name: name, isConnectedToSystem: true)
        var captured: AsyncThrowingStream<UplinkFrame, Error>.Continuation!
        self.frameStream = AsyncThrowingStream(bufferingPolicy: .unbounded) { c in
            captured = c
        }
        self.continuation = captured
    }

    var isConnected: Bool {
        get async { await !firmware.disconnected }
    }

    func readDeviceInfo() async throws -> DeviceInfoMetadata {
        await firmware.metadata
    }

    func writeFrame(_ frame: [UInt8]) async throws {
        try await firmware.recordAndRespond(frame, continuation: continuation)
    }

    func disconnect() async {
        await firmware.markDisconnected()
        continuation.finish()
    }
}

// MARK: - Test Suite

@Suite("CheerVibeBLE End-to-End DeviceSession Tests")
struct DeviceSessionTests {
    private func makeTempBackupDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cheervibe-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Handshake sends exact frame sequence: 0xA0 -> 9x0x12 -> 0xC5(macOS=1) -> 0xE7/0xE8 -> 0xE9(macOS=2,0x05)")
    func handshakeFrameSequence() async throws {
        let transport = MockCheerVibeTransport()
        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.clean
        )

        let hs = try await session.handshake()
        let sent = await transport.firmware.sentFrames

        #expect(sent.count == 4)
        #expect(sent[0] == FrameBuilder.statusQuery())
        #expect(sent[1] == FrameBuilder.setOS(.macOS))
        #expect(sent[2] == FrameBuilder.probeSlotProtocol())
        #expect(sent[3] == FrameBuilder.hostInfo(platform: .macOS, version: (1, 0, 0), connectionType: .direct, flags: 0x05))

        #expect(hs.deviceSummary.model == "CHP04003")
        #expect(hs.deviceSummary.firmware == "V1.0.6")
        #expect(hs.deviceSummary.protocolVersion == "V3.3")
        #expect(hs.deviceSummary.channel == 1)
        #expect(hs.status.mac == "AABBCC112233")
        #expect(hs.devInfo.slotCount == 34)
        #expect(hs.slotSnapshots.count == 34)

        await session.close()
        #expect(await transport.isConnected == false)
    }

    @Test("dump() assembles 0xE1 FF + 0xE1 1E + 15 serial 0xED slots with timeout retry")
    func fullDumpWithSlotRetry() async throws {
        let transport = MockCheerVibeTransport()
        // Drop the first 0xED read for slot 6 to verify single-slot retry recovery.
        await transport.firmware.configureFaults(dropFirstReadSlotID: 6)

        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.clean
        )

        let dump = try await session.dump()
        #expect(dump.snapshot.params.dpi == 40)
        #expect(dump.snapshot.params.wheelReverse == true)
        #expect(dump.snapshot.params.wheelSpeed == 5)
        #expect(dump.snapshot.params.airSensitivity == 60)
        #expect(dump.snapshot.params.zoom == true)
        #expect(dump.snapshot.params.edgeTouch == false)
        #expect(dump.dpiMax == 80)
        #expect(dump.snapshot.slots.count == 15)
        #expect(dump.snapshot.slots[1]?.click.code == 0x17)

        // Verify 0xE1 FF and 0xE1 1E were both sent, and slot 6 was retried.
        let sent = await transport.firmware.sentFrames
        #expect(sent.contains(FrameBuilder.readField(.all)))
        #expect(sent.contains(FrameBuilder.readField(.wheelSpeed)))
        let slot6Reads = sent.filter { $0 == FrameBuilder.readSlot(6) }
        #expect(slot6Reads.count == 2)

        await session.close()
    }

    @Test("Single-slot 0xE6 write + Read-After-Write verify + backup creation")
    func singleSlotWriteAndVerify() async throws {
        let transport = MockCheerVibeTransport()
        let backupDir = try makeTempBackupDir()
        defer { try? FileManager.default.removeItem(at: backupDir) }

        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.clean
        )

        let dump = try await session.dump()
        let target = Profile(
            name: "single-slot-patch",
            platform: .macos,
            airGestures: AirGesturesConfig(
                topLeft: ActionValue(action: "hid:space_prev"),
                topRight: ActionValue(action: "hid:space_next")
            )
        )
        let diff = try ProfileDiffEngine.diff(
            current: dump.snapshot,
            target: target,
            partial: true,
            deviceCaps: dump.handshake.devInfo.capabilities,
            dpiMax: dump.dpiMax
        )
        #expect(diff.slotChanges.count == 2)
        #expect(diff.recommendedWriteMode == .singleSlot)

        let result = try await session.applyDiff(
            diff,
            currentSnapshot: dump.snapshot,
            options: ApplyOptions(backup: true, backupDirectory: backupDir, verify: true)
        )

        #expect(result.mode == .singleSlot)
        #expect(result.changedSlots == [6, 7])
        #expect(result.verified == true)
        #expect(result.verifyRetriesUsed == 0)
        #expect(result.mismatches.isEmpty)
        #expect(result.backupPath != nil)
        if let backupPath = result.backupPath {
            #expect(FileManager.default.fileExists(atPath: backupPath))
        }

        // Verify hardware state actually received 0xE6 for slots 6 and 7.
        let slot6 = await transport.firmware.slots[6]
        #expect(slot6?.click.code == 0x24)
        #expect(slot6?.click.param1 == 0x01)
        #expect(slot6?.click.param2 == 0x50) // Ctrl+Left

        await session.close()
    }

    @Test("Read-After-Write mismatch triggers targeted retry and succeeds on retry")
    func verifyMismatchTargetedRetryRecovers() async throws {
        let transport = MockCheerVibeTransport()
        // Corrupt the first readback of slot 6 once, then return true value on retry.
        await transport.firmware.configureFaults(
            corruptReadbackSlotID: 6,
            corruptReadbackRemainingCount: 1
        )

        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.clean
        )

        let dump = try await session.dump()
        // Reset corrupt counter so it only triggers during post-write verification (not dump).
        await transport.firmware.configureFaults(
            corruptReadbackSlotID: 6,
            corruptReadbackRemainingCount: 1
        )

        let target = Profile(
            name: "retry-test",
            platform: .macos,
            airGestures: AirGesturesConfig(topLeft: ActionValue(action: "hid:space_prev"))
        )
        let diff = try ProfileDiffEngine.diff(current: dump.snapshot, target: target, partial: true)
        let result = try await session.applyDiff(
            diff,
            currentSnapshot: dump.snapshot,
            options: ApplyOptions(backup: false, verify: true, maxVerifyRetries: 2)
        )

        #expect(result.verified == true)
        #expect(result.verifyRetriesUsed == 1)
        #expect(result.mismatches.isEmpty)

        // Confirm 0xE6 for slot 6 was sent twice (initial write + 1 targeted retry).
        let sent = await transport.firmware.sentFrames
        let e6Slot6 = sent.filter { $0.count == 16 && $0[2] == 0xE6 && $0[3] == 6 }
        #expect(e6Slot6.count == 2)

        await session.close()
    }

    @Test("Persistent Read-After-Write mismatch fails with exit 4 and structured mismatches after 2 retries")
    func verifyMismatchExhaustedReturnsExit4() async throws {
        let transport = MockCheerVibeTransport()
        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.clean
        )

        let dump = try await session.dump()
        // Always corrupt slot 6 readback so initial verify + 2 retries all fail.
        await transport.firmware.configureFaults(
            corruptReadbackSlotID: 6,
            corruptReadbackRemainingCount: 10
        )

        let target = Profile(
            name: "mismatch-fail",
            platform: .macos,
            airGestures: AirGesturesConfig(topLeft: ActionValue(action: "hid:space_prev"))
        )
        let diff = try ProfileDiffEngine.diff(current: dump.snapshot, target: target, partial: true)

        do {
            _ = try await session.applyDiff(
                diff,
                currentSnapshot: dump.snapshot,
                options: ApplyOptions(backup: false, verify: true, maxVerifyRetries: 2)
            )
            Issue.record("Expected CLIError.verifyMismatch (exit 4) to be thrown.")
        } catch let err as CLIError {
            #expect(err.exitCode == .ioOrVerifyError)
            #expect(err.exitCode.rawValue == 4)
            #expect(err.type == "verify_mismatch")
            if case .array(let list)? = err.details?["mismatches"] {
                #expect(list.count == 1)
            } else {
                Issue.record("Expected details['mismatches'] array in verifyMismatch error.")
            }
        }

        // Initial 0xE6 + 2 targeted retries = 3 writes total.
        let sent = await transport.firmware.sentFrames
        let e6Slot6 = sent.filter { $0.count == 16 && $0[2] == 0xE6 && $0[3] == 6 }
        #expect(e6Slot6.count == 3)

        await session.close()
    }

    @Test("Transaction write (>= 6 changed slots) sends 0xEC -> 0xEA -> 34x0xE5 -> 0xEF(CRC16) -> 0xEC 00")
    func transactionWriteAndCRC16Verification() async throws {
        let transport = MockCheerVibeTransport()
        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.clean
        )

        let dump = try await session.dump()
        let target = Profile(
            name: "full-txn-profile",
            platform: .macos,
            params: ProfileParams(dpi: 53, air: AirParams(sensitivity: 70)),
            keys: KeySlotsConfig(
                z1: ThreeStateSlotConfig(click: ActionValue(action: "hid:enter"), double: ActionValue(action: "hid:space_next")),
                z2: ThreeStateSlotConfig(click: ActionValue(action: "hid:app_switch")),
                z3: ThreeStateSlotConfig(click: ActionValue(action: "hid:backspace")),
                sideLeft: ThreeStateSlotConfig(click: ActionValue(action: "hid:mission_control")),
                sideTopRight: ThreeStateSlotConfig(click: ActionValue(action: "voice:ptt(fn)"), double: ActionValue(action: "hid:esc"))
            ),
            airGestures: AirGesturesConfig(
                topLeft: ActionValue(action: "hid:space_prev"),
                topRight: ActionValue(action: "hid:space_next")
            ),
            groundGestures: GroundGesturesConfig(
                twoDown: ActionValue(action: "hid:show_desktop")
            )
        )

        let diff = try ProfileDiffEngine.diff(
            current: dump.snapshot,
            target: target,
            partial: false,
            deviceCaps: dump.handshake.devInfo.capabilities,
            dpiMax: dump.dpiMax
        )
        #expect(diff.slotChanges.count >= 6)
        #expect(diff.recommendedWriteMode == .transaction)

        let result = try await session.applyDiff(
            diff,
            currentSnapshot: dump.snapshot,
            options: ApplyOptions(backup: false, verify: true)
        )

        #expect(result.mode == .transaction)
        #expect(result.verified == true)

        let sent = await transport.firmware.sentFrames
        // Confirm 4-byte sync window open/close, 0xEA begin, exactly 34 0xE5 frames, and 0xEF commit.
        #expect(sent.contains(FrameBuilder.syncWindow(active: true)))
        #expect(sent.contains(FrameBuilder.syncWindow(active: false)))
        #expect(sent.contains { $0.count == 16 && $0[2] == 0xEA })
        let e5Frames = sent.filter { $0.count == 16 && $0[2] == 0xE5 }
        #expect(e5Frames.count == 34)
        // Verify slots 1..34 ascending order and slot 16..34 padded as emptySlot.
        for i in 0..<34 {
            #expect(e5Frames[i][3] == UInt8(i + 1))
        }
        #expect(e5Frames[15] == FrameBuilder.writeTxnSlot(SlotConfig.emptySlot(16)))

        let expectedCRC = ProtocolCRC.slotTableCRC16(Array(diff.targetSlots.values), slotCount: 34)
        #expect(await transport.firmware.lastCommittedCRC == expectedCRC)

        // Verify scalar param changes were applied too.
        #expect(await transport.firmware.status.dpiRaw == 53)
        #expect(await transport.firmware.fields[0x01] == 70)

        await session.close()
    }

    @Test("MIC failure (CBInternalErrorDomain Code=31) trips circuit breaker immediately with exit 3")
    func micFailureCircuitBreaker() async throws {
        let rawError = NSError(
            domain: "CBInternalErrorDomain",
            code: 31,
            userInfo: [NSLocalizedDescriptionKey: "The connection has timed out unexpectedly (MIC failure)."]
        )
        #expect(BLEErrorClassifier.isMICFailure(rawError) == true)

        let transport = MockCheerVibeTransport()
        await transport.firmware.configureFaults(failWithMICOnCommand: 0xE7)

        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.clean
        )

        do {
            _ = try await session.handshake()
            Issue.record("Expected CLIError.blePairingMICFailure() to be thrown.")
        } catch let err as CLIError {
            #expect(err.exitCode == .environmentError)
            #expect(err.exitCode.rawValue == 3)
            #expect(err.type == "ble_pairing_mic_failure")
            #expect(err.code == 3031)
            #expect(err.hint?.lowercased().contains("pair") == true)
        }

        await session.close()
    }

    @Test("Official CheerVibe.app preflight guard blocks writes with exit 3 before sending write frames")
    func officialAppGuardBlocksWrites() async throws {
        let transport = MockCheerVibeTransport()
        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.busy
        )

        let dump = try await session.dump()
        let framesBeforeWrite = await transport.firmware.sentFrames.count

        let target = Profile(
            name: "blocked-write",
            platform: .macos,
            airGestures: AirGesturesConfig(topLeft: ActionValue(action: "hid:space_prev"))
        )
        let diff = try ProfileDiffEngine.diff(current: dump.snapshot, target: target, partial: true)

        do {
            _ = try await session.applyDiff(
                diff,
                currentSnapshot: dump.snapshot,
                options: ApplyOptions(dryRun: false, backup: false, verify: true)
            )
            Issue.record("Expected deviceBusyByOfficialApp (exit 3).")
        } catch let err as CLIError {
            #expect(err.exitCode == .environmentError)
            #expect(err.exitCode.rawValue == 3)
            #expect(err.subtype == "device_busy_by_official_app")
        }

        // Zero write frames were sent!
        #expect(await transport.firmware.sentFrames.count == framesBeforeWrite)
        await session.close()
    }

    @Test("ACT_HOST blocked without --allow-host-actions and UDSProxyClient probe reports not_running")
    func hostActionGuardAndUDSProbe() async throws {
        let transport = MockCheerVibeTransport()
        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.clean
        )

        let dump = try await session.dump()
        let hostProfile = Profile(
            name: "host-action-test",
            platform: .macos,
            keys: KeySlotsConfig(
                z2: ThreeStateSlotConfig(
                    click: ActionValue(action: "host:launch_app", app: "/Applications/Antigravity.app", requiresHost: true)
                )
            )
        )
        let diff = try ProfileDiffEngine.diff(current: dump.snapshot, target: hostProfile, partial: true)

        do {
            _ = try await session.applyDiff(
                diff,
                currentSnapshot: dump.snapshot,
                options: ApplyOptions(allowHostActions: false, backup: false)
            )
            Issue.record("Expected hostActionBlocked (exit 2).")
        } catch let err as CLIError {
            #expect(err.exitCode == .validationError)
            #expect(err.exitCode.rawValue == 2)
            #expect(err.subtype == "host_action_blocked")
        }

        let probe = UDSProxyClient(socketPath: "/tmp/nonexistent-cheervibe-\(UUID().uuidString).sock").probe()
        #expect(probe.status == .notRunning)

        await session.close()
    }

    @Test("Real-hardware P0/P1 regression: skips intermediate RCP_RECEIVED/RCP_VALIDATED receipts on 0xEA/0xE6/0xEF and backfills missing FID 0x07 (dpi_max)")
    func intermediateReceiptsAndDPIMaxBackfill() async throws {
        let transport = MockCheerVibeTransport()
        await transport.firmware.configureFaults(
            omitDPIMaxFromAllFields: true,
            emitIntermediateReceipts: true
        )

        let session = DeviceSession(
            transport: transport,
            timing: .fastForTesting,
            officialAppChecker: MockAppChecker.clean
        )

        // P1: dump() must backfill FID 0x07 (dpi_max) explicitly when 0xE1 FF missed it
        let dump = try await session.dump()
        #expect(dump.dpiMax == 80)
        let sentAfterDump = await transport.firmware.sentFrames
        #expect(sentAfterDump.contains(FrameBuilder.readField(.dpiMax)))

        // P0: single-slot 0xE6 skips 0C E6 00/01 and succeeds on terminal 0C E6 02
        let singleTarget = Profile(
            name: "e6-intermediate",
            platform: .macos,
            airGestures: AirGesturesConfig(topLeft: ActionValue(action: "hid:browser_back"))
        )
        let singleDiff = try ProfileDiffEngine.diff(current: dump.snapshot, target: singleTarget, partial: true)
        let singleRes = try await session.applyDiff(
            singleDiff,
            currentSnapshot: dump.snapshot,
            options: ApplyOptions(backup: false, verify: true)
        )
        #expect(singleRes.verified == true)

        // P0: transaction 0xEA/0xEF skips 0C EF 00 00 -> 0C EF 01 00 and succeeds on terminal 0C EF 02 00
        let dump2 = try await session.dump()
        let txnTarget = Profile(
            name: "ef-intermediate",
            platform: .macos,
            keys: KeySlotsConfig(
                z2: ThreeStateSlotConfig(click: ActionValue(action: "hid:app_switch")),
                z3: ThreeStateSlotConfig(click: ActionValue(action: "hid:backspace")),
                sideLeft: ThreeStateSlotConfig(click: ActionValue(action: "hid:mission_control")),
                sideTopRight: ThreeStateSlotConfig(click: ActionValue(action: "voice:ptt(fn)"))
            ),
            airGestures: AirGesturesConfig(
                topRight: ActionValue(action: "hid:browser_forward"),
                leftUp: ActionValue(action: "hid:scroll_up")
            ),
            groundGestures: GroundGesturesConfig(
                twoDown: ActionValue(action: "hid:show_desktop")
            )
        )
        let txnDiff = try ProfileDiffEngine.diff(current: dump2.snapshot, target: txnTarget, partial: true)
        let txnRes = try await session.applyDiff(
            txnDiff,
            currentSnapshot: dump2.snapshot,
            options: ApplyOptions(forcedMode: .transaction, backup: false, verify: true)
        )
        #expect(txnRes.mode == .transaction)
        #expect(txnRes.verified == true)

        await session.close()
    }
}
