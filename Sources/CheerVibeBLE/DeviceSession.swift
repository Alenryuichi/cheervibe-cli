import AppKit
import CheerVibeCore
import Darwin
import Foundation

// MARK: - Official CheerVibe.app Mutual-Exclusion Guard

public struct OfficialAppStatus: Sendable, Equatable, Codable {
    public let isRunning: Bool
    public let pid: Int?
    public let lockFileExists: Bool
    public let lockFilePath: String

    public init(isRunning: Bool, pid: Int?, lockFileExists: Bool, lockFilePath: String) {
        self.isRunning = isRunning
        self.pid = pid
        self.lockFileExists = lockFileExists
        self.lockFilePath = lockFilePath
    }

    enum CodingKeys: String, CodingKey {
        case isRunning = "is_running"
        case pid
        case lockFileExists = "lock_file_exists"
        case lockFilePath = "lock_file_path"
    }
}

public protocol OfficialAppChecking: Sendable {
    func inspect() -> OfficialAppStatus
}

/// Checks both `~/Library/Application Support/CheerVibe/app.lock` and running `CheerVibe` processes.
public struct SystemOfficialAppChecker: OfficialAppChecking {
    public let lockFilePath: String

    public static var defaultLockFilePath: String {
        (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Application Support/CheerVibe/app.lock")
    }

    public init(lockFilePath: String? = nil) {
        self.lockFilePath = lockFilePath ?? Self.defaultLockFilePath
    }

    public func inspect() -> OfficialAppStatus {
        let fm = FileManager.default
        let lockExists = fm.fileExists(atPath: lockFilePath)
        var lockPID: Int? = nil

        if lockExists, let content = try? String(contentsOfFile: lockFilePath, encoding: .utf8) {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = Int(trimmed) {
                lockPID = parsed
            } else if let data = trimmed.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let pid = obj["pid"] as? Int
            {
                lockPID = pid
            }
        }

        // Check if PID from lock file is alive.
        let lockPIDAlive: Bool = {
            guard let pid = lockPID, pid > 0 else { return false }
            return Darwin.kill(pid_t(pid), 0) == 0 || errno == EPERM
        }()

        // Also inspect running macOS GUI apps for `CheerVibe.app`.
        let runningAppPID = findRunningOfficialAppPID()
        let effectivePID = runningAppPID ?? (lockPIDAlive ? lockPID : nil)
        let isRunning = (runningAppPID != nil) || lockPIDAlive || lockExists

        return OfficialAppStatus(
            isRunning: isRunning,
            pid: effectivePID ?? lockPID,
            lockFileExists: lockExists,
            lockFilePath: lockFilePath
        )
    }

    private func findRunningOfficialAppPID() -> Int? {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        for app in NSWorkspace.shared.runningApplications {
            if app.processIdentifier == selfPID { continue }
            if Self.matchesOfficialApp(
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName,
                executableName: app.executableURL?.lastPathComponent
            ) {
                return Int(app.processIdentifier)
            }
        }
        return nil
    }

    public static func matchesOfficialApp(
        bundleIdentifier: String?,
        localizedName: String?,
        executableName: String?
    ) -> Bool {
        let name = localizedName?.lowercased() ?? ""
        let bundle = bundleIdentifier?.lowercased() ?? ""
        let execName = executableName?.lowercased() ?? ""
        let ownBundles: Set<String> = [
            "com.cheervibe.daemon",
            "com.cheervibe.cvd",
            "com.cheervibe.cli",
        ]
        if ownBundles.contains(bundle) || execName == "cv" || execName == "cvd" {
            return false
        }
        return execName == "cheervibe"
            || name == "cheervibe"
            || bundle.contains("cheervibe")
            || bundle.contains("cheerdots")
    }
}

// MARK: - Session Timing & Result Models

public struct SessionTiming: Sendable, Equatable {
    public var e5IntervalNs: UInt64
    public var e0IntervalNs: UInt64
    public var paramCmdIntervalNs: UInt64
    public var readSlotIntervalNs: UInt64
    public var e1CollectIdleNs: UInt64
    public var a0SnapshotIdleNs: UInt64
    public var c5SettleNs: UInt64
    public var frameTimeoutSeconds: TimeInterval
    public var singleSlotTimeoutSeconds: TimeInterval
    public var txnCommitTimeoutSeconds: TimeInterval
    public var syncWindowTimeoutSeconds: TimeInterval
    public var singleSlotBusyRetryNs: UInt64
    public var txnCommitBusyRetryNs: UInt64

    /// Protocol-compliant production timings (`protocol.md` §1 & §4, `cli-spec.md` §8).
    public static let production = SessionTiming(
        e5IntervalNs: 15_000_000,               // >= 15ms (>= 12ms spec)
        e0IntervalNs: 120_000_000,              // >= 120ms Flash write pacing
        paramCmdIntervalNs: 40_000_000,         // >= 40ms dedicated param frames
        readSlotIntervalNs: 30_000_000,         // >= 30ms between 0xED reads
        e1CollectIdleNs: 450_000_000,           // 450ms idle window for slow BLE sniff (~300-350ms) 0xE1 FF burst
        a0SnapshotIdleNs: 220_000_000,          // 220ms idle window for 9x 0x12 snapshots
        c5SettleNs: 25_000_000,                 // 25ms after 0xC5 (no receipt)
        frameTimeoutSeconds: 2.0,
        singleSlotTimeoutSeconds: 3.0,          // >= 3.0s for 0xE6 Flash commit
        txnCommitTimeoutSeconds: 3.5,           // >= 3.0s for 0xEF Flash commit after intermediate receipts
        syncWindowTimeoutSeconds: 0.25,         // 200-250ms for 0xEC ack
        singleSlotBusyRetryNs: 150_000_000,     // 150ms backoff on 0xE6 BUSY
        txnCommitBusyRetryNs: 600_000_000       // 0.6s backoff on 0xEF BUSY
    )

    /// Fast timings for deterministic mock unit tests.
    public static let fastForTesting = SessionTiming(
        e5IntervalNs: 0,
        e0IntervalNs: 0,
        paramCmdIntervalNs: 0,
        readSlotIntervalNs: 0,
        e1CollectIdleNs: 30_000_000,
        a0SnapshotIdleNs: 30_000_000,
        c5SettleNs: 0,
        frameTimeoutSeconds: 1.0,
        singleSlotTimeoutSeconds: 1.0,
        txnCommitTimeoutSeconds: 1.0,
        syncWindowTimeoutSeconds: 0.1,
        singleSlotBusyRetryNs: 5_000_000,
        txnCommitBusyRetryNs: 5_000_000
    )

    public init(
        e5IntervalNs: UInt64,
        e0IntervalNs: UInt64,
        paramCmdIntervalNs: UInt64,
        readSlotIntervalNs: UInt64,
        e1CollectIdleNs: UInt64,
        a0SnapshotIdleNs: UInt64,
        c5SettleNs: UInt64,
        frameTimeoutSeconds: TimeInterval,
        singleSlotTimeoutSeconds: TimeInterval,
        txnCommitTimeoutSeconds: TimeInterval = 3.5,
        syncWindowTimeoutSeconds: TimeInterval,
        singleSlotBusyRetryNs: UInt64,
        txnCommitBusyRetryNs: UInt64
    ) {
        self.e5IntervalNs = e5IntervalNs
        self.e0IntervalNs = e0IntervalNs
        self.paramCmdIntervalNs = paramCmdIntervalNs
        self.readSlotIntervalNs = readSlotIntervalNs
        self.e1CollectIdleNs = e1CollectIdleNs
        self.a0SnapshotIdleNs = a0SnapshotIdleNs
        self.c5SettleNs = c5SettleNs
        self.frameTimeoutSeconds = frameTimeoutSeconds
        self.singleSlotTimeoutSeconds = singleSlotTimeoutSeconds
        self.txnCommitTimeoutSeconds = txnCommitTimeoutSeconds
        self.syncWindowTimeoutSeconds = syncWindowTimeoutSeconds
        self.singleSlotBusyRetryNs = singleSlotBusyRetryNs
        self.txnCommitBusyRetryNs = txnCommitBusyRetryNs
    }
}

public struct HandshakeResult: Sendable, Equatable {
    public let deviceSummary: DeviceSummary
    public let metadata: DeviceInfoMetadata
    public let status: DeviceStatusFrame
    public let devInfo: DeviceInfoFrame
    public let slotSnapshots: [SlotStatusEntry]
}

public struct DeviceDumpResult: Sendable, Equatable {
    public let handshake: HandshakeResult
    public let snapshot: DeviceStateSnapshot
    public let rawFields: [UInt8: HostFieldFrame]
    public let dpiMax: Int?
}

public struct VerifyMismatch: Sendable, Equatable, Codable {
    public let target: String
    public let slotID: UInt8?
    public let expected: String
    public let actual: String

    public init(target: String, slotID: UInt8? = nil, expected: String, actual: String) {
        self.target = target
        self.slotID = slotID
        self.expected = expected
        self.actual = actual
    }

    enum CodingKeys: String, CodingKey {
        case target
        case slotID = "slot_id"
        case expected
        case actual
    }

    public func toJSONValue() -> JSONValue {
        var obj: [String: JSONValue] = [
            "target": .string(target),
            "expected": .string(expected),
            "actual": .string(actual),
        ]
        if let slotID {
            obj["slot_id"] = .int(Int(slotID))
        }
        return .object(obj)
    }
}

public struct ApplyOptions: Sendable, Equatable {
    public var dryRun: Bool
    public var forcedMode: SlotWriteMode?
    public var allowHostActions: Bool
    public var backup: Bool
    public var backupDirectory: URL?
    public var verify: Bool
    public var maxVerifyRetries: Int

    public init(
        dryRun: Bool = false,
        forcedMode: SlotWriteMode? = nil,
        allowHostActions: Bool = false,
        backup: Bool = true,
        backupDirectory: URL? = nil,
        verify: Bool = true,
        maxVerifyRetries: Int = 2
    ) {
        self.dryRun = dryRun
        self.forcedMode = forcedMode
        self.allowHostActions = allowHostActions
        self.backup = backup
        self.backupDirectory = backupDirectory
        self.verify = verify
        self.maxVerifyRetries = maxVerifyRetries
    }
}

public struct ApplyResult: Sendable, Equatable, Codable {
    public let mode: SlotWriteMode
    public let dryRun: Bool
    public let backupPath: String?
    public let changedParams: [String]
    public let changedSlots: [UInt8]
    public let verified: Bool
    public let verifyRetriesUsed: Int
    public let mismatches: [VerifyMismatch]

    enum CodingKeys: String, CodingKey {
        case mode
        case dryRun = "dry_run"
        case backupPath = "backup_path"
        case changedParams = "changed_params"
        case changedSlots = "changed_slots"
        case verified
        case verifyRetriesUsed = "verify_retries_used"
        case mismatches
    }
}

// MARK: - Buffered Frame Mailbox (Lossless Single-Consumer Dispatcher)

private actor FrameMailbox {
    private struct Waiter {
        let id: UUID
        let predicate: @Sendable (UplinkFrame) -> Bool
        let continuation: CheckedContinuation<UplinkFrame, Error>
    }

    private var buffer: [UplinkFrame] = []
    private var waiters: [Waiter] = []
    private var terminalError: Error?
    private var finished = false
    private var pumpTask: Task<Void, Never>?

    func start(stream: AsyncThrowingStream<UplinkFrame, Error>) {
        guard pumpTask == nil else { return }
        pumpTask = Task {
            do {
                for try await frame in stream {
                    self.enqueue(frame)
                }
                self.markFinished(error: nil)
            } catch {
                self.markFinished(error: BLEErrorClassifier.mapError(error, context: "BLE notify stream error"))
            }
        }
    }

    func stop() {
        pumpTask?.cancel()
        pumpTask = nil
        markFinished(error: nil)
    }

    private func enqueue(_ frame: UplinkFrame) {
        if let idx = waiters.firstIndex(where: { $0.predicate(frame) }) {
            let waiter = waiters.remove(at: idx)
            waiter.continuation.resume(returning: frame)
        } else {
            buffer.append(frame)
        }
    }

    private func markFinished(error: Error?) {
        finished = true
        if let error, terminalError == nil {
            terminalError = error
        }
        let pending = waiters
        waiters.removeAll()
        let err = terminalError ?? CLIError.bleIO(subtype: "stream_closed", message: "BLE notification stream closed.")
        for waiter in pending {
            waiter.continuation.resume(throwing: err)
        }
    }

    func checkTerminalError() throws {
        if let terminalError {
            throw terminalError
        }
    }

    /// Pops the first buffered frame matching `predicate`, if already arrived.
    func popBuffered(matching predicate: @Sendable (UplinkFrame) -> Bool) throws -> UplinkFrame? {
        if let idx = buffer.firstIndex(where: predicate) {
            return buffer.remove(at: idx)
        }
        if let terminalError {
            throw terminalError
        }
        return nil
    }

    /// Drains all buffered frames matching `predicate` without blocking.
    func drainBuffered(matching predicate: @Sendable (UplinkFrame) -> Bool) throws -> [UplinkFrame] {
        var result: [UplinkFrame] = []
        var kept: [UplinkFrame] = []
        kept.reserveCapacity(buffer.count)
        for frame in buffer {
            if predicate(frame) {
                result.append(frame)
            } else {
                kept.append(frame)
            }
        }
        buffer = kept
        if result.isEmpty, let terminalError {
            throw terminalError
        }
        return result
    }

    /// Waits for the next frame matching `predicate` within `timeout`.
    func nextFrame(
        timeout: TimeInterval,
        description: String,
        matching predicate: @escaping @Sendable (UplinkFrame) -> Bool
    ) async throws -> UplinkFrame {
        if let idx = buffer.firstIndex(where: predicate) {
            return buffer.remove(at: idx)
        }
        if let terminalError {
            throw terminalError
        }
        if finished {
            throw CLIError.bleIO(subtype: "stream_closed", message: "BLE stream ended while waiting for \(description).")
        }

        let waiterID = UUID()
        return try await withThrowingTaskGroup(of: UplinkFrame.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UplinkFrame, Error>) in
                    Task {
                        await self.registerWaiter(id: waiterID, predicate: predicate, continuation: cont)
                    }
                }
            }
            group.addTask {
                let nanos = UInt64(max(timeout, 0.01) * 1_000_000_000)
                try await Task.sleep(nanoseconds: nanos)
                await self.cancelWaiter(
                    id: waiterID,
                    error: CLIError.bleIO(
                        subtype: "timeout",
                        message: "Timed out waiting for \(description) after \(String(format: "%.2f", timeout))s."
                    )
                )
                throw CLIError.bleIO(
                    subtype: "timeout",
                    message: "Timed out waiting for \(description) after \(String(format: "%.2f", timeout))s."
                )
            }
            defer { group.cancelAll() }
            guard let frame = try await group.next() else {
                throw CLIError.bleIO(subtype: "timeout", message: "Cancelled while waiting for \(description).")
            }
            return frame
        }
    }

    private func registerWaiter(
        id: UUID,
        predicate: @escaping @Sendable (UplinkFrame) -> Bool,
        continuation: CheckedContinuation<UplinkFrame, Error>
    ) {
        if let idx = buffer.firstIndex(where: predicate) {
            continuation.resume(returning: buffer.remove(at: idx))
            return
        }
        if let terminalError {
            continuation.resume(throwing: terminalError)
            return
        }
        if finished {
            continuation.resume(throwing: CLIError.bleIO(subtype: "stream_closed", message: "BLE stream already closed."))
            return
        }
        waiters.append(Waiter(id: id, predicate: predicate, continuation: continuation))
    }

    private func cancelWaiter(id: UUID, error: Error) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: idx)
            waiter.continuation.resume(throwing: error)
        }
    }
}

// MARK: - DeviceSession (Protocol Business Loop)

/// Orchestrates handshake, full dump, write preflight/backup, incremental & transactional writes,
/// and mandatory Read-After-Write verification over any `CheerVibeTransport`.
public actor DeviceSession {
    public typealias Logger = @Sendable (String) -> Void

    private let transport: any CheerVibeTransport
    private let timing: SessionTiming
    private let appChecker: any OfficialAppChecking
    private let logger: Logger?
    private let mailbox = FrameMailbox()

    private var cachedHandshake: HandshakeResult?
    private var nextTxID: UInt8 = 0

    public init(
        transport: any CheerVibeTransport,
        timing: SessionTiming = .production,
        officialAppChecker: any OfficialAppChecking = SystemOfficialAppChecker(),
        logger: Logger? = nil
    ) {
        self.transport = transport
        self.timing = timing
        self.appChecker = officialAppChecker
        self.logger = logger
    }

    public func close() async {
        await mailbox.stop()
        await transport.disconnect()
    }

    private func ensureMailboxStarted() async {
        await mailbox.start(stream: transport.frameStream)
    }

    private func pace(_ nanos: UInt64) async throws {
        guard nanos > 0 else { return }
        try await Task.sleep(nanoseconds: nanos)
    }

    private func allocateTxID() -> UInt8 {
        nextTxID = nextTxID == 255 ? 1 : nextTxID + 1
        return nextTxID
    }

    /// Runs write preflight check against official `CheerVibe.app` (`exit 3` if running/locked).
    public func checkOfficialAppWritePreflight() throws {
        let status = appChecker.inspect()
        if status.isRunning {
            throw CLIError.deviceBusyByOfficialApp(lockFile: status.lockFilePath, pid: status.pid)
        }
    }

    // MARK: 1. Handshake (`DIS` -> `0xA0` + 9x `0x12` -> `0xC5(OS_MAC=1)` -> `0xE7/0xE8` -> `0xE9(PLAT_MACOS=2, 0x05)`)

    public func handshake(force: Bool = false) async throws -> HandshakeResult {
        if !force, let cachedHandshake {
            return cachedHandshake
        }
        await ensureMailboxStarted()
        try await mailbox.checkTerminalError()

        // Step 1: DIS metadata (0x2A24/2A26/2A28)
        let metadata = try await transport.readDeviceInfo()
        if let major = metadata.protocolMajorVersion, major != 3 {
            throw CLIError.protocolIncompatible(
                message: "Unsupported device protocol version '\(metadata.normalizedProtocolVersion ?? "")'. Expected V3.x."
            )
        }

        // Step 2: 0xA0 status query -> collect 0x0A status + up to 9 frames of 0x12 slot status snapshots
        try await transport.writeFrame(FrameBuilder.statusQuery())
        let statusFrame = try await mailbox.nextFrame(
            timeout: timing.frameTimeoutSeconds,
            description: "0x0A device status"
        ) { frame in
            if case .deviceStatus = frame { return true }
            return false
        }
        guard case .deviceStatus(let status) = statusFrame else {
            throw CLIError.bleIO(message: "Unexpected frame while awaiting 0x0A device status.")
        }

        let snapshots = try await collectSlotSnapshots(expectedFrames: 9)

        // Step 3: 0xC5 set OS = macOS (1, RAM-only)
        try await transport.writeFrame(FrameBuilder.setOS(.macOS))
        try await pace(timing.c5SettleNs)

        // Step 4: 0xE7 slot protocol probe -> await 0xE8 device info
        try await transport.writeFrame(FrameBuilder.probeSlotProtocol())
        let infoFrame = try await mailbox.nextFrame(
            timeout: timing.frameTimeoutSeconds,
            description: "0xE8 device info"
        ) { frame in
            if case .deviceInfo = frame { return true }
            return false
        }
        guard case .deviceInfo(let devInfo) = infoFrame else {
            throw CLIError.bleIO(message: "Unexpected frame while awaiting 0xE8 device info.")
        }
        guard devInfo.capabilities.contains(.slotProto) else {
            throw CLIError.protocolIncompatible(
                message: "Device does not advertise CAP_D_SLOT_PROTO (v3 slot protocol required)."
            )
        }

        // Step 5: 0xE9 host identity announcement (PLAT_MACOS=2, flags=0x05) -> await 0x0C E9 receipt
        try await transport.writeFrame(FrameBuilder.hostInfo(
            platform: .macOS,
            version: (1, 0, 0),
            connectionType: .direct,
            flags: HostPlatform.macOS.defaultFlags
        ))
        let hostAckFrame = try await mailbox.nextFrame(
            timeout: timing.frameTimeoutSeconds,
            description: "0x0C E9 host info receipt"
        ) { frame in
            if case .slotReceipt(let r) = frame, r.command == 0xE9 { return true }
            return false
        }
        if case .slotReceipt(let receipt) = hostAckFrame {
            if receipt.status == .rejected || (receipt.errorRaw != 0) {
                throw CLIError.firmwareRejected(
                    command: 0xE9,
                    error: receipt.error,
                    rawError: receipt.errorRaw
                )
            }
        }

        let summary = DeviceSummary(
            name: metadata.gapName ?? transport.device.name,
            uuid: transport.device.uuid,
            model: metadata.modelNumber ?? devInfo.model?.displayName,
            firmware: metadata.firmwareRevision,
            protocolVersion: metadata.normalizedProtocolVersion ?? "V\(devInfo.versionString)",
            channel: transport.device.channel
        )
        let result = HandshakeResult(
            deviceSummary: summary,
            metadata: metadata,
            status: status,
            devInfo: devInfo,
            slotSnapshots: snapshots
        )
        cachedHandshake = result
        return result
    }

    private func collectSlotSnapshots(expectedFrames: Int) async throws -> [SlotStatusEntry] {
        var entriesBySlot: [UInt8: SlotStatusEntry] = [:]
        var framesCollected = 0
        let idleSeconds = Double(timing.a0SnapshotIdleNs) / 1_000_000_000.0

        while framesCollected < expectedFrames {
            do {
                let frame = try await mailbox.nextFrame(
                    timeout: max(idleSeconds, 0.02),
                    description: "0x12 slot snapshot"
                ) { frame in
                    if case .slotStatus = frame { return true }
                    return false
                }
                if case .slotStatus(let snap) = frame {
                    framesCollected += 1
                    for entry in snap.entries {
                        entriesBySlot[entry.slotID] = entry
                    }
                }
            } catch let err as CLIError where err.subtype == "timeout" {
                // Idle timeout reached (or device pushed fewer than 9 frames).
                break
            }
        }
        return entriesBySlot.values.sorted { $0.slotID < $1.slotID }
    }

    // MARK: 2. Reading Fields, Slots & Full Dump

    public func readField(_ fid: UInt8, retries: Int = 1) async throws -> HostFieldFrame {
        await ensureMailboxStarted()
        var lastError: Error?
        for attempt in 0...retries {
            do {
                try await transport.writeFrame(FrameBuilder.readField(fid))
                let frame = try await mailbox.nextFrame(
                    timeout: timing.frameTimeoutSeconds,
                    description: String(format: "0x0C field 0x%02X", fid)
                ) { frame in
                    if case .hostField(let hf) = frame, hf.fid == fid { return true }
                    return false
                }
                guard case .hostField(let hostField) = frame else {
                    throw CLIError.bleIO(message: "Unexpected frame while reading field \(fid).")
                }
                return hostField
            } catch let err as CLIError where err.subtype == "timeout" && attempt < retries {
                lastError = err
                logger?("Retrying readField 0x\(String(format: "%02X", fid)) (attempt \(attempt + 2))")
                try await pace(timing.readSlotIntervalNs)
            }
        }
        throw lastError ?? CLIError.bleIO(subtype: "timeout", message: "Failed to read field 0x\(String(format: "%02X", fid)).")
    }

    public func readAllFields() async throws -> [UInt8: HostFieldFrame] {
        await ensureMailboxStarted()
        try await transport.writeFrame(FrameBuilder.readField(.all))

        var fields: [UInt8: HostFieldFrame] = [:]
        let idleSeconds = Double(timing.e1CollectIdleNs) / 1_000_000_000.0
        let deadline = Date().addingTimeInterval(max(timing.frameTimeoutSeconds * 2.5, 5.0))

        while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            let waitSec = min(remaining, fields.isEmpty ? timing.frameTimeoutSeconds : max(idleSeconds, 0.02))
            if waitSec <= 0 { break }
            do {
                let frame = try await mailbox.nextFrame(
                    timeout: waitSec,
                    description: "0x0C host field (0xE1 FF)"
                ) { frame in
                    if case .hostField = frame { return true }
                    return false
                }
                if case .hostField(let hf) = frame {
                    fields[hf.fid] = hf
                }
            } catch let err as CLIError where err.subtype == "timeout" {
                break
            }
        }

        // If slow BLE sniff interval caused FID 0x07 (dpi_max) to be missed during 0xE1 FF burst, query explicitly.
        if fields[FieldID.dpiMax.rawValue] == nil,
           let dpiMaxField = try? await readField(FieldID.dpiMax.rawValue, retries: 1)
        {
            fields[dpiMaxField.fid] = dpiMaxField
        }

        // Wheel speed (FID 0x1E) is NOT returned by `0xE1 FF` and must be queried explicitly.
        if let wheelField = try? await readField(FieldID.wheelSpeed.rawValue, retries: 1) {
            fields[wheelField.fid] = wheelField
        }

        return fields
    }

    public func readSlot(_ slotID: UInt8, retries: Int = 2) async throws -> SlotConfig {
        await ensureMailboxStarted()
        var lastError: Error?
        for attempt in 0...retries {
            do {
                try await transport.writeFrame(FrameBuilder.readSlot(slotID))
                let frame = try await mailbox.nextFrame(
                    timeout: timing.frameTimeoutSeconds,
                    description: "0xED slot \(slotID) readback"
                ) { frame in
                    if case .slotReadback(let s) = frame, s.slotID == slotID { return true }
                    return false
                }
                guard case .slotReadback(let slot) = frame else {
                    throw CLIError.bleIO(message: "Unexpected frame while reading slot \(slotID).")
                }
                return slot
            } catch let err as CLIError where err.subtype == "timeout" && attempt < retries {
                lastError = err
                logger?("Retrying readSlot \(slotID) (attempt \(attempt + 2))")
                try await pace(timing.readSlotIntervalNs)
            }
        }
        throw lastError ?? CLIError.bleIO(subtype: "timeout", message: "Failed to read slot \(slotID).")
    }

    /// Performs full hardware dump: handshake + `0xE1 FF` + `0xE1 1E` + serial `0xED` for slots 1..15.
    public func dump(slotRange: ClosedRange<UInt8> = 1...15) async throws -> DeviceDumpResult {
        let hs = try await handshake()
        let fields = try await readAllFields()

        var slots: [UInt8: SlotConfig] = [:]
        slots.reserveCapacity(slotRange.count)
        for sid in slotRange {
            slots[sid] = try await readSlot(sid)
            if sid < slotRange.upperBound {
                try await pace(timing.readSlotIntervalNs)
            }
        }

        let params = DeviceParamsSnapshot(
            dpi: Int(hs.status.dpiRaw),
            wheelReverse: hs.status.wheelReverseEnabled,
            wheelSpeed: fields[FieldID.wheelSpeed.rawValue].map { Int($0.value) },
            fastScroll: nil,
            zoom: hs.status.zoomEnabled,
            edgeTouch: hs.status.edgeTouchEnabled,
            airSensitivity: fields[FieldID.airSensitivity.rawValue].map { Int($0.value) },
            airInertia: nil,
            doubleClickMs: fields[FieldID.doubleClickMaxGap.rawValue].map { Int($0.value) },
            longPressMs: fields[FieldID.longPressThreshold.rawValue].map { Int($0.value) },
            repeatMs: fields[FieldID.longPressRepeatMs.rawValue].map { Int($0.value) },
            tapMaxDuration: fields[FieldID.tapMaxDuration.rawValue].map { Int($0.value) },
            swipeStartOffset: fields[FieldID.swipeStartOffset.rawValue].map { Int($0.value) },
            moveThrottleMs: fields[FieldID.moveThrottleMs.rawValue].map { Int($0.value) }
        )

        let dpiMax = fields[FieldID.dpiMax.rawValue].map { Int($0.value) }
        return DeviceDumpResult(
            handshake: hs,
            snapshot: DeviceStateSnapshot(params: params, slots: slots),
            rawFields: fields,
            dpiMax: dpiMax
        )
    }

    // MARK: 3. Write Pipeline (Preflight -> Backup -> Incremental/Txn Write -> Read-After-Write Verify)

    public func applyDiff(
        _ diff: ProfileDiff,
        currentSnapshot: DeviceStateSnapshot,
        options: ApplyOptions = ApplyOptions()
    ) async throws -> ApplyResult {
        // Step 1: Official app write preflight guard
        if !options.dryRun {
            try checkOfficialAppWritePreflight()
        }

        // Step 2: Host-action & capability guards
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
            if let forced = options.forcedMode {
                return forced
            }
            if diff.recommendedWriteMode == .singleSlot && !hs.devInfo.capabilities.contains(.singleSlot) {
                return .transaction
            }
            return diff.recommendedWriteMode
        }()

        let changedParamPaths = diff.paramChanges.map(\.path)
        let changedSlotIDs = diff.slotChanges.map(\.slotID)

        // Step 3: Dry-run short-circuit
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

        // Step 4: Auto-backup current hardware state before any write
        var backupPath: String? = nil
        if options.backup {
            backupPath = try saveBackupSnapshot(currentSnapshot, directory: options.backupDirectory)
        }

        // Step 5: Write changed parameters (dedicated commands + 0xE0 Flash fields)
        for paramChange in diff.paramChanges {
            try await writeParamCommand(paramChange.command)
        }

        // Step 6: Write changed slots (single-slot 0xE6 or atomic transaction 0xEC/0xEA/34x0xE5/0xEF)
        if !diff.slotChanges.isEmpty {
            switch effectiveMode {
            case .singleSlot:
                for slotChange in diff.slotChanges {
                    try await writeSingleSlot(slotChange.to)
                }
            case .transaction:
                let slotCount = max(Int(hs.devInfo.slotCount), ProtocolConstants.defaultSlotCount)
                let fullTable = SlotConfig.padFullTable(Array(diff.targetSlots.values), slotCount: slotCount)
                try await writeTransaction(
                    fullTable: fullTable,
                    slotCount: slotCount,
                    useSyncWindow: hs.devInfo.capabilities.contains(.syncState)
                )
            }
        }

        // Step 7: Mandatory Read-After-Write verification (with up to 2 targeted retries)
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

    // MARK: Low-Level Write Primitives

    public func writeParamCommand(_ command: ParamWriteCommand) async throws {
        await ensureMailboxStarted()
        switch command {
        case .field(let fid, let value):
            try await transport.writeFrame(FrameBuilder.writeField(fid, value: value))
            let ackFrame = try await mailbox.nextFrame(
                timeout: timing.frameTimeoutSeconds,
                description: String(format: "0x0C write ack for FID 0x%02X", fid)
            ) { frame in
                if case .hostField(let hf) = frame, hf.fid == fid { return true }
                return false
            }
            if case .hostField(let hf) = ackFrame, hf.resultRaw != HostFieldResult.ok.rawValue {
                throw CLIError.bleIO(
                    subtype: "field_write_failed",
                    message: String(format: "Firmware rejected write to FID 0x%02X=%u with result=%u.", fid, value, hf.resultRaw),
                    details: [
                        "fid": .int(Int(fid)),
                        "value": .int(Int(value)),
                        "result": .int(Int(hf.resultRaw)),
                    ]
                )
            }
            try await pace(timing.e0IntervalNs)
        default:
            try await transport.writeFrame(command.encodeFrame())
            try await pace(timing.paramCmdIntervalNs)
        }
    }

    public func writeSingleSlot(_ slot: SlotConfig, maxBusyRetries: Int = 2) async throws {
        await ensureMailboxStarted()
        for attempt in 0...maxBusyRetries {
            // Drain any stale 0xE6 receipts before issuing write.
            _ = try? await mailbox.drainBuffered { frame in
                if case .slotReceipt(let r) = frame, r.command == 0xE6, r.slotID == slot.slotID {
                    return true
                }
                return false
            }
            try await transport.writeFrame(FrameBuilder.writeSingleSlot(slot))
            // Ignore intermediate RCP_RECEIVED(0) / RCP_VALIDATED(1); wait for terminal applied/rejected.
            let ackFrame = try await mailbox.nextFrame(
                timeout: timing.singleSlotTimeoutSeconds,
                description: "0x0C E6 terminal receipt for slot \(slot.slotID)"
            ) { frame in
                if case .slotReceipt(let r) = frame,
                   r.command == 0xE6,
                   r.slotID == slot.slotID,
                   (r.status == .applied || r.status == .rejected)
                {
                    return true
                }
                return false
            }
            guard case .slotReceipt(let receipt) = ackFrame else {
                throw CLIError.bleIO(message: "Unexpected receipt frame for 0xE6 slot \(slot.slotID).")
            }
            if receipt.status == .applied && receipt.errorRaw == ProtocolErrorCode.none.rawValue {
                return
            }
            if receipt.status == .rejected && receipt.error == .busy && attempt < maxBusyRetries {
                logger?("0xE6 slot \(slot.slotID) returned BUSY; backing off and retrying")
                try await pace(timing.singleSlotBusyRetryNs)
                continue
            }
            throw CLIError.firmwareRejected(
                command: 0xE6,
                error: receipt.error,
                rawError: receipt.errorRaw,
                slotID: slot.slotID
            )
        }
    }

    public func writeTransaction(
        fullTable: [SlotConfig],
        slotCount: Int = ProtocolConstants.defaultSlotCount,
        useSyncWindow: Bool = true
    ) async throws {
        await ensureMailboxStarted()
        let padded = SlotConfig.padFullTable(fullTable, slotCount: slotCount)
        let crc16 = ProtocolCRC.slotTableCRC16(padded, slotCount: slotCount)
        let txID = allocateTxID()
        let slotCountByte = UInt8(slotCount)

        var syncOpened = false
        var syncOpenedAt = Date()

        if useSyncWindow {
            try await transport.writeFrame(FrameBuilder.syncWindow(active: true))
            syncOpened = true
            syncOpenedAt = Date()
            _ = try? await mailbox.nextFrame(
                timeout: timing.syncWindowTimeoutSeconds,
                description: "0xEC sync window open ack"
            ) { frame in
                if case .syncAck(let ack) = frame, ack.active { return true }
                return false
            }
        }

        do {
            // Drain any stale transaction receipts before starting.
            _ = try? await mailbox.drainBuffered { frame in
                if case .slotReceipt(let r) = frame, (r.command == 0xEA || r.command == 0xE5 || r.command == 0xEF) {
                    return true
                }
                return false
            }

            // 0xEA BEGIN (skip intermediate RCP_RECEIVED(0); accept terminal applied/rejected or validated)
            try await transport.writeFrame(FrameBuilder.txnBegin(txID: txID, slotCount: slotCountByte, generation: 1))
            let beginFrame = try await mailbox.nextFrame(
                timeout: timing.frameTimeoutSeconds,
                description: "0x0C EA txn begin receipt"
            ) { frame in
                if case .slotReceipt(let r) = frame,
                   r.command == 0xEA,
                   (r.txID == txID || r.txID == 0),
                   (r.status == .applied || r.status == .rejected || r.status == .validated)
                {
                    return true
                }
                return false
            }
            if case .slotReceipt(let receipt) = beginFrame {
                if receipt.status == .rejected || receipt.errorRaw != 0 {
                    throw CLIError.firmwareRejected(
                        command: 0xEA,
                        error: receipt.error,
                        rawError: receipt.errorRaw
                    )
                }
            }

            // 34 x 0xE5 WRITE (ascending 1...slotCount, >= 15ms spacing, no ACK unless rejected)
            for slot in padded {
                if syncOpened && Date().timeIntervalSince(syncOpenedAt) >= 1.8 {
                    // Renew 3s hardware sync window before expiry.
                    try await transport.writeFrame(FrameBuilder.syncWindow(active: true))
                    syncOpenedAt = Date()
                }
                try await transport.writeFrame(FrameBuilder.writeTxnSlot(slot))
                // Check for immediate 0x0C E5 rejection without blocking.
                if let rejectFrame = try await mailbox.popBuffered(matching: { frame in
                    if case .slotReceipt(let r) = frame, r.command == 0xE5, r.status == .rejected {
                        return true
                    }
                    return false
                }), case .slotReceipt(let receipt) = rejectFrame {
                    throw CLIError.firmwareRejected(
                        command: 0xE5,
                        error: receipt.error,
                        rawError: receipt.errorRaw,
                        slotID: receipt.slotID
                    )
                }
                try await pace(timing.e5IntervalNs)
            }

            // 0xEF COMMIT (CRC16 little-endian, skip intermediate RCP_RECEIVED(0)/RCP_VALIDATED(1), wait >= 3.0s for terminal applied/rejected)
            for attempt in 0...2 {
                try await transport.writeFrame(FrameBuilder.txnCommit(txID: txID, slotCount: slotCountByte, crc16: crc16))
                let commitFrame = try await mailbox.nextFrame(
                    timeout: timing.txnCommitTimeoutSeconds,
                    description: "0x0C EF txn commit terminal receipt"
                ) { frame in
                    if case .slotReceipt(let r) = frame,
                       r.command == 0xEF,
                       (r.txID == txID || r.txID == 0),
                       (r.status == .applied || r.status == .rejected)
                    {
                        return true
                    }
                    return false
                }
                guard case .slotReceipt(let receipt) = commitFrame else {
                    throw CLIError.bleIO(message: "Unexpected frame awaiting 0xEF commit receipt.")
                }
                if receipt.status == .applied && receipt.errorRaw == ProtocolErrorCode.none.rawValue {
                    break
                }
                if receipt.status == .rejected && receipt.error == .busy && attempt < 2 {
                    logger?("0xEF commit returned BUSY; backing off 0.6s and retrying")
                    try await pace(timing.txnCommitBusyRetryNs)
                    continue
                }
                throw CLIError.firmwareRejected(
                    command: 0xEF,
                    error: receipt.error,
                    rawError: receipt.errorRaw
                )
            }

            if syncOpened {
                try await transport.writeFrame(FrameBuilder.syncWindow(active: false))
                syncOpened = false
            }
        } catch {
            if syncOpened {
                try? await transport.writeFrame(FrameBuilder.syncWindow(active: false))
            }
            throw error
        }
    }

    // MARK: 4. Read-After-Write Verification with Targeted Retries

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
            case .dpi, .wheelReverse, .zoom, .edgeTouch:
                return true
            default:
                return false
            }
        }

        var retriesUsed = 0

        for round in 0...maxRetries {
            var failedFields: [(path: String, fid: UInt8, expected: UInt8)] = []
            var failedSlots: [SlotChange] = []
            var mismatches: [VerifyMismatch] = []

            // 1. Verify changed scalar fields via 0xE1 <fid>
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
                try await pace(timing.readSlotIntervalNs)
            }

            // 2. Verify dedicated status-backed params (dpi / wheelReverse / zoom / edgeTouch) via 0xA0
            if !statusChecks.isEmpty {
                try await transport.writeFrame(FrameBuilder.statusQuery())
                let statusFrame = try await mailbox.nextFrame(
                    timeout: timing.frameTimeoutSeconds,
                    description: "0x0A status readback verification",
                    matching: { frame in
                        if case .deviceStatus = frame { return true }
                        return false
                    }
                )
                if case .deviceStatus(let status) = statusFrame {
                    // Drain any 0x12 snapshots pushed by 0xA0 quickly.
                    _ = try? await mailbox.drainBuffered { frame in
                        if case .slotStatus = frame { return true }
                        return false
                    }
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
            }

            // 3. Verify changed slots via 0xED <slotID>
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
                try await pace(timing.readSlotIntervalNs)
            }

            if mismatches.isEmpty {
                return (retriesUsed, [])
            }

            if round == maxRetries {
                return (retriesUsed, mismatches)
            }

            // Targeted retry of only mismatched items.
            retriesUsed += 1
            logger?("Read-after-write mismatch (\(mismatches.count) item(s)); targeted retry \(retriesUsed)/\(maxRetries)")

            for field in failedFields {
                try await writeParamCommand(.field(fid: field.fid, value: field.expected))
            }
            for check in statusChecks {
                if mismatches.contains(where: { $0.target == check.path }) {
                    try await writeParamCommand(check.command)
                }
            }
            for slotChange in failedSlots {
                try await writeSingleSlot(slotChange.to)
            }

            remainingFields = failedFields
            remainingSlots = failedSlots
        }

        return (retriesUsed, [])
    }

    // MARK: 5. Factory Reset & Raw Escape Hatch

    public func resetFactory(
        dryRun: Bool = false,
        backup: Bool = true,
        backupDirectory: URL? = nil,
        verify: Bool = true
    ) async throws -> ApplyResult {
        if !dryRun {
            try checkOfficialAppWritePreflight()
        }
        let dumpRes = try await dump()
        let emptySlots: [UInt8: SlotConfig] = Dictionary(
            uniqueKeysWithValues: (1...15).map { (UInt8($0), SlotConfig.emptySlot(UInt8($0))) }
        )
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

        let backupPath = backup ? try saveBackupSnapshot(dumpRes.snapshot, directory: backupDirectory) : nil
        // Send 0xE2 reset fields to factory
        try await transport.writeFrame(FrameBuilder.resetFieldsToFactory())
        try await pace(timing.e0IntervalNs)

        // Clear all slots atomically via transaction
        let slotCount = max(Int(dumpRes.handshake.devInfo.slotCount), ProtocolConstants.defaultSlotCount)
        try await writeTransaction(
            fullTable: Array(emptySlots.values),
            slotCount: slotCount,
            useSyncWindow: dumpRes.handshake.devInfo.capabilities.contains(.syncState)
        )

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
        try checkOfficialAppWritePreflight()
        await ensureMailboxStarted()
        try await transport.writeFrame(frame)
        if waitMs > 0 {
            try await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
        }
        return try await mailbox.drainBuffered { _ in true }
    }

    // MARK: 6. Pre-Write Auto-Backup (`~/.config/cheervibe/backups/<YYYYMMDD-HHMMSS>.yaml`)

    private func saveBackupSnapshot(_ snapshot: DeviceStateSnapshot, directory: URL?) throws -> String {
        try BackupStore.saveSnapshot(snapshot, directory: directory)
    }
}

// MARK: - Shared Backup Store & Unified Backend Protocol

public enum BackupStore {
    public static func saveSnapshot(_ snapshot: DeviceStateSnapshot, directory: URL?) throws -> String {
        let baseDir: URL = {
            if let directory { return directory }
            let configDir: String
            if let env = ProcessInfo.processInfo.environment["CV_CONFIG_DIR"], !env.isEmpty {
                configDir = (env as NSString).expandingTildeInPath
            } else {
                configDir = (NSHomeDirectory() as NSString).appendingPathComponent(".config/cheervibe")
            }
            return URL(fileURLWithPath: configDir, isDirectory: true)
                .appendingPathComponent("backups", isDirectory: true)
        }()

        let fm = FileManager.default
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())

        var fileURL = baseDir.appendingPathComponent("\(stamp).yaml")
        var suffix = 1
        while fm.fileExists(atPath: fileURL.path) {
            fileURL = baseDir.appendingPathComponent("\(stamp)-\(suffix).yaml")
            suffix += 1
        }

        let backupProfile = Profile.fromDeviceState(
            name: "backup-\(stamp)",
            description: "Automatic pre-write hardware snapshot",
            state: snapshot,
            platform: .macos
        )
        let yaml = try backupProfile.toYAML()
        try yaml.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL.path
    }
}

/// Unified session backend implemented by both `DeviceSession` (`direct_ble`) and `UDSDeviceBackend` (`uds_daemon`).
public protocol CheerVibeBackend: Sendable {
    var transportLabel: String { get }
    func checkOfficialAppWritePreflight() async throws
    func handshake(force: Bool) async throws -> HandshakeResult
    func readField(_ fid: UInt8, retries: Int) async throws -> HostFieldFrame
    func readSlot(_ slotID: UInt8, retries: Int) async throws -> SlotConfig
    func dump(slotRange: ClosedRange<UInt8>) async throws -> DeviceDumpResult
    func applyDiff(_ diff: ProfileDiff, currentSnapshot: DeviceStateSnapshot, options: ApplyOptions) async throws -> ApplyResult
    func resetFactory(dryRun: Bool, backup: Bool, backupDirectory: URL?, verify: Bool) async throws -> ApplyResult
    func rawSend(_ frame: [UInt8], waitMs: Int) async throws -> [UplinkFrame]
    func close() async
}

public extension CheerVibeBackend {
    func handshake() async throws -> HandshakeResult {
        try await handshake(force: false)
    }

    func readField(_ fid: UInt8) async throws -> HostFieldFrame {
        try await readField(fid, retries: 1)
    }

    func readSlot(_ slotID: UInt8) async throws -> SlotConfig {
        try await readSlot(slotID, retries: 2)
    }

    func dump() async throws -> DeviceDumpResult {
        try await dump(slotRange: 1...15)
    }
}

extension DeviceSession: CheerVibeBackend {
    public nonisolated var transportLabel: String { "direct_ble" }
}
