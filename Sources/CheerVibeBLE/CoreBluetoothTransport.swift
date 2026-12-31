import CheerVibeCore
@preconcurrency import CoreBluetooth
import Foundation

// MARK: - CoreBluetooth Environment & Discovery Helpers

public enum CoreBluetoothEnvironment {
    /// Reads macOS Bluetooth TCC authorization without triggering a prompt.
    public static func authorizationStatus() -> BLEAuthorizationStatus {
        switch CBManager.authorization {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .allowedAlways: return .allowedAlways
        @unknown default: return .unknown
        }
    }

    static func mapPowerState(_ state: CBManagerState) -> BLEPowerState {
        switch state {
        case .unknown: return .unknown
        case .resetting: return .resetting
        case .unsupported: return .unsupported
        case .unauthorized: return .unauthorized
        case .poweredOff: return .poweredOff
        case .poweredOn: return .poweredOn
        @unknown default: return .unknown
        }
    }

    static func isCheerDeviceName(_ name: String?) -> Bool {
        guard let name else { return false }
        let lower = name.lowercased()
        return lower.hasPrefix("cheer")
    }
}

// MARK: - Short-Lived CoreBluetooth Client (Scan + Connect)

/// Manages a single short-lived `CBCentralManager` instance for discovery and connection.
/// Strictly avoids reconnect loops to sidestep macOS 27.2 `-[CBService invalidate]` stack overflow.
public final class CoreBluetoothTransport: NSObject, CheerVibeTransport, @unchecked Sendable {
    public typealias Logger = @Sendable (String) -> Void

    private static let dataServiceUUID = CBUUID(string: GATTUUIDs.dataService)
    private static let dataNotifyUUID = CBUUID(string: GATTUUIDs.dataNotify)
    private static let dataWriteUUID = CBUUID(string: GATTUUIDs.dataWrite)
    private static let audioServiceUUID = CBUUID(string: GATTUUIDs.audioService)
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

    public let device: DiscoveredDevice
    public let frameStream: AsyncThrowingStream<UplinkFrame, Error>

    private let queue: DispatchQueue
    private let logger: Logger?
    private let streamContinuation: AsyncThrowingStream<UplinkFrame, Error>.Continuation

    // All mutable state below is isolated to `queue`.
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var disCharacteristics: [CBUUID: CBCharacteristic] = [:]
    private var readValues: [CBUUID: Data] = [:]
    private var pendingReadContinuations: [CBUUID: CheckedContinuation<Data?, Error>] = [:]
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var connectContinuation: CheckedContinuation<Void, Error>?
    private var servicesContinuation: CheckedContinuation<Void, Error>?
    private var pendingCharServiceCount = 0
    private var charsContinuation: CheckedContinuation<Void, Error>?
    private var notifyContinuation: CheckedContinuation<Void, Error>?
    private var connectedFlag = false
    private var disconnectedExplicitly = false
    private var cachedMetadata: DeviceInfoMetadata?

    public var isConnected: Bool {
        get async {
            await withCheckedContinuation { cont in
                queue.async {
                    cont.resume(returning: self.connectedFlag && !self.disconnectedExplicitly)
                }
            }
        }
    }

    private init(
        device: DiscoveredDevice,
        central: CBCentralManager,
        peripheral: CBPeripheral,
        queue: DispatchQueue,
        logger: Logger?
    ) {
        self.device = device
        self.central = central
        self.peripheral = peripheral
        self.queue = queue
        self.logger = logger

        var captured: AsyncThrowingStream<UplinkFrame, Error>.Continuation!
        self.frameStream = AsyncThrowingStream(bufferingPolicy: .unbounded) { continuation in
            captured = continuation
        }
        self.streamContinuation = captured
        super.init()
    }

    // MARK: Static Power Check, Scan, and Connect

    /// Queries `CBCentralManager.state` briefly without scanning or connecting.
    public static func probePowerState(timeout: TimeInterval = 3.0) async -> BLEPowerState {
        let queue = DispatchQueue(label: "com.cheervibe.ble.power")
        let probe = PowerStateProbe(queue: queue)
        return await probe.run(timeout: timeout)
    }

    /// Discovers CheerVibe peripherals:
    /// 1. Always calls `retrieveConnectedPeripherals(withServices: [1910, 1911, 1912])` first
    ///    because HID-connected mice do NOT advertise!
    /// 2. Falls back to short BLE advertising scan if none found or `includeAdvertising == true`.
    public static func scan(
        duration: TimeInterval = 3.0,
        includeAdvertising: Bool = false,
        timeout: TimeInterval = 10.0,
        logger: Logger? = nil
    ) async throws -> [DiscoveredDevice] {
        try checkAuthorizationPreflight()
        let queue = DispatchQueue(label: "com.cheervibe.ble.scan")
        let scanner = DeviceScanner(queue: queue, logger: logger)
        return try await scanner.scan(
            duration: duration,
            includeAdvertising: includeAdvertising,
            timeout: timeout
        )
    }

    /// Connects to a target CheerVibe peripheral (by UUID, channel, or first discovered),
    /// discovers GATT services/characteristics, reads DIS metadata, and subscribes ONLY to `...2b10`.
    public static func connect(
        deviceUUID: String? = nil,
        channel: Int? = nil,
        timeout: TimeInterval = 10.0,
        logger: Logger? = nil
    ) async throws -> CoreBluetoothTransport {
        try checkAuthorizationPreflight()
        let queue = DispatchQueue(label: "com.cheervibe.ble.session")
        let connector = DeviceConnector(queue: queue, logger: logger)
        let (central, peripheral, discovered) = try await connector.findPeripheral(
            deviceUUID: deviceUUID,
            channel: channel,
            timeout: timeout
        )
        let transport = CoreBluetoothTransport(
            device: discovered,
            central: central,
            peripheral: peripheral,
            queue: queue,
            logger: logger
        )
        try await transport.establishLink(timeout: timeout)
        return transport
    }

    private static func checkAuthorizationPreflight() throws {
        let auth = CoreBluetoothEnvironment.authorizationStatus()
        switch auth {
        case .denied, .restricted:
            throw CLIError.blePermissionDenied(
                message: "Bluetooth permission is \(auth.rawValue) for this executable."
            )
        case .allowedAlways, .notDetermined, .unknown:
            break
        }
    }

    // MARK: Connection Lifecycle

    private func establishLink(timeout: TimeInterval) async throws {
        queue.sync {
            self.central?.delegate = self
            self.peripheral?.delegate = self
        }

        do {
            try await withTimeout(seconds: timeout, operationName: "BLE connect") {
                try await self.connectPeripheral()
            }
            try await withTimeout(seconds: timeout, operationName: "GATT service discovery") {
                try await self.discoverServices()
            }
            try await withTimeout(seconds: timeout, operationName: "GATT characteristic discovery") {
                try await self.discoverCharacteristics()
            }
            // Subscribe ONLY to `...2b10` (idempotent guard; NEVER touch `...2b12` OTA!).
            try await withTimeout(seconds: timeout, operationName: "Subscribe 2b10 notify") {
                try await self.subscribeDataNotify()
            }
        } catch {
            await disconnect()
            throw BLEErrorClassifier.mapError(error, context: "BLE link establishment failed")
        }
    }

    private func connectPeripheral() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let central = self.central, let peripheral = self.peripheral else {
                    cont.resume(throwing: CLIError.bleIO(message: "Central or peripheral unavailable."))
                    return
                }
                self.connectContinuation = cont
                self.logger?("BLE connecting to \(self.device.name) (\(self.device.uuid))")
                central.connect(peripheral, options: nil)
            }
        }
    }

    private func discoverServices() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let peripheral = self.peripheral else {
                    cont.resume(throwing: CLIError.bleIO(message: "Peripheral released before service discovery."))
                    return
                }
                self.servicesContinuation = cont
                // Deliberately exclude OTA service from discovery to guarantee 2b12 is never touched.
                peripheral.discoverServices([
                    Self.dataServiceUUID,
                    Self.disServiceUUID,
                    Self.batteryServiceUUID,
                    Self.gapServiceUUID,
                ])
            }
        }
    }

    private func discoverCharacteristics() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let peripheral = self.peripheral, let services = peripheral.services, !services.isEmpty else {
                    cont.resume(throwing: CLIError.bleIO(message: "No GATT services discovered on peripheral."))
                    return
                }
                self.charsContinuation = cont
                self.pendingCharServiceCount = services.count
                for service in services {
                    switch service.uuid {
                    case Self.dataServiceUUID:
                        peripheral.discoverCharacteristics([Self.dataNotifyUUID, Self.dataWriteUUID], for: service)
                    case Self.disServiceUUID:
                        peripheral.discoverCharacteristics(
                            [Self.modelUUID, Self.serialUUID, Self.firmwareUUID, Self.softwareUUID],
                            for: service
                        )
                    case Self.batteryServiceUUID:
                        peripheral.discoverCharacteristics([Self.batteryLevelUUID], for: service)
                    case Self.gapServiceUUID:
                        peripheral.discoverCharacteristics([Self.gapNameUUID], for: service)
                    default:
                        self.pendingCharServiceCount -= 1
                    }
                }
                if self.pendingCharServiceCount == 0 {
                    let c = self.charsContinuation
                    self.charsContinuation = nil
                    c?.resume()
                }
            }
        }
    }

    private func subscribeDataNotify() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard let peripheral = self.peripheral else {
                    cont.resume(throwing: CLIError.bleIO(message: "Peripheral disconnected before subscribing 2b10."))
                    return
                }
                guard let notifyChar = self.notifyCharacteristic else {
                    cont.resume(throwing: CLIError.bleIO(
                        subtype: "missing_characteristic",
                        message: "Required notify characteristic \(GATTUUIDs.dataNotify) not found."
                    ))
                    return
                }
                guard self.writeCharacteristic != nil else {
                    cont.resume(throwing: CLIError.bleIO(
                        subtype: "missing_characteristic",
                        message: "Required write characteristic \(GATTUUIDs.dataWrite) not found."
                    ))
                    return
                }
                // Idempotency guard: never call setNotifyValue(true) twice on an already notifying characteristic.
                if notifyChar.isNotifying {
                    self.logger?("BLE 2b10 already notifying; skipping duplicate setNotifyValue")
                    cont.resume()
                    return
                }
                self.notifyContinuation = cont
                self.logger?("BLE subscribing to \(GATTUUIDs.dataNotify)")
                peripheral.setNotifyValue(true, for: notifyChar)
            }
        }
    }

    // MARK: CheerVibeTransport

    public func readDeviceInfo() async throws -> DeviceInfoMetadata {
        if let cached = queue.sync(execute: { self.cachedMetadata }) {
            return cached
        }

        let modelData = try? await readOptionalCharacteristic(Self.modelUUID)
        let serialData = try? await readOptionalCharacteristic(Self.serialUUID)
        let fwData = try? await readOptionalCharacteristic(Self.firmwareUUID)
        let swData = try? await readOptionalCharacteristic(Self.softwareUUID)
        let gapData = try? await readOptionalCharacteristic(Self.gapNameUUID)
        let battData = try? await readOptionalCharacteristic(Self.batteryLevelUUID)

        func utf8(_ data: Data?) -> String? {
            guard let data, !data.isEmpty else { return nil }
            return String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines))
        }

        let battery: UInt8? = battData.flatMap { $0.first }.flatMap { $0 <= 100 ? $0 : nil }
        let meta = DeviceInfoMetadata(
            modelNumber: utf8(modelData),
            serialNumber: utf8(serialData),
            firmwareRevision: utf8(fwData),
            softwareRevision: utf8(swData),
            gapName: utf8(gapData),
            batteryLevel: battery
        )
        queue.sync { self.cachedMetadata = meta }
        return meta
    }

    private func readOptionalCharacteristic(_ uuid: CBUUID) async throws -> Data? {
        try await withTimeout(seconds: 2.0, operationName: "Read GATT \(uuid.uuidString)") {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data?, Error>) in
                self.queue.async {
                    guard let peripheral = self.peripheral, let char = self.disCharacteristics[uuid] else {
                        cont.resume(returning: nil)
                        return
                    }
                    self.pendingReadContinuations[uuid] = cont
                    peripheral.readValue(for: char)
                }
            }
        }
    }

    public func writeFrame(_ frame: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.disconnectedExplicitly, self.connectedFlag,
                      let peripheral = self.peripheral,
                      let writeChar = self.writeCharacteristic
                else {
                    cont.resume(throwing: CLIError.bleIO(
                        subtype: "not_connected",
                        message: "Cannot write frame: BLE peripheral is not connected."
                    ))
                    return
                }
                self.logger?("TX -> 2b11 (\(frame.count)B): \(HexCodec.encode(frame))")
                // Strictly .withoutResponse per protocol.md §1!
                peripheral.writeValue(Data(frame), for: writeChar, type: .withoutResponse)
                cont.resume()
            }
        }
    }

    public func disconnect() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                if self.disconnectedExplicitly {
                    cont.resume()
                    return
                }
                self.disconnectedExplicitly = true
                self.connectedFlag = false

                // Clear delegate BEFORE cancelling to avoid recursive CoreBluetooth callbacks
                // (macOS 27.2 `-[CBService invalidate]` stack overflow mitigation).
                let peripheral = self.peripheral
                let central = self.central
                peripheral?.delegate = nil
                central?.delegate = nil

                if let peripheral, let central,
                   peripheral.state == .connected || peripheral.state == .connecting
                {
                    central.cancelPeripheralConnection(peripheral)
                }

                self.writeCharacteristic = nil
                self.notifyCharacteristic = nil
                self.disCharacteristics.removeAll()
                self.peripheral = nil
                self.central = nil

                self.failAllPending(with: CLIError.bleIO(subtype: "disconnected", message: "BLE transport disconnected."))
                self.streamContinuation.finish()
                cont.resume()
            }
        }
    }

    private func failAllPending(with error: Error) {
        let mapped = BLEErrorClassifier.mapError(error, context: "BLE operation aborted")
        if let c = readyContinuation { readyContinuation = nil; c.resume(throwing: mapped) }
        if let c = connectContinuation { connectContinuation = nil; c.resume(throwing: mapped) }
        if let c = servicesContinuation { servicesContinuation = nil; c.resume(throwing: mapped) }
        if let c = charsContinuation { charsContinuation = nil; c.resume(throwing: mapped) }
        if let c = notifyContinuation { notifyContinuation = nil; c.resume(throwing: mapped) }
        let reads = pendingReadContinuations
        pendingReadContinuations.removeAll()
        for (_, c) in reads {
            c.resume(throwing: mapped)
        }
    }

    private func tripMICFailureIfNeeded(_ error: Error?) -> Bool {
        guard let error, BLEErrorClassifier.isMICFailure(error) else { return false }
        logger?("BLE MIC failure (CBInternalErrorDomain Code=31) detected! Circuit-breaking immediately.")
        let micError = CLIError.blePairingMICFailure()
        connectedFlag = false
        peripheral?.delegate = nil
        failAllPending(with: micError)
        streamContinuation.finish(throwing: micError)
        return true
    }
}

// MARK: - CBCentralManagerDelegate & CBPeripheralDelegate

extension CoreBluetoothTransport: CBCentralManagerDelegate, CBPeripheralDelegate {
    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let power = CoreBluetoothEnvironment.mapPowerState(central.state)
        logger?("BLE central state updated: \(power.rawValue)")
        if central.state != .poweredOn && connectedFlag {
            connectedFlag = false
            let err = CLIError.bleIO(subtype: "bluetooth_state_changed", message: "Bluetooth state changed to \(power.rawValue).")
            failAllPending(with: err)
            streamContinuation.finish(throwing: err)
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        logger?("BLE connected to \(peripheral.identifier.uuidString)")
        connectedFlag = true
        if let c = connectContinuation {
            connectContinuation = nil
            c.resume()
        }
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectedFlag = false
        if tripMICFailureIfNeeded(error) { return }
        let err = error.map { BLEErrorClassifier.mapError($0, context: "Failed to connect peripheral") }
            ?? CLIError.bleIO(subtype: "connect_failed", message: "Failed to connect to \(device.name).")
        if let c = connectContinuation {
            connectContinuation = nil
            c.resume(throwing: err)
        }
        streamContinuation.finish(throwing: err)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connectedFlag = false
        // Clear delegate first, never touch services or call cancelPeripheralConnection synchronously here.
        peripheral.delegate = nil
        if disconnectedExplicitly {
            return
        }
        if tripMICFailureIfNeeded(error) { return }
        let err = error.map { BLEErrorClassifier.mapError($0, context: "Peripheral disconnected unexpectedly") }
            ?? CLIError.bleIO(subtype: "unexpected_disconnect", message: "Peripheral disconnected unexpectedly.")
        failAllPending(with: err)
        streamContinuation.finish(throwing: err)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if tripMICFailureIfNeeded(error) { return }
        if let error {
            if let c = servicesContinuation {
                servicesContinuation = nil
                c.resume(throwing: BLEErrorClassifier.mapError(error, context: "Service discovery failed"))
            }
            return
        }
        if let c = servicesContinuation {
            servicesContinuation = nil
            c.resume()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if tripMICFailureIfNeeded(error) { return }
        if let error {
            if let c = charsContinuation {
                charsContinuation = nil
                c.resume(throwing: BLEErrorClassifier.mapError(error, context: "Characteristic discovery failed"))
            }
            return
        }
        for char in service.characteristics ?? [] {
            // Hard safety fence: never touch OTA 2b12.
            if char.uuid == Self.otaWriteUUID { continue }
            switch char.uuid {
            case Self.dataNotifyUUID:
                notifyCharacteristic = char
            case Self.dataWriteUUID:
                writeCharacteristic = char
            case Self.modelUUID, Self.serialUUID, Self.firmwareUUID, Self.softwareUUID,
                 Self.batteryLevelUUID, Self.gapNameUUID:
                disCharacteristics[char.uuid] = char
            default:
                break
            }
        }
        pendingCharServiceCount -= 1
        if pendingCharServiceCount <= 0, let c = charsContinuation {
            charsContinuation = nil
            c.resume()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if tripMICFailureIfNeeded(error) { return }
        if let error {
            if let c = notifyContinuation {
                notifyContinuation = nil
                c.resume(throwing: BLEErrorClassifier.mapError(error, context: "Failed to enable notifications on \(characteristic.uuid)"))
            }
            return
        }
        if characteristic.uuid == Self.dataNotifyUUID, let c = notifyContinuation {
            notifyContinuation = nil
            c.resume()
        }
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if tripMICFailureIfNeeded(error) { return }

        if let readCont = pendingReadContinuations.removeValue(forKey: characteristic.uuid) {
            if let error {
                readCont.resume(throwing: BLEErrorClassifier.mapError(error, context: "Read failed for \(characteristic.uuid)"))
            } else {
                readCont.resume(returning: characteristic.value)
            }
            return
        }

        guard characteristic.uuid == Self.dataNotifyUUID else { return }
        if let error {
            logger?("RX 2b10 error: \(error.localizedDescription)")
            return
        }
        guard let data = characteristic.value, !data.isEmpty else { return }
        let rawFrames = FrameParser.splitFrames(data)
        for raw in rawFrames {
            logger?("RX <- 2b10 (16B): \(HexCodec.encode(raw))")
            if let parsed = try? FrameParser.parse(raw) {
                streamContinuation.yield(parsed)
            }
        }
    }
}

// MARK: - Internal Helper: Power State Probe

private final class PowerStateProbe: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private var central: CBCentralManager?
    private var continuation: CheckedContinuation<BLEPowerState, Never>?

    init(queue: DispatchQueue) {
        self.queue = queue
        super.init()
    }

    func run(timeout: TimeInterval) async -> BLEPowerState {
        await withCheckedContinuation { cont in
            queue.async {
                self.continuation = cont
                self.central = CBCentralManager(
                    delegate: self,
                    queue: self.queue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false]
                )
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    if let c = self.continuation {
                        self.continuation = nil
                        let state = self.central.map { CoreBluetoothEnvironment.mapPowerState($0.state) } ?? .unknown
                        self.central?.delegate = nil
                        self.central = nil
                        c.resume(returning: state)
                    }
                }
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state != .unknown && central.state != .resetting else { return }
        if let c = continuation {
            continuation = nil
            let state = CoreBluetoothEnvironment.mapPowerState(central.state)
            central.delegate = nil
            self.central = nil
            c.resume(returning: state)
        }
    }
}

// MARK: - Internal Helper: Scanner & Peripheral Finder

private final class DeviceScanner: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private let logger: CoreBluetoothTransport.Logger?
    private var central: CBCentralManager?
    private var poweredOnContinuation: CheckedContinuation<Void, Error>?
    private var discoveredByUUID: [String: DiscoveredDevice] = [:]

    init(queue: DispatchQueue, logger: CoreBluetoothTransport.Logger?) {
        self.queue = queue
        self.logger = logger
        super.init()
    }

    func scan(duration: TimeInterval, includeAdvertising: Bool, timeout: TimeInterval) async throws -> [DiscoveredDevice] {
        try await waitForPoweredOn(timeout: timeout)

        let connectedDevices: [DiscoveredDevice] = await withCheckedContinuation { cont in
            queue.async {
                guard let central = self.central else {
                    cont.resume(returning: [])
                    return
                }
                let serviceUUIDs = GATTUUIDs.discoveryServices.map { CBUUID(string: $0) }
                let peripherals = central.retrieveConnectedPeripherals(withServices: serviceUUIDs)
                self.logger?("retrieveConnectedPeripherals returned \(peripherals.count) peripheral(s)")
                for p in peripherals {
                    let name = p.name ?? "CheerVibe"
                    let uuid = p.identifier.uuidString
                    let dev = DiscoveredDevice(uuid: uuid, name: name, rssi: nil, isConnectedToSystem: true)
                    self.discoveredByUUID[uuid] = dev
                }
                cont.resume(returning: Array(self.discoveredByUUID.values))
            }
        }

        if connectedDevices.isEmpty || includeAdvertising {
            let scanSecs = max(0.5, min(duration, timeout))
            queue.async {
                self.logger?("Starting fallback BLE advertising scan for \(scanSecs)s")
                self.central?.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            }
            try? await Task.sleep(nanoseconds: UInt64(scanSecs * 1_000_000_000))
            queue.sync {
                self.central?.stopScan()
            }
        }

        return queue.sync {
            self.central?.delegate = nil
            self.central = nil
            return self.discoveredByUUID.values.sorted { lhs, rhs in
                if lhs.isConnectedToSystem != rhs.isConnectedToSystem {
                    return lhs.isConnectedToSystem
                }
                return lhs.name < rhs.name
            }
        }
    }

    private func waitForPoweredOn(timeout: TimeInterval) async throws {
        try await withTimeout(seconds: timeout, operationName: "Bluetooth power on") {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.queue.async {
                    self.poweredOnContinuation = cont
                    self.central = CBCentralManager(
                        delegate: self,
                        queue: self.queue,
                        options: [CBCentralManagerOptionShowPowerAlertKey: false]
                    )
                }
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .unknown, .resetting:
            return
        case .poweredOn:
            if let c = poweredOnContinuation {
                poweredOnContinuation = nil
                c.resume()
            }
        case .unauthorized:
            if let c = poweredOnContinuation {
                poweredOnContinuation = nil
                c.resume(throwing: CLIError.blePermissionDenied(message: "CoreBluetooth reported state=unauthorized."))
            }
        case .poweredOff:
            if let c = poweredOnContinuation {
                poweredOnContinuation = nil
                c.resume(throwing: CLIError(
                    exitCode: .environmentError,
                    type: "ble_environment",
                    subtype: "bluetooth_powered_off",
                    code: 3004,
                    message: "macOS Bluetooth is powered off.",
                    hint: "Enable Bluetooth in System Settings or Control Center."
                ))
            }
        case .unsupported:
            if let c = poweredOnContinuation {
                poweredOnContinuation = nil
                c.resume(throwing: CLIError(
                    exitCode: .environmentError,
                    type: "ble_environment",
                    subtype: "bluetooth_unsupported",
                    code: 3005,
                    message: "Bluetooth Low Energy is unsupported on this host."
                ))
            }
        @unknown default:
            break
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        guard CoreBluetoothEnvironment.isCheerDeviceName(advName) else { return }
        let uuid = peripheral.identifier.uuidString
        let name = advName ?? "CheerVibe"
        if discoveredByUUID[uuid] == nil {
            discoveredByUUID[uuid] = DiscoveredDevice(
                uuid: uuid,
                name: name,
                rssi: RSSI.intValue,
                isConnectedToSystem: false
            )
        }
    }
}

private final class DeviceConnector: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private let queue: DispatchQueue
    private let logger: CoreBluetoothTransport.Logger?
    private var central: CBCentralManager?
    private var poweredOnContinuation: CheckedContinuation<Void, Error>?
    private var scanMatchContinuation: CheckedContinuation<(CBPeripheral, DiscoveredDevice), Error>?
    private var targetUUID: String?
    private var targetChannel: Int?

    init(queue: DispatchQueue, logger: CoreBluetoothTransport.Logger?) {
        self.queue = queue
        self.logger = logger
        super.init()
    }

    func findPeripheral(
        deviceUUID: String?,
        channel: Int?,
        timeout: TimeInterval
    ) async throws -> (CBCentralManager, CBPeripheral, DiscoveredDevice) {
        self.targetUUID = deviceUUID?.uppercased()
        self.targetChannel = channel

        try await withTimeout(seconds: timeout, operationName: "Bluetooth power on") {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                self.queue.async {
                    self.poweredOnContinuation = cont
                    self.central = CBCentralManager(
                        delegate: self,
                        queue: self.queue,
                        options: [CBCentralManagerOptionShowPowerAlertKey: false]
                    )
                }
            }
        }

        // Step 1: Try retrievePeripherals(withIdentifiers:) if explicit UUID given, and
        // ALWAYS try retrieveConnectedPeripherals(withServices: [1910, 1911, 1912]) first!
        let directMatch: (CBCentralManager, CBPeripheral, DiscoveredDevice)? = queue.sync {
            guard let central = self.central else { return nil }
            let serviceUUIDs = GATTUUIDs.discoveryServices.map { CBUUID(string: $0) }
            let connected = central.retrieveConnectedPeripherals(withServices: serviceUUIDs)
            self.logger?("retrieveConnectedPeripherals found \(connected.count) peripheral(s)")

            if let match = self.selectPeripheral(from: connected, isConnectedToSystem: true) {
                return (central, match.0, match.1)
            }

            if let uuidStr = self.targetUUID, let nsUUID = UUID(uuidString: uuidStr) {
                let byID = central.retrievePeripherals(withIdentifiers: [nsUUID])
                if let match = self.selectPeripheral(from: byID, isConnectedToSystem: false) {
                    return (central, match.0, match.1)
                }
            }
            return nil
        }

        if let directMatch {
            return directMatch
        }

        // Step 2: Fallback short advertising scan for `Cheer*`
        let scanTimeout = min(max(timeout * 0.5, 2.0), 5.0)
        do {
            let (peripheral, discovered) = try await withTimeout(seconds: scanTimeout, operationName: "BLE fallback scan") {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(CBPeripheral, DiscoveredDevice), Error>) in
                    self.queue.async {
                        self.scanMatchContinuation = cont
                        self.logger?("No connected CheerVibe found; falling back to short advertising scan (\(scanTimeout)s)")
                        self.central?.scanForPeripherals(withServices: nil, options: nil)
                    }
                }
            }
            let central = queue.sync { () -> CBCentralManager in
                self.central?.stopScan()
                return self.central!
            }
            return (central, peripheral, discovered)
        } catch {
            queue.sync {
                self.central?.stopScan()
                self.central?.delegate = nil
                self.central = nil
            }
            if let cli = error as? CLIError, cli.exitCode == .environmentError {
                throw cli
            }
            throw CLIError.deviceNotFound()
        }
    }

    private func selectPeripheral(
        from list: [CBPeripheral],
        isConnectedToSystem: Bool
    ) -> (CBPeripheral, DiscoveredDevice)? {
        for p in list {
            let name = p.name ?? "CheerVibe"
            let uuid = p.identifier.uuidString
            let dev = DiscoveredDevice(uuid: uuid, name: name, rssi: nil, isConnectedToSystem: isConnectedToSystem)
            if let targetUUID, uuid.uppercased() != targetUUID {
                continue
            }
            if let targetChannel, dev.channel != targetChannel {
                continue
            }
            return (p, dev)
        }
        return nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .unknown, .resetting:
            return
        case .poweredOn:
            if let c = poweredOnContinuation {
                poweredOnContinuation = nil
                c.resume()
            }
        case .unauthorized:
            if let c = poweredOnContinuation {
                poweredOnContinuation = nil
                c.resume(throwing: CLIError.blePermissionDenied(message: "CoreBluetooth state is unauthorized."))
            }
        case .poweredOff:
            if let c = poweredOnContinuation {
                poweredOnContinuation = nil
                c.resume(throwing: CLIError(
                    exitCode: .environmentError,
                    type: "ble_environment",
                    subtype: "bluetooth_powered_off",
                    code: 3004,
                    message: "macOS Bluetooth is powered off.",
                    hint: "Enable Bluetooth in System Settings or Control Center."
                ))
            }
        default:
            if let c = poweredOnContinuation {
                poweredOnContinuation = nil
                c.resume(throwing: CLIError.bleIO(message: "Bluetooth state unavailable: \(central.state.rawValue)."))
            }
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        guard CoreBluetoothEnvironment.isCheerDeviceName(advName) else { return }
        let uuid = peripheral.identifier.uuidString
        let dev = DiscoveredDevice(uuid: uuid, name: advName ?? "CheerVibe", rssi: RSSI.intValue, isConnectedToSystem: false)
        if let targetUUID, uuid.uppercased() != targetUUID { return }
        if let targetChannel, dev.channel != targetChannel { return }
        if let c = scanMatchContinuation {
            scanMatchContinuation = nil
            central.stopScan()
            c.resume(returning: (peripheral, dev))
        }
    }
}

// MARK: - Generic Async Timeout Helper

private final class TimeoutGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func complete(_ result: Result<T, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }
}

func withTimeout<T: Sendable>(
    seconds: TimeInterval,
    operationName: String,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    // Race using an unstructured one-shot gate so non-cancellable CoreBluetooth continuations
    // cannot hang the structured TaskGroup exit past the timeout deadline.
    try await withCheckedThrowingContinuation { continuation in
        let gate = TimeoutGate(continuation)
        let opTask = Task {
            do {
                let value = try await operation()
                gate.complete(.success(value))
            } catch {
                gate.complete(.failure(error))
            }
        }
        Task {
            let nanos = UInt64(max(seconds, 0.01) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            opTask.cancel()
            gate.complete(.failure(CLIError.bleIO(
                subtype: "timeout",
                message: "\(operationName) timed out after \(String(format: "%.1f", seconds))s."
            )))
        }
    }
}
