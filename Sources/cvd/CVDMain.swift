import CCheerVibeDSP
import CheerVibeAudio
import CheerVibeWire
import Darwin
import Dispatch
import Foundation

// MARK: - Ultra-Lightweight Headless `cvd` Daemon Entry Point
// Zero AppKit, zero AudioToolbox, zero Yams, zero ArgumentParser, zero Swift Concurrency, zero ICU!

enum CVDMain {
    struct CLIOptions {
        var foreground = false
        var socket: String?
        var config: String?
        var device: String?
        var channel: Int?
        var micUID: String?
        var checkMic = false
        var eagerMic = false
        var json = false
        var verbose = false
        var showHelp = false
        var showVersion = false
    }

    static func run() {
        let opts = parseArguments(Array(CommandLine.arguments.dropFirst()))

        if opts.showHelp {
            writeText(STDOUT_FILENO, helpText)
            Darwin.exit(0)
        }
        if opts.showVersion {
            writeText(STDOUT_FILENO, "0.1.0\n")
            Darwin.exit(0)
        }
        if opts.checkMic {
            let cfgMicUID = (try? DaemonConfig.loadOptional(from: opts.config))?.mic?.micUID
            runCheckMic(json: opts.json, preferredUID: opts.micUID ?? cfgMicUID)
            Darwin.exit(0)
        }

        if let ch = opts.channel, !(1...3).contains(ch) {
            logInfo("Error: --channel must be 1, 2, or 3 (got \(ch)).")
            Darwin.exit(CLIExitCode.validationError.rawValue)
        }

        // 1. Official CheerVibe.app mutual-exclusion guard via pure-C `libproc` + `app.lock` (zero AppKit!)
        if let conflict = detectOfficialAppConflict() {
            logInfo("Error: Official CheerVibe.app is running (\(conflict)). Quit CheerVibe.app before starting cvd.")
            Darwin.exit(CLIExitCode.environmentError.rawValue)
        }

        let socketPath = ((opts.socket ?? UDSProxyServer.defaultSocketPath) as NSString).expandingTildeInPath

        // 2. Single-instance POSIX fcntl advisory lock on `cvd.pid`
        let lockFD: Int32
        do {
            lockFD = try acquireSingleInstanceLock(socketPath: socketPath)
        } catch {
            logInfo("Error: Another cvd instance is already running or lock failed: \(error.localizedDescription)")
            Darwin.exit(CLIExitCode.environmentError.rawValue)
        }

        // 3. Load optional `daemon.yaml` via zero-dependency flat YAML parser
        let daemonConfig: DaemonConfig
        do {
            daemonConfig = try DaemonConfig.loadOptional(from: opts.config)
        } catch {
            logInfo("Warning: Failed to parse daemon.yaml (\(error.localizedDescription)); using defaults.")
            daemonConfig = DaemonConfig()
        }

        // 4. Single serial GCD queue owning BLE, Voice, UDS DispatchSourceRead, Power Monitor, and Signals!
        let bleQueue = DispatchQueue(label: "com.cheervibe.cvd.ble", qos: .userInteractive)
        let isVerbose = opts.verbose
        let infoLogger: @Sendable (String) -> Void = { line in
            logInfo(line)
        }
        let debugLogger: @Sendable (String) -> Void = { line in
            guard isVerbose else { return }
            logRaw("[cvd] \(line)\n")
        }

        // 5. Lazy CoreAudio VirtualMicOutput (zero CoreAudio HAL calls at startup unless `--eager-mic`!)
        let gainPercent = daemonConfig.mic?.gainPercent ?? 100.0
        let holdMode = daemonConfig.mic?.holdMode ?? false
        let effectiveMicUID = opts.micUID ?? daemonConfig.mic?.micUID
        let virtualMic = VirtualMicOutput(
            holdMode: holdMode,
            eagerHAL: opts.eagerMic,
            preferredUID: effectiveMicUID,
            logger: infoLogger
        )

        if virtualMic.isReadyLightweight {
            infoLogger("Virtual mic driver detected: \(virtualMic.activeDriverName) (uid=\(virtualMic.activeMicUID), HAL init=\(opts.eagerMic ? "eager" : "lazy-on-voice"))")
        } else {
            infoLogger("Warning: No supported virtual mic driver found (checked CVMic.driver, CheerVibeMic.driver, BlackHole 2ch)")
        }

        // 6. Wire BLE Manager, Synchronous VoiceSessionController, HostActionDispatcher, and DispatchSource UDS Server
        let bleManager = DaemonBLEManager(
            queue: bleQueue,
            targetUUID: opts.device,
            targetChannel: opts.channel,
            infoLogger: infoLogger,
            debugLogger: debugLogger
        )
        var voiceTiming = VoiceSessionTiming.production
        if let drainMs = daemonConfig.mic?.micOffDrainMs {
            voiceTiming.micOffDrainSeconds = Double(drainMs) / 1000.0
            if voiceTiming.voiceTailDrainSeconds < voiceTiming.micOffDrainSeconds + 0.15 {
                voiceTiming.voiceTailDrainSeconds = voiceTiming.micOffDrainSeconds + 0.15
            }
        }
        if let tailMs = daemonConfig.mic?.tailDrainMs {
            voiceTiming.voiceTailDrainSeconds = max(voiceTiming.micOffDrainSeconds, Double(tailMs) / 1000.0)
        }

        let lockMicWhileConnected = daemonConfig.mic?.lockWhileConnected ?? true
        let voiceController = VoiceSessionController(
            queue: bleQueue,
            micOutput: virtualMic,
            timing: voiceTiming,
            gainPercent: gainPercent,
            lockMicWhileConnected: lockMicWhileConnected,
            commandSender: { [weak bleManager] frame in
                _ = bleManager?.writeRawFrame(frame)
            },
            resubscribeAudio: { [weak bleManager] in
                bleManager?.resubscribeAudioNotify()
            },
            logger: infoLogger
        )
        let hostDispatcher = HostActionDispatcher(
            config: daemonConfig,
            logger: infoLogger
        )
        bleManager.attachHandlers(
            virtualMic: virtualMic,
            voiceController: voiceController,
            hostDispatcher: hostDispatcher
        )

        let udsServer = UDSProxyServer(
            socketPath: socketPath,
            queue: bleQueue,
            logger: debugLogger
        ) { [weak bleManager] request, reply in
            guard let bleManager else {
                reply(.failure(id: request.id, type: "ble_io", subtype: "daemon_stopped", code: 4001, message: "Daemon stopped."))
                return
            }
            bleManager.handleRPC(request, socketPath: socketPath, completion: reply)
        }

        do {
            try udsServer.start()
        } catch {
            logInfo("Error: Failed to start UDS RPC server at \(socketPath): \(error.localizedDescription)")
            releaseSingleInstanceLock(fd: lockFD, socketPath: socketPath)
            Darwin.exit(CLIExitCode.environmentError.rawValue)
        }

        infoLogger("Listening on \(socketPath) (foreground=\(opts.foreground), pid=\(getpid()))")

        // 7. Pure-C IOKit sleep/wake monitor on `bleQueue` (replaces AppKit/NSWorkspace!)
        final class WakeBox: @unchecked Sendable {
            let ble: DaemonBLEManager
            let mic: VirtualMicOutput
            init(ble: DaemonBLEManager, mic: VirtualMicOutput) { self.ble = ble; self.mic = mic }
        }
        let wakeBox = Unmanaged.passRetained(WakeBox(ble: bleManager, mic: virtualMic))
        let powerMonitor = cv_power_monitor_start(
            bleQueue,
            { rawCtx in
                guard let rawCtx else { return }
                let box = Unmanaged<WakeBox>.fromOpaque(rawCtx).takeUnretainedValue()
                box.mic.handleSystemWake()
                box.ble.handleSystemWake()
            },
            wakeBox.toOpaque()
        )

        // 8. SIGINT / SIGTERM graceful shutdown directly on `bleQueue` (zero extra signal thread!)
        Darwin.signal(SIGINT, SIG_IGN)
        Darwin.signal(SIGTERM, SIG_IGN)

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: bleQueue)
        let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: bleQueue)
        var shuttingDown = false

        let performShutdown: () -> Void = {
            guard !shuttingDown else { return }
            shuttingDown = true
            sigint.cancel()
            sigterm.cancel()
            infoLogger("Shutdown signal received; cleaning up voice session, mic routing, UDS socket, and BLE...")
            cv_power_monitor_stop(powerMonitor)
            wakeBox.release()
            voiceController.shutdown()
            virtualMic.forceStopStream()
            virtualMic.restoreDefaultInputDevice()
            udsServer.stop()
            bleManager.shutdown()
            releaseSingleInstanceLock(fd: lockFD, socketPath: socketPath)
            infoLogger("Shutdown complete.")
            Darwin.exit(0)
        }

        sigint.setEventHandler(handler: performShutdown)
        sigterm.setEventHandler(handler: performShutdown)
        sigint.resume()
        sigterm.resume()

        // 9. Start CoreBluetooth central manager on `bleQueue` and park main thread via `dispatchMain()`
        bleQueue.async {
            bleManager.start()
        }

        dispatchMain()
    }

    // MARK: - Zero-Dependency Argument Parser

    private static let helpText = """
    OVERVIEW: CheerVibe Phase 2 lightweight background daemon (Telink-SBC virtual mic forwarding, 0xEB host actions, and BLE UDS proxy).

    USAGE: cvd [options]

    OPTIONS:
      -f, --foreground          Run in the foreground (default when invoked directly).
      --socket <path>           Unix Domain Socket path (default: ~/Library/Application Support/cheervibe/cvd.sock).
      --config <path>           Optional daemon YAML config path (default: ~/.config/cheervibe/daemon.yaml).
      --device <uuid>           Target device CoreBluetooth UUID.
      --channel <1..3>          Filter target device by Bluetooth channel (1..3).
      --mic-uid <uid>           Override virtual mic CoreAudio UID (default auto: CVMic -> CheerVibeMic -> BlackHole 2ch).
      --check-mic               Read-only check for supported virtual mic HAL drivers and exit.
      --eager-mic               Eagerly initialize CoreAudio HAL at startup (default: lazy on first voice session).
      --json                    Emit machine-readable JSON output (for --check-mic).
      -v, --verbose             Emit verbose BLE frame debug logs to stderr.
      --version                 Show the version.
      -h, --help                Show help information.

    """

    private static func parseArguments(_ args: [String]) -> CLIOptions {
        var opts = CLIOptions()
        var i = 0
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "-f", "--foreground":
                opts.foreground = true
            case "--check-mic":
                opts.checkMic = true
            case "--eager-mic":
                opts.eagerMic = true
            case "--json":
                opts.json = true
            case "-v", "--verbose":
                opts.verbose = true
            case "-h", "--help":
                opts.showHelp = true
            case "--version":
                opts.showVersion = true
            case "--socket":
                i += 1
                if i < args.count { opts.socket = args[i] }
            case "--config":
                i += 1
                if i < args.count { opts.config = args[i] }
            case "--device":
                i += 1
                if i < args.count { opts.device = args[i] }
            case "--channel":
                i += 1
                if i < args.count { opts.channel = Int(args[i]) }
            case "--mic-uid":
                i += 1
                if i < args.count { opts.micUID = args[i] }
            default:
                if arg.hasPrefix("--socket=") {
                    opts.socket = String(arg.dropFirst("--socket=".count))
                } else if arg.hasPrefix("--config=") {
                    opts.config = String(arg.dropFirst("--config=".count))
                } else if arg.hasPrefix("--device=") {
                    opts.device = String(arg.dropFirst("--device=".count))
                } else if arg.hasPrefix("--channel=") {
                    opts.channel = Int(arg.dropFirst("--channel=".count))
                } else if arg.hasPrefix("--mic-uid=") {
                    opts.micUID = String(arg.dropFirst("--mic-uid=".count))
                } else {
                    logInfo("Error: Unknown option '\(arg)'. Pass --help for usage.")
                    Darwin.exit(CLIExitCode.validationError.rawValue)
                }
            }
            i += 1
        }
        return opts
    }

    // MARK: - `--check-mic` Read-Only Diagnostic

    private static func runCheckMic(json: Bool, preferredUID: String?) {
        let report = VirtualMicOutput.inspectVirtualMic(preferredUID: preferredUID)
        if json {
            if let data = try? JSONSerialization.data(
                withJSONObject: report.toDictionary(),
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            ), let str = String(data: data, encoding: .utf8) {
                writeText(STDOUT_FILENO, str + "\n")
            }
        } else {
            var lines: [String] = [
                "Virtual Mic HAL Check:",
                "  mic_driver:     \(report.micDriver)",
                "  driver_path:    \(report.driverPath.isEmpty ? "(custom)" : report.driverPath) [\(report.driverInstalled ? "installed" : "missing")]",
                "  mic_uid:        \(report.expectedUID)",
                "  device_found:   \(report.deviceFound)",
            ]
            if let dev = report.device {
                lines.append("  device_id:      \(dev.deviceID)")
                lines.append("  device_name:    \(dev.name)")
                lines.append("  streams:        input=\(dev.inputChannels)ch, output=\(dev.outputChannels)ch")
                lines.append("  sample_rate:    \(Int(dev.sampleRate)) Hz")
                lines.append("  output_format:  \(dev.outputFormatDescription) [\(dev.outputFormatValid ? "valid" : "invalid")]")
                lines.append("  is_default_in:  \(dev.isDefaultInput)")
                lines.append("  is_default_out: \(dev.isDefaultOutput)")
            }
            lines.append("  default_input:  \(report.defaultInputName ?? "(none)") (\(report.defaultInputUID ?? "n/a"))")
            lines.append("  default_output: \(report.defaultOutputName ?? "(none)") (\(report.defaultOutputUID ?? "n/a"))")
            lines.append("  ready:          \(report.ready)")
            lines.append("  message:        \(report.message)")
            writeText(STDOUT_FILENO, lines.joined(separator: "\n") + "\n")
        }

        if !report.ready {
            Darwin.exit(CLIExitCode.environmentError.rawValue)
        }
    }

    // MARK: - Zero-AppKit Official App Mutual Exclusion Check

    private static func detectOfficialAppConflict() -> String? {
        // 1. Check running processes via pure-C `libproc`
        var pathBuf = [CChar](repeating: 0, count: 1024)
        let runningPID = cv_find_official_cheervibe_pid(&pathBuf, pathBuf.count)
        if runningPID > 0 {
            return "pid \(runningPID)"
        }
        // 2. Check official `app.lock` file
        let lockPath = (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Application Support/CheerVibe/app.lock")
        if Darwin.access(lockPath, F_OK) == 0 {
            return "lock file \(lockPath)"
        }
        return nil
    }

    // MARK: - Single-Instance Lock

    private static func pidLockPath(for socketPath: String) -> String {
        let dir = (socketPath as NSString).deletingLastPathComponent
        return (dir as NSString).appendingPathComponent("cvd.pid")
    }

    private static func acquireSingleInstanceLock(socketPath: String) throws -> Int32 {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let path = pidLockPath(for: socketPath)
        let fd = Darwin.open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else {
            throw UDSServerError.socketFailed(operation: "open(\(path))", errnoValue: errno)
        }
        var lockSpec = Darwin.flock(
            l_start: 0,
            l_len: 0,
            l_pid: 0,
            l_type: Int16(F_WRLCK),
            l_whence: Int16(SEEK_SET)
        )
        guard Darwin.fcntl(fd, F_SETLK, &lockSpec) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw UDSServerError.socketFailed(operation: "fcntl(F_SETLK, \(path))", errnoValue: err)
        }
        _ = Darwin.ftruncate(fd, 0)
        let pidStr = "\(getpid())\n"
        pidStr.withCString { cstr in
            _ = Darwin.write(fd, cstr, strlen(cstr))
        }
        return fd
    }

    private static func releaseSingleInstanceLock(fd: Int32, socketPath: String) {
        let path = pidLockPath(for: socketPath)
        var unlockSpec = Darwin.flock(
            l_start: 0,
            l_len: 0,
            l_pid: 0,
            l_type: Int16(F_UNLCK),
            l_whence: Int16(SEEK_SET)
        )
        _ = Darwin.fcntl(fd, F_SETLK, &unlockSpec)
        Darwin.close(fd)
        _ = Darwin.unlink(path)
    }

    // MARK: - Zero-ICU Stack-Buffered POSIX Logger

    private static func logInfo(_ message: String) {
        var tsBuf = [CChar](repeating: 0, count: 32)
        let n = cv_format_iso8601_utc_now(&tsBuf, tsBuf.count)
        let ts = tsBuf.withUnsafeBytes { raw in
            String(decoding: raw.prefix(n), as: UTF8.self)
        }
        logRaw("[\(ts)] [cvd] \(message)\n")
    }

    private static func logRaw(_ text: String) {
        writeText(STDERR_FILENO, text)
    }

    private static func writeText(_ fd: Int32, _ text: String) {
        text.withCString { ptr in
            let len = strlen(ptr)
            var sent = 0
            while sent < len {
                let n = Darwin.write(fd, ptr.advanced(by: sent), len - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
