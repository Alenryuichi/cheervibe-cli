import CheerVibeWire
import Darwin
import Dispatch
import Foundation

// MARK: - Voice Session Timing Constants (`docs/audio-daemon-spec.md` §3.3)

public struct VoiceSessionTiming: Sendable, Equatable {
    public var shortTapMinFrames: Int
    public var shortTapGraceSeconds: TimeInterval
    public var micOffDrainSeconds: TimeInterval
    public var voiceTailDrainSeconds: TimeInterval
    public var micOffVerifySeconds: TimeInterval
    public var firstPacketWatchdogSeconds: TimeInterval
    public var strayAudioThrottleSeconds: TimeInterval
    public var strayAudioMinPackets: Int
    public var strayAudioDebounceSeconds: TimeInterval

    /// Low-latency production constants tuned for 3.33 ms CVMic.driver:
    /// 0.30 s (~60 BLE frames) drains in-flight tail audio without locking hardware buttons for a full second.
    public static let production = VoiceSessionTiming(
        shortTapMinFrames: 20,
        shortTapGraceSeconds: 0.6,
        micOffDrainSeconds: 0.30,
        voiceTailDrainSeconds: 0.45,
        micOffVerifySeconds: 3.0,
        firstPacketWatchdogSeconds: 2.5,
        strayAudioThrottleSeconds: 2.0,
        strayAudioMinPackets: 10,
        strayAudioDebounceSeconds: 0.25
    )

    public init(
        shortTapMinFrames: Int = 20,
        shortTapGraceSeconds: TimeInterval = 0.6,
        micOffDrainSeconds: TimeInterval = 0.30,
        voiceTailDrainSeconds: TimeInterval = 0.45,
        micOffVerifySeconds: TimeInterval = 3.0,
        firstPacketWatchdogSeconds: TimeInterval = 2.5,
        strayAudioThrottleSeconds: TimeInterval = 2.0,
        strayAudioMinPackets: Int = 10,
        strayAudioDebounceSeconds: TimeInterval = 0.25
    ) {
        self.shortTapMinFrames = shortTapMinFrames
        self.shortTapGraceSeconds = shortTapGraceSeconds
        self.micOffDrainSeconds = micOffDrainSeconds
        self.voiceTailDrainSeconds = voiceTailDrainSeconds
        self.micOffVerifySeconds = micOffVerifySeconds
        self.firstPacketWatchdogSeconds = firstPacketWatchdogSeconds
        self.strayAudioThrottleSeconds = strayAudioThrottleSeconds
        self.strayAudioMinPackets = strayAudioMinPackets
        self.strayAudioDebounceSeconds = strayAudioDebounceSeconds
    }
}

public enum VoiceSessionPhase: String, Sendable, Equatable {
    case idle
    case active
    case shortTapGrace = "short_tap_grace"
    case draining
    case verifyingOff = "verifying_off"
}

public struct VoiceSessionSnapshot: Sendable, Equatable {
    public let phase: VoiceSessionPhase
    public let activeSlotID: UInt8?
    public let framesReceived: Int
    public let lastSessionFrames: Int
    public let totalFramesReceived: Int
    public let lastSessionPeakLevel: Float
    public let totalSessions: Int
    public let strayResetCount: Int
    public let latePacketsInVerify: Int
}

// MARK: - Single-Queue Synchronous VoiceSessionController (Zero Swift Concurrency, Zero Hot-Path Allocations)

/// Event-driven voice session controller isolated to a single serial `DispatchQueue` (`bleQueue`).
///
/// Zero `actor`, zero `async`/`await`, zero `Task`:
/// - `handleAudioPacket(_ bytes: UnsafeRawBufferPointer)` runs synchronously on `bleQueue`, decoding
///   directly via `CCheerVibeDSP` `cv_sbc_feed_callback` into the lock-free `mmap` SPSC ring buffer
///   with **zero heap allocations per 5 ms BLE audio packet**!
/// - All 6 production protection timers use lightweight `DispatchSourceTimer` on `queue`, guarded by
///   a monotonic `sessionToken` so no timer can ever fire across sessions.
/// - Hardware directly injects BLE HID dictation shortcuts; this controller NEVER synthesizes keyboard events.
public final class VoiceSessionController: @unchecked Sendable {
    public typealias CommandSender = @Sendable ([UInt8]) -> Void
    public typealias ResubscribeHandler = @Sendable () -> Void
    public typealias Logger = @Sendable (String) -> Void

    private let queue: DispatchQueue
    private let micOutput: any VirtualMicControlling
    private let commandSender: CommandSender
    private let resubscribeAudio: ResubscribeHandler
    private let timing: VoiceSessionTiming
    private let gainPercent: Float
    public let lockMicWhileConnected: Bool
    private let logger: Logger?

    private let decoder = TelinkSBCDecoder()

    // State (isolated exclusively to `queue`)
    private var phase: VoiceSessionPhase = .idle
    private var sessionToken: UInt64 = 0
    private var activeSlotID: UInt8?
    private var sessionStartNs: UInt64 = 0
    private var framesReceived: Int = 0
    private var sessionPeakLevel: Float = 0.0
    private var lastSessionFrames: Int = 0
    private var totalFramesReceived: Int = 0
    private var lastSessionPeakLevel: Float = 0.0
    private var recoveredOnce: Bool = false
    private var micOffSentInDrain: Bool = false
    private var totalSessions: Int = 0
    private var strayResetCount: Int = 0
    private var latePacketsInVerify: Int = 0

    // Monotonic uptime timestamps (ns) — zero `Date()` / Foundation calendar overhead on hot path
    private var lastStrayResetNs: UInt64 = 0
    private var strayBurstCount: Int = 0
    private var strayBurstStartNs: UInt64 = 0
    private var strayBurstLastNs: UInt64 = 0

    // Active DispatchSourceTimers (isolated to `queue`)
    private var firstPacketWatchdogTimer: DispatchSourceTimer?
    private var shortTapGraceTimer: DispatchSourceTimer?
    private var micOffDrainTimer: DispatchSourceTimer?
    private var tailDrainTimer: DispatchSourceTimer?
    private var verifyOffTimer: DispatchSourceTimer?

    public init(
        queue: DispatchQueue,
        micOutput: any VirtualMicControlling,
        timing: VoiceSessionTiming = .production,
        gainPercent: Float = 100.0,
        lockMicWhileConnected: Bool = false,
        commandSender: @escaping CommandSender,
        resubscribeAudio: @escaping ResubscribeHandler = {},
        logger: Logger? = nil
    ) {
        self.queue = queue
        self.micOutput = micOutput
        self.timing = timing
        self.gainPercent = gainPercent
        self.lockMicWhileConnected = lockMicWhileConnected
        self.commandSender = commandSender
        self.resubscribeAudio = resubscribeAudio
        self.logger = logger
    }

    deinit {
        cancelAllTimers()
    }

    /// Must be read on `queue`.
    public var currentPhase: VoiceSessionPhase { phase }

    /// True while audio streaming or tail drain is active (read on `queue`).
    public var isVoiceBusy: Bool {
        phase == .active || phase == .shortTapGrace || phase == .draining
    }

    /// Must be read on `queue`.
    public func snapshot() -> VoiceSessionSnapshot {
        VoiceSessionSnapshot(
            phase: phase,
            activeSlotID: activeSlotID,
            framesReceived: framesReceived,
            lastSessionFrames: lastSessionFrames,
            totalFramesReceived: totalFramesReceived,
            lastSessionPeakLevel: lastSessionPeakLevel,
            totalSessions: totalSessions,
            strayResetCount: strayResetCount,
            latePacketsInVerify: latePacketsInVerify
        )
    }

    // MARK: - 1. Handle `0xEB` Slot Events (`ACT_VOICE` action codes 1, 2, 3)

    /// Must be called on `queue`. Returns `true` if `event` is a voice action (`actionCode` 1..3).
    @discardableResult
    public func handleSlotEvent(_ event: SlotEventFrame) -> Bool {
        guard let voiceMode = VoiceMode(actionCode: event.actionCode) else {
            return false
        }
        guard let evPhase = event.phase else {
            logger?("Voice 0xEB ignored: unknown phase raw=\(event.phaseRaw)")
            return true
        }

        logger?("Voice 0xEB slot=\(event.slotID) mode=\(voiceMode.rawValue) phase=\(evPhase)")

        switch voiceMode {
        case .ptt:
            switch evPhase {
            case .down:
                switch phase {
                case .idle, .verifyingOff:
                    startSession(slotID: event.slotID)
                case .active:
                    logger?("Voice PTT received second DOWN while active; entering drain stop")
                    beginStopOrShortTapGrace()
                case .shortTapGrace, .draining:
                    resumeFromDrain(slotID: event.slotID)
                }
            case .up:
                if phase == .active {
                    beginStopOrShortTapGrace()
                }
            case .cancel:
                cancelImmediately(sendMicOff: true)
            case .trigger:
                if phase == .idle || phase == .verifyingOff {
                    startSession(slotID: event.slotID)
                } else {
                    beginStopOrShortTapGrace()
                }
            }

        case .hold, .asr:
            switch evPhase {
            case .trigger, .up:
                if phase == .idle || phase == .verifyingOff {
                    startSession(slotID: event.slotID)
                } else if phase == .active {
                    beginStopOrShortTapGrace()
                } else if phase == .shortTapGrace || phase == .draining {
                    resumeFromDrain(slotID: event.slotID)
                }
            case .down:
                break
            case .cancel:
                cancelImmediately(sendMicOff: true)
            }
        }

        return true
    }

    // MARK: - 2. Handle `...2b14` / `...2b18` Audio Packets (Zero-Allocation Hot Path)

    /// Must be called on `queue`.
    public func handleAudioPacket(_ bytes: UnsafeRawBufferPointer) {
        switch phase {
        case .active, .shortTapGrace, .draining:
            let wasZero = (framesReceived == 0)
            var decodedCount = 0
            decoder.feedZeroAlloc(bytes) { pcmPtr in
                let peak = micOutput.writeMono16k(pcmPtr, count: TelinkSBCDecoder.samplesPerFrame, gainPercent: gainPercent)
                if peak > sessionPeakLevel {
                    sessionPeakLevel = peak
                }
                framesReceived += 1
                totalFramesReceived += 1
                decodedCount += 1
            }

            guard decodedCount > 0 else { return }

            if wasZero {
                cancelTimer(&firstPacketWatchdogTimer)
                logger?("Voice first audio packet decoded: rx=\(bytes.count)B -> \(decodedCount) frame(s), 80 samples")
            }

            if phase == .shortTapGrace && framesReceived >= timing.shortTapMinFrames {
                logger?("Short-tap grace reached \(framesReceived) frames; entering drain window")
                enterDraining()
            }

        case .verifyingOff:
            latePacketsInVerify += 1

        case .idle:
            // Stray Audio Guard: require sustained idle audio packets (`strayAudioMinPackets` over
            // `strayAudioDebounceSeconds`) so a `2b14` packet arriving ahead of `2b10 0xEB down` never kills a session.
            let nowNs = Self.uptimeNs()
            if strayBurstLastNs != 0 && (nowNs &- strayBurstLastNs) > 500_000_000 {
                strayBurstCount = 0
                strayBurstStartNs = 0
            }
            if strayBurstStartNs == 0 {
                strayBurstStartNs = nowNs
            }
            strayBurstLastNs = nowNs
            strayBurstCount += 1

            let debounceNs = Self.secondsToNs(max(0.0, timing.strayAudioDebounceSeconds))
            guard strayBurstCount >= max(1, timing.strayAudioMinPackets),
                  (nowNs &- strayBurstStartNs) >= debounceNs
            else {
                return
            }

            let throttleNs = Self.secondsToNs(max(0.0, timing.strayAudioThrottleSeconds))
            let shouldReset = (lastStrayResetNs == 0) || ((nowNs &- lastStrayResetNs) >= throttleNs)
            if shouldReset {
                lastStrayResetNs = nowNs
                strayBurstCount = 0
                strayBurstStartNs = 0
                strayResetCount += 1
                logger?("Sustained stray audio (\(bytes.count)B) while idle -> sending 0x27=0x00 auto-reset (#\(strayResetCount))")
                commandSender(FrameBuilder.setMicMode(.stop))
            }
        }
    }

    /// Convenience overload for `Data`. Must be called on `queue`.
    public func handleAudioPacket(_ data: Data) {
        data.withUnsafeBytes { raw in
            handleAudioPacket(raw)
        }
    }

    // MARK: - 3. Connect, Disconnect & Graceful Shutdown (called on `queue`)

    public func handleConnected() {
        guard lockMicWhileConnected else { return }
        micOutput.switchToVirtualMic()
        logger?("BLE connected -> locked default input device to virtual mic (lock_while_connected=true)")
    }

    public func handleDisconnect() {
        let wasActive = phase != .idle
        sessionToken &+= 1
        cancelAllTimers()
        resetStrayBurst()
        decoder.dropPending()
        micOutput.stopStream()
        micOutput.restoreDefaultInputDevice()
        phase = .idle
        activeSlotID = nil
        framesReceived = 0
        recoveredOnce = false
        micOffSentInDrain = false
        if wasActive {
            logger?("BLE disconnected during voice session; virtual mic stopped and original default input restored")
        } else if lockMicWhileConnected {
            logger?("BLE disconnected -> unlocked and restored original default input device")
        }
    }

    public func shutdown() {
        let needsMicOff = (phase == .active || phase == .shortTapGrace || (phase == .draining && !micOffSentInDrain))
        sessionToken &+= 1
        cancelAllTimers()
        resetStrayBurst()
        if needsMicOff {
            logger?("Graceful shutdown during active voice session -> sending 0x27=0x00")
            commandSender(FrameBuilder.setMicMode(.stop))
        }
        decoder.dropPending()
        micOutput.stopStream()
        micOutput.restoreDefaultInputDevice()
        phase = .idle
        activeSlotID = nil
        framesReceived = 0
        recoveredOnce = false
        micOffSentInDrain = false
    }

    // MARK: - Internal State Transitions (all synchronous on `queue`, zero actor re-entrancy!)

    private func startSession(slotID: UInt8) {
        let t0 = Self.uptimeNs()
        sessionToken &+= 1
        let myToken = sessionToken
        cancelAllTimers()
        resetStrayBurst()
        decoder.dropPending()

        // Step 1 (t ~ 0 µs): Pre-allocate 128 KB mmap SPSC ring buffer (~2 µs) so any early 2b14 frames are buffered.
        do {
            try micOutput.prepareRingBuffer()
        } catch {
            logger?("Failed to prepare audio ring buffer: \(error.localizedDescription)")
            phase = .idle
            return
        }
        let tRing = Self.uptimeNs()

        phase = .active
        activeSlotID = slotID
        sessionStartNs = t0
        framesReceived = 0
        sessionPeakLevel = 0.0
        recoveredOnce = false
        micOffSentInDrain = false
        totalSessions += 1
        scheduleFirstPacketWatchdog(for: myToken)

        // Step 2 (t < 20 µs): Send `0x27 = 0x02` IMMEDIATELY so hardware mic-on + BLE radio roundtrip runs
        // in PARALLEL with local CoreAudio default-mic switch & IOProc start (eliminating clipped leading syllables!).
        commandSender(FrameBuilder.setMicMode(.voiceWithGreenBlink))
        let tTx27 = Self.uptimeNs()

        // Step 3: Fast default input switch (cached ID + cached real mic -> <= 1 read + 1 write XPC).
        micOutput.switchToVirtualMic()
        let tSwitch = Self.uptimeNs()

        // Step 4: Start CoreAudio IO (reuses persistent pre-registered IOProcID -> just AudioDeviceStart!).
        do {
            try micOutput.startStream()
        } catch {
            logger?("Failed to start virtual mic stream: \(error.localizedDescription); aborting session")
            cancelAllTimers()
            commandSender(FrameBuilder.setMicMode(.stop))
            micOutput.stopStream()
            micOutput.restoreDefaultInputDevice()
            phase = .idle
            activeSlotID = nil
            return
        }
        let tIO = Self.uptimeNs()

        let ringUs = Double(tRing &- t0) / 1_000.0
        let tx27Us = Double(tTx27 &- tRing) / 1_000.0
        let switchMs = Double(tSwitch &- tTx27) / 1_000_000.0
        let ioMs = Double(tIO &- tSwitch) / 1_000_000.0
        let totalMs = Double(tIO &- t0) / 1_000_000.0
        logger?(String(
            format: "Voice session #%d started (slot=%u, ring=%.0fµs, tx27=%.0fµs, switch=%.2fms, io_start=%.2fms, total=%.2fms)",
            totalSessions, slotID, ringUs, tx27Us, switchMs, ioMs, totalMs
        ))
    }

    private func resumeFromDrain(slotID: UInt8) {
        let myToken = sessionToken
        cancelAllTimers()
        resetStrayBurst()
        phase = .active
        activeSlotID = slotID
        if micOffSentInDrain {
            micOffSentInDrain = false
            scheduleFirstPacketWatchdog(for: myToken)
            commandSender(FrameBuilder.setMicMode(.voiceWithGreenBlink))
        }
    }

    private func beginStopOrShortTapGrace() {
        let myToken = sessionToken
        cancelTimer(&firstPacketWatchdogTimer)

        if framesReceived < timing.shortTapMinFrames && timing.shortTapGraceSeconds > 0 {
            phase = .shortTapGrace
            logger?("Short-tap guard: only \(framesReceived) frames (< \(timing.shortTapMinFrames)); deferring drain by up to \(timing.shortTapGraceSeconds)s")
            scheduleOneShot(slot: &shortTapGraceTimer, delaySeconds: timing.shortTapGraceSeconds) { [weak self] in
                self?.onShortTapGraceExpired(token: myToken)
            }
        } else {
            enterDraining()
        }
    }

    private func onShortTapGraceExpired(token: UInt64) {
        guard sessionToken == token, phase == .shortTapGrace else { return }
        logger?("Short-tap grace elapsed (frames=\(framesReceived)); entering drain window")
        enterDraining()
    }

    private func enterDraining() {
        let myToken = sessionToken
        cancelTimer(&shortTapGraceTimer)
        cancelTimer(&firstPacketWatchdogTimer)

        phase = .draining
        micOffSentInDrain = false

        let micOffDelay = max(0.0, timing.micOffDrainSeconds)
        let tailDelay = max(timing.voiceTailDrainSeconds, micOffDelay)

        scheduleOneShot(slot: &micOffDrainTimer, delaySeconds: micOffDelay) { [weak self] in
            self?.onMicOffDrainTimer(token: myToken)
        }
        scheduleOneShot(slot: &tailDrainTimer, delaySeconds: tailDelay) { [weak self] in
            self?.onTailDrainCompleted(token: myToken)
        }
    }

    private func onMicOffDrainTimer(token: UInt64) {
        guard sessionToken == token, phase == .draining, !micOffSentInDrain else { return }
        micOffSentInDrain = true
        logger?("Drain timer (\(timing.micOffDrainSeconds)s) -> sending 0x27=0x00")
        commandSender(FrameBuilder.setMicMode(.stop))
    }

    private func onTailDrainCompleted(token: UInt64) {
        guard sessionToken == token, phase == .draining else { return }
        if !micOffSentInDrain {
            micOffSentInDrain = true
            commandSender(FrameBuilder.setMicMode(.stop))
        }
        let finalFrames = framesReceived
        let finalPeak = sessionPeakLevel
        let duration = sessionStartNs > 0 ? Double(Self.uptimeNs() &- sessionStartNs) / 1_000_000_000.0 : 0.0
        lastSessionFrames = finalFrames
        lastSessionPeakLevel = finalPeak
        decoder.dropPending()
        micOutput.stopStream()
        if !lockMicWhileConnected {
            micOutput.restoreDefaultInputDevice()
        }

        logger?(String(
            format: "Voice session #%d ended: frames=%d, duration=%.2fs, peak=%.3f; %@",
            totalSessions, finalFrames, duration, finalPeak,
            lockMicWhileConnected ? "kept virtual mic locked (lock_while_connected=true)" : "restored original default input device"
        ))
        enterVerifyingOff(token: token)
    }

    private func cancelImmediately(sendMicOff: Bool) {
        let myToken = sessionToken
        cancelAllTimers()
        if sendMicOff {
            commandSender(FrameBuilder.setMicMode(.stop))
        }
        lastSessionFrames = framesReceived
        lastSessionPeakLevel = sessionPeakLevel
        decoder.dropPending()
        micOutput.stopStream()
        if !lockMicWhileConnected {
            micOutput.restoreDefaultInputDevice()
        }
        logger?(String(
            format: "Voice session #%d cancelled: frames=%d, peak=%.3f; %@",
            totalSessions, lastSessionFrames, lastSessionPeakLevel,
            lockMicWhileConnected ? "kept virtual mic locked (lock_while_connected=true)" : "restored original default input device"
        ))
        enterVerifyingOff(token: myToken)
    }

    private func enterVerifyingOff(token: UInt64) {
        phase = .verifyingOff
        activeSlotID = nil
        latePacketsInVerify = 0

        scheduleOneShot(slot: &verifyOffTimer, delaySeconds: max(0.0, timing.micOffVerifySeconds)) { [weak self] in
            self?.onVerifyOffCompleted(token: token)
        }
    }

    private func onVerifyOffCompleted(token: UInt64) {
        guard sessionToken == token, phase == .verifyingOff else { return }
        if latePacketsInVerify > 0 {
            logger?("Mic-off verification window ended with \(latePacketsInVerify) late audio packet(s)")
        }
        phase = .idle
        framesReceived = 0
        recoveredOnce = false
        micOffSentInDrain = false
        resetStrayBurst()
    }

    private func scheduleFirstPacketWatchdog(for token: UInt64) {
        cancelTimer(&firstPacketWatchdogTimer)
        guard timing.firstPacketWatchdogSeconds > 0 else { return }
        scheduleOneShot(slot: &firstPacketWatchdogTimer, delaySeconds: timing.firstPacketWatchdogSeconds) { [weak self] in
            self?.onFirstPacketWatchdogFired(token: token)
        }
    }

    private func onFirstPacketWatchdogFired(token: UInt64) {
        guard sessionToken == token, phase == .active, framesReceived == 0, !recoveredOnce else { return }
        recoveredOnce = true
        logger?("First-packet watchdog (\(timing.firstPacketWatchdogSeconds)s): 0 audio frames received -> triggering single audio resubscribe recovery")
        resubscribeAudio()
    }

    // MARK: - DispatchSourceTimer Helpers

    private func scheduleOneShot(
        slot: inout DispatchSourceTimer?,
        delaySeconds: TimeInterval,
        handler: @escaping () -> Void
    ) {
        cancelTimer(&slot)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let delayMs = max(1, Int((delaySeconds * 1000.0).rounded()))
        timer.schedule(deadline: .now() + .milliseconds(delayMs), leeway: .milliseconds(5))
        timer.setEventHandler {
            timer.cancel()
            handler()
        }
        slot = timer
        timer.resume()
    }

    private func cancelTimer(_ slot: inout DispatchSourceTimer?) {
        if let t = slot {
            t.setEventHandler {}
            t.cancel()
            slot = nil
        }
    }

    private func cancelAllTimers() {
        cancelTimer(&firstPacketWatchdogTimer)
        cancelTimer(&shortTapGraceTimer)
        cancelTimer(&micOffDrainTimer)
        cancelTimer(&tailDrainTimer)
        cancelTimer(&verifyOffTimer)
    }

    private func resetStrayBurst() {
        strayBurstCount = 0
        strayBurstStartNs = 0
        strayBurstLastNs = 0
    }

    @inline(__always)
    private static func uptimeNs() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    }

    @inline(__always)
    private static func secondsToNs(_ s: TimeInterval) -> UInt64 {
        guard s > 0 else { return 0 }
        return UInt64(s * 1_000_000_000.0)
    }
}
