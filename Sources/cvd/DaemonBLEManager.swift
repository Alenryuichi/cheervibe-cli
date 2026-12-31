import CheerVibeAudio
import CheerVibeWire
@preconcurrency import CoreBluetooth
import Darwin
import Dispatch
import Foundation

// MARK: - Daemon Connection State

enum DaemonBLEState: String {
    case idle
    case waitingBluetooth = "waiting_bluetooth"
    case scanning
    case connecting
    case handshaking
    case connected
    case backoff
    case needsRepair = "needs_repair"
    case stopped
}

private struct DISMetadata {
    var modelNumber: String?
    var serialNumber: String?
    var firmwareRevision: String?
    var softwareRevision: String?
    var gapName: String?
    var batteryLevel: UInt8?

    var normalizedProtocolVersion: String? {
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
}

// MARK: - Single-Queue GCD DaemonBLEManager (Zero Swift Concurrency, Zero Idle Frame Retention)

/// Ultra-lightweight CoreBluetooth manager isolated to ONE serial `DispatchQueue` (`bleQueue`).
///
/// Stage 2B guarantees:
/// 1. Zero `actor`, zero `async`/`await`, zero `Task` (eliminates cooperative thread pool & 200/s Task allocs).
/// 2. Audio packets on `...2b14` (primary) / `...2b18` (fallback) invoke `VoiceSessionController.handleAudioPacket`
///    synchronously with `UnsafeRawBufferPointer` (0 heap allocations, < 1 µs/frame).
/// 3. Zero idle frame buffering: non-event frames on `2b10` are dropped immediately unless an RPC/handshake waiter is active.
/// 4. 100% wire-compatible with `cv` CLI `UDSDeviceBackend` & `RawAndDaemonCommands`.
/// 5. macOS 27.2 stability hardening preserved: never touches OTA `1912`/`2b12`, clears `peripheral.delegate = nil`
///    in `didDisconnectPeripheral`, defers release +0.5s, exponential backoff, Code=31 MIC failure circuit breaker.
final class DaemonBLEManager: NSObject, @unchecked Sendable {
    typealias Logger = @Sendable (String) -> Void

    private static let dataServiceUUID = CBUUID(string: GATTUUIDs.dataService)
    private static let dataNotifyUUID = CBUUID(string: GATTUUIDs.dataNotify)
    /// Primary Telink-SBC audio notify characteristic on `1910` (`...2b14`, handle 43 on CHP04003).
    private static let dataNotifySecondaryUUID = CBUUID(string: GATTUUIDs.dataNotifySecondary)
    private static let dataWriteUUID = CBUUID(string: GATTUUIDs.dataWrite)

    private static let audioServiceUUID = CBUUID(string: GATTUUIDs.audioService)
    /// Fallback audio notify characteristic on `1911` (`...2b18`) when `...2b14` is absent.
    private static let audioMicNotifyUUID = CBUUID(string: GATTUUIDs.audioMicNotify)

    private static let otaServiceUUID = CBUUID(string: GATTUUIDs.otaService)
    private static let otaWriteUUID = CBUUID(string: GATTUUIDs.otaWrite)

    private static let disServiceUUID = CBUUID(string: GATTUUIDs.deviceInfoService)
    private static let modelUUID = CBUUID(string: GATTUUIDs.modelNumber)
    private static let serialUUID = CBUUID(string: GATTUUIDs.serialNumber)
    private static let firmwareUUID = CBUUID(string: GATTUUIDs.firmwareRevision)
    private static let softwareUUID = CBUUID(string: GATTUUIDs.softwareRevision)
    private static let batteryServiceUUID = CBUUID(string: GATTUUIDs.batteryService)
    private static let batteryLevelUUID = CBUUID(string: GATTUUIDs.batteryLevel)
    private static let gapServiceUUID = CBUUID(string: GATTUUIDs.gapService)
    private static let gapNameUUID = CBUUID(string: GATTUUIDs.gapDeviceName)

    private static let discoveryServiceUUIDs: [CBUUID] = [
        dataServiceUUID,
        audioServiceUUID,
        otaServiceUUID,
    ]

    private static let backoffSchedule: [Int] = [2, 4, 8, 16, 30]
    private static let keepaliveIntervalSeconds: Int = 30
    private static let micFailureCircuitBreakerThreshold: Int = 3
    private static let connectWatchdogSeconds: Int = 10

    let bleQueue: DispatchQueue
    private let targetUUID: String?
    private let targetChannel: Int?
    private let infoLogger: Logger?
    private let debugLogger: Logger?
    private let startedAtNs: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

    private weak var virtualMic: VirtualMicOutput?
    private var voiceController: VoiceSessionController?
    private var hostDispatcher: HostActionDispatcher?

    // All mutable BLE state below is strictly isolated to `bleQueue`.
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var dataNotifyChar: CBCharacteristic?
    private var audioDataNotifyChar: CBCharacteristic?
    private var audioMicNotifyChar: CBCharacteristic?
    private var disChars: [CBUUID: CBCharacteristic] = [:]
    private var pendingCharServices = 0

    private var state: DaemonBLEState = .idle
    private var connectionGeneration: UInt64 = 0
    private var consecutiveMICFailures = 0
    private var backoffIndex = 0
    private var reconnectTimer: DispatchSourceTimer?
    private var scanStopTimer: DispatchSourceTimer?
    private var connectWatchdogTimer: DispatchSourceTimer?
    private var keepaliveTimer: DispatchSourceTimer?
    private var lastErrorMessage: String?

    // Cached device snapshot
    private var connectedDeviceName: String?
    private var connectedDeviceUUID: String?
    private var lastMetadata = DISMetadata()
    private var lastStatusFrame: DeviceStatusFrame?
    private var lastDevInfoFrame: DeviceInfoFrame?
    private var lastSlotSnapshots: [SlotStatusEntry] = []

    // Single active frame waiter (zero idle buffer retention!)
    private struct FrameWaiter {
        let predicate: (UplinkFrame) -> Bool
        let timer: DispatchSourceTimer
        let completion: (Result<UplinkFrame, CLIError>) -> Void
    }
    private var activeWaiter: FrameWaiter?

    // Active DIS characteristic read callback
    private var activeReadUUID: CBUUID?
    private var activeReadTimer: DispatchSourceTimer?
    private var activeReadCompletion: ((Data?) -> Void)?

    // Transient collectors (nil when idle -> 0 bytes retained)
    private var rawCollectBuffer: [[UInt8]]?
    private var txnE5Rejection: SlotReceiptFrame?

    // Serialized UDS RPC FIFO queue (isolated to `bleQueue`)
    private var pendingRPCs: [(UDSServerRequest, @Sendable (UDSServerResponse) -> Void)] = []
    private var isRPCInFlight = false
    private var lastActivityNs: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    private var nextTxnID: UInt8 = 0
    /// Reusable 4 KB UTF-8 JSON scratch writer for zero-ObjC-bridge `daemon.status` / `ping` fast path.
    private var statusJSONWriter = FastJSONWriter(capacity: 4096)

    init(
        queue: DispatchQueue,
        targetUUID: String? = nil,
        targetChannel: Int? = nil,
        infoLogger: Logger? = nil,
        debugLogger: Logger? = nil
    ) {
        self.bleQueue = queue
        self.targetUUID = targetUUID?.uppercased()
        self.targetChannel = targetChannel
        self.infoLogger = infoLogger
        self.debugLogger = debugLogger
        super.init()
    }

    func attachHandlers(
        virtualMic: VirtualMicOutput,
        voiceController: VoiceSessionController,
        hostDispatcher: HostActionDispatcher
    ) {
        self.virtualMic = virtualMic
        self.voiceController = voiceController
        self.hostDispatcher = hostDispatcher
    }

    /// Must be called on `bleQueue`.
    func start() {
        guard state == .idle || state == .stopped else { return }
        state = .waitingBluetooth
        backoffIndex = 0
        lastErrorMessage = nil
        debugLogger?("Starting CoreBluetooth central manager")
        central = CBCentralManager(
            delegate: self,
            queue: bleQueue,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
        startKeepaliveTimer()
    }

    /// Must be called on `bleQueue`.
    func shutdown() {
        connectionGeneration &+= 1
        state = .stopped
        cancelTimer(&reconnectTimer)
        cancelTimer(&scanStopTimer)
        cancelTimer(&connectWatchdogTimer)
        cancelTimer(&keepaliveTimer)
        failActiveWaiter(with: CLIError.bleIO(subtype: "daemon_stopped", message: "cvd daemon shutting down."))
        cancelActiveDISRead()
        failAllPendingRPCs(with: CLIError.bleIO(subtype: "daemon_stopped", message: "cvd daemon shutting down."))

        central?.stopScan()
        let oldPeripheral = peripheral
        let oldCentral = central
        oldPeripheral?.delegate = nil
        oldCentral?.delegate = nil
        if let p = oldPeripheral, let c = oldCentral,
           p.state == .connected || p.state == .connecting
        {
            c.cancelPeripheralConnection(p)
        }

        peripheral = nil
        central = nil
        writeChar = nil
        dataNotifyChar = nil
        audioDataNotifyChar = nil
        audioMicNotifyChar = nil
        disChars.removeAll()
    }

    /// Must be called on `bleQueue`.
    func handleSystemWake() {
        guard state != .stopped else { return }
        infoLogger?("System wake detected (IOKit); BLE state=\(state.rawValue)")
        if state == .needsRepair {
            // Allow wake to clear transient MIC-failure breaker and retry once Bluetooth stabilizes.
            consecutiveMICFailures = 0
            backoffIndex = 0
            if central?.state == .poweredOn {
                state = .backoff
                attemptDiscoverAndConnect()
            } else {
                state = .waitingBluetooth
            }
            return
        }
        if state == .connected, let p = peripheral, p.state == .connected {
            if !isRPCInFlight && !(voiceController?.isVoiceBusy ?? false) {
                let gen = connectionGeneration
                guard writeRawFrame(FrameBuilder.statusQuery()) else { return }
                waitForFrame(timeoutMs: 2500, description: "wake 0x0A liveness probe", matching: {
                    if case .deviceStatus = $0 { return true }
                    return false
                }) { [weak self] res in
                    guard let self, self.connectionGeneration == gen, self.state == .connected else { return }
                    if case .failure = res {
                        self.infoLogger?("Post-wake 0xA0 liveness probe timed out (zombie BLE link); forcing reconnect")
                        self.forceDisconnectAndReconnect(reason: "Post-wake BLE liveness timeout.")
                    }
                }
            } else {
                _ = writeRawFrame(FrameBuilder.statusQuery())
            }
        } else if central?.state == .poweredOn {
            if peripheral != nil {
                forceDisconnectAndReconnect(reason: "Stale BLE connection on system wake.")
            } else {
                backoffIndex = 0
                attemptDiscoverAndConnect()
            }
        }
    }

    // MARK: - Low-Level Write & Audio Resubscribe (all on `bleQueue`)

    @discardableResult
    func writeRawFrame(_ frame: [UInt8]) -> Bool {
        guard let p = peripheral, let wc = writeChar, p.state == .connected else {
            return false
        }
        lastActivityNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        debugLogger?("TX -> 2b11 (\(frame.count)B): \(HexCodec.encode(frame))")
        p.writeValue(Data(frame), for: wc, type: .withoutResponse)
        return true
    }

    func resubscribeAudioNotify() {
        guard let p = peripheral,
              let ac = audioDataNotifyChar ?? audioMicNotifyChar,
              p.state == .connected
        else {
            return
        }
        infoLogger?("Resubscribing audio notify characteristic \(ac.uuid.uuidString) for first-packet recovery")
        if ac.isNotifying {
            p.setNotifyValue(false, for: ac)
            bleQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                guard let self,
                      let p2 = self.peripheral,
                      let ac2 = self.audioDataNotifyChar ?? self.audioMicNotifyChar,
                      p2.state == .connected
                else { return }
                p2.setNotifyValue(true, for: ac2)
            }
        } else {
            p.setNotifyValue(true, for: ac)
        }
    }

    // MARK: - Discovery & Reconnect (on `bleQueue`)

    private func attemptDiscoverAndConnect() {
        guard state != .stopped && state != .needsRepair else { return }
        guard let central, central.state == .poweredOn else {
            state = .waitingBluetooth
            return
        }

        cancelTimer(&reconnectTimer)
        cancelTimer(&scanStopTimer)

        // 1. Prefer retrieveConnectedPeripherals (HID-connected mice do NOT advertise!)
        let connected = central.retrieveConnectedPeripherals(withServices: Self.discoveryServiceUUIDs)
        debugLogger?("retrieveConnectedPeripherals returned \(connected.count) peripheral(s)")

        if let match = selectMatchingPeripheral(from: connected) {
            beginConnect(to: match)
            return
        }

        // 2. Fallback to 5s advertising scan
        state = .scanning
        debugLogger?("No connected CheerVibe peripheral found; starting 5s fallback scan")
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])

        let t = DispatchSource.makeTimerSource(queue: bleQueue)
        t.schedule(deadline: .now() + .seconds(5), leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in
            guard let self, self.state == .scanning else { return }
            self.cancelTimer(&self.scanStopTimer)
            self.central?.stopScan()
            self.debugLogger?("Fallback scan timed out; scheduling backoff reconnect")
            self.scheduleBackoffReconnect()
        }
        scanStopTimer = t
        t.resume()
    }

    private func selectMatchingPeripheral(from peripherals: [CBPeripheral]) -> CBPeripheral? {
        for p in peripherals {
            let uuid = p.identifier.uuidString.uppercased()
            let name = p.name ?? ""
            if let targetUUID, uuid != targetUUID { continue }
            if let targetChannel, Self.inferChannel(from: name) != targetChannel { continue }
            if targetUUID != nil || Self.isCheerDeviceName(name) || peripherals.count == 1 {
                return p
            }
        }
        return nil
    }

    private func beginConnect(to target: CBPeripheral) {
        central?.stopScan()
        cancelTimer(&scanStopTimer)
        cancelTimer(&connectWatchdogTimer)

        connectionGeneration &+= 1
        let gen = connectionGeneration
        state = .connecting
        peripheral = target
        connectedDeviceName = target.name ?? "CheerVibe"
        connectedDeviceUUID = target.identifier.uuidString
        target.delegate = self

        let wd = DispatchSource.makeTimerSource(queue: bleQueue)
        wd.schedule(deadline: .now() + .seconds(Self.connectWatchdogSeconds), leeway: .milliseconds(500))
        wd.setEventHandler { [weak self] in
            guard let self, self.connectionGeneration == gen, self.state == .connecting else { return }
            self.infoLogger?("BLE connect/discover/subscribe timed out after \(Self.connectWatchdogSeconds)s; retrying")
            self.forceDisconnectAndReconnect(reason: "BLE connect/subscribe timed out.")
        }
        connectWatchdogTimer = wd
        wd.resume()

        debugLogger?("Connecting to \(connectedDeviceName ?? "CheerVibe") (\(connectedDeviceUUID ?? ""))")
        central?.connect(target, options: nil)
    }

    private func teardownConnection(
        to targetState: DaemonBLEState,
        error: CLIError,
        deferPeripheralRelease: Bool = false
    ) {
        connectionGeneration &+= 1
        cancelTimer(&connectWatchdogTimer)
        cancelTimer(&scanStopTimer)
        if targetState == .waitingBluetooth || targetState == .needsRepair || targetState == .stopped {
            cancelTimer(&reconnectTimer)
        }

        // Update state synchronously BEFORE failing waiters/callbacks to prevent stale `.handshaking` transitions.
        state = targetState
        let oldPeripheral = peripheral
        oldPeripheral?.delegate = nil
        peripheral = nil
        writeChar = nil
        dataNotifyChar = nil
        audioDataNotifyChar = nil
        audioMicNotifyChar = nil
        disChars.removeAll()
        pendingCharServices = 0

        failActiveWaiter(with: error)
        cancelActiveDISRead()
        failAllPendingRPCs(with: error)
        voiceController?.handleDisconnect()

        if deferPeripheralRelease, let old = oldPeripheral {
            bleQueue.asyncAfter(deadline: .now() + .milliseconds(500)) {
                _ = old
            }
        }
    }

    private func forceDisconnectAndReconnect(reason: String) {
        guard state != .stopped && state != .needsRepair else { return }
        let old = peripheral
        if let old, old.state == .connected || old.state == .connecting {
            central?.cancelPeripheralConnection(old)
        }
        teardownConnection(
            to: .backoff,
            error: CLIError.bleIO(subtype: "disconnected", message: reason),
            deferPeripheralRelease: true
        )
        scheduleBackoffReconnect()
    }

    private func scheduleBackoffReconnect() {
        guard state != .stopped && state != .needsRepair else { return }
        let delaySec = Self.backoffSchedule[min(backoffIndex, Self.backoffSchedule.count - 1)]
        backoffIndex = min(backoffIndex + 1, Self.backoffSchedule.count - 1)
        state = .backoff
        let gen = connectionGeneration
        debugLogger?("Scheduling BLE reconnect in \(delaySec)s (backoff step \(backoffIndex))")

        cancelTimer(&reconnectTimer)
        let t = DispatchSource.makeTimerSource(queue: bleQueue)
        t.schedule(deadline: .now() + .seconds(delaySec), leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in
            guard let self, self.connectionGeneration == gen, self.state == .backoff else { return }
            self.cancelTimer(&self.reconnectTimer)
            self.attemptDiscoverAndConnect()
        }
        reconnectTimer = t
        t.resume()
    }

    private func tripMICFailureIfNeeded(_ error: Error?) -> Bool {
        guard let error, Self.isMICFailure(error) else { return false }
        consecutiveMICFailures += 1
        if consecutiveMICFailures < Self.micFailureCircuitBreakerThreshold {
            infoLogger?("Transient CBInternalErrorDomain Code=31 (MIC failure \(consecutiveMICFailures)/\(Self.micFailureCircuitBreakerThreshold)); retrying with backoff before tripping needs_repair")
            teardownConnection(
                to: .backoff,
                error: CLIError.bleIO(subtype: "transient_mic_failure", message: "Transient BLE MIC failure (\(consecutiveMICFailures)/\(Self.micFailureCircuitBreakerThreshold)); retrying."),
                deferPeripheralRelease: true
            )
            let gen = connectionGeneration
            bleQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
                guard let self, self.connectionGeneration == gen, self.state == .backoff else { return }
                self.scheduleBackoffReconnect()
            }
            return true
        }

        infoLogger?("CRITICAL: CBInternalErrorDomain Code=31 (MIC failure) reached \(consecutiveMICFailures) consecutive errors! Tripping circuit breaker (state=needs_repair).")
        lastErrorMessage = CLIError.blePairingMICFailure().message
        teardownConnection(to: .needsRepair, error: CLIError.blePairingMICFailure(), deferPeripheralRelease: true)
        return true
    }

    // MARK: - 30s Idle Keepalive (`0xA0`, coalesced with 5s leeway, 0 Tasks)

    private func startKeepaliveTimer() {
        cancelTimer(&keepaliveTimer)
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(
            deadline: .now() + .seconds(Self.keepaliveIntervalSeconds),
            repeating: .seconds(Self.keepaliveIntervalSeconds),
            leeway: .seconds(5)
        )
        timer.setEventHandler { [weak self] in
            self?.onKeepaliveTick()
        }
        keepaliveTimer = timer
        timer.resume()
    }

    private func onKeepaliveTick() {
        guard state == .connected,
              !isRPCInFlight,
              !(voiceController?.isVoiceBusy ?? false),
              let p = peripheral, p.state == .connected, writeChar != nil
        else {
            return
        }
        let idleNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- lastActivityNs
        let thresholdNs = UInt64(Self.keepaliveIntervalSeconds - 1) * 1_000_000_000
        guard idleNs >= thresholdNs else { return }

        debugLogger?("Idle keepalive (30s) -> sending 0xA0")
        writeRawFrame(FrameBuilder.statusQuery())
    }

    // MARK: - Post-Subscribe Handshake (Event-Driven Continuation Chain on `bleQueue`)

    private func startPostSubscribeHandshake() {
        cancelTimer(&connectWatchdogTimer)
        state = .handshaking
        lastMetadata = DISMetadata()
        readDISMetadataChain { [weak self] meta in
            guard let self, self.state == .handshaking else { return }
            self.lastMetadata = meta
            self.handshakeStepA0()
        }
    }

    private func readDISMetadataChain(completion: @escaping (DISMetadata) -> Void) {
        let uuids: [CBUUID] = [
            Self.modelUUID,
            Self.serialUUID,
            Self.firmwareUUID,
            Self.softwareUUID,
            Self.gapNameUUID,
            Self.batteryLevelUUID,
        ]
        var values: [CBUUID: Data] = [:]

        func readIndex(_ idx: Int) {
            if idx >= uuids.count {
                func utf8(_ u: CBUUID) -> String? {
                    guard let d = values[u], !d.isEmpty else { return nil }
                    return String(data: d, encoding: .utf8)?
                        .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
                }
                let batt = values[Self.batteryLevelUUID]?.first.flatMap { $0 <= 100 ? $0 : nil }
                completion(DISMetadata(
                    modelNumber: utf8(Self.modelUUID),
                    serialNumber: utf8(Self.serialUUID),
                    firmwareRevision: utf8(Self.firmwareUUID),
                    softwareRevision: utf8(Self.softwareUUID),
                    gapName: utf8(Self.gapNameUUID),
                    batteryLevel: batt
                ))
                return
            }
            let uuid = uuids[idx]
            guard let p = peripheral, let c = disChars[uuid], p.state == .connected else {
                readIndex(idx + 1)
                return
            }
            readDISChar(uuid: uuid, char: c, peripheral: p) { data in
                if let data { values[uuid] = data }
                readIndex(idx + 1)
            }
        }

        readIndex(0)
    }

    private func readDISChar(uuid: CBUUID, char: CBCharacteristic, peripheral: CBPeripheral, completion: @escaping (Data?) -> Void) {
        cancelActiveDISRead()
        activeReadUUID = uuid
        activeReadCompletion = completion

        let t = DispatchSource.makeTimerSource(queue: bleQueue)
        t.schedule(deadline: .now() + .milliseconds(1500), leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in
            guard let self, self.activeReadUUID == uuid else { return }
            let cb = self.activeReadCompletion
            self.cancelActiveDISRead()
            cb?(nil)
        }
        activeReadTimer = t
        t.resume()
        peripheral.readValue(for: char)
    }

    private func cancelActiveDISRead() {
        activeReadUUID = nil
        activeReadCompletion = nil
        cancelTimer(&activeReadTimer)
    }

    private func handshakeStepA0() {
        guard writeRawFrame(FrameBuilder.statusQuery()) else {
            abortHandshake(reason: "Not connected at 0xA0")
            return
        }
        waitForFrame(timeoutMs: 2500, description: "0x0A status", matching: {
            if case .deviceStatus = $0 { return true }
            return false
        }) { [weak self] result in
            guard let self, self.state == .handshaking else { return }
            switch result {
            case .success(.deviceStatus(let status)):
                self.lastStatusFrame = status
                self.collectSlotSnapshots(maxFrames: 9, idleMs: 180) { snaps in
                    guard self.state == .handshaking else { return }
                    self.lastSlotSnapshots = snaps
                    self.handshakeStepC5()
                }
            case .failure(let err):
                self.abortHandshake(reason: err.message)
            default:
                self.abortHandshake(reason: "Unexpected frame for 0xA0")
            }
        }
    }

    private func collectSlotSnapshots(
        maxFrames: Int,
        idleMs: Int,
        completion: @escaping ([SlotStatusEntry]) -> Void
    ) {
        var bySlot: [UInt8: SlotStatusEntry] = [:]
        var count = 0

        func next() {
            if count >= maxFrames {
                completion(bySlot.values.sorted { $0.slotID < $1.slotID })
                return
            }
            waitForFrame(timeoutMs: idleMs, description: "0x12 snapshot", matching: {
                if case .slotStatus = $0 { return true }
                return false
            }) { result in
                if case .success(.slotStatus(let snap)) = result {
                    count += 1
                    for e in snap.entries { bySlot[e.slotID] = e }
                    next()
                } else {
                    completion(bySlot.values.sorted { $0.slotID < $1.slotID })
                }
            }
        }
        next()
    }

    private func handshakeStepC5() {
        guard writeRawFrame(FrameBuilder.setOS(.macOS)) else {
            abortHandshake(reason: "Not connected at 0xC5")
            return
        }
        bleQueue.asyncAfter(deadline: .now() + .milliseconds(25)) { [weak self] in
            guard let self, self.state == .handshaking else { return }
            self.handshakeStepE7()
        }
    }

    private func handshakeStepE7() {
        guard writeRawFrame(FrameBuilder.probeSlotProtocol()) else {
            abortHandshake(reason: "Not connected at 0xE7")
            return
        }
        waitForFrame(timeoutMs: 2500, description: "0xE8 device info", matching: {
            if case .deviceInfo = $0 { return true }
            return false
        }) { [weak self] result in
            guard let self, self.state == .handshaking else { return }
            switch result {
            case .success(.deviceInfo(let info)):
                self.lastDevInfoFrame = info
                self.handshakeStepE9()
            case .failure(let err):
                self.abortHandshake(reason: err.message)
            default:
                self.abortHandshake(reason: "Unexpected frame for 0xE7")
            }
        }
    }

    private func handshakeStepE9() {
        let frame = FrameBuilder.hostInfo(
            platform: .macOS,
            version: (1, 0, 0),
            connectionType: .viaApp,
            flags: HostPlatform.macOS.defaultFlags
        )
        guard writeRawFrame(frame) else {
            abortHandshake(reason: "Not connected at 0xE9")
            return
        }
        let gen = connectionGeneration
        waitForFrame(timeoutMs: 2000, description: "0x0C E9 ack", matching: {
            if case .slotReceipt(let r) = $0, r.command == 0xE9 { return true }
            return false
        }) { [weak self] _ in
            guard let self, self.connectionGeneration == gen, self.state == .handshaking, self.peripheral != nil else { return }
            self.state = .connected
            self.backoffIndex = 0
            self.consecutiveMICFailures = 0
            self.lastErrorMessage = nil
            self.voiceController?.handleConnected()
            let activeAudio = self.audioDataNotifyChar ?? self.audioMicNotifyChar
            self.infoLogger?("BLE connected & handshake complete (\(self.connectedDeviceName ?? "CheerVibe")); audio_notify=\(activeAudio?.uuid.uuidString ?? "none") (isNotifying=\(activeAudio?.isNotifying ?? false))")
        }
    }

    private func abortHandshake(reason: String) {
        infoLogger?("BLE handshake failed: \(reason)")
        lastErrorMessage = reason
        guard state != .needsRepair && state != .stopped else { return }
        forceDisconnectAndReconnect(reason: "BLE handshake failed: \(reason)")
    }

    // MARK: - Frame Waiter Primitive (Single Active Waiter, 0 Idle Memory)

    private func waitForFrame(
        timeoutMs: Int,
        description: String,
        matching predicate: @escaping (UplinkFrame) -> Bool,
        completion: @escaping (Result<UplinkFrame, CLIError>) -> Void
    ) {
        failActiveWaiter(with: CLIError.bleIO(subtype: "superseded", message: "Waiter superseded."))
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + .milliseconds(max(10, timeoutMs)), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            guard let self, let waiter = self.activeWaiter else { return }
            self.activeWaiter = nil
            waiter.timer.cancel()
            let secStr = String(format: "%.2f", Double(timeoutMs) / 1000.0)
            waiter.completion(.failure(CLIError.bleIO(
                subtype: "timeout",
                message: "Timed out waiting for \(description) after \(secStr)s."
            )))
        }
        activeWaiter = FrameWaiter(predicate: predicate, timer: timer, completion: completion)
        timer.resume()
    }

    private func failActiveWaiter(with error: CLIError) {
        guard let waiter = activeWaiter else { return }
        activeWaiter = nil
        waiter.timer.setEventHandler {}
        waiter.timer.cancel()
        waiter.completion(.failure(error))
    }

    // MARK: - UDS RPC Entry Point (Runs on `bleQueue`)

    func handleRPC(
        _ request: UDSServerRequest,
        socketPath: String,
        completion: @escaping @Sendable (UDSServerResponse) -> Void
    ) {
        // Non-BLE status queries answer immediately without blocking behind GATT queue or waking CoreAudio HAL.
        if request.method == "ping" || request.method == "daemon.status" {
            completion(buildDaemonStatusResponse(id: request.id, socketPath: socketPath))
            return
        }

        pendingRPCs.append((request, completion))
        if !isRPCInFlight {
            drainNextRPC()
        }
    }

    private func failAllPendingRPCs(with error: CLIError) {
        let queued = pendingRPCs
        pendingRPCs.removeAll()
        for (req, cb) in queued {
            cb(.fromCLIError(id: req.id, error))
        }
    }

    private func drainNextRPC() {
        guard !isRPCInFlight, !pendingRPCs.isEmpty else { return }
        let (request, completion) = pendingRPCs.removeFirst()
        isRPCInFlight = true

        let finish: @Sendable (UDSServerResponse) -> Void = { [weak self] response in
            completion(response)
            guard let self else { return }
            self.isRPCInFlight = false
            self.drainNextRPC()
        }

        executeBLERPCWithVoiceWait(request: request, retriesRemaining: 30, completion: finish)
    }

    private func executeBLERPCWithVoiceWait(
        request: UDSServerRequest,
        retriesRemaining: Int,
        completion: @escaping @Sendable (UDSServerResponse) -> Void
    ) {
        if state == .needsRepair {
            completion(.fromCLIError(id: request.id, CLIError.blePairingMICFailure()))
            return
        }
        guard state == .connected else {
            let suffix = lastErrorMessage.map { ", \($0)" } ?? ""
            completion(.fromCLIError(id: request.id, CLIError.bleIO(
                subtype: "daemon_not_connected",
                message: "cvd is not connected to a CheerVibe device (state=\(state.rawValue)\(suffix))."
            )))
            return
        }

        let conflictsWithVoice = request.method != "ble.status"
        if conflictsWithVoice && (voiceController?.isVoiceBusy ?? false) {
            if retriesRemaining > 0 {
                bleQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                    self?.executeBLERPCWithVoiceWait(
                        request: request,
                        retriesRemaining: retriesRemaining - 1,
                        completion: completion
                    )
                }
            } else {
                completion(.fromCLIError(id: request.id, CLIError.bleIO(
                    subtype: "voice_busy",
                    message: "Voice streaming is currently active; retry '\(request.method)' after voice session finishes."
                )))
            }
            return
        }

        dispatchBLERPC(request, completion: completion)
    }

    /// Zero-ObjC-bridge UTF-8 serialization for `daemon.status` / `ping` (reuses single 4 KB buffer on `bleQueue`).
    private func buildDaemonStatusResponse(id: Int, socketPath: String) -> UDSServerResponse {
        let activeAudio = audioDataNotifyChar ?? audioMicNotifyChar
        let audioUUID = activeAudio?.uuid.uuidString
        let audioSub = activeAudio?.isNotifying ?? false
        let uptimeSec = Int((clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startedAtNs) / 1_000_000_000)

        let micReady = virtualMic?.isReadyLightweight ?? VirtualMicOutput.isDriverBundleInstalled
        let halInit = virtualMic?.halInitialized ?? false
        let micUID = virtualMic?.activeMicUID ?? VirtualMicOutput.virtualMicUID
        let micDriver = virtualMic?.activeDriverName ?? "none"

        statusJSONWriter.reset()
        statusJSONWriter.beginObject()
        statusJSONWriter.beginObjectField("data")
        if let audioUUID { statusJSONWriter.field("audio_char_uuid", audioUUID) }
        statusJSONWriter.field("audio_subscribed", audioSub)
        statusJSONWriter.field("ble_state", state.rawValue)
        statusJSONWriter.field("connected", state == .connected)
        if let name = connectedDeviceName { statusJSONWriter.field("device_name", name) }
        if let uuid = connectedDeviceUUID { statusJSONWriter.field("device_uuid", uuid) }
        statusJSONWriter.field("hal_initialized", halInit)
        if let err = lastErrorMessage { statusJSONWriter.field("last_error", err) }
        statusJSONWriter.field("mic_driver", micDriver)
        statusJSONWriter.field("mic_ready", micReady)
        statusJSONWriter.field("mic_uid", micUID)
        statusJSONWriter.field("needs_repair", state == .needsRepair)
        statusJSONWriter.field("socket_path", socketPath)
        statusJSONWriter.field("uptime_seconds", uptimeSec)

        if let vs = voiceController?.snapshot() {
            statusJSONWriter.beginObjectField("voice")
            if let audioUUID { statusJSONWriter.field("audio_char_uuid", audioUUID) }
            statusJSONWriter.field("audio_subscribed", audioSub)
            statusJSONWriter.field("frames_received", vs.framesReceived)
            statusJSONWriter.field("last_session_frames", vs.lastSessionFrames)
            statusJSONWriter.field("last_session_peak", Double(vs.lastSessionPeakLevel))
            statusJSONWriter.field("phase", vs.phase.rawValue)
            statusJSONWriter.field("stray_reset_count", vs.strayResetCount)
            statusJSONWriter.field("total_frames_received", vs.totalFramesReceived)
            statusJSONWriter.field("total_sessions", vs.totalSessions)
            statusJSONWriter.endObject()
        }

        statusJSONWriter.endObject() // data
        statusJSONWriter.field("id", id)
        statusJSONWriter.field("ok", true)
        statusJSONWriter.endObject()
        statusJSONWriter.appendNewline()
        return .rawUTF8(statusJSONWriter.bytes, id: id, ok: true)
    }

    // MARK: - BLE RPC Dispatchers (All Wire-Identical to Stage 1)

    private func dispatchBLERPC(
        _ request: UDSServerRequest,
        completion: @escaping @Sendable (UDSServerResponse) -> Void
    ) {
        let id = request.id
        switch request.method {
        case "ble.status":
            rpcBLEStatus { result in
                switch result {
                case .success(let dict): completion(.success(id: id, data: dict))
                case .failure(let err): completion(.fromCLIError(id: id, err))
                }
            }

        case "ble.read_field", "ble.read_fields":
            if let fid = Self.intParam(request.params["fid"]) {
                readFieldInternal(UInt8(clamping: fid)) { result in
                    switch result {
                    case .success(let hf):
                        completion(.success(id: id, data: [
                            "fid": Int(hf.fid),
                            "value": Int(hf.value),
                            "result": Int(hf.resultRaw),
                            "layout_version": Int(hf.layoutVersion),
                        ]))
                    case .failure(let err):
                        completion(.fromCLIError(id: id, err))
                    }
                }
            } else {
                readAllFieldsInternal { fields in
                    let (dict, detail) = Self.formatFieldsPayload(fields)
                    completion(.success(id: id, data: [
                        "fields": dict,
                        "fields_detail": detail,
                    ]))
                }
            }

        case "ble.read_slot":
            guard let sid = Self.intParam(request.params["slot_id"]), (1...34).contains(sid) else {
                completion(.fromCLIError(id: id, CLIError.validation(
                    subtype: "invalid_slot_id",
                    message: "ble.read_slot requires integer slot_id in 1..34."
                )))
                return
            }
            readSlotInternal(UInt8(sid)) { result in
                switch result {
                case .success(let slot): completion(.success(id: id, data: Self.encodeSlotDict(slot)))
                case .failure(let err): completion(.fromCLIError(id: id, err))
                }
            }

        case "ble.read_slots", "ble.dump":
            let slotIDs: [UInt8]
            if let arr = request.params["slot_ids"] as? [Any] {
                slotIDs = arr.compactMap { Self.intParam($0) }.filter { (1...34).contains($0) }.map { UInt8($0) }
            } else {
                slotIDs = Array(1...15)
            }
            rpcBLEStatus { [weak self] statusRes in
                guard let self else { return }
                switch statusRes {
                case .failure(let err):
                    completion(.fromCLIError(id: id, err))
                case .success:
                    self.readAllFieldsInternal { fields in
                        self.readSlotsSerially(slotIDs: slotIDs) { slotRes in
                            switch slotRes {
                            case .failure(let err):
                                completion(.fromCLIError(id: id, err))
                            case .success(let readSlots):
                                let (fieldDict, fieldDetail) = Self.formatFieldsPayload(fields)
                                completion(.success(id: id, data: [
                                    "status": self.buildStatusDict(),
                                    "fields": fieldDict,
                                    "fields_detail": fieldDetail,
                                    "slots": readSlots.map { Self.encodeSlotDict($0) },
                                ]))
                            }
                        }
                    }
                }
            }

        case "ble.write_slot":
            guard let slotHex = request.params["slot_hex"] as? String else {
                completion(.fromCLIError(id: id, CLIError.validation(
                    subtype: "missing_param",
                    message: "ble.write_slot requires 'slot_hex' (13B hex)."
                )))
                return
            }
            let slot: SlotConfig
            do {
                slot = try SlotConfig.decode(try HexCodec.decode(slotHex))
            } catch let cliErr as CLIError {
                completion(.fromCLIError(id: id, cliErr))
                return
            } catch {
                completion(.fromCLIError(id: id, CLIError.validation(message: error.localizedDescription)))
                return
            }
            let verify = (request.params["verify"] as? Bool) ?? true
            writeSingleSlotInternal(slot, attempt: 0) { [weak self] res in
                guard let self else { return }
                switch res {
                case .failure(let err):
                    completion(.fromCLIError(id: id, err))
                case .success:
                    if !verify {
                        completion(.success(id: id, data: Self.encodeSlotDict(slot)))
                        return
                    }
                    self.readSlotInternal(slot.slotID) { readRes in
                        switch readRes {
                        case .failure(let err):
                            completion(.fromCLIError(id: id, err))
                        case .success(let verified):
                            if verified.encode() == slot.encode() {
                                completion(.success(id: id, data: Self.encodeSlotDict(verified)))
                            } else {
                                completion(.fromCLIError(id: id, CLIError.verifyMismatch(
                                    message: "Slot \(slot.slotID) read-after-write mismatch."
                                )))
                            }
                        }
                    }
                }
            }

        case "ble.write_field":
            if let fid = Self.intParam(request.params["fid"]), let val = Self.intParam(request.params["value"]) {
                writeFieldInternal(fid: UInt8(clamping: fid), value: UInt8(clamping: val)) { res in
                    switch res {
                    case .success:
                        completion(.success(id: id, data: ["fid": fid, "value": val, "ok": true]))
                    case .failure(let err):
                        completion(.fromCLIError(id: id, err))
                    }
                }
                return
            }
            if let param = request.params["param"] as? String {
                writeNamedParamInternal(param: param, value: request.params["value"]) { res in
                    switch res {
                    case .success:
                        completion(.success(id: id, data: ["param": param, "ok": true]))
                    case .failure(let err):
                        completion(.fromCLIError(id: id, err))
                    }
                }
                return
            }
            completion(.fromCLIError(id: id, CLIError.validation(
                subtype: "missing_param",
                message: "ble.write_field requires (fid, value) or (param, value)."
            )))

        case "ble.apply_profile":
            guard let rawSlots = request.params["slots"] as? [Any] else {
                completion(.fromCLIError(id: id, CLIError.validation(
                    subtype: "missing_param",
                    message: "ble.apply_profile requires 'slots' array of 13B hex strings."
                )))
                return
            }
            var slots: [SlotConfig] = []
            slots.reserveCapacity(rawSlots.count)
            do {
                for item in rawSlots {
                    guard let hex = item as? String else {
                        throw CLIError.validation(subtype: "invalid_slot", message: "Each entry in 'slots' must be a 13B hex string.")
                    }
                    slots.append(try SlotConfig.decode(try HexCodec.decode(hex)))
                }
            } catch let cliErr as CLIError {
                completion(.fromCLIError(id: id, cliErr))
                return
            } catch {
                completion(.fromCLIError(id: id, CLIError.validation(message: error.localizedDescription)))
                return
            }

            let writtenCount = slots.count
            let modeStr = (request.params["mode"] as? String) ?? (writtenCount <= 5 ? "single_slot" : "transaction")
            if modeStr == "transaction" {
                writeTransactionInternal(slots: slots) { res in
                    switch res {
                    case .success:
                        completion(.success(id: id, data: ["mode": modeStr, "written_slots": writtenCount]))
                    case .failure(let err):
                        completion(.fromCLIError(id: id, err))
                    }
                }
            } else {
                writeSingleSlotsSerially(slots: slots, index: 0) { res in
                    switch res {
                    case .success:
                        completion(.success(id: id, data: ["mode": modeStr, "written_slots": writtenCount]))
                    case .failure(let err):
                        completion(.fromCLIError(id: id, err))
                    }
                }
            }

        case "ble.reset_fields":
            guard writeRawFrame(FrameBuilder.resetFieldsToFactory()) else {
                completion(.fromCLIError(id: id, CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected.")))
                return
            }
            bleQueue.asyncAfter(deadline: .now() + .milliseconds(120)) {
                completion(.success(id: id, data: ["ok": true]))
            }

        case "ble.raw":
            guard let hex = request.params["hex"] as? String else {
                completion(.fromCLIError(id: id, CLIError.validation(subtype: "missing_param", message: "ble.raw requires 'hex'.")))
                return
            }
            let bytes: [UInt8]
            do {
                bytes = try HexCodec.decode(hex)
            } catch let cliErr as CLIError {
                completion(.fromCLIError(id: id, cliErr))
                return
            } catch {
                completion(.fromCLIError(id: id, CLIError.validation(message: error.localizedDescription)))
                return
            }
            guard bytes.count == ProtocolConstants.frameLength || bytes.count == ProtocolConstants.syncFrameLength else {
                completion(.fromCLIError(id: id, CLIError.validation(
                    subtype: "invalid_frame_length",
                    message: "Raw frame must be 16B or 4B."
                )))
                return
            }
            let waitMs = max(0, min(Self.intParam(request.params["wait_ms"]) ?? 300, 5000))
            rawCollectBuffer = []
            guard writeRawFrame(bytes) else {
                rawCollectBuffer = nil
                completion(.fromCLIError(id: id, CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected.")))
                return
            }
            bleQueue.asyncAfter(deadline: .now() + .milliseconds(waitMs)) { [weak self] in
                let received = self?.rawCollectBuffer ?? []
                self?.rawCollectBuffer = nil
                completion(.success(id: id, data: [
                    "sent_hex": HexCodec.encode(bytes),
                    "received_hex": received.map { HexCodec.encode($0) },
                ]))
            }

        default:
            completion(.fromCLIError(id: id, CLIError.validation(
                subtype: "unknown_method",
                message: "Unknown UDS RPC method '\(request.method)'."
            )))
        }
    }

    // MARK: - BLE Protocol Primitives (Callback-Driven on `bleQueue`)

    private func rpcBLEStatus(completion: @escaping (Result<[String: Any], CLIError>) -> Void) {
        guard writeRawFrame(FrameBuilder.statusQuery()) else {
            completion(.failure(CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected.")))
            return
        }
        waitForFrame(timeoutMs: 2000, description: "0x0A status", matching: {
            if case .deviceStatus = $0 { return true }
            return false
        }) { [weak self] res in
            guard let self else { return }
            if case .success(.deviceStatus(let status)) = res {
                self.lastStatusFrame = status
            }
            self.collectSlotSnapshots(maxFrames: 9, idleMs: 50) { freshSnaps in
                if !freshSnaps.isEmpty {
                    self.lastSlotSnapshots = freshSnaps
                }
                completion(.success(self.buildStatusDict()))
            }
        }
    }

    private func buildStatusDict() -> [String: Any] {
        let resolvedName = lastMetadata.gapName ?? connectedDeviceName ?? "CheerVibe"
        var obj: [String: Any] = [
            "connected": true,
            "name": resolvedName,
            "uuid": connectedDeviceUUID ?? "",
        ]
        if let ch = Self.inferChannel(from: resolvedName) ?? connectedDeviceName.flatMap({ Self.inferChannel(from: $0) }) {
            obj["channel"] = ch
        }
        if let m = lastMetadata.modelNumber { obj["model"] = m }
        if let s = lastMetadata.serialNumber { obj["serial"] = s }
        if let fw = lastMetadata.firmwareRevision { obj["firmware"] = fw }
        if let sw = lastMetadata.softwareRevision { obj["software_revision"] = sw }
        if let proto = lastMetadata.normalizedProtocolVersion { obj["protocol"] = proto }
        if let gap = lastMetadata.gapName { obj["gap_name"] = gap }
        if let batt = lastMetadata.batteryLevel { obj["battery_level"] = Int(batt) }

        if let st = lastStatusFrame {
            if let b = st.battery { obj["battery"] = Int(b) }
            obj["features"] = Int(st.features)
            obj["dpi_raw"] = Int(st.dpiRaw)
            obj["key_raw"] = Int(st.keyRaw)
            obj["region"] = Int(st.region)
            obj["device_type"] = Int(st.deviceType)
            obj["capability"] = Int(st.capability)
            obj["capability_high"] = Int(st.capabilityHigh)
            obj["cfg_layout_version"] = Int(st.cfgLayoutVersion)
            obj["mode"] = st.isAirMode ? "air" : "ground"
            obj["wheel_reverse"] = st.wheelReverseEnabled
            obj["zoom"] = st.zoomEnabled
            obj["edge_touch"] = st.edgeTouchEnabled
            obj["mac"] = st.mac
        }
        if let di = lastDevInfoFrame {
            obj["model_raw"] = Int(di.modelRaw)
            obj["version_major"] = Int(di.versionMajor)
            obj["version_minor"] = Int(di.versionMinor)
            obj["version_patch"] = Int(di.versionPatch)
            obj["slot_count"] = Int(di.slotCount)
            obj["capabilities"] = di.capabilities.names
            obj["capabilities_raw"] = Int(di.capabilities.rawValue)
            obj["capabilities_hex"] = String(format: "0x%08X", di.capabilities.rawValue)
        }
        obj["slot_snapshots"] = lastSlotSnapshots.map { entry -> [String: Any] in
            [
                "slot_id": Int(entry.slotID),
                "click_code": Int(entry.clickCode),
                "flags": Int(entry.flags.rawValue),
            ]
        }
        return obj
    }

    private func readFieldInternal(
        _ fid: UInt8,
        completion: @escaping (Result<HostFieldFrame, CLIError>) -> Void
    ) {
        guard writeRawFrame(FrameBuilder.readField(fid)) else {
            completion(.failure(CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected.")))
            return
        }
        waitForFrame(timeoutMs: 2000, description: String(format: "FID 0x%02X", fid), matching: {
            if case .hostField(let hf) = $0, hf.fid == fid { return true }
            return false
        }) { res in
            switch res {
            case .success(.hostField(let hf)): completion(.success(hf))
            case .failure(let err): completion(.failure(err))
            default: completion(.failure(CLIError.bleIO(message: "Unexpected frame reading field \(fid).")))
            }
        }
    }

    private func readAllFieldsInternal(completion: @escaping ([UInt8: HostFieldFrame]) -> Void) {
        guard writeRawFrame(FrameBuilder.readField(.all)) else {
            completion([:])
            return
        }
        var result: [UInt8: HostFieldFrame] = [:]
        // Preserve #32 P1 fix: >= 5.0s deadline & 450ms inter-frame idle window for slow BLE sniff intervals.
        let deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 5_500_000_000

        func finishBackfills() {
            let needDPIMax = (result[FieldID.dpiMax.rawValue] == nil)
            let readWheel: () -> Void = { [weak self] in
                guard let self else { completion(result); return }
                self.readFieldInternal(FieldID.wheelSpeed.rawValue) { res in
                    if case .success(let wheel) = res { result[wheel.fid] = wheel }
                    completion(result)
                }
            }
            if needDPIMax {
                readFieldInternal(FieldID.dpiMax.rawValue) { res in
                    if case .success(let dm) = res { result[dm.fid] = dm }
                    readWheel()
                }
            } else {
                readWheel()
            }
        }

        func nextField() {
            let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            guard nowNs < deadlineNs else {
                finishBackfills()
                return
            }
            let remMs = Int((deadlineNs - nowNs) / 1_000_000)
            let waitMs = min(remMs, result.isEmpty ? 2500 : 450)
            guard waitMs >= 10 else {
                finishBackfills()
                return
            }
            waitForFrame(timeoutMs: waitMs, description: "0x0C field", matching: {
                if case .hostField = $0 { return true }
                return false
            }) { res in
                if case .success(.hostField(let hf)) = res {
                    result[hf.fid] = hf
                    nextField()
                } else {
                    finishBackfills()
                }
            }
        }

        nextField()
    }

    private func readSlotInternal(
        _ slotID: UInt8,
        completion: @escaping (Result<SlotConfig, CLIError>) -> Void
    ) {
        guard writeRawFrame(FrameBuilder.readSlot(slotID)) else {
            completion(.failure(CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected.")))
            return
        }
        waitForFrame(timeoutMs: 2000, description: "0xED slot \(slotID)", matching: {
            if case .slotReadback(let s) = $0, s.slotID == slotID { return true }
            return false
        }) { res in
            switch res {
            case .success(.slotReadback(let slot)): completion(.success(slot))
            case .failure(let err): completion(.failure(err))
            default: completion(.failure(CLIError.bleIO(message: "Unexpected frame reading slot \(slotID).")))
            }
        }
    }

    private func readSlotsSerially(
        slotIDs: [UInt8],
        index: Int = 0,
        collected: [SlotConfig] = [],
        completion: @escaping @Sendable (Result<[SlotConfig], CLIError>) -> Void
    ) {
        if index >= slotIDs.count {
            completion(.success(collected))
            return
        }
        readSlotInternal(slotIDs[index]) { [weak self] res in
            guard let self else { return }
            switch res {
            case .failure(let err):
                completion(.failure(err))
            case .success(let slot):
                var nextCollected = collected
                nextCollected.append(slot)
                if index + 1 < slotIDs.count {
                    let snapshot = nextCollected
                    self.bleQueue.asyncAfter(deadline: .now() + .milliseconds(30)) {
                        self.readSlotsSerially(slotIDs: slotIDs, index: index + 1, collected: snapshot, completion: completion)
                    }
                } else {
                    completion(.success(nextCollected))
                }
            }
        }
    }

    private func writeFieldInternal(
        fid: UInt8,
        value: UInt8,
        completion: @escaping @Sendable (Result<Void, CLIError>) -> Void
    ) {
        guard writeRawFrame(FrameBuilder.writeField(fid, value: value)) else {
            completion(.failure(CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected.")))
            return
        }
        waitForFrame(timeoutMs: 2000, description: String(format: "0xE0 ack FID 0x%02X", fid), matching: {
            if case .hostField(let hf) = $0, hf.fid == fid { return true }
            return false
        }) { [weak self] res in
            guard let self else { return }
            switch res {
            case .failure(let err):
                completion(.failure(err))
            case .success(.hostField(let hf)):
                if hf.resultRaw != HostFieldResult.ok.rawValue {
                    completion(.failure(CLIError.bleIO(
                        subtype: "field_write_failed",
                        message: "Firmware rejected FID \(fid)=\(value) (result=\(hf.resultRaw))."
                    )))
                    return
                }
                self.bleQueue.asyncAfter(deadline: .now() + .milliseconds(120)) {
                    completion(.success(()))
                }
            default:
                completion(.failure(CLIError.bleIO(message: "Unexpected frame for 0xE0.")))
            }
        }
    }

    private func writeNamedParamInternal(
        param: String,
        value: Any?,
        completion: @escaping @Sendable (Result<Void, CLIError>) -> Void
    ) {
        let frame: [UInt8]
        switch param {
        case "dpi":
            guard let v = Self.intParam(value) else {
                completion(.failure(CLIError.validation(message: "dpi requires int.")))
                return
            }
            frame = FrameBuilder.setDPI(UInt8(clamping: v))
        case "wheel_reverse":
            guard let b = value as? Bool else {
                completion(.failure(CLIError.validation(message: "wheel_reverse requires bool.")))
                return
            }
            frame = FrameBuilder.setWheelReverse(b)
        case "zoom":
            guard let b = value as? Bool else {
                completion(.failure(CLIError.validation(message: "zoom requires bool.")))
                return
            }
            frame = FrameBuilder.setTwoFingerZoom(b)
        case "edge_touch":
            guard let b = value as? Bool else {
                completion(.failure(CLIError.validation(message: "edge_touch requires bool.")))
                return
            }
            frame = FrameBuilder.setEdgeTouch(b)
        case "fast_scroll":
            guard let b = value as? Bool else {
                completion(.failure(CLIError.validation(message: "fast_scroll requires bool.")))
                return
            }
            frame = FrameBuilder.setGroundInertia(b)
        case "air_inertia":
            guard let b = value as? Bool else {
                completion(.failure(CLIError.validation(message: "air_inertia requires bool.")))
                return
            }
            frame = FrameBuilder.setAirInertia(b)
        default:
            completion(.failure(CLIError.validation(subtype: "unknown_param", message: "Unsupported param '\(param)'.")))
            return
        }

        guard writeRawFrame(frame) else {
            completion(.failure(CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected.")))
            return
        }
        bleQueue.asyncAfter(deadline: .now() + .milliseconds(40)) {
            completion(.success(()))
        }
    }

    private func writeSingleSlotsSerially(
        slots: [SlotConfig],
        index: Int,
        completion: @escaping @Sendable (Result<Void, CLIError>) -> Void
    ) {
        if index >= slots.count {
            completion(.success(()))
            return
        }
        writeSingleSlotInternal(slots[index], attempt: 0) { [weak self] res in
            switch res {
            case .failure(let err): completion(.failure(err))
            case .success: self?.writeSingleSlotsSerially(slots: slots, index: index + 1, completion: completion)
            }
        }
    }

    private func writeSingleSlotInternal(
        _ slot: SlotConfig,
        attempt: Int,
        completion: @escaping @Sendable (Result<Void, CLIError>) -> Void
    ) {
        let slotID = slot.slotID
        guard writeRawFrame(FrameBuilder.writeSingleSlot(slot)) else {
            completion(.failure(CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected.")))
            return
        }
        // Preserve #32 P0 fix: strictly wait for terminal receipt (RCP_APPLIED or RCP_REJECTED).
        waitForFrame(timeoutMs: 3500, description: "0xE6 terminal receipt for slot \(slotID)", matching: {
            if case .slotReceipt(let r) = $0,
               r.command == 0xE6,
               r.slotID == slotID,
               (r.status == .applied || r.status == .rejected)
            {
                return true
            }
            return false
        }) { [weak self] res in
            guard let self else { return }
            switch res {
            case .failure(let err):
                completion(.failure(err))
            case .success(.slotReceipt(let r)):
                if r.status == .applied && r.errorRaw == ProtocolErrorCode.none.rawValue {
                    completion(.success(()))
                } else if r.status == .rejected && r.error == .busy && attempt < 2 {
                    self.bleQueue.asyncAfter(deadline: .now() + .milliseconds(150)) {
                        self.writeSingleSlotInternal(slot, attempt: attempt + 1, completion: completion)
                    }
                } else {
                    completion(.failure(CLIError.firmwareRejected(
                        command: 0xE6,
                        error: r.error,
                        rawError: r.errorRaw,
                        slotID: slotID
                    )))
                }
            default:
                completion(.failure(CLIError.bleIO(message: "Unexpected frame for 0xE6.")))
            }
        }
    }

    private func allocateTxnID() -> UInt8 {
        nextTxnID = nextTxnID == 255 ? 1 : nextTxnID + 1
        return nextTxnID
    }

    private func writeTransactionInternal(
        slots: [SlotConfig],
        completion: @escaping @Sendable (Result<Void, CLIError>) -> Void
    ) {
        let slotCount = max(Int(lastDevInfoFrame?.slotCount ?? 34), ProtocolConstants.defaultSlotCount)
        let padded = SlotConfig.padFullTable(slots, slotCount: slotCount)
        let crc16 = ProtocolCRC.slotTableCRC16(padded, slotCount: slotCount)
        let txID = allocateTxnID()

        let finishWithSyncClose: @Sendable (Result<Void, CLIError>) -> Void = { [weak self] res in
            self?.txnE5Rejection = nil
            _ = self?.writeRawFrame(FrameBuilder.syncWindow(active: false))
            completion(res)
        }

        // Step 1: 0xEC 01 open sync window
        _ = writeRawFrame(FrameBuilder.syncWindow(active: true))
        var syncOpenedAtNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        waitForFrame(timeoutMs: 250, description: "0xEC open", matching: {
            if case .syncAck(let a) = $0, a.active { return true }
            return false
        }) { [weak self] _ in
            guard let self else { return }
            // Step 2: 0xEA BEGIN
            guard self.writeRawFrame(FrameBuilder.txnBegin(txID: txID, slotCount: UInt8(slotCount), generation: 1)) else {
                finishWithSyncClose(.failure(CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected.")))
                return
            }
            self.waitForFrame(timeoutMs: 3000, description: "0xEA begin", matching: {
                if case .slotReceipt(let r) = $0,
                   r.command == 0xEA,
                   (r.txID == txID || r.txID == 0),
                   (r.status == .applied || r.status == .rejected || r.status == .validated)
                {
                    return true
                }
                return false
            }) { beginRes in
                switch beginRes {
                case .failure(let err):
                    finishWithSyncClose(.failure(err))
                case .success(.slotReceipt(let r)):
                    if r.status == .rejected || r.errorRaw != 0 {
                        finishWithSyncClose(.failure(CLIError.firmwareRejected(command: 0xEA, error: r.error, rawError: r.errorRaw)))
                        return
                    }
                    // Step 3: 34 x 0xE5 WRITE (15ms spacing, renew sync window at 1.8s)
                    self.txnE5Rejection = nil
                    self.streamTxnSlots(
                        padded: padded,
                        index: 0,
                        syncOpenedAtNs: &syncOpenedAtNs,
                        onDone: { e5Res in
                            switch e5Res {
                            case .failure(let err):
                                finishWithSyncClose(.failure(err))
                            case .success:
                                // Step 4: 0xEF COMMIT (terminal .applied || .rejected, 3.5s, BUSY 600ms retry)
                                self.commitTxn(txID: txID, slotCount: UInt8(slotCount), crc16: crc16, attempt: 0, completion: finishWithSyncClose)
                            }
                        }
                    )
                default:
                    finishWithSyncClose(.failure(CLIError.bleIO(message: "Unexpected frame for 0xEA.")))
                }
            }
        }
    }

    private func streamTxnSlots(
        padded: [SlotConfig],
        index: Int,
        syncOpenedAtNs: inout UInt64,
        onDone: @escaping @Sendable (Result<Void, CLIError>) -> Void
    ) {
        if let rej = txnE5Rejection {
            txnE5Rejection = nil
            onDone(.failure(CLIError.firmwareRejected(
                command: 0xE5,
                error: rej.error,
                rawError: rej.errorRaw,
                slotID: rej.slotID
            )))
            return
        }
        if index >= padded.count {
            onDone(.success(()))
            return
        }
        let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if nowNs &- syncOpenedAtNs >= 1_800_000_000 {
            _ = writeRawFrame(FrameBuilder.syncWindow(active: true))
            syncOpenedAtNs = nowNs
        }
        guard writeRawFrame(FrameBuilder.writeTxnSlot(padded[index])) else {
            onDone(.failure(CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected during 0xE5.")))
            return
        }
        let capturedSyncNs = syncOpenedAtNs
        bleQueue.asyncAfter(deadline: .now() + .milliseconds(15)) { [weak self] in
            guard let self else { return }
            var ns = capturedSyncNs
            self.streamTxnSlots(padded: padded, index: index + 1, syncOpenedAtNs: &ns, onDone: onDone)
        }
    }

    private func commitTxn(
        txID: UInt8,
        slotCount: UInt8,
        crc16: UInt16,
        attempt: Int,
        completion: @escaping @Sendable (Result<Void, CLIError>) -> Void
    ) {
        guard writeRawFrame(FrameBuilder.txnCommit(txID: txID, slotCount: slotCount, crc16: crc16)) else {
            completion(.failure(CLIError.bleIO(subtype: "not_connected", message: "BLE peripheral not connected at 0xEF.")))
            return
        }
        waitForFrame(timeoutMs: 3500, description: "0xEF terminal commit receipt", matching: {
            if case .slotReceipt(let r) = $0,
               r.command == 0xEF,
               (r.txID == txID || r.txID == 0),
               (r.status == .applied || r.status == .rejected)
            {
                return true
            }
            return false
        }) { [weak self] res in
            guard let self else { return }
            switch res {
            case .failure(let err):
                completion(.failure(err))
            case .success(.slotReceipt(let r)):
                if r.status == .applied && r.errorRaw == ProtocolErrorCode.none.rawValue {
                    completion(.success(()))
                } else if r.status == .rejected && r.error == .busy && attempt < 2 {
                    self.bleQueue.asyncAfter(deadline: .now() + .milliseconds(600)) {
                        self.commitTxn(txID: txID, slotCount: slotCount, crc16: crc16, attempt: attempt + 1, completion: completion)
                    }
                } else {
                    completion(.failure(CLIError.firmwareRejected(command: 0xEF, error: r.error, rawError: r.errorRaw)))
                }
            default:
                completion(.failure(CLIError.bleIO(message: "Unexpected frame for 0xEF.")))
            }
        }
    }

    // MARK: - Formatting & Utility Helpers

    private static func formatFieldsPayload(_ fields: [UInt8: HostFieldFrame]) -> ([String: Any], [[String: Any]]) {
        var dict: [String: Any] = [:]
        var detail: [[String: Any]] = []
        for k in fields.keys.sorted() {
            if let v = fields[k] {
                dict[String(format: "0x%02X", k)] = Int(v.value)
                detail.append([
                    "fid": Int(v.fid),
                    "value": Int(v.value),
                    "result": Int(v.resultRaw),
                    "layout_version": Int(v.layoutVersion),
                ])
            }
        }
        return (dict, detail)
    }

    private static func encodeSlotDict(_ slot: SlotConfig) -> [String: Any] {
        [
            "slot_id": Int(slot.slotID),
            "raw_hex": HexCodec.encode(slot.encode()),
            "click": ActionSpec.decompile(slot.click, platform: .macos).dslString,
            "double": ActionSpec.decompile(slot.double, platform: .macos).dslString,
            "long": ActionSpec.decompile(slot.long, platform: .macos).dslString,
        ]
    }

    private static func intParam(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }

    private static func isCheerDeviceName(_ name: String?) -> Bool {
        guard let name else { return false }
        return name.lowercased().hasPrefix("cheer")
    }

    private static func inferChannel(from name: String) -> Int? {
        guard let idx = name.lastIndex(of: "_") else { return nil }
        let suffix = name[name.index(after: idx)...]
        guard let num = Int(suffix), (1...3).contains(num) else { return nil }
        return num
    }

    private static func isMICFailure(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "CBInternalErrorDomain" && nsError.code == 31 { return true }
        if nsError.localizedDescription.lowercased().contains("mic failure") { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isMICFailure(underlying)
        }
        return false
    }

    private func cancelTimer(_ slot: inout DispatchSourceTimer?) {
        if let t = slot {
            t.setEventHandler {}
            t.cancel()
            slot = nil
        }
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate (All on `bleQueue`)

extension DaemonBLEManager: CBCentralManagerDelegate, CBPeripheralDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        debugLogger?("Central state -> \(central.state.rawValue)")
        switch central.state {
        case .poweredOn:
            if state == .needsRepair {
                // Bluetooth radio toggled off->on: reset breaker so user can recover without restarting cvd.
                consecutiveMICFailures = 0
                state = .waitingBluetooth
            }
            if state != .stopped && peripheral == nil {
                backoffIndex = 0
                attemptDiscoverAndConnect()
            }
        case .unauthorized:
            lastErrorMessage = "Bluetooth TCC unauthorized for cvd (com.cheervibe.daemon)."
            infoLogger?(lastErrorMessage!)
        case .poweredOff, .resetting:
            let msg = central.state == .resetting ? "macOS Bluetooth daemon is resetting." : "macOS Bluetooth is powered off."
            lastErrorMessage = msg
            if state != .stopped {
                teardownConnection(
                    to: .waitingBluetooth,
                    error: CLIError.bleIO(subtype: "bluetooth_unavailable", message: msg),
                    deferPeripheralRelease: true
                )
            }
        default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard state == .scanning else { return }
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let uuid = peripheral.identifier.uuidString.uppercased()
        if let targetUUID, uuid != targetUUID { return }
        if let targetChannel, Self.inferChannel(from: name ?? "") != targetChannel { return }
        guard targetUUID != nil || Self.isCheerDeviceName(name) else { return }

        debugLogger?("Discovered CheerVibe via scan: \(name ?? "CheerVibe") (\(uuid)) RSSI=\(RSSI)")
        beginConnect(to: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard peripheral === self.peripheral, state == .connecting else { return }
        debugLogger?("Connected to \(peripheral.identifier.uuidString); discovering services (excluding OTA 1912)")
        writeChar = nil
        dataNotifyChar = nil
        audioDataNotifyChar = nil
        audioMicNotifyChar = nil
        disChars.removeAll()

        peripheral.discoverServices([
            Self.dataServiceUUID,
            Self.audioServiceUUID,
            Self.disServiceUUID,
            Self.batteryServiceUUID,
            Self.gapServiceUUID,
        ])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        peripheral.delegate = nil
        guard peripheral === self.peripheral else { return }
        if tripMICFailureIfNeeded(error) { return }
        debugLogger?("didFailToConnect: \(error?.localizedDescription ?? "unknown")")
        teardownConnection(
            to: .backoff,
            error: CLIError.bleIO(subtype: "connect_failed", message: error?.localizedDescription ?? "BLE connect failed."),
            deferPeripheralRelease: true
        )
        scheduleBackoffReconnect()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // macOS 27.2 `-[CBService invalidate]` stack-overflow mitigation:
        // Clear delegate FIRST; never call cancelPeripheralConnection or touch services synchronously here.
        peripheral.delegate = nil

        guard peripheral === self.peripheral else { return }
        if state == .stopped { return }
        if tripMICFailureIfNeeded(error) { return }

        infoLogger?("BLE disconnected (\(error?.localizedDescription ?? "clean")); deferring release +0.5s and restoring default mic")
        teardownConnection(
            to: .backoff,
            error: CLIError.bleIO(subtype: "disconnected", message: "BLE peripheral disconnected."),
            deferPeripheralRelease: true
        )
        let gen = connectionGeneration
        bleQueue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            guard let self, self.connectionGeneration == gen, self.state == .backoff else { return }
            self.scheduleBackoffReconnect()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard peripheral === self.peripheral else { return }
        if tripMICFailureIfNeeded(error) { return }
        if let error {
            infoLogger?("didDiscoverServices error: \(error.localizedDescription)")
            forceDisconnectAndReconnect(reason: "didDiscoverServices failed: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services, !services.isEmpty else {
            infoLogger?("No services discovered; disconnecting to retry")
            forceDisconnectAndReconnect(reason: "No GATT services discovered.")
            return
        }

        pendingCharServices = services.count
        for svc in services {
            switch svc.uuid {
            case Self.dataServiceUUID:
                peripheral.discoverCharacteristics(
                    [Self.dataNotifyUUID, Self.dataWriteUUID, Self.dataNotifySecondaryUUID],
                    for: svc
                )
            case Self.audioServiceUUID:
                peripheral.discoverCharacteristics([Self.audioMicNotifyUUID], for: svc)
            case Self.disServiceUUID:
                peripheral.discoverCharacteristics([Self.modelUUID, Self.serialUUID, Self.firmwareUUID, Self.softwareUUID], for: svc)
            case Self.batteryServiceUUID:
                peripheral.discoverCharacteristics([Self.batteryLevelUUID], for: svc)
            case Self.gapServiceUUID:
                peripheral.discoverCharacteristics([Self.gapNameUUID], for: svc)
            default:
                pendingCharServices -= 1
            }
        }
        if pendingCharServices <= 0 {
            infoLogger?("No expected CheerVibe GATT services found; reconnecting")
            forceDisconnectAndReconnect(reason: "Expected CheerVibe GATT services missing.")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if tripMICFailureIfNeeded(error) { return }
        if let error {
            debugLogger?("didDiscoverCharacteristicsFor \(service.uuid) error: \(error.localizedDescription)")
        } else {
            for c in service.characteristics ?? [] {
                if c.uuid == Self.otaWriteUUID { continue } // Hard fence: NEVER touch OTA 2b12!
                switch c.uuid {
                case Self.dataNotifyUUID:
                    dataNotifyChar = c
                case Self.dataNotifySecondaryUUID:
                    audioDataNotifyChar = c
                case Self.dataWriteUUID:
                    writeChar = c
                case Self.audioMicNotifyUUID:
                    audioMicNotifyChar = c
                case Self.modelUUID, Self.serialUUID, Self.firmwareUUID, Self.softwareUUID,
                     Self.batteryLevelUUID, Self.gapNameUUID:
                    disChars[c.uuid] = c
                default:
                    break
                }
            }
        }

        pendingCharServices -= 1
        guard pendingCharServices <= 0 else { return }

        guard let dn = dataNotifyChar, writeChar != nil else {
            infoLogger?("Required 2b10/2b11 characteristics missing; disconnecting")
            central?.cancelPeripheralConnection(peripheral)
            return
        }

        if !dn.isNotifying {
            infoLogger?("Subscribing to control notify \(dn.uuid.uuidString)")
            peripheral.setNotifyValue(true, for: dn)
        }
        if let primaryAudio = audioDataNotifyChar ?? audioMicNotifyChar {
            if !primaryAudio.isNotifying {
                infoLogger?("Subscribing to audio stream notify \(primaryAudio.uuid.uuidString)")
                peripheral.setNotifyValue(true, for: primaryAudio)
            }
        } else {
            infoLogger?("Warning: neither 2b14 nor 2b18 audio notify characteristic was discovered")
        }

        if dn.isNotifying {
            startPostSubscribeHandshake()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if tripMICFailureIfNeeded(error) { return }
        if let error {
            infoLogger?("didUpdateNotificationStateFor \(characteristic.uuid) error: \(error.localizedDescription)")
            if characteristic.uuid == Self.dataNotifyUUID && state == .connecting {
                forceDisconnectAndReconnect(reason: "Control notify subscription failed: \(error.localizedDescription)")
            }
            return
        }
        infoLogger?("Notify state updated for \(characteristic.uuid.uuidString): isNotifying=\(characteristic.isNotifying)")
        if characteristic.uuid == Self.dataNotifyUUID && state == .connecting {
            if characteristic.isNotifying {
                startPostSubscribeHandshake()
            } else {
                forceDisconnectAndReconnect(reason: "Control notify did not become active.")
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if tripMICFailureIfNeeded(error) { return }

        if activeReadUUID == characteristic.uuid {
            let cb = activeReadCompletion
            cancelActiveDISRead()
            cb?(error == nil ? characteristic.value : nil)
            return
        }

        if let error {
            debugLogger?("RX error on \(characteristic.uuid): \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }

        // 1. Audio hot path (`...2b14` primary / `...2b18` fallback):
        //    DIRECT synchronous call on `bleQueue` with `UnsafeRawBufferPointer` — ZERO Task, ZERO copy, ZERO heap allocs!
        if characteristic.uuid == Self.dataNotifySecondaryUUID || characteristic.uuid == Self.audioMicNotifyUUID {
            data.withUnsafeBytes { raw in
                voiceController?.handleAudioPacket(raw)
            }
            return
        }

        // 2. Control/event path (`...2b10`)
        guard characteristic.uuid == Self.dataNotifyUUID else { return }
        let rawFrames = FrameParser.splitFrames(data)
        for raw in rawFrames {
            debugLogger?("RX <- 2b10 (16B): \(HexCodec.encode(raw))")
            if rawCollectBuffer != nil {
                rawCollectBuffer?.append(raw)
            }
            guard let parsed = try? FrameParser.parse(raw) else { continue }

            switch parsed {
            case .slotEvent(let ev):
                if VoiceMode(actionCode: ev.actionCode) != nil {
                    voiceController?.handleSlotEvent(ev)
                } else if HostActionKind(actionCode: ev.actionCode) != nil {
                    hostDispatcher?.dispatch(ev)
                }

            case .slotReceipt(let r) where r.command == 0xE5 && r.status == .rejected:
                txnE5Rejection = r

            default:
                if case .deviceStatus(let st) = parsed {
                    lastStatusFrame = st
                }
                if let waiter = activeWaiter, waiter.predicate(parsed) {
                    activeWaiter = nil
                    waiter.timer.setEventHandler {}
                    waiter.timer.cancel()
                    waiter.completion(.success(parsed))
                }
                // No active waiter -> drop immediately (zero idle mailbox buffer retention!)
            }
        }
    }
}
