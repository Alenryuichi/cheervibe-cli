import Foundation
import Testing
@testable import CheerVibeCore

@Suite("Golden Byte Vectors (CRC16 + V01-V22 + R01-R07)")
struct GoldenVectorsTests {
    private func hex(_ string: String) throws -> [UInt8] {
        try HexCodec.decode(string)
    }

    // MARK: - 7.1 CRC-16/CCITT-FALSE (3 Vectors)

    @Test("CRC16 standard vector '123456789'")
    func crc16Standard() {
        let bytes = Array("123456789".utf8)
        #expect(ProtocolCRC.crc16CCITTFALSE(bytes) == 0x29B1)
    }

    @Test("CRC16 of 34 empty slots (442B)")
    func crc16EmptyTable34() {
        let empty = (1...34).map { SlotConfig.emptySlot(UInt8($0)) }
        #expect(ProtocolCRC.slotTableCRC16(empty, slotCount: 34) == 0x7BFB)
    }

    @Test("CRC16 of tbl34 (V09 slot1 + V10 slot5 + V11 slot6 + 31 empty)")
    func crc16SampleTable34() {
        let slot1 = SlotConfig(
            slotID: 1,
            click: SlotStateAction(type: .hid, code: 0x17),
            double: SlotStateAction(type: .hid, code: 0x24, param1: 0x01, param2: 0x4F)
        )
        let slot5 = SlotConfig(
            slotID: 5,
            click: SlotStateAction(type: .voice, code: 0x01, appleFn: true),
            double: SlotStateAction(type: .hid, code: 0x24, param1: 0x00, param2: 0x29)
        )
        let slot6 = SlotConfig(
            slotID: 6,
            click: SlotStateAction(type: .hid, code: 0x24, param1: 0x01, param2: 0x50)
        )
        let crc = ProtocolCRC.slotTableCRC16([slot1, slot5, slot6], slotCount: 34)
        #expect(crc == 0x406B)
        #expect(UInt8(crc & 0xFF) == 0x6B)
        #expect(UInt8((crc >> 8) & 0xFF) == 0x40)
    }

    // MARK: - 7.2 Downlink Command Frames (V01-V22)

    @Test("V01-V08 handshake, read, status pull, and 4B sync window frames")
    func downlinkV01ToV08() throws {
        // V01: 0xA0 status query
        #expect(FrameBuilder.statusQuery() == (try hex("0a 04 a0 00 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V02: 0xC5 set OS = macOS (1)
        #expect(FrameBuilder.setOS(.macOS) == (try hex("0a 03 c5 01 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V03: 0xE7 slot proto probe
        #expect(FrameBuilder.probeSlotProtocol() == (try hex("0a 02 e7 00 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V04: 0xE9 host info (macOS=2, v1.0.0, direct=1, flags=0x05)
        #expect(
            FrameBuilder.hostInfo(platform: .macOS, version: (1, 0, 0), connectionType: .direct)
                == (try hex("0a 08 e9 02 01 00 00 01 05 00 00 00 00 00 00 00"))
        )
        // V05: 0xED read slot 1
        #expect(FrameBuilder.readSlot(1) == (try hex("0a 03 ed 01 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V06: 0x13 pull slot status snapshot
        #expect(FrameBuilder.pullSlotStatus() == (try hex("0a 03 13 00 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V07: 0xEC sync window ON (4B short frame)
        let v07 = FrameBuilder.syncWindow(active: true)
        #expect(v07.count == 4)
        #expect(v07 == (try hex("0a 03 ec 01")))
        // V08: 0xEC sync window OFF (4B short frame)
        let v08 = FrameBuilder.syncWindow(active: false)
        #expect(v08.count == 4)
        #expect(v08 == (try hex("0a 03 ec 00")))
    }

    @Test("V09-V14 single-slot writes and transaction frames")
    func downlinkV09ToV14() throws {
        // V09: 0xE6 slot 1 (click=HID Enter 0x17, double=HID 0x24 Ctrl+Right, C1=0x03, C2=0x00)
        let slot1 = SlotConfig(
            slotID: 1,
            click: try ActionSpec.parse("hid:enter").compile(),
            double: try ActionSpec.parse("hid:space_next").compile()
        )
        #expect(FrameBuilder.writeSingleSlot(slot1) == (try hex("0a 0f e6 01 05 17 00 00 24 01 4f 00 00 00 03 00")))

        // V10: 0xE6 slot 5 (click=VOICE PTT + Apple Fn C2=0x01, double=HID 0x24 Esc 00 29, C1=0x03)
        let slot5 = SlotConfig(
            slotID: 5,
            click: try ActionSpec.parse("voice:ptt(fn)").compile(),
            double: try ActionSpec.parse("hotkey:esc").compile()
        )
        #expect(FrameBuilder.writeSingleSlot(slot5) == (try hex("0a 0f e6 05 07 01 00 00 24 00 29 00 00 00 03 01")))

        // V11: 0xE6 slot 6 air top_left (click=HID 0x24 Ctrl+Left, C1=0x01, C2=0x00)
        let slot6 = SlotConfig(
            slotID: 6,
            click: try ActionSpec.parse("hid:space_prev").compile()
        )
        #expect(FrameBuilder.writeSingleSlot(slot6) == (try hex("0a 0f e6 06 01 24 01 50 00 00 00 00 00 00 01 00")))

        // V12: 0xE5 slot 16 empty_slot(16)
        #expect(FrameBuilder.writeTxnSlot(.emptySlot(16)) == (try hex("0a 0f e5 10 00 00 00 00 00 00 00 00 00 00 00 00")))

        // V13: 0xEA txn begin (tx=1, slots=34, gen=1)
        #expect(FrameBuilder.txnBegin(txID: 1, slotCount: 34, generation: 1) == (try hex("0a 06 ea 01 22 01 00 00 00 00 00 00 00 00 00 00")))

        // V14: 0xEF txn commit (tx=1, slots=34, crc=0x406B for tbl34)
        let crc = ProtocolCRC.slotTableCRC16([slot1, slot5, slot6], slotCount: 34)
        #expect(crc == 0x406B)
        #expect(FrameBuilder.txnCommit(txID: 1, slotCount: 34, crc16: crc) == (try hex("0a 06 ef 01 22 6b 40 00 00 00 00 00 00 00 00 00")))
    }

    @Test("V15-V22 scalar fields, DPI, toggles, mic, and LED commands")
    func downlinkV15ToV22() throws {
        // V15: 0xE1 FF read all fields
        #expect(FrameBuilder.readField(.all) == (try hex("0a 04 e1 ff 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V16: 0xE0 write air sensitivity = 60 (0x3C)
        #expect(FrameBuilder.writeField(.airSensitivity, value: 60) == (try hex("0a 04 e0 01 3c 00 00 00 00 00 00 00 00 00 00 00")))
        // V17: 0xE0 write wheel speed = 5
        #expect(FrameBuilder.writeField(.wheelSpeed, value: 5) == (try hex("0a 04 e0 1e 05 00 00 00 00 00 00 00 00 00 00 00")))
        // V18: 0xE2 reset fields factory
        #expect(FrameBuilder.resetFieldsToFactory() == (try hex("0a 03 e2 00 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V19: 0x22 set DPI = 1200 (idx 40 = 0x28)
        #expect(FrameBuilder.setDPI(DPIPreset.dpi1200.rawValue) == (try hex("0a 03 22 28 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V20: 0xC6 wheel reverse ON
        #expect(FrameBuilder.setWheelReverse(true) == (try hex("0a 03 c6 01 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V21: 0xC2 / 0xC3 / 0xC4 / 0xC7 toggles ON
        #expect(FrameBuilder.setTwoFingerZoom(true) == (try hex("0a 03 c2 01 00 00 00 00 00 00 00 00 00 00 00 00")))
        #expect(FrameBuilder.setGroundInertia(true) == (try hex("0a 03 c3 01 00 00 00 00 00 00 00 00 00 00 00 00")))
        #expect(FrameBuilder.setEdgeTouch(true) == (try hex("0a 03 c4 01 00 00 00 00 00 00 00 00 00 00 00 00")))
        #expect(FrameBuilder.setAirInertia(true) == (try hex("0a 03 c7 01 00 00 00 00 00 00 00 00 00 00 00 00")))
        // V22: 0x27=2, 0x27=0, 0x28=1
        #expect(FrameBuilder.setMicMode(.voiceWithGreenBlink) == (try hex("0a 03 27 02 00 00 00 00 00 00 00 00 00 00 00 00")))
        #expect(FrameBuilder.setMicMode(.stop) == (try hex("0a 03 27 00 00 00 00 00 00 00 00 00 00 00 00 00")))
        #expect(FrameBuilder.setAgentLED(.yellowBlink3s) == (try hex("0a 03 28 01 00 00 00 00 00 00 00 00 00 00 00 00")))
    }

    // MARK: - 7.3 Uplink Parsing Vectors (R01-R07)

    @Test("R01 DeviceStatus frame")
    func uplinkR01() throws {
        let frame = try FrameParser.parse(try hex("0a 25 dc 64 28 00 00 02 f2 06 aa bb cc 11 22 33"))
        guard case .deviceStatus(let status) = frame else {
            Issue.record("Expected .deviceStatus, got \(frame)")
            return
        }
        #expect(status.battery == 100)
        #expect(status.dpiRaw == 40)
        #expect(status.isAirMode == true)
        #expect(status.zoomEnabled == true)
        #expect(status.edgeTouchEnabled == false)
        #expect(status.wheelReverseEnabled == true)
        #expect(status.capability == 0xF2)
        #expect(status.capabilityHigh == 0xDC)
        #expect(status.cfgLayoutVersion == 6)
        #expect(status.mac == "AABBCC112233")
    }

    @Test("R02 DeviceInfo frame (0xE8 inside 0x0A)")
    func uplinkR02() throws {
        let frame = try FrameParser.parse(try hex("0a 0b e8 01 00 03 03 bf 0f 07 00 22 00 00 00 00"))
        guard case .deviceInfo(let info) = frame else {
            Issue.record("Expected .deviceInfo, got \(frame)")
            return
        }
        #expect(info.model == .cheerDots2)
        #expect(info.versionString == "0.3.3")
        #expect(info.capabilities.rawValue == 0x00070FBF)
        #expect(info.capabilities.contains([.slotProto, .appleFn, .slotReadback, .singleSlot, .syncState, .slotStatus]))
        #expect(info.slotCount == 34)
    }

    @Test("R03 SlotReadback frame (0x0A 0F ED) matches V09 slot 1")
    func uplinkR03() throws {
        let frame = try FrameParser.parse(try hex("0a 0f ed 01 05 17 00 00 24 01 4f 00 00 00 03 00"))
        guard case .slotReadback(let slot) = frame else {
            Issue.record("Expected .slotReadback, got \(frame)")
            return
        }
        let expected = SlotConfig(
            slotID: 1,
            click: SlotStateAction(type: .hid, code: 0x17),
            double: SlotStateAction(type: .hid, code: 0x24, param1: 0x01, param2: 0x4F)
        )
        #expect(slot == expected)
        #expect(FrameBuilder.writeSingleSlot(slot) == (try hex("0a 0f e6 01 05 17 00 00 24 01 4f 00 00 00 03 00")))
    }

    @Test("R04 SlotStatus snapshot frame (0x12)")
    func uplinkR04() throws {
        let frame = try FrameParser.parse(try hex("12 0f 01 04 01 17 01 02 41 05 03 18 01 04 24 05"))
        guard case .slotStatus(let snapshot) = frame else {
            Issue.record("Expected .slotStatus, got \(frame)")
            return
        }
        #expect(snapshot.startSlot == 1)
        #expect(snapshot.count == 4)
        #expect(snapshot.entries == [
            SlotStatusEntry(slotID: 1, clickCode: 0x17, flags: [.valid]),
            SlotStatusEntry(slotID: 2, clickCode: 0x41, flags: [.valid, .hasParam]),
            SlotStatusEntry(slotID: 3, clickCode: 0x18, flags: [.valid]),
            SlotStatusEntry(slotID: 4, clickCode: 0x24, flags: [.valid, .hasParam]),
        ])
    }

    @Test("R05 SyncAck frame (0x0C EC 02)")
    func uplinkR05() throws {
        let frame = try FrameParser.parse(try hex("0c ec 02 00 00 01 00 00 00 00 00 00 00 00 00 00"))
        #expect(frame == .syncAck(SyncAckFrame(active: true)))
    }

    @Test("R06 HostField frame (0x0C < 0xE0)")
    func uplinkR06() throws {
        let frame = try FrameParser.parse(try hex("0c 01 3c 00 06 00 00 00 00 00 00 00 00 00 00 00"))
        guard case .hostField(let field) = frame else {
            Issue.record("Expected .hostField, got \(frame)")
            return
        }
        #expect(field.fid == 0x01)
        #expect(field.value == 60)
        #expect(field.result == .ok)
        #expect(field.layoutVersion == 6)
    }

    @Test("R07 SlotEvent frame (0xEB)")
    func uplinkR07() throws {
        let frame = try FrameParser.parse(try hex("eb 08 eb 05 00 01 01 00 00 00 00 00 00 00 00 00"))
        guard case .slotEvent(let event) = frame else {
            Issue.record("Expected .slotEvent, got \(frame)")
            return
        }
        #expect(event.slotID == 5)
        #expect(event.state == .click)
        #expect(event.phase == .down)
        #expect(event.actionCode == 1)
        #expect(event.param1 == 0)
        #expect(event.param2 == 0)
    }

    @Test("Uplink priority disambiguation and concatenated 16B splitFrames")
    func priorityAndSplitFrames() throws {
        let receipt = try hex("0c e6 02 00 00 05 00 00 00 00 00 00 00 00 00 00")
        let syncOff = try hex("0c ec 02 00 00 00 00 00 00 00 00 00 00 00 00 00")
        let legacy  = try hex("10 01 02 03 00 00 00 00 00 00 00 00 00 00 00 00")
        let combined = Data(receipt + syncOff + legacy)

        let parsed = try FrameParser.parseAll(combined)
        #expect(parsed.count == 3)
        #expect(parsed[0] == .slotReceipt(SlotReceiptFrame(command: 0xE6, statusRaw: 2, errorRaw: 0, txID: 0, slotID: 5)))
        #expect(parsed[1] == .syncAck(SyncAckFrame(active: false)))
        #expect(parsed[2] == .legacyEvent(reportID: 0x10, raw: legacy))
    }
}
