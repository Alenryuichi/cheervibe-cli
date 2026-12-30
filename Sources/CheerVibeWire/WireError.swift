import Foundation

// MARK: - Target Profile Platform

public enum ProfilePlatform: String, Sendable, Equatable, Hashable, Codable {
    case macos
    case windows
    case linux
}

// MARK: - Semantic Exit Codes (`cli-spec.md` §3.3)

public enum CLIExitCode: Int32, Sendable, Equatable, Hashable, Codable {
    case success = 0
    case internalError = 1
    case validationError = 2
    case environmentError = 3
    case ioOrVerifyError = 4
    case incompatibleOrUnimplemented = 5
    case confirmationRequired = 10
}

// MARK: - Sendable JSONValue

public enum JSONValue: Sendable, Equatable, Hashable, Codable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([JSONValue].self) {
            self = .array(arr)
        } else if let obj = try? container.decode([String: JSONValue].self) {
            self = .object(obj)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let b):
            try container.encode(b)
        case .int(let i):
            try container.encode(i)
        case .double(let d):
            try container.encode(d)
        case .string(let s):
            try container.encode(s)
        case .array(let arr):
            try container.encode(arr)
        case .object(let obj):
            try container.encode(obj)
        }
    }
}

// MARK: - Structured CLIError

public struct CLIError: Error, LocalizedError, Sendable, Equatable {
    public let exitCode: CLIExitCode
    public let type: String
    public let subtype: String
    public let code: Int
    public let message: String
    public let hint: String?
    public let risk: String?
    public let action: String?
    public let details: [String: JSONValue]?

    public var errorDescription: String? { message }

    public init(
        exitCode: CLIExitCode,
        type: String,
        subtype: String,
        code: Int,
        message: String,
        hint: String? = nil,
        risk: String? = nil,
        action: String? = nil,
        details: [String: JSONValue]? = nil
    ) {
        self.exitCode = exitCode
        self.type = type
        self.subtype = subtype
        self.code = code
        self.message = message
        self.hint = hint
        self.risk = risk
        self.action = action
        self.details = details
    }

    public static func internalError(message: String, details: [String: JSONValue]? = nil) -> CLIError {
        CLIError(exitCode: .internalError, type: "internal", subtype: "unexpected_error", code: 1000, message: message, details: details)
    }

    public static func validation(
        subtype: String = "invalid_argument",
        message: String,
        hint: String? = nil,
        details: [String: JSONValue]? = nil
    ) -> CLIError {
        CLIError(exitCode: .validationError, type: "validation", subtype: subtype, code: 2001, message: message, hint: hint, details: details)
    }

    public static func capabilityUnsupported(capability: String, message: String) -> CLIError {
        CLIError(
            exitCode: .validationError,
            type: "validation",
            subtype: "capability_unsupported",
            code: 2003,
            message: message,
            details: ["capability": .string(capability)]
        )
    }

    public static func deviceBusyByOfficialApp(lockFile: String, pid: Int?) -> CLIError {
        var details: [String: JSONValue] = ["lock_file": .string(lockFile)]
        if let pid { details["pid"] = .int(pid) }
        let pidDesc = pid.map { " (pid \($0))" } ?? ""
        return CLIError(
            exitCode: .environmentError,
            type: "ble_conflict",
            subtype: "device_busy_by_official_app",
            code: 3002,
            message: "Official CheerVibe.app is running and holds app.lock\(pidDesc).",
            hint: "Quit CheerVibe.app first, then re-run the command.",
            details: details
        )
    }

    public static func blePermissionDenied(message: String) -> CLIError {
        CLIError(
            exitCode: .environmentError,
            type: "ble_permission",
            subtype: "bluetooth_unauthorized",
            code: 3001,
            message: message,
            hint: "Grant Bluetooth access in System Settings -> Privacy & Security -> Bluetooth."
        )
    }

    public static func deviceNotFound(message: String = "No connected CheerVibe device found.") -> CLIError {
        CLIError(
            exitCode: .environmentError,
            type: "device_not_found",
            subtype: "no_connected_device",
            code: 3003,
            message: message,
            hint: "Wake the mouse and ensure it is paired & connected in macOS Bluetooth Settings."
        )
    }

    public static func blePairingMICFailure() -> CLIError {
        CLIError(
            exitCode: .environmentError,
            type: "ble_pairing_mic_failure",
            subtype: "mic_failure_code_31",
            code: 3031,
            message: "CoreBluetooth reported CBInternalErrorDomain Code=31 (MIC failure).",
            hint: "Forget the device in macOS Bluetooth Settings and pair it again."
        )
    }

    public static func bleIO(
        subtype: String = "ble_io_error",
        message: String,
        hint: String? = nil,
        details: [String: JSONValue]? = nil
    ) -> CLIError {
        CLIError(exitCode: .ioOrVerifyError, type: "ble_io", subtype: subtype, code: 4001, message: message, hint: hint, details: details)
    }

    public static func firmwareRejected(
        command: UInt8,
        error: ProtocolErrorCode?,
        rawError: UInt8,
        slotID: UInt8? = nil
    ) -> CLIError {
        var details: [String: JSONValue] = [
            "command": .string(String(format: "0x%02X", command)),
            "error_code": .int(Int(rawError)),
        ]
        if let slotID { details["slot_id"] = .int(Int(slotID)) }
        let errName = error.map { "\($0)" } ?? "unknown(\(rawError))"
        return CLIError(
            exitCode: .ioOrVerifyError,
            type: "firmware_rejected",
            subtype: errName,
            code: 4002,
            message: "Firmware rejected command 0x\(String(format: "%02X", command)) with \(errName).",
            details: details
        )
    }

    public static func verifyMismatch(message: String, details: [String: JSONValue]? = nil, hint: String? = nil) -> CLIError {
        CLIError(
            exitCode: .ioOrVerifyError,
            type: "verify_mismatch",
            subtype: "read_after_write_mismatch",
            code: 4003,
            message: message,
            hint: hint,
            details: details
        )
    }

    public static func protocolIncompatible(message: String) -> CLIError {
        CLIError(exitCode: .incompatibleOrUnimplemented, type: "protocol_incompatible", subtype: "unsupported_protocol_version", code: 5001, message: message)
    }

    public static func notImplementedPhase2(command: String) -> CLIError {
        CLIError(
            exitCode: .incompatibleOrUnimplemented,
            type: "not_implemented",
            subtype: "not_implemented_phase2",
            code: 5002,
            message: "Command '\(command)' is reserved for Phase 2 (cvd daemon).",
            hint: "See docs/audio-daemon-spec.md for Phase 2 daemon roadmap."
        )
    }

    public static func confirmationRequired(
        action: String,
        risk: String = "high-risk-write",
        hint: String = "Re-run with --yes after explicit user confirmation."
    ) -> CLIError {
        CLIError(
            exitCode: .confirmationRequired,
            type: "confirmation",
            subtype: "confirmation_required",
            code: 10001,
            message: "High-risk operation '\(action)' requires explicit confirmation (--yes).",
            hint: hint,
            risk: risk,
            action: action
        )
    }

    public func toEnvelope(command: String) -> ErrorEnvelope {
        ErrorEnvelope(
            command: command,
            error: ErrorBody(
                type: type,
                subtype: subtype,
                code: code,
                message: message,
                hint: hint,
                risk: risk,
                action: action,
                details: details
            )
        )
    }
}

// MARK: - lark-cli Style JSON Envelopes (`cli-spec.md` §3.1 & §3.2)

public struct DeviceSummary: Sendable, Equatable, Hashable, Codable {
    public let name: String
    public let uuid: String
    public let model: String?
    public let firmware: String?
    public let protocolVersion: String?
    public let channel: Int?

    public init(
        name: String,
        uuid: String,
        model: String? = nil,
        firmware: String? = nil,
        protocolVersion: String? = nil,
        channel: Int? = nil
    ) {
        self.name = name
        self.uuid = uuid
        self.model = model
        self.firmware = firmware
        self.protocolVersion = protocolVersion
        self.channel = channel
    }

    enum CodingKeys: String, CodingKey {
        case name
        case uuid
        case model
        case firmware
        case protocolVersion = "protocol"
        case channel
    }
}

public struct EnvelopeMeta: Sendable, Equatable, Hashable, Codable {
    public let durationMs: Int
    public let transport: String

    public init(durationMs: Int, transport: String = "direct_ble") {
        self.durationMs = durationMs
        self.transport = transport
    }

    enum CodingKeys: String, CodingKey {
        case durationMs = "duration_ms"
        case transport
    }
}

/// Written strictly to `stdout` on exit 0.
public struct SuccessEnvelope<DataPayload: Encodable & Sendable>: Encodable, Sendable {
    public let ok: Bool
    public let command: String
    public let device: DeviceSummary?
    public let data: DataPayload
    public let meta: EnvelopeMeta?

    public init(
        command: String,
        device: DeviceSummary? = nil,
        data: DataPayload,
        meta: EnvelopeMeta? = nil
    ) {
        self.ok = true
        self.command = command
        self.device = device
        self.data = data
        self.meta = meta
    }
}

public struct ErrorBody: Sendable, Equatable, Codable {
    public let type: String
    public let subtype: String
    public let code: Int
    public let message: String
    public let hint: String?
    public let risk: String?
    public let action: String?
    public let details: [String: JSONValue]?

    public init(
        type: String,
        subtype: String,
        code: Int,
        message: String,
        hint: String? = nil,
        risk: String? = nil,
        action: String? = nil,
        details: [String: JSONValue]? = nil
    ) {
        self.type = type
        self.subtype = subtype
        self.code = code
        self.message = message
        self.hint = hint
        self.risk = risk
        self.action = action
        self.details = details
    }
}

/// Written strictly to `stderr` on non-zero exit.
public struct ErrorEnvelope: Sendable, Equatable, Codable {
    public let ok: Bool
    public let command: String
    public let error: ErrorBody

    public init(command: String, error: ErrorBody) {
        self.ok = false
        self.command = command
        self.error = error
    }
}

public enum EnvelopeCodec {
    public static func encodeJSON<T: Encodable>(_ value: T, pretty: Bool = true) throws -> String {
        let encoder = JSONEncoder()
        var formatting: JSONEncoder.OutputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if pretty {
            formatting.insert(.prettyPrinted)
        }
        encoder.outputFormatting = formatting
        let data = try encoder.encode(value)
        guard let str = String(data: data, encoding: .utf8) else {
            throw CLIError.internalError(message: "Failed to decode UTF-8 JSON output.")
        }
        return str
    }
}
