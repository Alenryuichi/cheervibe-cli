import ArgumentParser
import CheerVibeBLE
import CheerVibeCore
import Foundation

// MARK: - `cv profile` Group

struct ProfileCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "profile",
        abstract: "Manage, diff, apply, switch, and reset declarative YAML hardware profiles. [Risk: read/write/high-risk-write]",
        subcommands: [
            ProfileListCommand.self,
            ProfileShowCommand.self,
            ProfileSaveCommand.self,
            ProfileDiffCommand.self,
            ProfileApplyCommand.self,
            ProfileUseCommand.self,
            ProfileResetCommand.self,
        ]
    )
}

// MARK: - `cv profile list`

struct ProfileListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List saved profiles in ~/.config/cheervibe/profiles/ with active/previous markers. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    struct Entry: Encodable, Sendable {
        let name: String
        let path: String
        let description: String?
        let isActive: Bool
        let isPrevious: Bool

        enum CodingKeys: String, CodingKey {
            case name, path, description
            case isActive = "is_active"
            case isPrevious = "is_previous"
        }
    }

    struct OutputData: Encodable, Sendable {
        let directory: String
        let activeProfile: String?
        let previousProfile: String?
        let profiles: [Entry]

        enum CodingKeys: String, CodingKey {
            case directory
            case activeProfile = "active_profile"
            case previousProfile = "previous_profile"
            case profiles
        }
    }

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        let state = (try? store.loadState()) ?? LocalState()
        let entries: [Entry] = store.listSavedProfiles().map { url in
            let parsed = try? Profile.load(fromFile: url)
            let name = parsed?.name ?? url.deletingPathExtension().lastPathComponent
            return Entry(
                name: name,
                path: url.path,
                description: parsed?.description,
                isActive: state.activeProfile == name,
                isPrevious: state.previousProfile == name
            )
        }
        let data = OutputData(
            directory: store.profilesURL.path,
            activeProfile: state.activeProfile,
            previousProfile: state.previousProfile,
            profiles: entries
        )

        try OutputWriter.emitSuccess(
            command: "profile list",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: {
                if entries.isEmpty {
                    return "No saved profiles in \(store.profilesURL.path)."
                }
                return entries.map { e in
                    let marker = e.isActive ? "* " : (e.isPrevious ? "- " : "  ")
                    let desc = e.description.map { " — \($0)" } ?? ""
                    return "\(marker)\(e.name)\(desc)"
                }.joined(separator: "\n")
            }
        )
    }
}

// MARK: - `cv profile show <name|file> [--resolved]`

struct ProfileShowCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Inspect a YAML profile offline, optionally expanding extends and showing compiled SlotConfig hex. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Profile name in ~/.config/cheervibe/profiles/ or path to a YAML file.")
    var profileRef: String

    @Flag(name: .long, help: "Resolve extends inheritance and include compiled 13B SlotConfig summary.")
    var resolved: Bool = false

    struct CompiledSlotSummary: Encodable, Sendable {
        let slotID: UInt8
        let path: String
        let hex: String
        let caps1Hex: String
        let caps2Hex: String

        enum CodingKeys: String, CodingKey {
            case slotID = "slot_id"
            case path, hex
            case caps1Hex = "caps1_hex"
            case caps2Hex = "caps2_hex"
        }
    }

    struct OutputData: Encodable, Sendable {
        let sourcePath: String
        let resolved: Bool
        let profile: Profile
        let compiledSlots: [CompiledSlotSummary]?
        let hostRequired: [HostActionRequirement]?
        let requiresAppleFn: Bool?

        enum CodingKeys: String, CodingKey {
            case sourcePath = "source_path"
            case resolved
            case profile
            case compiledSlots = "compiled_slots"
            case hostRequired = "host_required"
            case requiresAppleFn = "requires_apple_fn"
        }
    }

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        let (profile, url) = try store.loadProfile(profileRef, resolveExtends: resolved)

        var compiledSummary: [CompiledSlotSummary]? = nil
        var hostActions: [HostActionRequirement]? = nil
        var reqFn: Bool? = nil

        if resolved {
            let compiled = try profile.compile(partial: false)
            compiledSummary = SlotRegistry.activeSlots.map { def in
                let slot = compiled.slots[def.slotID] ?? SlotConfig.emptySlot(def.slotID)
                return CompiledSlotSummary(
                    slotID: def.slotID,
                    path: def.path,
                    hex: HexCodec.encode(slot.encode()),
                    caps1Hex: String(format: "0x%02X", slot.caps1.rawValue),
                    caps2Hex: String(format: "0x%02X", slot.caps2.rawValue)
                )
            }
            hostActions = compiled.hostActions
            reqFn = compiled.requiresAppleFn
        }

        let data = OutputData(
            sourcePath: url.path,
            resolved: resolved,
            profile: profile,
            compiledSlots: compiledSummary,
            hostRequired: hostActions,
            requiresAppleFn: reqFn
        )

        try OutputWriter.emitSuccess(
            command: "profile show",
            format: global.effectiveFormat,
            data: data,
            startedAt: started,
            transport: "offline",
            prettyRenderer: {
                var lines = [
                    "Profile: \(profile.name) (\(url.path))",
                    "Platform: \(profile.effectivePlatform.rawValue)",
                ]
                if let desc = profile.description {
                    lines.append("Description: \(desc)")
                }
                if let compiledSummary {
                    lines.append("Compiled 15 active slots:")
                    for s in compiledSummary {
                        let idStr = String(format: "%2d", s.slotID)
                        let p = s.path.padding(toLength: 26, withPad: " ", startingAt: 0)
                        lines.append("  #\(idStr) \(p) \(s.hex)")
                    }
                } else if let yaml = try? profile.toYAML() {
                    lines.append("")
                    lines.append(yaml)
                }
                return lines.joined(separator: "\n")
            },
            yamlRenderer: { try profile.toYAML() }
        )
    }
}

// MARK: - `cv profile save <name>`

struct ProfileSaveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "save",
        abstract: "Read current hardware configuration and save as a named profile. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Profile name (^[a-z0-9][a-z0-9_-]*$).")
    var name: String

    @Flag(name: .long, help: "Read configuration from live hardware (default behavior).")
    var fromDevice: Bool = false

    @Flag(name: .long, help: "Overwrite existing saved profile with the same name.")
    var force: Bool = false

    struct OutputData: Encodable, Sendable {
        let name: String
        let path: String
        let overwritten: Bool
    }

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        // Validate profile name syntax offline first.
        try Profile(name: name).validateMetadata()

        let destURL = store.profilesURL.appendingPathComponent("\(name).yaml")
        let alreadyExists = FileManager.default.fileExists(atPath: destURL.path)
        if alreadyExists && !force {
            throw CLIError.validation(
                subtype: "profile_already_exists",
                message: "Profile '\(name)' already exists at \(destURL.path).",
                hint: "Pass --force to overwrite the existing profile."
            )
        }

        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        let dumpRes: DeviceDumpResult
        do {
            dumpRes = try await session.dump()
            await session.close()
        } catch {
            await session.close()
            throw error
        }

        try store.ensureDirectories()
        let profile = Profile.fromDeviceState(
            name: name,
            description: "Saved from \(dumpRes.handshake.deviceSummary.name)",
            state: dumpRes.snapshot,
            platform: .macos
        )
        let yaml = try profile.toYAML()
        try yaml.write(to: destURL, atomically: true, encoding: .utf8)

        let data = OutputData(name: name, path: destURL.path, overwritten: alreadyExists)
        try OutputWriter.emitSuccess(
            command: "profile save",
            format: global.effectiveFormat,
            device: dumpRes.handshake.deviceSummary,
            data: data,
            startedAt: started,
            transport: transportLabel,
            prettyRenderer: { "Saved profile '\(name)' to \(destURL.path)" }
        )
    }
}

// MARK: - `cv profile diff <name|file>`

struct ProfileDiffCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "diff",
        abstract: "Compare a YAML profile against current live hardware state. [Risk: read]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Profile name or YAML file path.")
    var profileRef: String

    @Flag(name: .long, help: "Only diff fields/slots explicitly declared in the profile.")
    var partial: Bool = false

    struct OutputData: Encodable, Sendable {
        let profile: String
        let partial: Bool
        let hasChanges: Bool
        let recommendedMode: SlotWriteMode
        let paramChanges: [ParamChange]
        let slotChanges: [SlotChange]
        let hostRequired: [HostActionRequirement]

        enum CodingKeys: String, CodingKey {
            case profile, partial
            case hasChanges = "has_changes"
            case recommendedMode = "recommended_mode"
            case paramChanges = "param_changes"
            case slotChanges = "slot_changes"
            case hostRequired = "host_required"
        }
    }

    func run() async throws {
        let started = Date()
        let store = ConfigStore()
        let (profile, _) = try store.loadProfile(profileRef, resolveExtends: true)

        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        let dumpRes: DeviceDumpResult
        do {
            dumpRes = try await session.dump()
            await session.close()
        } catch {
            await session.close()
            throw error
        }

        let diff = try ProfileDiffEngine.diff(
            current: dumpRes.snapshot,
            target: profile,
            partial: partial,
            deviceCaps: dumpRes.handshake.devInfo.capabilities,
            dpiMax: dumpRes.dpiMax
        )

        let data = OutputData(
            profile: profile.name,
            partial: partial,
            hasChanges: diff.hasChanges,
            recommendedMode: diff.recommendedWriteMode,
            paramChanges: diff.paramChanges,
            slotChanges: diff.slotChanges,
            hostRequired: diff.hostRequired
        )

        try OutputWriter.emitSuccess(
            command: "profile diff",
            format: global.effectiveFormat,
            device: dumpRes.handshake.deviceSummary,
            data: data,
            startedAt: started,
            transport: transportLabel,
            prettyRenderer: {
                if !diff.hasChanges {
                    return "Hardware already matches profile '\(profile.name)'."
                }
                var lines = ["Diff for profile '\(profile.name)' (recommended mode: \(diff.recommendedWriteMode.rawValue)):"]
                for p in diff.paramChanges {
                    lines.append("  [param] \(p.path): \(p.from) -> \(p.to)")
                }
                for s in diff.slotChanges {
                    lines.append("  [slot #\(s.slotID)] \(s.path): \(s.fromHex) -> \(s.toHex)")
                }
                if !diff.hostRequired.isEmpty {
                    lines.append("  [warn] host_required actions: \(diff.hostRequired.map(\.path).joined(separator: ", "))")
                }
                return lines.joined(separator: "\n")
            }
        )
    }
}

// MARK: - `cv profile apply <name|file>`

struct ProfileApplyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "apply",
        abstract: "Incrementally or transactionally apply a YAML profile to hardware with backup and readback verification. [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Profile name or YAML file path.")
    var profileRef: String

    @Flag(name: .long, help: "Compute diff and plan without sending write frames.")
    var dryRun: Bool = false

    @Flag(name: .long, help: "Only update parameters/slots explicitly declared in the profile.")
    var partial: Bool = false

    @Flag(name: .long, help: "Force atomic 34-slot transaction write (0xEC/0xEA/34x0xE5/0xEF).")
    var txn: Bool = false

    @Flag(name: .long, help: "Force serial single-slot writes (0xE6).")
    var singleSlot: Bool = false

    @Flag(name: .long, help: "Allow writing ACT_HOST actions requiring Phase 2 cvd daemon.")
    var allowHostActions: Bool = false

    @Flag(name: .long, help: "Skip automatic pre-write hardware snapshot backup.")
    var noBackup: Bool = false

    @Flag(name: .long, help: "Skip mandatory read-after-write verification.")
    var noVerify: Bool = false

    struct OutputData: Encodable, Sendable {
        let profile: String
        let mode: SlotWriteMode
        let dryRun: Bool
        let backupPath: String?
        let changedParams: [String]
        let changedSlots: [UInt8]
        let verified: Bool
        let verifyRetriesUsed: Int
        let mismatches: [VerifyMismatch]

        enum CodingKeys: String, CodingKey {
            case profile, mode
            case dryRun = "dry_run"
            case backupPath = "backup_path"
            case changedParams = "changed_params"
            case changedSlots = "changed_slots"
            case verified
            case verifyRetriesUsed = "verify_retries_used"
            case mismatches
        }
    }

    func run() async throws {
        if txn && singleSlot {
            throw CLIError.validation(
                subtype: "conflicting_flags",
                message: "Cannot pass both --txn and --single-slot."
            )
        }
        let forcedMode: SlotWriteMode? = txn ? .transaction : (singleSlot ? .singleSlot : nil)
        try await executeApply(
            commandName: "profile apply",
            global: global,
            profileRef: profileRef,
            dryRun: dryRun,
            partial: partial,
            forcedMode: forcedMode,
            allowHostActions: allowHostActions,
            backup: !noBackup,
            verify: !noVerify,
            updateActiveState: false
        )
    }
}

// MARK: - `cv profile use <name|->`

struct ProfileUseCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "use",
        abstract: "Apply a profile and record active/previous state ('-' toggles back to previous profile). [Risk: write]"
    )

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Profile name, file path, or '-' to switch to the previous profile.")
    var target: String

    @Flag(name: .long, help: "Preview diff without writing to hardware.")
    var dryRun: Bool = false

    @Flag(name: .long, help: "Allow writing ACT_HOST actions requiring Phase 2 cvd daemon.")
    var allowHostActions: Bool = false

    func run() async throws {
        let store = ConfigStore()
        let resolvedTarget: String
        if target == "-" {
            let state = try store.loadState()
            guard let prev = state.previousProfile, !prev.isEmpty else {
                throw CLIError.validation(
                    subtype: "no_previous_profile",
                    message: "No previous profile recorded in \(store.stateURL.path).",
                    hint: "Apply at least two profiles with 'cv profile use <name>' before using '-'."
                )
            }
            resolvedTarget = prev
        } else {
            resolvedTarget = target
        }

        try await executeApply(
            commandName: "profile use",
            global: global,
            profileRef: resolvedTarget,
            dryRun: dryRun,
            partial: false,
            forcedMode: nil,
            allowHostActions: allowHostActions,
            backup: true,
            verify: true,
            updateActiveState: true
        )
    }
}

// MARK: - `cv profile reset [--factory | --backup <id>] [--dry-run] [--yes]`

struct ProfileResetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "reset",
        abstract: "Reset device fields & slots to factory defaults or roll back to a backup snapshot. [Risk: high-risk-write]"
    )

    @OptionGroup var global: GlobalOptions

    @Flag(name: .long, help: "Reset hardware fields (0xE2) and clear all slots.")
    var factory: Bool = false

    @Option(name: .long, help: "Restore from a backup ID in ~/.config/cheervibe/backups/ or file path.")
    var backup: String?

    @Flag(name: .long, help: "Preview reset without sending write frames.")
    var dryRun: Bool = false

    @Flag(name: .long, help: "Confirm high-risk write operation (required unless --dry-run).")
    var yes: Bool = false

    func run() async throws {
        let started = Date()
        if !factory && backup == nil {
            throw CLIError.validation(
                subtype: "missing_reset_mode",
                message: "Specify either --factory or --backup <id>."
            )
        }
        if factory && backup != nil {
            throw CLIError.validation(
                subtype: "conflicting_flags",
                message: "Cannot specify both --factory and --backup."
            )
        }

        // High-risk confirmation gate (exit 10) unless dry-run.
        if !dryRun && !yes {
            let action = factory ? "profile reset --factory" : "profile reset --backup \(backup ?? "")"
            throw CLIError.confirmationRequired(action: action, risk: "high-risk-write")
        }

        let store = ConfigStore()
        if let backupID = backup {
            let backupURL = try store.resolveBackupURL(backupID)
            try await executeApply(
                commandName: "profile reset",
                global: global,
                profileRef: backupURL.path,
                dryRun: dryRun,
                partial: false,
                forcedMode: .transaction,
                allowHostActions: true,
                backup: true,
                verify: true,
                updateActiveState: false
            )
            return
        }

        let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
        do {
            let result = try await session.resetFactory(
                dryRun: dryRun,
                backup: true,
                backupDirectory: store.backupsURL,
                verify: true
            )
            let summary = try await session.handshake().deviceSummary
            await session.close()

            try OutputWriter.emitSuccess(
                command: "profile reset",
                format: global.effectiveFormat,
                device: summary,
                data: result,
                startedAt: started,
                transport: transportLabel,
                prettyRenderer: {
                    result.dryRun
                        ? "Dry-run: would send 0xE2 factory reset and clear \(result.changedSlots.count) slot(s)."
                        : "Factory reset complete (verified=\(result.verified))."
                }
            )
        } catch {
            await session.close()
            throw error
        }
    }
}

// MARK: - Shared Apply Executor

private func executeApply(
    commandName: String,
    global: GlobalOptions,
    profileRef: String,
    dryRun: Bool,
    partial: Bool,
    forcedMode: SlotWriteMode?,
    allowHostActions: Bool,
    backup: Bool,
    verify: Bool,
    updateActiveState: Bool
) async throws {
    let started = Date()
    let store = ConfigStore()
    let (profile, _) = try store.loadProfile(profileRef, resolveExtends: true)

    // Pre-compile offline to catch schema / ACT_HOST errors before opening BLE.
    let preCompiled = try profile.compile(partial: partial)
    if !preCompiled.hostActions.isEmpty && !allowHostActions {
        throw CLIError.hostActionBlocked(actions: preCompiled.hostActions)
    }

    let (session, transportLabel) = try await BLEClientFactory.openSession(global: global, store: store)
    do {
        if !dryRun {
            try await session.checkOfficialAppWritePreflight()
        }
        let dumpRes = try await session.dump()
        let diff = try ProfileDiffEngine.diff(
            current: dumpRes.snapshot,
            target: profile,
            partial: partial,
            deviceCaps: dumpRes.handshake.devInfo.capabilities,
            dpiMax: dumpRes.dpiMax
        )
        let result = try await session.applyDiff(
            diff,
            currentSnapshot: dumpRes.snapshot,
            options: ApplyOptions(
                dryRun: dryRun,
                forcedMode: forcedMode,
                allowHostActions: allowHostActions,
                backup: backup,
                backupDirectory: store.backupsURL,
                verify: verify
            )
        )
        await session.close()

        if updateActiveState && !dryRun {
            var state = (try? store.loadState()) ?? LocalState()
            if state.activeProfile != profile.name {
                state.previousProfile = state.activeProfile
                state.activeProfile = profile.name
                try? store.saveState(state)
            }
        }

        let payload = ProfileApplyCommand.OutputData(
            profile: profile.name,
            mode: result.mode,
            dryRun: result.dryRun,
            backupPath: result.backupPath,
            changedParams: result.changedParams,
            changedSlots: result.changedSlots,
            verified: result.verified,
            verifyRetriesUsed: result.verifyRetriesUsed,
            mismatches: result.mismatches
        )

        try OutputWriter.emitSuccess(
            command: commandName,
            format: global.effectiveFormat,
            device: dumpRes.handshake.deviceSummary,
            data: payload,
            startedAt: started,
            transport: transportLabel,
            prettyRenderer: {
                if payload.dryRun {
                    return "Dry-run '\(payload.profile)' (\(payload.mode.rawValue)): \(payload.changedParams.count) param(s), \(payload.changedSlots.count) slot(s) would change."
                }
                return "Applied '\(payload.profile)' via \(payload.mode.rawValue): \(payload.changedParams.count) param(s), \(payload.changedSlots.count) slot(s), verified=\(payload.verified)."
            }
        )
    } catch {
        await session.close()
        throw error
    }
}
