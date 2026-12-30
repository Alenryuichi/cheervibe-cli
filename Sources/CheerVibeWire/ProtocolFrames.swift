import Foundation

// MARK: - GATT UUIDs & Constants

public enum GATTUUIDs {
    public static let dataService = "00010203-0405-0607-0809-0a0b0c0d1910"
    public static let dataNotify = "00010203-0405-0607-0809-0a0b0c0d2b10"
    public static let dataNotifySecondary = "00010203-0405-0607-0809-0a0b0c0d2b14"
    public static let dataWrite = "00010203-0405-0607-0809-0a0b0c0d2b11"

    public static let audioService = "00010203-0405-0607-0809-0a0b0c0d1911"
    public static let audioMicNotify = "00010203-0405-0607-0809-0a0b0c0d2b18"
    public static let audioSpeakerWrite = "00010203-0405-0607-0809-0a0b0c0d2b19"

    public static let otaService = "00010203-0405-0607-0809-0a0b0c0d1912"
    /// Write-without-response only. Never subscribe notify (triggers CBATTErrorDomain Code=6).
    public static let otaWrite = "00010203-0405-0607-0809-0a0b0c0d2b12"

    public static let batteryService = "0000180f-0000-1000-8000-00805f9b34fb"
    public static let batteryLevel = "00002a19-0000-1000-8000-00805f9b34fb"

    public static let deviceInfoService = "0000180a-0000-1000-8000-00805f9b34fb"
    public static let modelNumber = "00002a24-0000-1000-8000-00805f9b34fb"
    public static let serialNumber = "00002a25-0000-1000-8000-00805f9b34fb"
    public static let firmwareRevision = "00002a26-0000-1000-8000-00805f9b34fb"
    public static let softwareRevision = "00002a28-0000-1000-8000-00805f9b34fb"

    public static let gapService = "00001800-0000-1000-8000-00805f9b34fb"
    public static let gapDeviceName = "00002a00-0000-1000-8000-00805f9b34fb"

    public static let discoveryServices: [String] = [dataService, audioService, otaService]
    public static let supportedModels: Set<String> = ["CHP04003", "CHP07002"]
}

public enum ProtocolConstants {
    public static let frameLength = 16
    public static let syncFrameLength = 4
    public static let slotPayloadLength = 13
    public static let activeSlotCount = 15
    public static let defaultSlotCount = 34

    public static let reportIDCommand: UInt8 = 0x0A
    public static let reportIDReceipt: UInt8 = 0x0C
    public static let reportIDSlotStatus: UInt8 = 0x12
    public static let reportIDSlotEvent: UInt8 = 0xEB
}

// MARK: - Protocol Enumerations

/// OS type for `0xC5` (RAM-only). Distinct numbering from `HostPlatform` (`0xE9`).
public enum OSType: UInt8, Sendable, Equatable, Hashable, Codable {
    case none = 0
    case macOS = 1
    case windows = 2
    case android = 3
    case iOS = 4
    case linux = 5
    case harmonyPC = 6
    case harmonyPhone = 7
}

/// Host platform ID for `0xE9`. Distinct numbering from `OSType` (`0xC5`).
public enum HostPlatform: UInt8, Sendable, Equatable, Hashable, Codable {
    case windows = 1
    case macOS = 2
    case linux = 3
    case harmonyPC = 4
    case android = 5
    case iOS = 6
    case harmonyPhone = 7

    /// Required `platform_flags` matching `platform_id` (mismatch causes device rejection).
    /// bit0 = desktop (1..4), bit1 = mobile (5..7), bit2 = primary modifier is Cmd (macOS, iOS).
    public var defaultFlags: UInt8 {
        switch self {
        case .windows, .linux, .harmonyPC:
            return 0x01
        case .macOS:
            return 0x05
        case .android, .harmonyPhone:
            return 0x02
        case .iOS:
            return 0x06
        }
    }
}

public enum ConnectionType: UInt8, Sendable, Equatable, Hashable, Codable {
    case direct = 1
    case viaApp = 2
}

public enum DeviceModel: UInt8, Sendable, Equatable, Hashable, Codable {
    case cheerDots2 = 1
    case cheerDotsPro = 2

    public var displayName: String {
        switch self {
        case .cheerDots2: return "CheerDots 2"
        case .cheerDotsPro: return "CheerDots Pro"
        }
    }
}

public struct DeviceCapabilities: OptionSet, Sendable, Equatable, Hashable, Codable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let voiceHold     = DeviceCapabilities(rawValue: 1 << 0)   // 0x0001
    public static let builtinASR    = DeviceCapabilities(rawValue: 1 << 1)   // 0x0002
    public static let localCombo    = DeviceCapabilities(rawValue: 1 << 2)   // 0x0004
    public static let mobileCodes   = DeviceCapabilities(rawValue: 1 << 3)   // 0x0008
    public static let multiSlot     = DeviceCapabilities(rawValue: 1 << 4)   // 0x0010
    public static let slotProto     = DeviceCapabilities(rawValue: 1 << 5)   // 0x0020
    public static let screen        = DeviceCapabilities(rawValue: 1 << 6)   // 0x0040
    public static let touchArea     = DeviceCapabilities(rawValue: 1 << 7)   // 0x0080
    public static let launchpad     = DeviceCapabilities(rawValue: 1 << 8)   // 0x0100
    public static let slotStatus    = DeviceCapabilities(rawValue: 1 << 9)   // 0x0200
    public static let syncState     = DeviceCapabilities(rawValue: 1 << 10)  // 0x0400
    public static let appleFn       = DeviceCapabilities(rawValue: 1 << 11)  // 0x0800
    public static let slotReadback  = DeviceCapabilities(rawValue: 1 << 16)  // 0x10000
    public static let singleSlot    = DeviceCapabilities(rawValue: 1 << 17)  // 0x20000

    public var names: [String] {
        let pairs: [(DeviceCapabilities, String)] = [
            (.voiceHold, "CAP_D_VOICE_HOLD"),
            (.builtinASR, "CAP_D_BUILTIN_ASR"),
            (.localCombo, "CAP_D_LOCAL_COMBO"),
            (.mobileCodes, "CAP_D_MOBILE_CODES"),
            (.multiSlot, "CAP_D_MULTI_SLOT"),
            (.slotProto, "CAP_D_SLOT_PROTO"),
            (.screen, "CAP_D_SCREEN"),
            (.touchArea, "CAP_D_TOUCH_AREA"),
            (.launchpad, "CAP_LAUNCHPAD"),
            (.slotStatus, "CAP_SLOT_STATUS"),
            (.syncState, "CAP_SYNC_STATE"),
            (.appleFn, "CAP_D_APPLE_FN"),
            (.slotReadback, "CAP_SLOT_READBACK"),
            (.singleSlot, "CAP_SINGLE_SLOT"),
        ]
        return pairs.compactMap { contains($0.0) ? $0.1 : nil }
    }
}

public enum ReceiptStatus: UInt8, Sendable, Equatable, Hashable, Codable {
    case received = 0
    case validated = 1
    case applied = 2
    case rejected = 3
}

public enum ProtocolErrorCode: UInt8, Sendable, Equatable, Hashable, Codable {
    case none = 0
    case badLength = 1
    case badSlot = 2
    case reservedNotZero = 3
    case noTxn = 4
    case txnIdMismatch = 5
    case slotIncomplete = 6
    case crcMismatch = 7
    case notSupported = 8
    case busy = 9
}

public enum HostFieldResult: UInt8, Sendable, Equatable, Hashable, Codable {
    case ok = 0
    case unknownOrReadOnly = 1
    case outOfRange = 2
    case flashWriteFailed = 3
}

public enum FieldID: UInt8, Sendable, Equatable, Hashable, Codable {
    case airSensitivity = 0x01
    case dpiMax = 0x07
    case capabilityLow = 0x08
    case layoutVersion = 0x09
    case longPressRepeatMs = 0x0D
    case keymapVersion = 0x0E
    case voiceHoldCap = 0x0F
    case airEventEnable = 0x10
    case touchEventMask = 0x11
    case pressEventMask = 0x12
    case tapMaxDuration = 0x13
    case swipeStartOffset = 0x15
    case moveThrottleMs = 0x16
    case longPressThreshold = 0x17
    case doubleClickMaxGap = 0x18
    case wheelSpeed = 0x1E
    case capabilityHigh = 0x1F
    case all = 0xFF

    public static let readOnlyFIDs: Set<UInt8> = [0x07, 0x08, 0x09, 0x0E, 0x0F, 0x1F]
}

public enum DPIPreset: UInt8, CaseIterable, Sendable, Equatable, Hashable, Codable {
    case dpi800 = 26
    case dpi1200 = 40
    case dpi1600 = 53
    case dpi2000 = 66
    case dpi2400 = 80

    public var dpiValue: Int {
        switch self {
        case .dpi800: return 800
        case .dpi1200: return 1200
        case .dpi1600: return 1600
        case .dpi2000: return 2000
        case .dpi2400: return 2400
        }
    }
}

public enum MicMode: UInt8, Sendable, Equatable, Hashable, Codable {
    case stop = 0
    case record = 1
    case voiceWithGreenBlink = 2
    case greenBlinkOnly = 3
}

public enum AgentLEDMode: UInt8, Sendable, Equatable, Hashable, Codable {
    case greenSolid = 0
    case yellowBlink3s = 1
    case yellowFastBlink = 2
    case greenBlinkThenSolid = 3
    case redBlink = 4
}

public enum SlotEventState: UInt8, Sendable, Equatable, Hashable, Codable {
    case click = 0
    case double = 1
    case long = 2
}

public enum SlotEventPhase: UInt8, Sendable, Equatable, Hashable, Codable {
    case trigger = 0
    case down = 1
    case up = 2
    case cancel = 3
}

public struct SlotStatusFlags: OptionSet, Sendable, Equatable, Hashable, Codable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let valid      = SlotStatusFlags(rawValue: 0x01)
    public static let downgraded = SlotStatusFlags(rawValue: 0x02)
    public static let hasParam   = SlotStatusFlags(rawValue: 0x04)
    public static let active     = SlotStatusFlags(rawValue: 0x08)
}

// MARK: - CRC-16/CCITT-FALSE & Hex Utilities

public enum ProtocolCRC {
    /// CRC-16/CCITT-FALSE: poly=0x1021, init=0xFFFF, refin=false, refout=false, xorout=0x0000.
    public static func crc16CCITTFALSE(_ bytes: some Sequence<UInt8>) -> UInt16 {
        var crc: UInt16 = 0xFFFF
        for byte in bytes {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 {
                if (crc & 0x8000) != 0 {
                    crc = (crc << 1) ^ 0x1021
                } else {
                    crc <<= 1
                }
            }
        }
        return crc
    }

    /// Computes CRC-16 over ascending `1...slotCount` slots (padded with `emptySlot`).
    public static func slotTableCRC16(
        _ slots: [SlotConfig],
        slotCount: Int = ProtocolConstants.defaultSlotCount
    ) -> UInt16 {
        let full = SlotConfig.padFullTable(slots, slotCount: slotCount)
        var buffer: [UInt8] = []
        buffer.reserveCapacity(slotCount * ProtocolConstants.slotPayloadLength)
        for slot in full {
            buffer.append(contentsOf: slot.encode())
        }
        return crc16CCITTFALSE(buffer)
    }
}

public enum HexCodec {
    public static func encode(_ bytes: some Sequence<UInt8>, separator: String = " ", uppercase: Bool = false) -> String {
        let format = uppercase ? "%02X" : "%02x"
        return bytes.map { String(format: format, $0) }.joined(separator: separator)
    }

    public static func decode(_ hex: String) throws -> [UInt8] {
        let cleaned = hex.filter { !$0.isWhitespace && $0 != ":" && $0 != "-" }
        guard cleaned.count % 2 == 0 else {
            throw CLIError.validation(
                subtype: "invalid_hex",
                message: "Hex string must have an even number of characters: \(hex)"
            )
        }
        var result: [UInt8] = []
        result.reserveCapacity(cleaned.count / 2)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<next], radix: 16) else {
                throw CLIError.validation(
                    subtype: "invalid_hex",
                    message: "Invalid hex byte '\(cleaned[idx..<next])' in '\(hex)'"
                )
            }
            result.append(byte)
            idx = next
        }
        return result
    }
}

// MARK: - Downlink Frame Builder (Host -> Device, write to 2b11)

public enum FrameBuilder {
    /// Generic 16-byte command frame: `[0x0A, LEN, CMD, params..., 0x00...]`, where `LEN = 2 + params.count`.
    public static func buildCommand(_ command: UInt8, params: [UInt8] = []) -> [UInt8] {
        precondition(params.count <= ProtocolConstants.frameLength - 3, "Command params exceed 13-byte frame payload")
        var frame = [UInt8](repeating: 0, count: ProtocolConstants.frameLength)
        frame[0] = ProtocolConstants.reportIDCommand
        frame[1] = UInt8(2 + params.count)
        frame[2] = command
        for (i, b) in params.enumerated() {
            frame[3 + i] = b
        }
        return frame
    }

    /// V01: `0xA0` status query.
    public static func statusQuery() -> [UInt8] {
        buildCommand(0xA0, params: [0x00, 0x00])
    }

    /// V02: `0xC5` set OS type (RAM-only, required on every connect).
    public static func setOS(_ os: OSType) -> [UInt8] {
        buildCommand(0xC5, params: [os.rawValue])
    }

    /// V03: `0xE7` slot protocol capability probe.
    public static func probeSlotProtocol() -> [UInt8] {
        buildCommand(0xE7)
    }

    /// V04: `0xE9` host identity announcement.
    public static func hostInfo(
        platform: HostPlatform = .macOS,
        version: (major: UInt8, minor: UInt8, patch: UInt8) = (1, 0, 0),
        connectionType: ConnectionType = .direct,
        flags: UInt8? = nil
    ) -> [UInt8] {
        buildCommand(0xE9, params: [
            platform.rawValue,
            version.major,
            version.minor,
            version.patch,
            connectionType.rawValue,
            flags ?? platform.defaultFlags,
        ])
    }

    /// V05: `0xED` read full 13B `SlotConfig`.
    public static func readSlot(_ slotID: UInt8) -> [UInt8] {
        buildCommand(0xED, params: [slotID])
    }

    /// V06: `0x13` pull slot status snapshot (`0x12`).
    public static func pullSlotStatus() -> [UInt8] {
        buildCommand(0x13, params: [0x00])
    }

    /// V07 / V08: `0xEC` sync window (unique 4-byte short frame).
    public static func syncWindow(active: Bool) -> [UInt8] {
        [ProtocolConstants.reportIDCommand, 0x03, 0xEC, active ? 0x01 : 0x00]
    }

    /// V09 / V10 / V11: `0xE6` single-slot persistent Flash write.
    public static func writeSingleSlot(_ slot: SlotConfig) -> [UInt8] {
        buildCommand(0xE6, params: slot.encode())
    }

    /// V12: `0xE5` transaction slot write.
    public static func writeTxnSlot(_ slot: SlotConfig) -> [UInt8] {
        buildCommand(0xE5, params: slot.encode())
    }

    /// V13: `0xEA` transaction begin.
    public static func txnBegin(
        txID: UInt8,
        slotCount: UInt8 = UInt8(ProtocolConstants.defaultSlotCount),
        generation: UInt16 = 1
    ) -> [UInt8] {
        buildCommand(0xEA, params: [
            txID,
            slotCount,
            UInt8(generation & 0xFF),
            UInt8((generation >> 8) & 0xFF),
        ])
    }

    /// V14: `0xEF` transaction commit (CRC16 little-endian).
    public static func txnCommit(
        txID: UInt8,
        slotCount: UInt8 = UInt8(ProtocolConstants.defaultSlotCount),
        crc16: UInt16
    ) -> [UInt8] {
        buildCommand(0xEF, params: [
            txID,
            slotCount,
            UInt8(crc16 & 0xFF),
            UInt8((crc16 >> 8) & 0xFF),
        ])
    }

    /// V15: `0xE1` read scalar field (`0xFF` for all standard fields; `0x1E` separately for wheel speed).
    public static func readField(_ fid: UInt8) -> [UInt8] {
        buildCommand(0xE1, params: [fid, 0x00])
    }

    public static func readField(_ fid: FieldID) -> [UInt8] {
        readField(fid.rawValue)
    }

    /// V16 / V17: `0xE0` write scalar field to Flash.
    public static func writeField(_ fid: UInt8, value: UInt8) -> [UInt8] {
        buildCommand(0xE0, params: [fid, value])
    }

    public static func writeField(_ fid: FieldID, value: UInt8) -> [UInt8] {
        writeField(fid.rawValue, value: value)
    }

    /// V18: `0xE2` reset scalar fields to factory defaults.
    public static func resetFieldsToFactory() -> [UInt8] {
        buildCommand(0xE2, params: [0x00])
    }

    /// V19: `0x22` set DPI index.
    public static func setDPI(_ index: UInt8) -> [UInt8] {
        buildCommand(0x22, params: [index])
    }

    /// V20: `0xC6` wheel reverse (natural scrolling).
    public static func setWheelReverse(_ enabled: Bool) -> [UInt8] {
        buildCommand(0xC6, params: [enabled ? 0x01 : 0x00])
    }

    /// V21: `0xC2` two-finger zoom toggle.
    public static func setTwoFingerZoom(_ enabled: Bool) -> [UInt8] {
        buildCommand(0xC2, params: [enabled ? 0x01 : 0x00])
    }

    /// V21: `0xC3` ground inertial scroll toggle.
    public static func setGroundInertia(_ enabled: Bool) -> [UInt8] {
        buildCommand(0xC3, params: [enabled ? 0x01 : 0x00])
    }

    /// V21: `0xC4` edge touch toggle.
    public static func setEdgeTouch(_ enabled: Bool) -> [UInt8] {
        buildCommand(0xC4, params: [enabled ? 0x01 : 0x00])
    }

    /// V21: `0xC7` air vertical inertial scroll toggle.
    public static func setAirInertia(_ enabled: Bool) -> [UInt8] {
        buildCommand(0xC7, params: [enabled ? 0x01 : 0x00])
    }

    /// V22: `0x27` mic / green LED control (Phase 2).
    public static func setMicMode(_ mode: MicMode) -> [UInt8] {
        buildCommand(0x27, params: [mode.rawValue])
    }

    /// V22: `0x28` agent LED state (Phase 2).
    public static func setAgentLED(_ mode: AgentLEDMode) -> [UInt8] {
        buildCommand(0x28, params: [mode.rawValue])
    }

    /// `0x46` per-slot voice hold (Phase 2).
    public static func setVoiceHold(slotID: UInt8, hold: Bool) -> [UInt8] {
        buildCommand(0x46, params: [slotID, hold ? 0x01 : 0x00])
    }

    /// `0xA1` request device to emit one HID key combination.
    public static func sendKey(modifiers: UInt8, hidUsage: UInt8) -> [UInt8] {
        buildCommand(0xA1, params: [modifiers, hidUsage])
    }
}

// MARK: - Uplink Frame Types (Device -> Host, notify on 2b10)

public struct DeviceStatusFrame: Sendable, Equatable, Hashable, Codable {
    public let features: UInt8
    public let isAirMode: Bool
    public let zoomEnabled: Bool
    public let edgeTouchEnabled: Bool
    public let wheelReverseEnabled: Bool
    public let capabilityHigh: UInt8
    public let battery: UInt8?
    public let dpiRaw: UInt8
    public let keyRaw: UInt8
    public let region: UInt8
    public let deviceType: UInt8
    public let capability: UInt8
    public let cfgLayoutVersion: UInt8
    public let mac: String

    public init(
        features: UInt8,
        capabilityHigh: UInt8,
        battery: UInt8?,
        dpiRaw: UInt8,
        keyRaw: UInt8,
        region: UInt8,
        deviceType: UInt8,
        capability: UInt8,
        cfgLayoutVersion: UInt8,
        mac: String
    ) {
        self.features = features
        self.isAirMode = (features & 0x01) != 0
        self.zoomEnabled = (features & 0x04) != 0
        self.edgeTouchEnabled = (features & 0x08) != 0
        self.wheelReverseEnabled = (features & 0x20) != 0
        self.capabilityHigh = capabilityHigh
        self.battery = battery
        self.dpiRaw = dpiRaw
        self.keyRaw = keyRaw
        self.region = region
        self.deviceType = deviceType
        self.capability = capability
        self.cfgLayoutVersion = cfgLayoutVersion
        self.mac = mac
    }
}

public struct DeviceInfoFrame: Sendable, Equatable, Hashable, Codable {
    public let modelRaw: UInt8
    public let model: DeviceModel?
    public let versionMajor: UInt8
    public let versionMinor: UInt8
    public let versionPatch: UInt8
    public let capabilities: DeviceCapabilities
    public let slotCount: UInt8

    public var versionString: String {
        "\(versionMajor).\(versionMinor).\(versionPatch)"
    }

    public init(
        modelRaw: UInt8,
        versionMajor: UInt8,
        versionMinor: UInt8,
        versionPatch: UInt8,
        capabilities: DeviceCapabilities,
        slotCount: UInt8
    ) {
        self.modelRaw = modelRaw
        self.model = DeviceModel(rawValue: modelRaw)
        self.versionMajor = versionMajor
        self.versionMinor = versionMinor
        self.versionPatch = versionPatch
        self.capabilities = capabilities
        self.slotCount = slotCount
    }
}

public struct SyncAckFrame: Sendable, Equatable, Hashable, Codable {
    public let active: Bool
    public init(active: Bool) { self.active = active }
}

public struct SlotReceiptFrame: Sendable, Equatable, Hashable, Codable {
    public let command: UInt8
    public let statusRaw: UInt8
    public let status: ReceiptStatus?
    public let errorRaw: UInt8
    public let error: ProtocolErrorCode?
    public let txID: UInt8
    public let slotID: UInt8

    public init(command: UInt8, statusRaw: UInt8, errorRaw: UInt8, txID: UInt8, slotID: UInt8) {
        self.command = command
        self.statusRaw = statusRaw
        self.status = ReceiptStatus(rawValue: statusRaw)
        self.errorRaw = errorRaw
        self.error = ProtocolErrorCode(rawValue: errorRaw)
        self.txID = txID
        self.slotID = slotID
    }
}

public struct HostFieldFrame: Sendable, Equatable, Hashable, Codable {
    public let fid: UInt8
    public let value: UInt8
    public let resultRaw: UInt8
    public let result: HostFieldResult?
    public let layoutVersion: UInt8

    public init(fid: UInt8, value: UInt8, resultRaw: UInt8, layoutVersion: UInt8) {
        self.fid = fid
        self.value = value
        self.resultRaw = resultRaw
        self.result = HostFieldResult(rawValue: resultRaw)
        self.layoutVersion = layoutVersion
    }
}

public struct SlotStatusEntry: Sendable, Equatable, Hashable, Codable {
    public let slotID: UInt8
    public let clickCode: UInt8
    public let flags: SlotStatusFlags

    public init(slotID: UInt8, clickCode: UInt8, flags: SlotStatusFlags) {
        self.slotID = slotID
        self.clickCode = clickCode
        self.flags = flags
    }
}

public struct SlotStatusFrame: Sendable, Equatable, Hashable, Codable {
    public let startSlot: UInt8
    public let count: UInt8
    public let entries: [SlotStatusEntry]

    public init(startSlot: UInt8, count: UInt8, entries: [SlotStatusEntry]) {
        self.startSlot = startSlot
        self.count = count
        self.entries = entries
    }
}

public struct SlotEventFrame: Sendable, Equatable, Hashable, Codable {
    public let slotID: UInt8
    public let stateRaw: UInt8
    public let state: SlotEventState?
    public let phaseRaw: UInt8
    public let phase: SlotEventPhase?
    public let actionCode: UInt8
    public let param1: UInt8
    public let param2: UInt8

    public init(
        slotID: UInt8,
        stateRaw: UInt8,
        phaseRaw: UInt8,
        actionCode: UInt8,
        param1: UInt8,
        param2: UInt8
    ) {
        self.slotID = slotID
        self.stateRaw = stateRaw
        self.state = SlotEventState(rawValue: stateRaw)
        self.phaseRaw = phaseRaw
        self.phase = SlotEventPhase(rawValue: phaseRaw)
        self.actionCode = actionCode
        self.param1 = param1
        self.param2 = param2
    }
}

public enum UplinkFrame: Sendable, Equatable, Hashable {
    case slotReadback(SlotConfig)
    case deviceInfo(DeviceInfoFrame)
    case deviceStatus(DeviceStatusFrame)
    case syncAck(SyncAckFrame)
    case slotReceipt(SlotReceiptFrame)
    case hostField(HostFieldFrame)
    case slotStatus(SlotStatusFrame)
    case slotEvent(SlotEventFrame)
    case legacyEvent(reportID: UInt8, raw: [UInt8])
    case unknown(raw: [UInt8])
}

// MARK: - 9-Level Priority Uplink Frame Parser

public enum FrameParser {
    /// Splits concatenated notification payload into 16-byte frames.
    public static func splitFrames(_ data: Data) -> [[UInt8]] {
        splitFrames([UInt8](data))
    }

    public static func splitFrames(_ bytes: [UInt8]) -> [[UInt8]] {
        let count = bytes.count / ProtocolConstants.frameLength
        guard count > 0 else { return [] }
        var frames: [[UInt8]] = []
        frames.reserveCapacity(count)
        for i in 0..<count {
            let start = i * ProtocolConstants.frameLength
            frames.append(Array(bytes[start..<(start + ProtocolConstants.frameLength)]))
        }
        return frames
    }

    public static func parseAll(_ data: Data) throws -> [UplinkFrame] {
        try splitFrames(data).map(parse)
    }

    /// Parses a single 16-byte uplink frame strictly following the 9-level dispatch priority in `protocol.md` §2.2.
    public static func parse(_ frame: [UInt8]) throws -> UplinkFrame {
        guard frame.count == ProtocolConstants.frameLength else {
            throw CLIError.bleIO(
                subtype: "invalid_frame_length",
                message: "Expected 16-byte uplink frame, got \(frame.count) bytes."
            )
        }

        // Priority 1: 0A 0F ED -> SlotConfig readback
        if frame[0] == 0x0A && frame[1] == 0x0F && frame[2] == 0xED {
            let slot = try SlotConfig.decode(Array(frame[3..<16]))
            return .slotReadback(slot)
        }

        // Priority 2: 0A .. E8 -> Device info frame
        if frame[0] == 0x0A && frame[2] == 0xE8 {
            let capsRaw =
                UInt32(frame[7])
                | (UInt32(frame[8]) << 8)
                | (UInt32(frame[9]) << 16)
                | (UInt32(frame[10]) << 24)
            return .deviceInfo(DeviceInfoFrame(
                modelRaw: frame[3],
                versionMajor: frame[4],
                versionMinor: frame[5],
                versionPatch: frame[6],
                capabilities: DeviceCapabilities(rawValue: capsRaw),
                slotCount: frame[11]
            ))
        }

        // Priority 3: 0A .. -> Device status frame
        if frame[0] == 0x0A {
            let mac = HexCodec.encode(frame[10..<16], separator: "", uppercase: true)
            let battery: UInt8? = frame[3] <= 100 ? frame[3] : nil
            return .deviceStatus(DeviceStatusFrame(
                features: frame[1],
                capabilityHigh: frame[2],
                battery: battery,
                dpiRaw: frame[4],
                keyRaw: frame[5],
                region: frame[6],
                deviceType: frame[7],
                capability: frame[8],
                cfgLayoutVersion: frame[9],
                mac: mac
            ))
        }

        // Priority 4: 0C EC 02 -> Sync window ack
        if frame[0] == 0x0C && frame[1] == 0xEC && frame[2] == 0x02 {
            return .syncAck(SyncAckFrame(active: frame[5] != 0))
        }

        // Priority 5: 0C [>= 0xE0] -> Slot protocol / transaction receipt
        if frame[0] == 0x0C && frame[1] >= 0xE0 {
            return .slotReceipt(SlotReceiptFrame(
                command: frame[1],
                statusRaw: frame[2],
                errorRaw: frame[3],
                txID: frame[4],
                slotID: frame[5]
            ))
        }

        // Priority 6: 0C [< 0xE0] -> Scalar host field readback / write ack
        if frame[0] == 0x0C && frame[1] < 0xE0 {
            return .hostField(HostFieldFrame(
                fid: frame[1],
                value: frame[2],
                resultRaw: frame[3],
                layoutVersion: frame[4]
            ))
        }

        // Priority 7: 12 -> Slot status snapshot
        if frame[0] == 0x12 {
            let startSlot = frame[2]
            let count = frame[3]
            let entryCount = min(Int(count), 4)
            var entries: [SlotStatusEntry] = []
            entries.reserveCapacity(entryCount)
            for i in 0..<entryCount {
                let offset = 4 + i * 3
                entries.append(SlotStatusEntry(
                    slotID: frame[offset],
                    clickCode: frame[offset + 1],
                    flags: SlotStatusFlags(rawValue: frame[offset + 2])
                ))
            }
            return .slotStatus(SlotStatusFrame(
                startSlot: startSlot,
                count: count,
                entries: entries
            ))
        }

        // Priority 8: EB -> Unified slot action event
        if frame[0] == 0xEB {
            return .slotEvent(SlotEventFrame(
                slotID: frame[3],
                stateRaw: frame[4] & 0x03,
                phaseRaw: frame[5],
                actionCode: frame[6],
                param1: frame[7],
                param2: frame[8]
            ))
        }

        // Priority 9: 10 / 0F / 11 -> Legacy air/touch/action events
        if frame[0] == 0x10 || frame[0] == 0x0F || frame[0] == 0x11 {
            return .legacyEvent(reportID: frame[0], raw: frame)
        }

        return .unknown(raw: frame)
    }
}
