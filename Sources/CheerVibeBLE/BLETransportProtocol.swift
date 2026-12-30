import CheerVibeCore
import Foundation

// MARK: - Bluetooth Environment Status Types

public enum BLEAuthorizationStatus: String, Sendable, Equatable, Hashable, Codable {
    case notDetermined = "not_determined"
    case restricted = "restricted"
    case denied = "denied"
    case allowedAlways = "allowed_always"
    case unknown = "unknown"
}

public enum BLEPowerState: String, Sendable, Equatable, Hashable, Codable {
    case unknown = "unknown"
    case resetting = "resetting"
    case unsupported = "unsupported"
    case unauthorized = "unauthorized"
    case poweredOff = "powered_off"
    case poweredOn = "powered_on"
}

public struct DiscoveredDevice: Sendable, Equatable, Hashable, Codable {
    public let uuid: String
    public let name: String
    public let channel: Int?
    public let rssi: Int?
    public let isConnectedToSystem: Bool

    public init(
        uuid: String,
        name: String,
        channel: Int? = nil,
        rssi: Int? = nil,
        isConnectedToSystem: Bool = true
    ) {
        self.uuid = uuid
        self.name = name
        self.channel = channel ?? Self.inferChannel(from: name)
        self.rssi = rssi
        self.isConnectedToSystem = isConnectedToSystem
    }

    enum CodingKeys: String, CodingKey {
        case uuid
        case name
        case channel
        case rssi
        case isConnectedToSystem = "is_connected_to_system"
    }

    /// Infers Bluetooth channel `1..3` from typical broadcast names like `CheerVibe_1` or `CheerDots2_2`.
    public static func inferChannel(from name: String) -> Int? {
        guard let lastUnderscore = name.lastIndex(of: "_") else { return nil }
        let suffix = name[name.index(after: lastUnderscore)...]
        guard let num = Int(suffix), (1...3).contains(num) else { return nil }
        return num
    }
}

public struct DeviceInfoMetadata: Sendable, Equatable, Hashable, Codable {
    public let modelNumber: String?
    public let serialNumber: String?
    public let firmwareRevision: String?
    public let softwareRevision: String?
    public let gapName: String?
    public let batteryLevel: UInt8?

    public init(
        modelNumber: String? = nil,
        serialNumber: String? = nil,
        firmwareRevision: String? = nil,
        softwareRevision: String? = nil,
        gapName: String? = nil,
        batteryLevel: UInt8? = nil
    ) {
        self.modelNumber = modelNumber
        self.serialNumber = serialNumber
        self.firmwareRevision = firmwareRevision
        self.softwareRevision = softwareRevision
        self.gapName = gapName
        self.batteryLevel = batteryLevel
    }

    enum CodingKeys: String, CodingKey {
        case modelNumber = "model"
        case serialNumber = "serial"
        case firmwareRevision = "firmware"
        case softwareRevision = "software_revision"
        case gapName = "gap_name"
        case batteryLevel = "battery_level"
    }

    /// Normalizes GATT `0x2A28` (e.g. `V0.3.3`) into display protocol string (e.g. `V3.3`) per `protocol.md` §3.1.
    public var normalizedProtocolVersion: String? {
        guard let raw = softwareRevision?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        var stripped = raw
        if stripped.hasPrefix("V") || stripped.hasPrefix("v") {
            stripped = String(stripped.dropFirst())
        }
        if stripped.hasPrefix("0.") {
            stripped = String(stripped.dropFirst(2))
        }
        return "V\(stripped)"
    }

    /// Extracts major protocol version integer from normalized version (e.g. `V3.3` -> `3`).
    public var protocolMajorVersion: Int? {
        guard let norm = normalizedProtocolVersion else { return nil }
        let body = norm.hasPrefix("V") ? String(norm.dropFirst()) : norm
        guard let firstPart = body.split(separator: ".").first else { return nil }
        return Int(firstPart)
    }
}

// MARK: - BLE Error Classifier

public enum BLEErrorClassifier {
    /// Detects CoreBluetooth `CBInternalErrorDomain Code=31 (MIC failure)` indicating stale pairing LTK.
    public static func isMICFailure(_ error: Error) -> Bool {
        if let cliError = error as? CLIError {
            return cliError.type == "ble_pairing_mic_failure" || cliError.code == 3031
        }
        let nsError = error as NSError
        if nsError.domain == "CBInternalErrorDomain" && nsError.code == 31 {
            return true
        }
        let desc = nsError.localizedDescription.lowercased()
        if desc.contains("mic failure") {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMICFailure(underlying)
        }
        return false
    }

    /// Maps a CoreBluetooth / transport error into a structured `CLIError`.
    public static func mapError(_ error: Error, context: String) -> CLIError {
        if let cliError = error as? CLIError {
            return cliError
        }
        if isMICFailure(error) {
            return .blePairingMICFailure()
        }
        let nsError = error as NSError
        return .bleIO(
            subtype: "corebluetooth_error",
            message: "\(context): \(nsError.localizedDescription)",
            details: [
                "domain": .string(nsError.domain),
                "code": .int(nsError.code),
            ]
        )
    }
}

// MARK: - Mockable Transport Protocol

/// Abstraction over a connected CheerVibe BLE link (implemented by `CoreBluetoothTransport` and test mocks).
public protocol CheerVibeTransport: Sendable {
    /// Basic descriptor of the connected peripheral.
    var device: DiscoveredDevice { get }

    /// Stream of parsed 16-byte uplink frames received from `...2b10`.
    /// Terminates with `CLIError.blePairingMICFailure()` if Code=31 MIC failure occurs.
    var frameStream: AsyncThrowingStream<UplinkFrame, Error> { get }

    /// Whether the transport currently believes the BLE link is open.
    var isConnected: Bool { get async }

    /// Reads DIS (`0x2A24/25/26/28`), GAP name (`0x2A00`), and battery level (`0x2A19`).
    func readDeviceInfo() async throws -> DeviceInfoMetadata

    /// Writes a downlink command frame (16B or 4B `0xEC`) to `...2b11` using `.withoutResponse`.
    func writeFrame(_ frame: [UInt8]) async throws

    /// Gracefully disconnects and releases delegate/resources without reconnect loops.
    func disconnect() async
}
