import ArgumentParser
import CheerVibeBLE
import CheerVibeCore
import Darwin
import Foundation

@main
struct CV: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cv",
        abstract: "Agent-first macOS BLE CLI for CheerVibe / CheerDots 2 hardware configuration.",
        discussion: """
        Agent Quickstart:
          cv doctor --offline --json                  Check Bluetooth TCC, official app conflicts & macOS hotkeys
          cv schema slots --json                      Inspect 15 active hardware slots & aliases (offline)
          cv profile show profiles/vibe-coding.yaml --resolved --json
          cv dump -o backup.yaml                      Export live hardware config as YAML Profile v1
          cv profile diff profiles/vibe-coding.yaml   Preview incremental changes against hardware
          cv profile apply profiles/vibe-coding.yaml --dry-run

        Exit Codes:
          0  Success (including --dry-run)
          1  Internal error
          2  Validation / schema / capability / host_action_blocked error
          3  Environment / Bluetooth TCC / official CheerVibe.app conflict / MIC failure
          4  BLE I/O timeout / firmware rejected / read-after-write verify mismatch
          5  Protocol incompatible or Phase 2 daemon not installed
          10 High-risk write requires explicit --yes confirmation
        """,
        version: "0.1.0",
        subcommands: [
            ScanCommand.self,
            DoctorCommand.self,
            StatusCommand.self,
            DeviceCommand.self,
            DumpCommand.self,
            GetCommand.self,
            SchemaCommand.self,
            SetCommand.self,
            UnsetCommand.self,
            ProfileCommand.self,
            RawCommand.self,
            DaemonCommand.self,
        ]
    )

    static func main() async {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let inferredFormat = inferOutputFormat(from: rawArgs)
        let inferredCommand = inferCommandName(from: rawArgs)

        do {
            var command = try CV.parseAsRoot(rawArgs)
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch let cliError as CLIError {
            OutputWriter.emitError(cliError, command: inferredCommand, format: inferredFormat)
            Darwin.exit(cliError.exitCode.rawValue)
        } catch {
            // Preserve native ArgumentParser --help / --version behavior (exit code 0).
            let apCode = CV.exitCode(for: error)
            if apCode.rawValue == 0 {
                CV.exit(withError: error)
            }
            let message = CV.fullMessage(for: error)
            let mapped: CLIError
            if apCode == .validationFailure {
                mapped = CLIError.validation(subtype: "invalid_cli_arguments", message: message)
            } else {
                mapped = BLEErrorClassifier.mapError(error, context: "Command failed")
            }
            if inferredFormat == .json || inferredFormat == .yaml {
                OutputWriter.emitError(mapped, command: inferredCommand, format: inferredFormat)
                Darwin.exit(mapped.exitCode.rawValue)
            } else {
                OutputWriter.emitError(mapped, command: inferredCommand, format: .pretty)
                Darwin.exit(mapped.exitCode.rawValue)
            }
        }
    }

    private static func inferOutputFormat(from args: [String]) -> OutputFormat {
        if args.contains("--json") { return .json }
        for (idx, arg) in args.enumerated() {
            if arg == "--format", idx + 1 < args.count, let f = OutputFormat(rawValue: args[idx + 1].lowercased()) {
                return f
            }
            if arg.hasPrefix("--format=") {
                let val = String(arg.dropFirst("--format=".count)).lowercased()
                if let f = OutputFormat(rawValue: val) { return f }
            }
        }
        if let env = ProcessInfo.processInfo.environment["CV_FORMAT"]?.lowercased(),
           let parsed = OutputFormat(rawValue: env)
        {
            return parsed
        }
        return isatty(STDOUT_FILENO) != 0 ? .pretty : .json
    }

    private static func inferCommandName(from args: [String]) -> String {
        var words: [String] = []
        var skipNext = false
        for arg in args {
            if skipNext {
                skipNext = false
                continue
            }
            if arg.hasPrefix("-") {
                if ["--device", "--channel", "--format", "--timeout", "--output", "-o", "--backup", "--wait-ms", "--duration", "--tail"].contains(arg) {
                    skipNext = true
                }
                continue
            }
            words.append(arg)
            if words.count == 2 { break }
        }
        if words.isEmpty { return "cv" }
        let groups: Set<String> = ["device", "profile", "raw", "daemon"]
        if words.count >= 2 && groups.contains(words[0]) {
            return "\(words[0]) \(words[1])"
        }
        return words[0]
    }
}
