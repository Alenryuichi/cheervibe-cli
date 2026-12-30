import CheerVibeAudio
import CheerVibeBLE
import CheerVibeWire
import Dispatch
import Foundation
import Testing

// MARK: - Test Doubles

private final class MockVirtualMic: VirtualMicControlling, @unchecked Sendable {
    private let lock = NSLock()
    var streamStartCount = 0
    var streamStopCount = 0
    var isStreaming = false
    var ringPrepared = false
    var switchToVirtualCount = 0
    var restoreDefaultCount = 0
    var isUsingVirtualMic = false
    var resetBufferCount = 0
    var writtenFramesCount = 0
    var totalWrittenSamples = 0
    var callOrder: [String] = []

    func prepareRingBuffer() throws {
        lock.withLock {
            ringPrepared = true
            callOrder.append("prepareRingBuffer")
        }
    }

    func startStream() throws {
        lock.withLock {
            streamStartCount += 1
            isStreaming = true
            callOrder.append("startStream")
        }
    }

    func stopStream() {
        lock.withLock {
            streamStopCount += 1
            isStreaming = false
            ringPrepared = false
            callOrder.append("stopStream")
        }
    }

    @discardableResult
    func writeMono16k(_ samples: UnsafePointer<Int16>, count: Int, gainPercent: Float) -> Float {
        var peak: Int32 = 0
        for i in 0..<count {
            let m = abs(Int32(samples[i]))
            if m > peak { peak = m }
        }
        lock.withLock {
            writtenFramesCount += 1
            totalWrittenSamples += count
        }
        return min(1.0, Float(peak) / 32768.0)
    }

    func resetAudioBuffer() {
        lock.withLock {
            resetBufferCount += 1
        }
    }

    func switchToVirtualMic() {
        lock.withLock {
            switchToVirtualCount += 1
            isUsingVirtualMic = true
            callOrder.append("switchToVirtualMic")
        }
    }

    func restoreDefaultInputDevice() {
        lock.withLock {
            restoreDefaultCount += 1
            isUsingVirtualMic = false
            callOrder.append("restoreDefaultInputDevice")
        }
    }

    func sanitizeDefaultDevicesOnStartup() {}
    func handleSystemWake() {}
}

private final class RecordedFrames: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [[UInt8]] = []
    private var _resubscribeCount = 0

    func append(_ frame: [UInt8]) {
        lock.withLock { frames.append(frame) }
    }

    func incrementResubscribe() {
        lock.withLock { _resubscribeCount += 1 }
    }

    var all: [[UInt8]] {
        lock.withLock { frames }
    }

    var resubscribeCount: Int {
        lock.withLock { _resubscribeCount }
    }
}

private final class MockHostExecutor: HostActionExecuting, @unchecked Sendable {
    private let lock = NSLock()
    var frontmostBundle: String?
    var frontmostName: String?
    var openedApps: [String] = []
    var ranCommands: [String] = []

    func frontmostAppIdentifiers() -> (bundleID: String?, name: String?) {
        lock.withLock { (frontmostBundle, frontmostName) }
    }

    func openApplication(namedOrAt target: String) throws {
        lock.withLock { openedApps.append(target) }
    }

    @discardableResult
    func runShellCommand(_ command: String, timeoutSeconds: Double) throws -> Int32 {
        lock.withLock { ranCommands.append(command) }
        return 0
    }
}

// MARK: - AudioRingBuffer, VoiceSessionController, HostActionDispatcher & DispatchSource UDS Tests

@Suite("AudioRingBuffer (mmap SPSC), VoiceSessionController (Single-Queue GCD), HostActionDispatcher & UDS RPC")
struct AudioRingBufferAndSessionTests {

    @Test("AudioRingBuffer mmap/munmap lifecycle, 16kHz -> 48kHz 3x linear interpolation, underrun silence & overflow drop")
    func ringBufferResamplingAndMmapLifecycle() {
        // On-demand allocation starts unmapped (0 KB idle footprint)
        let ring = AudioRingBuffer(capacityFrames: 256, allocateImmediately: false)
        #expect(ring.isAllocated == false)
        #expect(ring.allocate() == true)
        #expect(ring.isAllocated == true)

        // Write 3 mono samples -> 9 stereo frames (0.0 -> 0.5 -> 1.0 -> -1.0)
        let samples: [Int16] = [16384, 32767, -32768]
        let written = ring.writeMono16k(samples, gainPercent: 100.0)
        #expect(written == 9)
        #expect(ring.availableFrames == 9)

        var out = [Float](repeating: 99.0, count: 12 * 2)
        let readCount = out.withUnsafeMutableBufferPointer { buf in
            ring.readStereo48k(into: buf.baseAddress!, frameCount: 12)
        }
        #expect(readCount == 9)
        #expect(ring.availableFrames == 0)
        #expect(ring.underrunCallbacks == 1)

        // Verify 3x linear interpolation & stereo mirroring (L == R)
        #expect(abs(out[0] - (0.5 / 3.0)) < 1e-4)
        #expect(out[0] == out[1])
        #expect(abs(out[2] - (1.0 / 3.0)) < 1e-4)
        #expect(abs(out[4] - 0.5) < 1e-4)
        #expect(abs(out[16] - (-1.0)) < 1e-4)
        #expect(out[16] == out[17])
        for i in 18..<24 {
            #expect(out[i] == 0.0)
        }

        // SPSC overflow test: 256-frame ring + 90 mono samples (270 stereo frames) -> fills 256, drops 14
        let burst = [Int16](repeating: 4000, count: 90)
        _ = ring.writeMono16k(burst)
        #expect(ring.availableFrames == 256)
        #expect(ring.droppedFrames == 14)

        // munmap releases backing pages cleanly
        ring.deallocate()
        #expect(ring.isAllocated == false)
    }

    @Test("VoiceSessionController PTT lifecycle: switches mic FIRST, decodes audio, delayed 0x27=0, tail drain, restores real mic")
    func voiceSessionPTTLifecycle() async throws {
        let queue = DispatchQueue(label: "test.voice.ptt")
        let mic = MockVirtualMic()
        let recorded = RecordedFrames()
        let fastTiming = VoiceSessionTiming(
            shortTapMinFrames: 2,
            shortTapGraceSeconds: 0.08,
            micOffDrainSeconds: 0.06,
            voiceTailDrainSeconds: 0.12,
            micOffVerifySeconds: 0.08,
            firstPacketWatchdogSeconds: 0.5,
            strayAudioThrottleSeconds: 0.2
        )

        let controller = VoiceSessionController(
            queue: queue,
            micOutput: mic,
            timing: fastTiming,
            commandSender: { frame in
                recorded.append(frame)
                if frame == FrameBuilder.setMicMode(.voiceWithGreenBlink) {
                    mic.callOrder.append("tx_0x27_0x02")
                }
            },
            resubscribeAudio: { recorded.incrementResubscribe() }
        )

        let downEvent = SlotEventFrame(slotID: 5, stateRaw: 0, phaseRaw: SlotEventPhase.down.rawValue, actionCode: VoiceMode.ptt.actionCode, param1: 0, param2: 0)
        let upEvent = SlotEventFrame(slotID: 5, stateRaw: 0, phaseRaw: SlotEventPhase.up.rawValue, actionCode: VoiceMode.ptt.actionCode, param1: 0, param2: 0)

        let handledDown = queue.sync { controller.handleSlotEvent(downEvent) }
        #expect(handledDown == true)
        #expect(queue.sync { controller.currentPhase } == .active)
        #expect(mic.isStreaming == true)
        #expect(mic.isUsingVirtualMic == true)
        // Parallel 0ms startup order: mmap ring -> TX 0x27=0x02 FIRST -> switch default mic -> startStream!
        #expect(mic.callOrder.prefix(4) == ["prepareRingBuffer", "tx_0x27_0x02", "switchToVirtualMic", "startStream"])
        #expect(recorded.all == [FrameBuilder.setMicMode(.voiceWithGreenBlink)])

        // Feed 3 distinct 20B SBC frames (T02 + T04 + T05)
        let p1 = Data(try HexCodec.decode("a5 76 54 43 21 9a 3c f1 28 6d b4 0e 77 c2 59 e1 34 8f 16 a0"))
        let p2 = Data(try HexCodec.decode("5a 10 f1 02 ef 12 34 56 78 9a bc de f0 13 57 9b df 24 68 ac"))
        let p3 = Data(try HexCodec.decode("33 00 0a 00 00 ff f0 00 80 04 00 c0 07 ff 20 0e 00 55 5a aa"))
        queue.sync {
            controller.handleAudioPacket(p1)
            controller.handleAudioPacket(p2)
            controller.handleAudioPacket(p3)
        }
        #expect(mic.writtenFramesCount == 3)
        #expect(mic.totalWrittenSamples == 240)

        // PTT UP -> enters draining; 0x27=0x00 NOT sent yet; tail audio still decoded
        queue.sync {
            controller.handleSlotEvent(upEvent)
            controller.handleAudioPacket(p1)
        }
        #expect(queue.sync { controller.currentPhase } == .draining)
        #expect(recorded.all.count == 1)
        #expect(mic.writtenFramesCount == 4)

        // Past micOffDrainSeconds (60ms) -> 0x27=0x00 sent
        try await Task.sleep(nanoseconds: 85_000_000)
        #expect(recorded.all == [FrameBuilder.setMicMode(.voiceWithGreenBlink), FrameBuilder.setMicMode(.stop)])

        // Past voiceTailDrainSeconds (120ms) -> stream stopped & real mic restored
        try await Task.sleep(nanoseconds: 80_000_000)
        #expect(mic.isStreaming == false)
        #expect(mic.isUsingVirtualMic == false)
        #expect(mic.restoreDefaultCount >= 1)
        #expect(queue.sync { controller.currentPhase } == .verifyingOff)

        // Late packet during verifyingOff does NOT trigger stray 0x27=0x00
        queue.sync { controller.handleAudioPacket(p2) }
        #expect(recorded.all.count == 2)

        // Past micOffVerifySeconds (80ms) -> back to idle with preserved telemetry
        try await Task.sleep(nanoseconds: 110_000_000)
        let snap = queue.sync { controller.snapshot() }
        #expect(snap.phase == .idle)
        #expect(snap.framesReceived == 0)
        #expect(snap.lastSessionFrames == 4)
        #expect(snap.totalFramesReceived == 4)
        #expect(snap.lastSessionPeakLevel > 0.01)
        #expect(recorded.resubscribeCount == 0)
        #expect(GATTUUIDs.dataNotifySecondary.lowercased().hasSuffix("2b14"))
    }

    @Test("VoiceSessionController Stray Audio debounce, watchdog resubscribe, short-tap grace, toggle, and disconnect recovery")
    func voiceSessionEdgeCasesAndSessionTokenGuard() async throws {
        let queue = DispatchQueue(label: "test.voice.edges")
        let mic = MockVirtualMic()
        let recorded = RecordedFrames()
        let fastTiming = VoiceSessionTiming(
            shortTapMinFrames: 20,
            shortTapGraceSeconds: 0.06,
            micOffDrainSeconds: 0.04,
            voiceTailDrainSeconds: 0.07,
            micOffVerifySeconds: 0.04,
            firstPacketWatchdogSeconds: 0.06,
            strayAudioThrottleSeconds: 0.15,
            strayAudioMinPackets: 3,
            strayAudioDebounceSeconds: 0.02
        )
        let controller = VoiceSessionController(
            queue: queue,
            micOutput: mic,
            timing: fastTiming,
            commandSender: { frame in recorded.append(frame) },
            resubscribeAudio: { recorded.incrementResubscribe() }
        )

        // 1. Single stray packet before 0xEB down must NOT send 0x27=0x00
        let pkt = Data(repeating: 0x11, count: 20)
        queue.sync { controller.handleAudioPacket(pkt) }
        #expect(recorded.all.isEmpty)

        // Sustained stray packets past minPackets + debounce DO send throttled 0x27=0x00
        try await Task.sleep(nanoseconds: 25_000_000)
        queue.sync {
            controller.handleAudioPacket(pkt)
            controller.handleAudioPacket(pkt)
            controller.handleAudioPacket(pkt)
        }
        #expect(recorded.all == [FrameBuilder.setMicMode(.stop)])

        // 2. Watchdog fires once when 0 frames arrive
        let pttDown = SlotEventFrame(slotID: 5, stateRaw: 0, phaseRaw: SlotEventPhase.down.rawValue, actionCode: VoiceMode.ptt.actionCode, param1: 0, param2: 0)
        let pttUp = SlotEventFrame(slotID: 5, stateRaw: 0, phaseRaw: SlotEventPhase.up.rawValue, actionCode: VoiceMode.ptt.actionCode, param1: 0, param2: 0)
        _ = queue.sync { controller.handleSlotEvent(pttDown) }
        try await Task.sleep(nanoseconds: 90_000_000)
        #expect(recorded.resubscribeCount == 1)

        // 3. Disconnect restores real mic immediately
        queue.sync { controller.handleDisconnect() }
        #expect(queue.sync { controller.currentPhase } == .idle)
        #expect(mic.isStreaming == false)
        #expect(mic.isUsingVirtualMic == false)

        // 4. Short-tap grace (<20 frames) + fast session #2 never gets killed by session #1 watchdog
        let sbcFrame = Data(try HexCodec.decode("a5 76 54 43 21 9a 3c f1 28 6d b4 0e 77 c2 59 e1 34 8f 16 a0"))
        queue.sync {
            controller.handleSlotEvent(pttDown)
            controller.handleSlotEvent(pttUp)
        }
        #expect(queue.sync { controller.currentPhase } == .shortTapGrace)
        queue.sync {
            controller.handleSlotEvent(pttDown)
            controller.handleAudioPacket(sbcFrame)
        }
        try await Task.sleep(nanoseconds: 90_000_000)
        #expect(recorded.resubscribeCount == 1, "Previous session watchdog must never fire into resumed session")

        // 5. Graceful shutdown sends 0x27=0x00 and restores real mic
        let beforeShutdown = recorded.all.count
        queue.sync { controller.shutdown() }
        #expect(queue.sync { controller.currentPhase } == .idle)
        #expect(mic.isStreaming == false)
        #expect(mic.isUsingVirtualMic == false)
        #expect(recorded.all.count == beforeShutdown + 1)
        #expect(recorded.all.last == FrameBuilder.setMicMode(.stop))
    }

    @Test("VoiceSessionController lock_while_connected keeps virtual mic locked across sessions and restores on disconnect")
    func voiceSessionLockWhileConnected() {
        let q = DispatchQueue(label: "test.voice.lock")
        let mic = MockVirtualMic()
        let controller = VoiceSessionController(
            queue: q,
            micOutput: mic,
            timing: VoiceSessionTiming(
                shortTapMinFrames: 1,
                shortTapGraceSeconds: 0.05,
                micOffDrainSeconds: 0.04,
                voiceTailDrainSeconds: 0.07,
                micOffVerifySeconds: 0.10
            ),
            lockMicWhileConnected: true,
            commandSender: { _ in }
        )

        // 1. BLE connect immediately locks virtual mic
        q.sync { controller.handleConnected() }
        #expect(mic.callOrder == ["switchToVirtualMic"])

        // 2. Voice PTT down -> audio -> up -> drain ends WITHOUT restoring default input
        let downEv = SlotEventFrame(slotID: 5, stateRaw: 0, phaseRaw: SlotEventPhase.down.rawValue, actionCode: 1, param1: 0, param2: 0)
        let upEv = SlotEventFrame(slotID: 5, stateRaw: 0, phaseRaw: SlotEventPhase.up.rawValue, actionCode: 1, param1: 0, param2: 0)
        q.sync {
            controller.handleSlotEvent(downEv)
            var silentPkt = [UInt8](repeating: 0, count: 20)
            silentPkt[0] = 0x9C
            controller.handleAudioPacket(Data(silentPkt))
            controller.handleSlotEvent(upEv)
        }
        Thread.sleep(forTimeInterval: 0.12)
        #expect(!mic.callOrder.contains("restoreDefaultInputDevice"))

        // 3. BLE disconnect restores real mic
        q.sync { controller.handleDisconnect() }
        #expect(mic.callOrder.last == "restoreDefaultInputDevice")
    }

    @Test("Zero-dependency flat YAML daemon.yaml parser and HostActionDispatcher routing")
    func flatYAMLAndHostActionDispatcher() {
        let yaml = """
        # Optional daemon config
        mic:
          gain_percent: 120
          hold: false
          lock_while_connected: true
          mic_uid: com.cheervibe.virtualmic.device
          mic_off_drain_ms: 250
          tail_drain_ms: 400
        actions:
          "1.click":
            type: launch_app
            apps: ["Cursor", "Terminal"]
          "2.click":
            type: run_command
            command: "echo hello"
            timeout_seconds: 5
        """
        let config = DaemonConfig.parseFlatYAML(yaml)
        #expect(config.mic?.gainPercent == 120)
        #expect(config.mic?.holdMode == false)
        #expect(config.mic?.lockWhileConnected == true)
        #expect(config.mic?.micUID == "com.cheervibe.virtualmic.device")
        #expect(config.mic?.micOffDrainMs == 250)
        #expect(config.mic?.tailDrainMs == 400)
        #expect(config.actions?["1.click"]?.apps == ["Cursor", "Terminal"])
        #expect(config.actions?["2.click"]?.command == "echo hello")

        let topLevelMicYAML = "mic_uid: BlackHole2ch_UID\n"
        #expect(DaemonConfig.parseFlatYAML(topLevelMicYAML).mic?.micUID == "BlackHole2ch_UID")

        let exec = MockHostExecutor()
        exec.frontmostName = "Cursor"
        let dispatcher = HostActionDispatcher(config: config, executor: exec)

        let ev1 = SlotEventFrame(slotID: 1, stateRaw: 0, phaseRaw: SlotEventPhase.trigger.rawValue, actionCode: HostActionKind.launchApp.actionCode, param1: 0, param2: 0)
        #expect(dispatcher.executeSync(ev1) == true)
        #expect(exec.openedApps == ["Terminal"])

        let ev2 = SlotEventFrame(slotID: 2, stateRaw: 0, phaseRaw: SlotEventPhase.trigger.rawValue, actionCode: HostActionKind.runCommand.actionCode, param1: 0, param2: 0)
        #expect(dispatcher.executeSync(ev2) == true)
        #expect(exec.ranCommands == ["echo hello"])

        let ev3 = SlotEventFrame(slotID: 3, stateRaw: 0, phaseRaw: SlotEventPhase.trigger.rawValue, actionCode: HostActionKind.launchpad.actionCode, param1: 0, param2: 0)
        #expect(dispatcher.executeSync(ev3) == true)
        #expect(exec.openedApps.count == 2)
        #expect(exec.openedApps[1].hasSuffix("Apps.app") || exec.openedApps[1].hasSuffix("Launchpad.app"))

        let evDown = SlotEventFrame(slotID: 2, stateRaw: 0, phaseRaw: SlotEventPhase.down.rawValue, actionCode: HostActionKind.runCommand.actionCode, param1: 0, param2: 0)
        #expect(dispatcher.executeSync(evDown) == true)
        #expect(exec.ranCommands.count == 1)

        // Regression test: macOS 27 `lsappinfo info -only bundleid -only name <ASN>` output format
        let modernOut = """
        "Antigravity" ASN:0x0-0x7a7556db: (in front)
            bundleID="com.google.antigravity"
            bundle path=[ NULL ]
        """
        let parsedModern = MacOSHostActionExecutor.parseLsappinfoOutput(modernOut)
        #expect(parsedModern.bundleID == "com.google.antigravity")
        #expect(parsedModern.name == "Antigravity")

        let legacyOut = """
            "CFBundleIdentifier"="com.apple.Terminal"
            "LSDisplayName"="Terminal"
        """
        let parsedLegacy = MacOSHostActionExecutor.parseLsappinfoOutput(legacyOut)
        #expect(parsedLegacy.bundleID == "com.apple.Terminal")
        #expect(parsedLegacy.name == "Terminal")
    }

    @Test("DispatchSourceRead UDSProxyServer <-> UDSProxyClient end-to-end local Unix socket RPC and 0600 permissions")
    func udsServerClientEndToEnd() throws {
        let tmpDir = "/tmp/cvd-test-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(tmpDir)/cvd.sock"
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let serverQueue = DispatchQueue(label: "test.uds.server")
        let server = UDSProxyServer(socketPath: sockPath, queue: serverQueue) { req, reply in
            switch req.method {
            case "daemon.status":
                var w = FastJSONWriter(capacity: 512)
                w.beginObject()
                w.beginObjectField("data")
                w.field("ble_state", "connected")
                w.field("connected", true)
                w.field("mic_driver", "CVMic.driver")
                w.field("mic_uid", "com.cheervibe.virtualmic.device")
                w.endObject()
                w.field("id", req.id)
                w.field("ok", true)
                w.endObject()
                w.appendNewline()
                reply(.rawUTF8(w.bytes, id: req.id, ok: true))
            case "ping":
                reply(.success(id: req.id, data: [
                    "pong": true,
                    "echo": (req.params["msg"] as? String) ?? "none",
                ]))
            case "ble.status":
                reply(.success(id: req.id, data: [
                    "connected": true,
                    "battery": 95,
                ]))
            default:
                reply(.failure(
                    id: req.id,
                    type: "validation",
                    subtype: "unknown_method",
                    code: 2001,
                    message: "Unknown method \(req.method)"
                ))
            }
        }

        try serverQueue.sync { try server.start() }

        // Verify socket permissions are strictly 0600
        let attrs = try FileManager.default.attributesOfItem(atPath: sockPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        #expect(perms == 0o600, "Socket permissions must be 0600, got \(String(perms, radix: 8))")

        let client = UDSProxyClient(socketPath: sockPath)
        #expect(client.probe(timeout: 1.0).status == .running)

        // Zero-ObjC-bridge fast path (`daemon.status`) + RTT sanity check
        let daemonStatus = try client.call(method: "daemon.status", timeout: 2.0)
        #expect(daemonStatus.ok == true)
        if case .object(let obj)? = daemonStatus.data {
            #expect(obj["ble_state"] == .string("connected"))
            #expect(obj["mic_driver"] == .string("CVMic.driver"))
            #expect(obj["mic_uid"] == .string("com.cheervibe.virtualmic.device"))
        } else {
            Issue.record("Expected object payload for daemon.status fast path")
        }

        let pong = try client.call(method: "ping", params: ["msg": .string("hello-cvd")], timeout: 2.0)
        #expect(pong.ok == true)
        #expect(pong.id == 1)
        if case .object(let obj)? = pong.data {
            #expect(obj["pong"] == .bool(true))
            #expect(obj["echo"] == .string("hello-cvd"))
        } else {
            Issue.record("Expected object payload for ping")
        }

        let status = try client.call(method: "ble.status", timeout: 2.0)
        #expect(status.ok == true)
        if case .object(let obj)? = status.data {
            #expect(obj["connected"] == .bool(true))
            #expect(obj["battery"] == .int(95))
        } else {
            Issue.record("Expected object payload for ble.status")
        }

        let errResp = try client.call(method: "nonexistent.method", timeout: 2.0)
        #expect(errResp.ok == false)
        #expect(errResp.error?.subtype == "unknown_method")
        #expect(errResp.error?.code == 2001)

        serverQueue.sync { server.stop() }
        #expect(client.probe(timeout: 0.5).status == .notRunning)
        #expect(!FileManager.default.fileExists(atPath: sockPath))
    }

    @Test("Multi-virtual-mic auto-discovery priority (explicit > CVMic > CheerVibeMic > BlackHole 2ch) and blacklist guard")
    func multiVirtualMicPriorityAndBlacklist() {
        // 1. Filesystem priority (lazy startup without CoreAudio HAL calls)
        let allInstalled: (String) -> Bool = { _ in true }
        let pAll = VirtualMicOutput.selectDriverByFilesystem(preferredUID: nil, pathExists: allInstalled)
        #expect(pAll?.uid == "com.cheervibe.virtualmic.device")
        #expect(pAll?.driverName == "CVMic.driver")

        let legacyAndBlackHole: (String) -> Bool = { !$0.contains("CVMic.driver") }
        let pLegacy = VirtualMicOutput.selectDriverByFilesystem(preferredUID: nil, pathExists: legacyAndBlackHole)
        #expect(pLegacy?.uid == "com.cheerdots.cheervibe.virtualmic.device")
        #expect(pLegacy?.driverName == "CheerVibeMic.driver")

        let onlyBlackHole: (String) -> Bool = { $0.contains("BlackHole2ch.driver") }
        let pBH = VirtualMicOutput.selectDriverByFilesystem(preferredUID: nil, pathExists: onlyBlackHole)
        #expect(pBH?.uid == "BlackHole2ch_UID")
        #expect(pBH?.driverName == "BlackHole 2ch")

        let noneInstalled: (String) -> Bool = { _ in false }
        #expect(VirtualMicOutput.selectDriverByFilesystem(preferredUID: nil, pathExists: noneInstalled) == nil)

        // Explicit --mic-uid overrides auto priority
        let pExplicitKnown = VirtualMicOutput.selectDriverByFilesystem(preferredUID: "BlackHole2ch_UID", pathExists: allInstalled)
        #expect(pExplicitKnown?.uid == "BlackHole2ch_UID")
        #expect(pExplicitKnown?.driverName == "BlackHole 2ch")

        let pExplicitCustom = VirtualMicOutput.selectDriverByFilesystem(preferredUID: "com.custom.loopback", pathExists: noneInstalled)
        #expect(pExplicitCustom?.uid == "com.custom.loopback")
        #expect(pExplicitCustom?.driverName == "custom(com.custom.loopback)")

        // 2. HAL device selection priority
        func mkDev(id: UInt32, uid: String, name: String, inCh: Int = 2, outCh: Int = 2, builtIn: Bool = false) -> CoreAudioDeviceInfo {
            CoreAudioDeviceInfo(
                deviceID: id,
                uid: uid,
                name: name,
                inputChannels: inCh,
                outputChannels: outCh,
                sampleRate: 48_000,
                outputFormatValid: true,
                outputFormatDescription: "48000Hz/2ch/32bit Float32",
                isDefaultInput: false,
                isDefaultOutput: false,
                isBuiltIn: builtIn
            )
        }

        let builtInMic = mkDev(id: 10, uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", inCh: 1, outCh: 0, builtIn: true)
        let builtInSpk = mkDev(id: 11, uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers", inCh: 0, outCh: 2, builtIn: true)
        let cvMic = mkDev(id: 101, uid: "com.cheervibe.virtualmic.device", name: "CVMic")
        let legacyMic = mkDev(id: 102, uid: "com.cheerdots.cheervibe.virtualmic.device", name: "CheerVibe Mic")
        let blackHole = mkDev(id: 103, uid: "BlackHole2ch_UID", name: "BlackHole 2ch")
        let customVirtual = mkDev(id: 104, uid: "com.custom.loopback", name: "Custom Loopback")

        let halAll = [builtInMic, builtInSpk, blackHole, legacyMic, cvMic, customVirtual]
        let sel1 = VirtualMicOutput.selectDeviceFromHAL(devices: halAll, preferredUID: nil)
        #expect(sel1?.device.uid == "com.cheervibe.virtualmic.device")
        #expect(sel1?.candidate.driverName == "CVMic.driver")

        let sel2 = VirtualMicOutput.selectDeviceFromHAL(devices: [builtInMic, blackHole, legacyMic], preferredUID: nil)
        #expect(sel2?.device.uid == "com.cheerdots.cheervibe.virtualmic.device")
        #expect(sel2?.candidate.driverName == "CheerVibeMic.driver")

        let sel3 = VirtualMicOutput.selectDeviceFromHAL(devices: [builtInMic, blackHole], preferredUID: nil)
        #expect(sel3?.device.uid == "BlackHole2ch_UID")
        #expect(sel3?.candidate.driverName == "BlackHole 2ch")

        let selExplicit = VirtualMicOutput.selectDeviceFromHAL(devices: halAll, preferredUID: "com.custom.loopback")
        #expect(selExplicit?.device.deviceID == 104)
        #expect(selExplicit?.candidate.driverName == "custom(com.custom.loopback)")

        // Missing explicit UID returns nil (never silently falls back)
        #expect(VirtualMicOutput.selectDeviceFromHAL(devices: halAll, preferredUID: "nonexistent.uid") == nil)

        // 3. Universal virtual mic blacklist guard (prevents saving ANY virtual mic as original real mic/speaker!)
        #expect(VirtualMicOutput.isVirtualMicUID("com.cheervibe.virtualmic.device") == true)
        #expect(VirtualMicOutput.isVirtualMicUID("com.cheerdots.cheervibe.virtualmic.device") == true)
        #expect(VirtualMicOutput.isVirtualMicUID("BlackHole2ch_UID") == true)
        #expect(VirtualMicOutput.isVirtualMicUID("com.custom.loopback", configuredUID: "com.custom.loopback") == true)
        #expect(VirtualMicOutput.isVirtualMicUID("BuiltInMicrophoneDevice", configuredUID: "com.custom.loopback") == false)

        // Fallback real input/output selection skips ALL virtual mics including custom configured UID
        let onlyVirtualAndBuiltIn = [cvMic, legacyMic, blackHole, customVirtual, builtInMic, builtInSpk]
        #expect(VirtualMicOutput.pickFallbackRealInputDevice(from: onlyVirtualAndBuiltIn, configuredUID: "com.custom.loopback")?.uid == "BuiltInMicrophoneDevice")
        #expect(VirtualMicOutput.pickFallbackRealOutputDevice(from: onlyVirtualAndBuiltIn, configuredUID: "com.custom.loopback")?.uid == "BuiltInSpeakerDevice")
        #expect(VirtualMicOutput.pickFallbackRealInputDevice(from: [cvMic, legacyMic, blackHole, customVirtual], configuredUID: "com.custom.loopback") == nil)
    }
}
