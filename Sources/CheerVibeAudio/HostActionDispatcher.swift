import CheerVibeWire
import Darwin
import Dispatch
import Foundation

// MARK: - Zero-Dependency `daemon.yaml` Config Parser (Zero Yams, Zero AppKit)

public struct DaemonMicConfig: Sendable, Equatable {
    public var gainPercent: Float?
    public var holdMode: Bool?
    public var lockWhileConnected: Bool?
    public var micUID: String?
    public var micOffDrainMs: Int?
    public var tailDrainMs: Int?

    public init(
        gainPercent: Float? = nil,
        holdMode: Bool? = nil,
        lockWhileConnected: Bool? = nil,
        micUID: String? = nil,
        micOffDrainMs: Int? = nil,
        tailDrainMs: Int? = nil
    ) {
        self.gainPercent = gainPercent
        self.holdMode = holdMode
        self.lockWhileConnected = lockWhileConnected
        self.micUID = micUID
        self.micOffDrainMs = micOffDrainMs
        self.tailDrainMs = tailDrainMs
    }
}

public struct DaemonHostActionRule: Sendable, Equatable {
    public var type: String?
    public var app: String?
    public var apps: [String]?
    public var command: String?
    public var timeoutSeconds: Double?

    public init(
        type: String? = nil,
        app: String? = nil,
        apps: [String]? = nil,
        command: String? = nil,
        timeoutSeconds: Double? = nil
    ) {
        self.type = type
        self.app = app
        self.apps = apps
        self.command = command
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct DaemonConfig: Sendable, Equatable {
    public var mic: DaemonMicConfig?
    public var actions: [String: DaemonHostActionRule]?

    public init(mic: DaemonMicConfig? = nil, actions: [String: DaemonHostActionRule]? = nil) {
        self.mic = mic
        self.actions = actions
    }

    public static var defaultConfigPath: String {
        if let env = ProcessInfo.processInfo.environment["CV_CONFIG_DIR"], !env.isEmpty {
            return ((env as NSString).expandingTildeInPath as NSString).appendingPathComponent("daemon.yaml")
        }
        return (NSHomeDirectory() as NSString).appendingPathComponent(".config/cheervibe/daemon.yaml")
    }

    /// Loads optional `daemon.yaml` using a lightweight zero-dependency YAML subset parser
    /// (supports top-level `mic:` and `actions:` maps, inline `[a, b]` arrays, and `- item` lists).
    public static func loadOptional(from path: String? = nil) throws -> DaemonConfig {
        let resolved = ((path ?? defaultConfigPath) as NSString).expandingTildeInPath
        guard Darwin.access(resolved, R_OK) == 0 else {
            return DaemonConfig()
        }
        let raw = try String(contentsOfFile: resolved, encoding: .utf8)
        return parseFlatYAML(raw)
    }

    public static func parseFlatYAML(_ text: String) -> DaemonConfig {
        var mic = DaemonMicConfig()
        var hasMic = false
        var actions: [String: DaemonHostActionRule] = [:]

        enum Section { case none, mic, actions }
        var section: Section = .none
        var currentActionKey: String?
        var inAppsList = false

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let strippedLine = stripYAMLComment(String(rawLine))
            let trimmed = strippedLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            let indent = strippedLine.prefix(while: { $0 == " " || $0 == "\t" }).count

            if indent == 0 {
                inAppsList = false
                currentActionKey = nil
                if trimmed == "mic:" {
                    section = .mic
                } else if trimmed == "actions:" {
                    section = .actions
                } else if let (k, v) = splitKeyValue(trimmed), k == "mic_uid", !v.isEmpty {
                    mic.micUID = unquote(v)
                    hasMic = true
                    section = .none
                } else {
                    section = .none
                }
                continue
            }

            switch section {
            case .none:
                continue

            case .mic:
                guard let (k, v) = splitKeyValue(trimmed) else { continue }
                switch k {
                case "gain_percent", "gain":
                    if let f = Float(v) { mic.gainPercent = f; hasMic = true }
                case "hold":
                    if let b = parseBool(v) { mic.holdMode = b; hasMic = true }
                case "lock_while_connected", "lock":
                    if let b = parseBool(v) { mic.lockWhileConnected = b; hasMic = true }
                case "mic_uid", "uid":
                    let cleaned = unquote(v)
                    if !cleaned.isEmpty { mic.micUID = cleaned; hasMic = true }
                case "mic_off_drain_ms":
                    if let ms = Int(v), ms >= 0, ms <= 5000 { mic.micOffDrainMs = ms; hasMic = true }
                case "tail_drain_ms":
                    if let ms = Int(v), ms >= 0, ms <= 5000 { mic.tailDrainMs = ms; hasMic = true }
                default:
                    break
                }

            case .actions:
                if inAppsList && trimmed.hasPrefix("- ") {
                    if let key = currentActionKey {
                        let item = unquote(String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces))
                        var rule = actions[key] ?? DaemonHostActionRule()
                        var list = rule.apps ?? []
                        list.append(item)
                        rule.apps = list
                        actions[key] = rule
                    }
                    continue
                }

                // Action key entry (indent == 2, ends with ":")
                if indent <= 2, trimmed.hasSuffix(":") {
                    inAppsList = false
                    let key = unquote(String(trimmed.dropLast()).trimmingCharacters(in: .whitespaces))
                    currentActionKey = key
                    if actions[key] == nil {
                        actions[key] = DaemonHostActionRule()
                    }
                    continue
                }

                // Rule property (indent >= 4)
                guard let key = currentActionKey, let (k, v) = splitKeyValue(trimmed) else { continue }
                inAppsList = false
                var rule = actions[key] ?? DaemonHostActionRule()
                switch k {
                case "type":
                    rule.type = unquote(v)
                case "app":
                    rule.app = unquote(v)
                case "apps":
                    if v.isEmpty {
                        inAppsList = true
                        rule.apps = rule.apps ?? []
                    } else if v.hasPrefix("[") && v.hasSuffix("]") {
                        let inner = String(v.dropFirst().dropLast())
                        rule.apps = inner.split(separator: ",").map {
                            unquote(String($0).trimmingCharacters(in: .whitespaces))
                        }.filter { !$0.isEmpty }
                    }
                case "command":
                    rule.command = unquote(v)
                case "timeout_seconds":
                    if let d = Double(v) { rule.timeoutSeconds = d }
                default:
                    break
                }
                actions[key] = rule
            }
        }

        return DaemonConfig(
            mic: hasMic ? mic : nil,
            actions: actions.isEmpty ? nil : actions
        )
    }

    private static func stripYAMLComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        for (idx, ch) in line.enumerated() {
            if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "\"" && !inSingle { inDouble.toggle() }
            else if ch == "#" && !inSingle && !inDouble {
                return String(line.prefix(idx))
            }
        }
        return line
    }

    private static func splitKeyValue(_ s: String) -> (String, String)? {
        guard let colon = s.firstIndex(of: ":") else { return nil }
        let key = unquote(String(s[..<colon]).trimmingCharacters(in: .whitespaces))
        let val = String(s[s.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
        return (key, val)
    }

    private static func unquote(_ s: String) -> String {
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")), s.count >= 2 {
            return String(s.dropFirst().dropLast())
        }
        return s
    }

    private static func parseBool(_ s: String) -> Bool? {
        switch s.lowercased() {
        case "true", "yes", "1": return true
        case "false", "no", "0": return false
        default: return nil
        }
    }
}

// MARK: - Zero-AppKit Executor (`posix_spawn` + `/usr/bin/open`)

public protocol HostActionExecuting: Sendable {
    func frontmostAppIdentifiers() -> (bundleID: String?, name: String?)
    func openApplication(namedOrAt target: String) throws
    @discardableResult
    func runShellCommand(_ command: String, timeoutSeconds: Double) throws -> Int32
    func runShellCommandDetailed(_ command: String, timeoutSeconds: Double) throws -> (status: Int32, stderr: String?)
}

public extension HostActionExecuting {
    func runShellCommandDetailed(_ command: String, timeoutSeconds: Double) throws -> (status: Int32, stderr: String?) {
        let status = try runShellCommand(command, timeoutSeconds: timeoutSeconds)
        return (status, nil)
    }
}

/// Pure POSIX/Darwin host action executor — zero `AppKit` / `NSWorkspace` dependency!
public struct MacOSHostActionExecutor: HostActionExecuting {
    public init() {}

    public func frontmostAppIdentifiers() -> (bundleID: String?, name: String?) {
        // Query the frontmost ASN first: newer macOS `lsappinfo info ... front` returns empty without an explicit ASN.
        let frontASN = runCapture("/usr/bin/lsappinfo", args: ["front"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let target = (frontASN?.isEmpty == false) ? frontASN! : "front"
        guard let output = runCapture("/usr/bin/lsappinfo", args: ["info", "-only", "bundleid", "-only", "name", target]) else {
            return (nil, nil)
        }
        return Self.parseLsappinfoOutput(output)
    }

    /// Parses both modern macOS (`"App" ASN:...` + `bundleID="..."`) and legacy (`CFBundleIdentifier=...` + `LSDisplayName=...`) `lsappinfo` output.
    public static func parseLsappinfoOutput(_ output: String) -> (bundleID: String?, name: String?) {
        var bundleID: String?
        var name: String?
        for rawLine in output.split(separator: "\n") {
            let s = String(rawLine).trimmingCharacters(in: .whitespaces)
            if name == nil, s.hasPrefix("\""), let asnRange = s.range(of: "\" ASN:") {
                let candidate = String(s[s.index(after: s.startIndex)..<asnRange.lowerBound])
                if !candidate.isEmpty { name = candidate }
            }
            if let eq = s.firstIndex(of: "=") {
                let lhs = s[..<eq].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                let rhs = s[s.index(after: eq)...].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
                guard !rhs.isEmpty, rhs != "[ NULL ]" else { continue }
                if lhs == "CFBundleIdentifier" || lhs == "bundleID" {
                    bundleID = rhs
                } else if lhs == "LSDisplayName" {
                    name = rhs
                }
            }
        }
        return (bundleID, name)
    }

    public func openApplication(namedOrAt target: String) throws {
        let expanded = (target as NSString).expandingTildeInPath
        let args: [String]
        if expanded.hasPrefix("/") && Darwin.access(expanded, F_OK) == 0 {
            args = [expanded]
        } else {
            args = ["-a", target]
        }
        let (status, stderr) = try spawnAndWait(path: "/usr/bin/open", args: args, timeoutSeconds: 10.0)
        if status != 0 {
            let detail = stderr.map { " (\($0))" } ?? ""
            throw CLIError.bleIO(subtype: "host_open_failed", message: "/usr/bin/open exited with status \(status)\(detail)")
        }
    }

    @discardableResult
    public func runShellCommand(_ command: String, timeoutSeconds: Double) throws -> Int32 {
        try runShellCommandDetailed(command, timeoutSeconds: timeoutSeconds).status
    }

    public func runShellCommandDetailed(_ command: String, timeoutSeconds: Double) throws -> (status: Int32, stderr: String?) {
        try spawnAndWait(path: "/bin/zsh", args: ["-lc", command], timeoutSeconds: timeoutSeconds)
    }

    private func spawnAndWait(path: String, args: [String], timeoutSeconds: Double) throws -> (status: Int32, stderr: String?) {
        let allArgs = [path] + args
        var cArgs: [UnsafeMutablePointer<CChar>?] = allArgs.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil { free(ptr) }
        }

        var stderrPipe: [Int32] = [-1, -1]
        let hasStderrPipe = (Darwin.pipe(&stderrPipe) == 0)
        if hasStderrPipe {
            let flags = fcntl(stderrPipe[0], F_GETFL, 0)
            if flags >= 0 { _ = fcntl(stderrPipe[0], F_SETFL, flags | O_NONBLOCK) }
        }
        defer {
            if hasStderrPipe { Darwin.close(stderrPipe[0]) }
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        if hasStderrPipe {
            posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, stderrPipe[0])
            posix_spawn_file_actions_addclose(&fileActions, stderrPipe[1])
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &fileActions, nil, &cArgs, environ)
        if hasStderrPipe { Darwin.close(stderrPipe[1]) }
        guard rc == 0 else {
            throw CLIError.bleIO(subtype: "posix_spawn_failed", message: "posix_spawn(\(path)) failed: errno=\(rc)")
        }

        var errData = Data()
        let maxErrBytes = 512
        var drainBuf = [UInt8](repeating: 0, count: 256)
        func drainStderr() {
            guard hasStderrPipe else { return }
            while true {
                let n = Darwin.read(stderrPipe[0], &drainBuf, drainBuf.count)
                if n <= 0 { break }
                if errData.count < maxErrBytes {
                    let take = min(n, maxErrBytes - errData.count)
                    errData.append(contentsOf: drainBuf[0..<take])
                }
            }
        }
        func formatStderr() -> String? {
            drainStderr()
            guard !errData.isEmpty else { return nil }
            let text = String(data: errData, encoding: .utf8)?
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (text?.isEmpty == false) ? text : nil
        }

        let deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(max(timeoutSeconds, 0.5) * 1_000_000_000.0)
        var status: Int32 = 0
        while true {
            drainStderr()
            let w = waitpid(pid, &status, WNOHANG)
            if w == pid {
                let code: Int32 = (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : -1
                return (code, formatStderr())
            }
            if w < 0 {
                return (-1, formatStderr())
            }
            if clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadlineNs {
                _ = Darwin.kill(pid, SIGTERM)
                usleep(50_000)
                _ = waitpid(pid, &status, WNOHANG)
                return (-1, formatStderr() ?? "timed out")
            }
            usleep(10_000) // 10ms poll only while child is running on background GCD thread
        }
    }

    private func runCapture(_ path: String, args: [String]) -> String? {
        var pipeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&pipeFDs) == 0 else { return nil }
        defer { Darwin.close(pipeFDs[0]) }

        let allArgs = [path] + args
        var cArgs: [UnsafeMutablePointer<CChar>?] = allArgs.map { strdup($0) }
        cArgs.append(nil)
        defer { for p in cArgs where p != nil { free(p) } }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pipeFDs[1], STDOUT_FILENO)
        posix_spawn_file_actions_addclose(&actions, pipeFDs[0])
        posix_spawn_file_actions_addclose(&actions, pipeFDs[1])
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &actions, nil, &cArgs, environ)
        Darwin.close(pipeFDs[1])
        guard rc == 0 else { return nil }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 1024)
        while true {
            let n = Darwin.read(pipeFDs[0], &buf, buf.count)
            if n <= 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        var status: Int32 = 0
        _ = waitpid(pid, &status, 0)
        return String(data: out, encoding: .utf8)
    }
}

// MARK: - HostActionDispatcher (`0xEB` `ACT_HOST` Router, Zero Swift Concurrency)

public final class HostActionDispatcher: @unchecked Sendable {
    public typealias Logger = @Sendable (String) -> Void

    private let config: DaemonConfig
    private let executor: any HostActionExecuting
    private let logger: Logger?

    public init(
        config: DaemonConfig = DaemonConfig(),
        executor: any HostActionExecuting = MacOSHostActionExecutor(),
        logger: Logger? = nil
    ) {
        self.config = config
        self.executor = executor
        self.logger = logger
    }

    /// Dispatches an `ACT_HOST` `0xEB` event asynchronously on a GCD utility queue (never blocks `bleQueue`).
    @discardableResult
    public func dispatch(_ event: SlotEventFrame) -> Bool {
        guard let kind = HostActionKind(actionCode: event.actionCode) else {
            return false
        }
        guard let phase = event.phase, phase == .trigger || phase == .up else {
            return true
        }

        let rule = resolveRule(for: event, kind: kind)
        logger?("ACT_HOST dispatch slot=\(event.slotID) kind=\(kind.rawValue) phase=\(phase)")

        DispatchQueue.global(qos: .userInitiated).async { [executor, logger] in
            Self.execute(kind: kind, rule: rule, executor: executor, logger: logger)
        }
        return true
    }

    /// Synchronous execution entry point for deterministic unit tests.
    @discardableResult
    public func executeSync(_ event: SlotEventFrame) -> Bool {
        guard let kind = HostActionKind(actionCode: event.actionCode) else {
            return false
        }
        guard let phase = event.phase, phase == .trigger || phase == .up else {
            return true
        }
        let rule = resolveRule(for: event, kind: kind)
        Self.execute(kind: kind, rule: rule, executor: executor, logger: logger)
        return true
    }

    private func resolveRule(for event: SlotEventFrame, kind: HostActionKind) -> DaemonHostActionRule? {
        guard let actions = config.actions else { return nil }
        let stateName: String
        switch event.state {
        case .click, .none: stateName = "click"
        case .double: stateName = "double"
        case .long: stateName = "long"
        }
        if let specific = actions["\(event.slotID).\(stateName)"] { return specific }
        if let bySlot = actions["\(event.slotID)"] { return bySlot }
        if let byKind = actions[kind.rawValue] { return byKind }
        return nil
    }

    private static func execute(
        kind: HostActionKind,
        rule: DaemonHostActionRule?,
        executor: any HostActionExecuting,
        logger: Logger?
    ) {
        func logShellResult(_ label: String, _ res: (status: Int32, stderr: String?)) {
            if let err = res.stderr, !err.isEmpty, res.status != 0 {
                logger?("ACT_HOST \(label) exited with status=\(res.status) stderr=\"\(err)\"")
            } else {
                logger?("ACT_HOST \(label) exited with status=\(res.status)")
            }
        }

        do {
            if let cmd = rule?.command, !cmd.isEmpty, (kind == .runCommand || rule?.type == "run_command") {
                let res = try executor.runShellCommandDetailed(cmd, timeoutSeconds: rule?.timeoutSeconds ?? 15.0)
                logShellResult("run_command", res)
                return
            }

            switch kind {
            case .launchApp:
                if let apps = rule?.apps, !apps.isEmpty {
                    let target = pickNextApp(from: apps, frontmost: executor.frontmostAppIdentifiers())
                    try executor.openApplication(namedOrAt: target)
                    logger?("ACT_HOST launch_app cycled -> \(target)")
                } else if let app = rule?.app, !app.isEmpty {
                    try executor.openApplication(namedOrAt: app)
                    logger?("ACT_HOST launch_app -> \(app)")
                } else {
                    logger?("ACT_HOST launch_app ignored: no app configured in daemon.yaml")
                }

            case .launchpad:
                let appsApp = "/System/Applications/Apps.app"
                let launchpadApp = "/System/Applications/Launchpad.app"
                let target = Darwin.access(appsApp, F_OK) == 0 ? appsApp : launchpadApp
                try executor.openApplication(namedOrAt: target)
                logger?("ACT_HOST launchpad -> \(target)")

            case .runCommand:
                if let cmd = rule?.command, !cmd.isEmpty {
                    let res = try executor.runShellCommandDetailed(cmd, timeoutSeconds: rule?.timeoutSeconds ?? 15.0)
                    logShellResult("run_command", res)
                } else {
                    logger?("ACT_HOST run_command ignored: no command configured in daemon.yaml")
                }

            case .openSettings:
                if let cmd = rule?.command, !cmd.isEmpty {
                    let res = try executor.runShellCommandDetailed(cmd, timeoutSeconds: rule?.timeoutSeconds ?? 10.0)
                    logShellResult("open_settings", res)
                } else {
                    try executor.openApplication(namedOrAt: "/System/Applications/System Settings.app")
                }

            case .screenshot:
                let cmd = rule?.command ?? "/usr/sbin/screencapture -i -c"
                let res = try executor.runShellCommandDetailed(cmd, timeoutSeconds: rule?.timeoutSeconds ?? 30.0)
                logShellResult("screenshot", res)

            case .switchPreset, .macro:
                if let cmd = rule?.command, !cmd.isEmpty {
                    let res = try executor.runShellCommandDetailed(cmd, timeoutSeconds: rule?.timeoutSeconds ?? 15.0)
                    logShellResult(kind.rawValue, res)
                } else {
                    logger?("ACT_HOST \(kind.rawValue) has no configured command in daemon.yaml")
                }
            }
        } catch {
            logger?("ACT_HOST \(kind.rawValue) failed: \(error.localizedDescription)")
        }
    }

    private static func pickNextApp(
        from apps: [String],
        frontmost: (bundleID: String?, name: String?)
    ) -> String {
        guard apps.count > 1 else { return apps[0] }
        let frontBundle = frontmost.bundleID?.lowercased() ?? ""
        let frontName = frontmost.name?.lowercased() ?? ""
        for (idx, candidate) in apps.enumerated() {
            let lower = candidate.lowercased()
            let base = URL(fileURLWithPath: candidate).deletingPathExtension().lastPathComponent.lowercased()
            if (!frontBundle.isEmpty && lower == frontBundle)
                || (!frontName.isEmpty && (lower == frontName || base == frontName))
            {
                return apps[(idx + 1) % apps.count]
            }
        }
        return apps[0]
    }
}
