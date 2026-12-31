import CCheerVibeDSP
import CoreAudio
import Darwin
import Dispatch
import Foundation

// MARK: - Virtual Mic Driver Candidate & Priority Registry

public struct VirtualMicDriverCandidate: Sendable, Equatable {
    public let uid: String
    public let driverName: String
    public let driverPath: String

    public init(uid: String, driverName: String, driverPath: String) {
        self.uid = uid
        self.driverName = driverName
        self.driverPath = driverPath
    }
}

// MARK: - CoreAudio Virtual Mic Inspection & Control (Zero AudioToolbox / Zero AppKit)

public struct CoreAudioDeviceInfo: Sendable, Equatable {
    public let deviceID: UInt32
    public let uid: String
    public let name: String
    public let inputChannels: Int
    public let outputChannels: Int
    public let sampleRate: Double
    public let outputFormatValid: Bool
    public let outputFormatDescription: String
    public let isDefaultInput: Bool
    public let isDefaultOutput: Bool
    public let isBuiltIn: Bool

    public init(
        deviceID: UInt32,
        uid: String,
        name: String,
        inputChannels: Int,
        outputChannels: Int,
        sampleRate: Double,
        outputFormatValid: Bool,
        outputFormatDescription: String,
        isDefaultInput: Bool,
        isDefaultOutput: Bool,
        isBuiltIn: Bool
    ) {
        self.deviceID = deviceID
        self.uid = uid
        self.name = name
        self.inputChannels = inputChannels
        self.outputChannels = outputChannels
        self.sampleRate = sampleRate
        self.outputFormatValid = outputFormatValid
        self.outputFormatDescription = outputFormatDescription
        self.isDefaultInput = isDefaultInput
        self.isDefaultOutput = isDefaultOutput
        self.isBuiltIn = isBuiltIn
    }

    public func toDictionary() -> [String: Any] {
        [
            "device_id": Int(deviceID),
            "uid": uid,
            "name": name,
            "input_channels": inputChannels,
            "output_channels": outputChannels,
            "sample_rate": sampleRate,
            "output_format_valid": outputFormatValid,
            "output_format_description": outputFormatDescription,
            "is_default_input": isDefaultInput,
            "is_default_output": isDefaultOutput,
            "is_built_in": isBuiltIn,
        ]
    }
}

public struct VirtualMicCheckReport: Sendable, Equatable {
    public let expectedUID: String
    public let micDriver: String
    public let driverInstalled: Bool
    public let driverPath: String
    public let deviceFound: Bool
    public let device: CoreAudioDeviceInfo?
    public let defaultInputUID: String?
    public let defaultInputName: String?
    public let defaultOutputUID: String?
    public let defaultOutputName: String?
    public let ready: Bool
    public let message: String

    public func toDictionary() -> [String: Any] {
        var dict: [String: Any] = [
            "expected_uid": expectedUID,
            "mic_uid": expectedUID,
            "mic_driver": micDriver,
            "driver_installed": driverInstalled,
            "driver_path": driverPath,
            "device_found": deviceFound,
            "ready": ready,
            "message": message,
        ]
        if let device { dict["device"] = device.toDictionary() }
        if let defaultInputUID { dict["default_input_uid"] = defaultInputUID }
        if let defaultInputName { dict["default_input_name"] = defaultInputName }
        if let defaultOutputUID { dict["default_output_uid"] = defaultOutputUID }
        if let defaultOutputName { dict["default_output_name"] = defaultOutputName }
        return dict
    }
}

public enum VirtualMicError: Error, LocalizedError, Sendable {
    case deviceNotFound(uid: String)
    case invalidStreams(uid: String, inputChannels: Int, outputChannels: Int)
    case ringAllocationFailed
    case coreAudioError(operation: String, status: OSStatus)

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound(let uid):
            return "Virtual microphone device '\(uid)' not found in CoreAudio HAL."
        case .invalidStreams(let uid, let inCh, let outCh):
            return "Virtual microphone '\(uid)' requires both Input and Output streams (got in=\(inCh), out=\(outCh))."
        case .ringAllocationFailed:
            return "Failed to mmap SPSC audio ring buffer."
        case .coreAudioError(let op, let status):
            return "CoreAudio '\(op)' failed with OSStatus \(status)."
        }
    }
}

/// Synchronous protocol abstracted for deterministic unit testing of `VoiceSessionController`
/// without mutating host CoreAudio devices.
public protocol VirtualMicControlling: AnyObject, Sendable {
    /// Pre-allocates (`mmap`) the lock-free SPSC ring buffer before sending `0x27=0x02` (~2 µs).
    func prepareRingBuffer() throws
    func startStream() throws
    func stopStream()
    @discardableResult
    func writeMono16k(_ samples: UnsafePointer<Int16>, count: Int, gainPercent: Float) -> Float
    func resetAudioBuffer()
    func switchToVirtualMic()
    func restoreDefaultInputDevice()
    func sanitizeDefaultDevicesOnStartup()
    func handleSystemWake()
}

/// Native CoreAudio HAL output engine optimized for sub-millisecond voice startup latency:
///
/// 1. **Multi-virtual-mic auto-discovery priority**:
///    `--mic-uid` / `daemon.yaml` `mic_uid` > `CVMic.driver` > `CheerVibeMic.driver` > `BlackHole 2ch`.
/// 2. **Lazy CoreAudio HAL init**: startup checks driver bundles via POSIX `access()` ONLY.
/// 3. **On-demand `mmap`/`munmap` ring buffer**: 128 KB (`16384` stereo frames) mapped at `t=0` via
///    `prepareRingBuffer()` (~2 µs) and immediately `munmap()`'d on `stopStream()` (0 KB idle footprint).
/// 4. **Persistent `AudioDeviceIOProcID`**: registered ONCE with `'suse'` Input=0 on first voice session
///    and retained across sessions (`stopStream()` calls only `AudioDeviceStop` + `munmap` — 0% idle CPU,
///    0 callbacks, 0 KB ring buffer; eliminates ~31 ms `CreateIOProcID` + `'suse'` + `DestroyIOProcID` XPC
///    per keypress!). Destroyed only on wake/hotplug/process exit.
/// 5. **Cached Default Input Listener (`AudioObjectAddPropertyListenerBlock`)**: tracks the user's real
///    default input device asynchronously off the hot path so `switchToVirtualMic()` needs at most
///    1× 4B read + 1× 4B write XPC (zero `getDeviceName` or `listAllDevices` on `Fn` keypress!).
/// 6. **Dynamic CoreAudio frame size**: IOProc computes `mDataByteSize / 8` dynamically (supports 128-frame
///    ultra-low-latency `CVMic.driver`, 512-frame `CheerVibeMic.driver`, and any `[64..4096]` buffer size).
public final class VirtualMicOutput: VirtualMicControlling, @unchecked Sendable {
    public typealias Logger = @Sendable (String) -> Void

    public static let cvMicUID = "com.cheervibe.virtualmic.device"
    public static let legacyCheerVibeMicUID = "com.cheerdots.cheervibe.virtualmic.device"
    public static let blackHole2chUID = "BlackHole2ch_UID"

    public static let virtualMicUID = cvMicUID
    public static let driverPath = "/Library/Audio/Plug-Ins/HAL/CVMic.driver"

    public static let expectedSampleRate: Double = 48_000.0
    public static let expectedChannels = 2
    public static let expectedBytesPerFrame = 8

    public static let knownVirtualMicDrivers: [VirtualMicDriverCandidate] = [
        VirtualMicDriverCandidate(
            uid: cvMicUID,
            driverName: "CVMic.driver",
            driverPath: "/Library/Audio/Plug-Ins/HAL/CVMic.driver"
        ),
        VirtualMicDriverCandidate(
            uid: legacyCheerVibeMicUID,
            driverName: "CheerVibeMic.driver",
            driverPath: "/Library/Audio/Plug-Ins/HAL/CheerVibeMic.driver"
        ),
        VirtualMicDriverCandidate(
            uid: blackHole2chUID,
            driverName: "BlackHole 2ch",
            driverPath: "/Library/Audio/Plug-Ins/HAL/BlackHole2ch.driver"
        ),
    ]

    public static let knownVirtualMicUIDs: Set<String> = Set(knownVirtualMicDrivers.map(\.uid))

    public let ringBuffer: AudioRingBuffer
    public let preferredUID: String?
    private let logger: Logger?

    // Control state (serialized on caller's single serial `bleQueue`)
    private var activeDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var registeredIOProcDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var cachedVirtualMicID: AudioDeviceID = kAudioObjectUnknown
    private var _activeMicUID: String
    private var _activeDriverName: String
    private var _activeDriverPath: String
    private var ioProcID: AudioDeviceIOProcID?
    private var isStreaming = false
    private var holdMode: Bool
    private var _halInitialized = false

    private var previousInputDeviceID: AudioDeviceID?
    private var previousInputDeviceUID: String?

    // Background-updated cache of the user's current REAL default input device (eliminates hot-path UID/name XPC!)
    private let observedRealMicLock: UnsafeMutablePointer<os_unfair_lock_s>
    private var observedRealMicID: AudioDeviceID = kAudioObjectUnknown
    private var observedRealMicUID: String?
    private var defaultInputListenerBlock: AudioObjectPropertyListenerBlock?
    private var defaultInputListenerInstalled = false

    public init(
        capacityFrames: Int = AudioRingBuffer.defaultCapacityFrames,
        holdMode: Bool = false,
        eagerHAL: Bool = false,
        preferredUID: String? = nil,
        logger: Logger? = nil
    ) {
        let trimmedPref = preferredUID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePref = (trimmedPref?.isEmpty == false) ? trimmedPref : nil
        self.preferredUID = effectivePref
        self.ringBuffer = AudioRingBuffer(capacityFrames: capacityFrames, allocateImmediately: false)
        self.holdMode = holdMode
        self.logger = logger
        self.observedRealMicLock = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        self.observedRealMicLock.initialize(to: os_unfair_lock_s())

        // Pure POSIX `access()` filesystem probe at startup (ZERO CoreAudio HAL calls!).
        if let selected = Self.selectDriverByFilesystem(preferredUID: effectivePref) {
            self._activeMicUID = selected.uid
            self._activeDriverName = selected.driverName
            self._activeDriverPath = selected.driverPath
        } else {
            self._activeMicUID = effectivePref ?? Self.cvMicUID
            self._activeDriverName = "none"
            self._activeDriverPath = Self.driverPath
        }

        if eagerHAL {
            ensureHALInitialized()
            sanitizeDefaultDevicesOnStartup()
        }
    }

    deinit {
        removeDefaultInputListener()
        teardownIOProc()
        if _halInitialized {
            restoreDefaultInputDevice()
        }
        observedRealMicLock.deinitialize(count: 1)
        observedRealMicLock.deallocate()
    }

    public var halInitialized: Bool { _halInitialized }
    public var activeMicUID: String { _activeMicUID }
    public var activeDriverName: String { _activeDriverName }

    public static var isDriverBundleInstalled: Bool {
        selectDriverByFilesystem(preferredUID: nil) != nil
    }

    public var isReadyLightweight: Bool {
        if _halInitialized {
            return cachedVirtualMicID != kAudioObjectUnknown
        }
        return Self.selectDriverByFilesystem(preferredUID: preferredUID) != nil
    }

    // MARK: - Pure Priority Selection & Blacklist Helpers (Unit-Testable)

    public static func isVirtualMicUID(_ uid: String, configuredUID: String? = nil) -> Bool {
        if knownVirtualMicUIDs.contains(uid) {
            return true
        }
        if let configuredUID, !configuredUID.isEmpty, uid == configuredUID {
            return true
        }
        return false
    }

    public static func selectDriverByFilesystem(
        preferredUID: String?,
        pathExists: (String) -> Bool = { Darwin.access($0, F_OK) == 0 }
    ) -> VirtualMicDriverCandidate? {
        if let pref = preferredUID?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty {
            if let known = knownVirtualMicDrivers.first(where: { $0.uid == pref }) {
                return known
            }
            return VirtualMicDriverCandidate(uid: pref, driverName: "custom(\(pref))", driverPath: "")
        }
        for candidate in knownVirtualMicDrivers {
            if pathExists(candidate.driverPath) {
                return candidate
            }
        }
        return nil
    }

    public static func selectDeviceFromHAL(
        devices: [CoreAudioDeviceInfo],
        preferredUID: String?
    ) -> (device: CoreAudioDeviceInfo, candidate: VirtualMicDriverCandidate)? {
        if let pref = preferredUID?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty {
            guard let dev = devices.first(where: { $0.uid == pref }) else {
                return nil
            }
            let cand = knownVirtualMicDrivers.first(where: { $0.uid == pref })
                ?? VirtualMicDriverCandidate(uid: pref, driverName: "custom(\(pref))", driverPath: "")
            return (dev, cand)
        }
        for candidate in knownVirtualMicDrivers {
            if let dev = devices.first(where: { $0.uid == candidate.uid && $0.inputChannels > 0 && $0.outputChannels > 0 }) {
                return (dev, candidate)
            }
        }
        for candidate in knownVirtualMicDrivers {
            if let dev = devices.first(where: { $0.uid == candidate.uid }) {
                return (dev, candidate)
            }
        }
        return nil
    }

    public static func pickFallbackRealInputDevice(
        from devices: [CoreAudioDeviceInfo],
        configuredUID: String? = nil
    ) -> CoreAudioDeviceInfo? {
        let candidates = devices.filter {
            !isVirtualMicUID($0.uid, configuredUID: configuredUID) && $0.inputChannels > 0
        }
        if let builtIn = candidates.first(where: { $0.isBuiltIn }) { return builtIn }
        if let macBook = candidates.first(where: {
            $0.name.localizedCaseInsensitiveContains("macbook") || $0.name.localizedCaseInsensitiveContains("built-in")
        }) { return macBook }
        return candidates.first
    }

    public static func pickFallbackRealOutputDevice(
        from devices: [CoreAudioDeviceInfo],
        configuredUID: String? = nil
    ) -> CoreAudioDeviceInfo? {
        let candidates = devices.filter {
            !isVirtualMicUID($0.uid, configuredUID: configuredUID) && $0.outputChannels > 0
        }
        if let builtIn = candidates.first(where: { $0.isBuiltIn }) { return builtIn }
        return candidates.first
    }

    // MARK: - Read-Only HAL Inspection (`cvd --check-mic`)

    public static func inspectVirtualMic(preferredUID: String? = nil) -> VirtualMicCheckReport {
        let devices = listAllDevices()
        let defaultInputID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let defaultOutputID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)

        let defaultInput = devices.first { $0.deviceID == defaultInputID }
        let defaultOutput = devices.first { $0.deviceID == defaultOutputID }

        let matched = selectDeviceFromHAL(devices: devices, preferredUID: preferredUID)
        let fsCandidate = selectDriverByFilesystem(preferredUID: preferredUID)

        let activeCandidate = matched?.candidate ?? fsCandidate ?? knownVirtualMicDrivers[0]
        let driverInstalled = activeCandidate.driverPath.isEmpty
            ? (matched != nil)
            : (Darwin.access(activeCandidate.driverPath, F_OK) == 0)

        let mic = matched?.device
        let ready = (mic != nil) && (mic!.inputChannels > 0) && (mic!.outputChannels > 0) && mic!.outputFormatValid
        let message: String
        if let mic {
            if ready {
                message = "\(activeCandidate.driverName) (\(mic.name)) detected and ready (48kHz / 2ch / Float32, id=\(mic.deviceID))."
            } else {
                message = "\(activeCandidate.driverName) (\(mic.name), id=\(mic.deviceID)) found but stream/format mismatch: \(mic.outputFormatDescription)."
            }
        } else if driverInstalled && !activeCandidate.driverPath.isEmpty {
            message = "Driver bundle exists at \(activeCandidate.driverPath), but device UID '\(activeCandidate.uid)' is not registered in coreaudiod."
        } else if let pref = preferredUID, !pref.isEmpty {
            message = "Configured virtual mic UID '\(pref)' not found in CoreAudio HAL."
        } else {
            message = "No supported virtual mic driver found (checked CVMic.driver, CheerVibeMic.driver, BlackHole 2ch)."
        }

        return VirtualMicCheckReport(
            expectedUID: activeCandidate.uid,
            micDriver: matched?.candidate.driverName ?? fsCandidate?.driverName ?? "none",
            driverInstalled: driverInstalled,
            driverPath: activeCandidate.driverPath,
            deviceFound: mic != nil,
            device: mic,
            defaultInputUID: defaultInput?.uid,
            defaultInputName: defaultInput?.name,
            defaultOutputUID: defaultOutput?.uid,
            defaultOutputName: defaultOutput?.name,
            ready: ready,
            message: message
        )
    }

    public static func listAllDevices() -> [CoreAudioDeviceInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0
        else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        let defaultInputID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let defaultOutputID = readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)

        return deviceIDs.compactMap { devID in
            guard let uid = readStringProperty(deviceID: devID, selector: kAudioDevicePropertyDeviceUID) else {
                return nil
            }
            let name = readStringProperty(deviceID: devID, selector: kAudioObjectPropertyName) ?? uid
            let inCh = readChannelCount(deviceID: devID, scope: kAudioDevicePropertyScopeInput)
            let outCh = readChannelCount(deviceID: devID, scope: kAudioDevicePropertyScopeOutput)
            let sampleRate = readNominalSampleRate(deviceID: devID) ?? 0.0
            let (fmtValid, fmtDesc) = inspectOutputStreamFormat(deviceID: devID)
            let transport = readTransportType(deviceID: devID)

            return CoreAudioDeviceInfo(
                deviceID: devID,
                uid: uid,
                name: name,
                inputChannels: inCh,
                outputChannels: outCh,
                sampleRate: sampleRate,
                outputFormatValid: fmtValid,
                outputFormatDescription: fmtDesc,
                isDefaultInput: devID == defaultInputID,
                isDefaultOutput: devID == defaultOutputID,
                isBuiltIn: transport == kAudioDeviceTransportTypeBuiltIn
            )
        }
    }

    // MARK: - VirtualMicControlling

    /// Pre-maps the 128 KB lock-free SPSC ring buffer via `mmap(MAP_ANON)` (~2 µs) so early
    /// `2b14` SBC frames arriving during `switchToVirtualMic()` / `startStream()` are never dropped.
    public func prepareRingBuffer() throws {
        guard ringBuffer.allocate() else {
            throw VirtualMicError.ringAllocationFailed
        }
    }

    public func startStream() throws {
        if isStreaming {
            return
        }
        ensureHALInitialized()
        try startStreamInternal()
    }

    /// Stops IO (`AudioDeviceStop`) and immediately `munmap()`s the 128 KB ring buffer (0% idle CPU,
    /// 0 KB dirty ring pages), while RETAINING the pre-registered `ioProcID` so the next keypress skips
    /// `AudioDeviceCreateIOProcID` + `'suse'` XPC!
    public func stopStream() {
        if holdMode {
            // Do NOT call ringBuffer.reset() while CoreAudio IOProc is actively consuming;
            // the IOProc drains any remaining frames in < 3 ms without risking SPSC underflow.
            return
        }
        stopStreamKeepingIOProc()
    }

    /// Full teardown destroying `ioProcID` and unmapping ring buffer (used on shutdown / wake / deinit).
    public func forceStopStream() {
        teardownIOProc()
    }

    @discardableResult
    public func writeMono16k(_ samples: UnsafePointer<Int16>, count: Int, gainPercent: Float = 100.0) -> Float {
        ringBuffer.writeMono16k(samples, count: count, gainPercent: gainPercent).peak
    }

    public func resetAudioBuffer() {
        ringBuffer.reset()
    }

    /// Ultra-fast hot-path switch to virtual mic:
    /// Uses cached `cachedVirtualMicID` + listener-cached real default input `(deviceID, uid)` so
    /// the common keypress path executes ONLY 1× 4B read + 1× 4B write XPC (zero string/name queries!).
    public func switchToVirtualMic() {
        ensureHALInitialized()
        let micID = resolveVirtualMicIDHotPath()
        guard micID != kAudioObjectUnknown else {
            logger?("switchToVirtualMic: no supported virtual mic found (preferred=\(preferredUID ?? "auto"))")
            return
        }

        let currentID = Self.readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        if currentID != kAudioObjectUnknown && currentID != micID {
            os_unfair_lock_lock(observedRealMicLock)
            let obsID = observedRealMicID
            let obsUID = observedRealMicUID
            os_unfair_lock_unlock(observedRealMicLock)

            if currentID == obsID, let uid = obsUID {
                // Fast RAM-cache hit: 0 extra XPC!
                previousInputDeviceID = currentID
                previousInputDeviceUID = uid
            } else if let uid = Self.readStringProperty(deviceID: currentID, selector: kAudioDevicePropertyDeviceUID),
                      !Self.isVirtualMicUID(uid, configuredUID: preferredUID)
            {
                previousInputDeviceID = currentID
                previousInputDeviceUID = uid
                os_unfair_lock_lock(observedRealMicLock)
                observedRealMicID = currentID
                observedRealMicUID = uid
                os_unfair_lock_unlock(observedRealMicLock)
            }
        }

        if currentID != micID {
            var status = Self.setDefaultDeviceID(micID, selector: kAudioHardwarePropertyDefaultInputDevice)
            if status != noErr {
                // Cached AudioDeviceID may be stale after coreaudiod restart -> refresh once and retry.
                cachedVirtualMicID = kAudioObjectUnknown
                let refreshedID = resolveVirtualMicIDHotPath()
                if refreshedID != kAudioObjectUnknown && refreshedID != micID {
                    status = Self.setDefaultDeviceID(refreshedID, selector: kAudioHardwarePropertyDefaultInputDevice)
                }
            }
            if status != noErr {
                logger?("Failed to switch default input device to \(_activeDriverName): OSStatus=\(status)")
            }
        }
    }

    /// Restores the saved real default input device ONLY when macOS default input is still on a virtual mic,
    /// preventing hijacking of a newly connected Bluetooth headset (AirPods / FreeBuds) or USB mic.
    public func restoreDefaultInputDevice() {
        guard _halInitialized else { return }

        let savedID = previousInputDeviceID
        let savedUID = previousInputDeviceUID
        previousInputDeviceID = nil
        previousInputDeviceUID = nil

        let currentID = Self.readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        if currentID != kAudioObjectUnknown,
           let currentUID = Self.readStringProperty(deviceID: currentID, selector: kAudioDevicePropertyDeviceUID),
           !Self.isVirtualMicUID(currentUID, configuredUID: preferredUID)
        {
            // User or macOS already switched default input to a real device (e.g. AirPods / FreeBuds); keep it.
            return
        }

        // Fast path: saved real device is still alive at the same AudioDeviceID -> 1 setDefault XPC!
        if let prevID = savedID, let prevUID = savedUID,
           !Self.isVirtualMicUID(prevUID, configuredUID: preferredUID),
           Self.readStringProperty(deviceID: prevID, selector: kAudioDevicePropertyDeviceUID) == prevUID
        {
            if currentID != prevID {
                let status = Self.setDefaultDeviceID(prevID, selector: kAudioHardwarePropertyDefaultInputDevice)
                if status == noErr {
                    logger?("Restored default input device -> id=\(prevID) (\(prevUID))")
                    return
                }
            } else {
                return
            }
        }

        // Slow fallback (e.g. Bluetooth headset unplugged mid-session): enumerate & pick real fallback mic.
        let devices = Self.listAllDevices()
        let currentUID = devices.first(where: { $0.deviceID == currentID })?.uid

        var targetDevice: CoreAudioDeviceInfo? = nil
        if let prevUID = savedUID, !Self.isVirtualMicUID(prevUID, configuredUID: preferredUID) {
            targetDevice = devices.first { $0.uid == prevUID && $0.inputChannels > 0 }
        }
        if targetDevice == nil, let curUID = currentUID,
           Self.isVirtualMicUID(curUID, configuredUID: preferredUID)
        {
            targetDevice = Self.pickFallbackRealInputDevice(from: devices, configuredUID: preferredUID)
        }

        guard let target = targetDevice,
              !Self.isVirtualMicUID(target.uid, configuredUID: preferredUID)
        else {
            return
        }

        if currentID != target.deviceID {
            let status = Self.setDefaultDeviceID(target.deviceID, selector: kAudioHardwarePropertyDefaultInputDevice)
            if status == noErr {
                logger?("Restored default input device -> \(target.name) (id=\(target.deviceID))")
            } else {
                logger?("Failed to restore default input device \(target.name): OSStatus=\(status)")
            }
        }
    }

    /// Startup/lazy self-check: recovers if default input OR default output was stuck on ANY virtual mic.
    public func sanitizeDefaultDevicesOnStartup() {
        ensureHALInitialized()
        let devices = Self.listAllDevices()

        let defaultInID = Self.readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        if let currentIn = devices.first(where: { $0.deviceID == defaultInID }),
           Self.isVirtualMicUID(currentIn.uid, configuredUID: preferredUID),
           let fallbackIn = Self.pickFallbackRealInputDevice(from: devices, configuredUID: preferredUID)
        {
            let status = Self.setDefaultDeviceID(fallbackIn.deviceID, selector: kAudioHardwarePropertyDefaultInputDevice)
            logger?("Startup recovery: default input stuck on \(currentIn.name) -> restored to \(fallbackIn.name) (status=\(status))")
        }

        let defaultOutID = Self.readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
        if let currentOut = devices.first(where: { $0.deviceID == defaultOutID }),
           Self.isVirtualMicUID(currentOut.uid, configuredUID: preferredUID),
           let fallbackOut = Self.pickFallbackRealOutputDevice(from: devices, configuredUID: preferredUID)
        {
            let status = Self.setDefaultDeviceID(fallbackOut.deviceID, selector: kAudioHardwarePropertyDefaultOutputDevice)
            logger?("Startup recovery: default output stuck on \(currentOut.name) -> restored to \(fallbackOut.name) (status=\(status))")
        }
    }

    public func handleSystemWake() {
        let wasStreaming = isStreaming
        // Destroy and invalidate cached IOProc across sleep/wake so CoreAudio rebuilds cleanly.
        teardownIOProc()
        cachedVirtualMicID = kAudioObjectUnknown
        if wasStreaming {
            logger?("System wake detected while virtual mic stream active; recreating CoreAudio IOProc")
            do {
                try startStreamInternal()
            } catch {
                logger?("Failed to recreate IOProc after wake: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Lazy CoreAudio HAL Cold-Init + Default-Input Listener

    private func ensureHALInitialized() {
        guard !_halInitialized else { return }
        let t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        if let (devID, cand) = Self.resolveActiveVirtualMicID(preferredUID: preferredUID) {
            cachedVirtualMicID = devID
            _activeMicUID = cand.uid
            _activeDriverName = cand.driverName
            _activeDriverPath = cand.driverPath
        } else {
            cachedVirtualMicID = kAudioObjectUnknown
        }
        _halInitialized = true

        // Snapshot current real default input device & install async property listener off the hot path.
        refreshObservedRealDefaultInput()
        installDefaultInputListener()

        let elapsedMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1_000_000.0
        logger?(String(
            format: "CoreAudio HAL cold-init: %.2f ms (driver=%@, uid=%@, mic_id=%u)",
            elapsedMs, _activeDriverName, _activeMicUID, cachedVirtualMicID
        ))

        // Guard against system-wide mute if default output was stuck on any virtual mic.
        let defaultOutID = Self.readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
        if defaultOutID != kAudioObjectUnknown,
           let outUID = Self.readStringProperty(deviceID: defaultOutID, selector: kAudioDevicePropertyDeviceUID),
           Self.isVirtualMicUID(outUID, configuredUID: preferredUID)
        {
            let devices = Self.listAllDevices()
            if let fallbackOut = Self.pickFallbackRealOutputDevice(from: devices, configuredUID: preferredUID) {
                let status = Self.setDefaultDeviceID(fallbackOut.deviceID, selector: kAudioHardwarePropertyDefaultOutputDevice)
                logger?("HAL cold-init recovery: default output stuck on \(outUID) -> \(fallbackOut.name) (status=\(status))")
            }
        }
    }

    private func refreshObservedRealDefaultInput() {
        let curID = Self.readDefaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        guard curID != kAudioObjectUnknown,
              let curUID = Self.readStringProperty(deviceID: curID, selector: kAudioDevicePropertyDeviceUID),
              !Self.isVirtualMicUID(curUID, configuredUID: preferredUID)
        else {
            return
        }
        os_unfair_lock_lock(observedRealMicLock)
        observedRealMicID = curID
        observedRealMicUID = curUID
        os_unfair_lock_unlock(observedRealMicLock)
    }

    private func installDefaultInputListener() {
        guard !defaultInputListenerInstalled else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.refreshObservedRealDefaultInput()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.global(qos: .utility),
            block
        )
        if status == noErr {
            defaultInputListenerBlock = block
            defaultInputListenerInstalled = true
        }
    }

    private func removeDefaultInputListener() {
        guard defaultInputListenerInstalled, let block = defaultInputListenerBlock else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            DispatchQueue.global(qos: .utility),
            block
        )
        defaultInputListenerBlock = nil
        defaultInputListenerInstalled = false
    }

    /// Zero-XPC cached lookup on hot path (falls back to HAL scan only if unknown).
    private func resolveVirtualMicIDHotPath() -> AudioDeviceID {
        if cachedVirtualMicID != kAudioObjectUnknown {
            return cachedVirtualMicID
        }
        if let (devID, cand) = Self.resolveActiveVirtualMicID(preferredUID: preferredUID) {
            cachedVirtualMicID = devID
            _activeMicUID = cand.uid
            _activeDriverName = cand.driverName
            _activeDriverPath = cand.driverPath
            return devID
        }
        return kAudioObjectUnknown
    }

    private static func resolveActiveVirtualMicID(preferredUID: String?) -> (AudioDeviceID, VirtualMicDriverCandidate)? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0
        else {
            return nil
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return nil
        }

        var byUID: [String: AudioDeviceID] = [:]
        byUID.reserveCapacity(count)
        for devID in deviceIDs {
            if let uid = readStringProperty(deviceID: devID, selector: kAudioDevicePropertyDeviceUID) {
                byUID[uid] = devID
            }
        }

        if let pref = preferredUID?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty {
            guard let id = byUID[pref] else { return nil }
            let cand = knownVirtualMicDrivers.first(where: { $0.uid == pref })
                ?? VirtualMicDriverCandidate(uid: pref, driverName: "custom(\(pref))", driverPath: "")
            return (id, cand)
        }

        for cand in knownVirtualMicDrivers {
            if let id = byUID[cand.uid] {
                return (id, cand)
            }
        }
        return nil
    }

    // MARK: - Persistent CoreAudio IOProc Lifecycle

    private func startStreamInternal() throws {
        var devID = resolveVirtualMicIDHotPath()
        guard devID != kAudioObjectUnknown else {
            throw VirtualMicError.deviceNotFound(uid: _activeMicUID)
        }

        if !ringBuffer.isAllocated {
            guard ringBuffer.allocate() else {
                throw VirtualMicError.ringAllocationFailed
            }
        }

        // Fast path: reuse persistent pre-registered IOProcID (eliminates ~31 ms CreateIOProcID + 'suse' XPC!).
        if let existingProc = ioProcID, registeredIOProcDeviceID == devID {
            let startStatus = AudioDeviceStart(devID, existingProc)
            if startStatus == noErr {
                activeDeviceID = devID
                isStreaming = true
                return
            }
            // Device ID may have changed after coreaudiod restart -> tear down and re-register once.
            logger?("AudioDeviceStart on cached IOProc failed (OSStatus=\(startStatus)); re-registering IOProc")
            _ = AudioDeviceDestroyIOProcID(devID, existingProc)
            ioProcID = nil
            registeredIOProcDeviceID = kAudioObjectUnknown
            cachedVirtualMicID = kAudioObjectUnknown
            devID = resolveVirtualMicIDHotPath()
            guard devID != kAudioObjectUnknown else {
                ringBuffer.deallocate()
                throw VirtualMicError.deviceNotFound(uid: _activeMicUID)
            }
        } else if let staleProc = ioProcID, registeredIOProcDeviceID != kAudioObjectUnknown {
            _ = AudioDeviceDestroyIOProcID(registeredIOProcDeviceID, staleProc)
            ioProcID = nil
            registeredIOProcDeviceID = kAudioObjectUnknown
        }

        // Cold IOProc registration (once per process lifetime / device change)
        var inCh = Self.readChannelCount(deviceID: devID, scope: kAudioDevicePropertyScopeInput)
        var outCh = Self.readChannelCount(deviceID: devID, scope: kAudioDevicePropertyScopeOutput)
        if inCh <= 0 || outCh <= 0 {
            // Re-resolve once in case coreaudiod restarted and invalidated cachedVirtualMicID.
            cachedVirtualMicID = kAudioObjectUnknown
            devID = resolveVirtualMicIDHotPath()
            if devID != kAudioObjectUnknown {
                inCh = Self.readChannelCount(deviceID: devID, scope: kAudioDevicePropertyScopeInput)
                outCh = Self.readChannelCount(deviceID: devID, scope: kAudioDevicePropertyScopeOutput)
            }
        }
        guard devID != kAudioObjectUnknown, inCh > 0 && outCh > 0 else {
            ringBuffer.deallocate()
            throw VirtualMicError.invalidStreams(
                uid: _activeMicUID,
                inputChannels: inCh,
                outputChannels: outCh
            )
        }

        let clientData = UnsafeMutableRawPointer(ringBuffer.rawRingPointer)
        var procID: AudioDeviceIOProcID?
        let createStatus = AudioDeviceCreateIOProcID(devID, Self.ioRenderCallback, clientData, &procID)
        guard createStatus == noErr, let validProcID = procID else {
            ringBuffer.deallocate()
            throw VirtualMicError.coreAudioError(operation: "AudioDeviceCreateIOProcID", status: createStatus)
        }

        do {
            try Self.disableInputScopeForIOProc(deviceID: devID, ioProcID: validProcID)
        } catch {
            _ = AudioDeviceDestroyIOProcID(devID, validProcID)
            ringBuffer.deallocate()
            throw error
        }

        let startStatus = AudioDeviceStart(devID, validProcID)
        guard startStatus == noErr else {
            _ = AudioDeviceDestroyIOProcID(devID, validProcID)
            ringBuffer.deallocate()
            throw VirtualMicError.coreAudioError(operation: "AudioDeviceStart", status: startStatus)
        }

        registeredIOProcDeviceID = devID
        activeDeviceID = devID
        ioProcID = validProcID
        isStreaming = true
        logger?("CoreAudio IOProc registered & started on \(_activeDriverName) (id=\(devID), input scope disabled, mmap ring=128KB)")
    }

    /// Stops IO and immediately `munmap()`s ring buffer, retaining `ioProcID` for instant subsequent starts.
    private func stopStreamKeepingIOProc() {
        if isStreaming {
            if activeDeviceID != kAudioObjectUnknown, let procID = ioProcID {
                _ = AudioDeviceStop(activeDeviceID, procID)
            }
            activeDeviceID = kAudioObjectUnknown
            isStreaming = false
            logger?("CoreAudio IOProc stopped (id retained); unmapping 128KB ring buffer")
        }
        if ringBuffer.isAllocated {
            ringBuffer.deallocate()
        }
    }

    /// Destroys `ioProcID` completely (process shutdown / sleep-wake / deinit).
    private func teardownIOProc() {
        if isStreaming, activeDeviceID != kAudioObjectUnknown, let procID = ioProcID {
            _ = AudioDeviceStop(activeDeviceID, procID)
        }
        isStreaming = false
        activeDeviceID = kAudioObjectUnknown

        if let procID = ioProcID, registeredIOProcDeviceID != kAudioObjectUnknown {
            _ = AudioDeviceDestroyIOProcID(registeredIOProcDeviceID, procID)
        }
        ioProcID = nil
        registeredIOProcDeviceID = kAudioObjectUnknown

        if ringBuffer.isAllocated {
            ringBuffer.deallocate()
        }
    }

    /// Real-time CoreAudio C callback — strictly wait-free, zero locks, zero allocations, zero ObjC/Swift runtime calls.
    /// Dynamically adapts to any CoreAudio buffer size (`128` frames on `CVMic.driver`, `512` on `CheerVibeMic.driver`, etc.).
    private static let ioRenderCallback: AudioDeviceIOProc = {
        _, _, _, _, outOutputData, _, inClientData -> OSStatus in
        guard let clientData = inClientData else {
            return noErr
        }
        let ringPtr = clientData.assumingMemoryBound(to: cv_spsc_ring_t.self)
        let bufferList = UnsafeMutableAudioBufferListPointer(outOutputData)
        for i in 0..<bufferList.count {
            let buf = bufferList[i]
            guard let rawData = buf.mData, buf.mDataByteSize >= 8 else { continue }
            let frameCount = Int(buf.mDataByteSize) / 8
            let floatPtr = rawData.assumingMemoryBound(to: Float.self)
            _ = cv_ring_pop_48k_stereo(ringPtr, floatPtr, frameCount)
        }
        return noErr
    }

    private static func disableInputScopeForIOProc(deviceID: AudioDeviceID, ioProcID: AudioDeviceIOProcID) throws {
        var streamsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var streamsSize: UInt32 = 0
        let streamCount: Int
        if AudioObjectGetPropertyDataSize(deviceID, &streamsAddr, 0, nil, &streamsSize) == noErr, streamsSize > 0 {
            streamCount = max(1, Int(streamsSize) / MemoryLayout<AudioStreamID>.size)
        } else {
            streamCount = 1
        }

        let usageByteSize = MemoryLayout<AudioHardwareIOProcStreamUsage>.size
            + max(0, streamCount - 1) * MemoryLayout<UInt32>.size
        let rawPtr = UnsafeMutableRawPointer.allocate(
            byteCount: usageByteSize,
            alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment
        )
        defer { rawPtr.deallocate() }
        memset(rawPtr, 0, usageByteSize)

        let usagePtr = rawPtr.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usagePtr.pointee.mIOProc = unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self)
        usagePtr.pointee.mNumberStreams = UInt32(streamCount)

        var suseAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(deviceID, &suseAddr, 0, nil, UInt32(usageByteSize), rawPtr)
        guard status == noErr else {
            throw VirtualMicError.coreAudioError(
                operation: "kAudioDevicePropertyIOProcStreamUsage(Input=0)",
                status: status
            )
        }
    }

    // MARK: - CoreAudio Property Helpers

    private static func readDefaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return status == noErr ? devID : kAudioObjectUnknown
    }

    private static func setDefaultDeviceID(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> OSStatus {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var mutableID = deviceID
        return AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &mutableID
        )
    }

    private static func readStringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() else {
            return nil
        }
        return str as String
    }

    private static func readNominalSampleRate(deviceID: AudioDeviceID) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0.0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate)
        return status == noErr ? rate : nil
    }

    private static func readTransportType(deviceID: AudioDeviceID) -> UInt32 {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &transport)
        return status == noErr ? transport : 0
    }

    private static func readChannelCount(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else {
            return 0
        }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        var total = 0
        for b in buffers {
            total += Int(b.mNumberChannels)
        }
        return total
    }

    private static func inspectOutputStreamFormat(deviceID: AudioDeviceID) -> (valid: Bool, description: String) {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &asbd)
        guard status == noErr else {
            return (false, "unavailable (OSStatus=\(status))")
        }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isPacked = (asbd.mFormatFlags & kAudioFormatFlagIsPacked) != 0
        let isInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
        let valid =
            asbd.mFormatID == kAudioFormatLinearPCM
            && isFloat
            && isPacked
            && isInterleaved
            && abs(asbd.mSampleRate - expectedSampleRate) < 1.0
            && asbd.mChannelsPerFrame == UInt32(expectedChannels)
            && asbd.mBytesPerFrame == UInt32(expectedBytesPerFrame)

        let desc = String(
            format: "%.0fHz/%uch/%ubit %@ (flags=0x%X, bpf=%u)",
            asbd.mSampleRate,
            asbd.mChannelsPerFrame,
            asbd.mBitsPerChannel,
            isFloat ? "Float32" : "Int",
            asbd.mFormatFlags,
            asbd.mBytesPerFrame
        )
        return (valid, desc)
    }
}
