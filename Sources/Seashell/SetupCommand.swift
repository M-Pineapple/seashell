import Foundation
import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Setup Models

public enum SetupStepStatus: String, Codable, Sendable {
    case created
    case updated
    case unchanged
    case skipped
    case planned
    case failed
}

public struct SetupStepResult: Codable, Equatable, Sendable {
    public let id: String
    public let status: SetupStepStatus
    public let detail: String

    public init(id: String, status: SetupStepStatus, detail: String) {
        self.id = id
        self.status = status
        self.detail = detail
    }
}

public struct SetupReport: Codable, Equatable, Sendable {
    public let dryRun: Bool
    public let backupDirectory: String?
    public let steps: [SetupStepResult]

    public var hasFailures: Bool {
        steps.contains { $0.status == .failed }
    }

    public func renderText() -> String {
        var lines: [String] = []
        lines.append(dryRun ? "SeaShell Setup (dry-run preview — no files modified)" : "SeaShell Setup")
        lines.append(String(repeating: "─", count: 60))

        for step in steps {
            let icon: String
            switch step.status {
            case .created, .updated: icon = "✓"
            case .unchanged:         icon = "•"
            case .skipped:           icon = "⊘"
            case .planned:           icon = "→"
            case .failed:            icon = "✗"
            }
            lines.append("[\(icon)] \(step.id) (\(step.status.rawValue)): \(step.detail)")
        }

        lines.append(String(repeating: "─", count: 60))
        if let backupDirectory {
            lines.append("Backups saved to: \(backupDirectory)")
        }
        lines.append("Note: User dotfiles (~/.config/fish, ~/.config/waveterm) were left untouched.")
        lines.append("Next: Run `seashell doctor` to verify your setup.")
        return lines.joined(separator: "\n")
    }
}

public struct SetupOptions: Sendable {
    public var homeDirectory: String
    public var binaryPath: String
    public var repoDirectory: String?
    public var desktopPort: Int
    public var cliPort: Int
    public var dryRun: Bool
    public var skipConfig: Bool
    public var skipMcp: Bool
    public var skipHooks: Bool
    public var skipCommands: Bool
    public var withDaemon: Bool
    public var isMacOS: Bool

    public init(
        homeDirectory: String = NSHomeDirectory(),
        binaryPath: String = SetupOptions.defaultBinaryPath(),
        repoDirectory: String? = SetupOptions.detectRepoDirectory(),
        desktopPort: Int = 9876,
        cliPort: Int = 9879,
        dryRun: Bool = false,
        skipConfig: Bool = false,
        skipMcp: Bool = false,
        skipHooks: Bool = false,
        skipCommands: Bool = false,
        withDaemon: Bool = false,
        isMacOS: Bool = {
            #if os(macOS)
            return true
            #else
            return false
            #endif
        }()
    ) {
        self.homeDirectory = homeDirectory
        self.binaryPath = binaryPath
        self.repoDirectory = repoDirectory
        self.desktopPort = desktopPort
        self.cliPort = cliPort
        self.dryRun = dryRun
        self.skipConfig = skipConfig
        self.skipMcp = skipMcp
        self.skipHooks = skipHooks
        self.skipCommands = skipCommands
        self.withDaemon = withDaemon
        self.isMacOS = isMacOS
    }

    public static func defaultBinaryPath() -> String {
        let arg0 = CommandLine.arguments.first ?? "seashell"
        let url = URL(fileURLWithPath: arg0).standardizedFileURL.resolvingSymlinksInPath()
        return url.path
    }

    /// Locate the SeaShell repository checkout (containing `examples/wave-config` and `helper/seashell-helper`)
    /// by walking up from the binary path and the current working directory.
    public static func detectRepoDirectory(
        binaryPath: String = defaultBinaryPath(),
        currentDirectory: String = FileManager.default.currentDirectoryPath
    ) -> String? {
        let fm = FileManager.default
        let starts = [
            URL(fileURLWithPath: currentDirectory).standardizedFileURL,
            URL(fileURLWithPath: binaryPath).deletingLastPathComponent().standardizedFileURL
        ]

        for start in starts {
            var cursor = start
            for _ in 0..<6 {
                let waveConfig = cursor.appendingPathComponent("examples/wave-config/bin").path
                let helper = cursor.appendingPathComponent("helper/seashell-helper").path
                if fm.fileExists(atPath: waveConfig) && fm.fileExists(atPath: helper) {
                    return cursor.path
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        return nil
    }
}

// MARK: - Setup Engine (Idempotent, Backup-First)

public final class SetupEngine {
    public let options: SetupOptions
    private let fm = FileManager.default
    private let backupRoot: String
    private var createdBackupDir = false

    public init(options: SetupOptions = SetupOptions()) {
        self.options = options
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        let stamp = formatter.string(from: Date())
        self.backupRoot = options.homeDirectory + "/.seashell-backups/setup-\(stamp)"
    }

    public func run() -> SetupReport {
        var steps: [SetupStepResult] = []

        if options.skipConfig {
            steps.append(SetupStepResult(id: "seashell-config", status: .skipped, detail: "Skipped via --skip-config"))
        } else {
            steps.append(ensureSeashellConfig())
        }

        if options.skipCommands {
            steps.append(SetupStepResult(id: "shell-commands", status: .skipped, detail: "Skipped via --skip-commands"))
        } else {
            steps.append(installShellCommandsAndHelper())
        }

        if options.skipMcp {
            steps.append(SetupStepResult(id: "mcp-claude-desktop", status: .skipped, detail: "Skipped via --skip-mcp"))
            steps.append(SetupStepResult(id: "mcp-claude-code", status: .skipped, detail: "Skipped via --skip-mcp"))
        } else {
            steps.append(registerClaudeDesktopMCP())
            steps.append(registerClaudeCodeMCP())
        }

        if options.skipHooks {
            steps.append(SetupStepResult(id: "claude-hooks", status: .skipped, detail: "Skipped via --skip-hooks"))
        } else {
            steps.append(wireClaudeHooks())
        }

        if options.withDaemon {
            steps.append(installDaemon())
        }

        return SetupReport(
            dryRun: options.dryRun,
            backupDirectory: createdBackupDir ? backupRoot : nil,
            steps: steps
        )
    }

    // MARK: - Step 1: ~/.seashell/config.json

    private func ensureSeashellConfig() -> SetupStepResult {
        let dir = options.homeDirectory + "/.seashell"
        let configPath = dir + "/config.json"

        if fm.fileExists(atPath: configPath) {
            // Verify valid JSON; never clobber existing user config.
            if let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
               (try? JSONDecoder().decode(Configuration.self, from: data)) != nil {
                return SetupStepResult(
                    id: "seashell-config",
                    status: .unchanged,
                    detail: "~/.seashell/config.json already exists and is valid"
                )
            }
            return SetupStepResult(
                id: "seashell-config",
                status: .failed,
                detail: "~/.seashell/config.json exists but could not be parsed (left untouched)"
            )
        }

        if options.dryRun {
            return SetupStepResult(
                id: "seashell-config",
                status: .planned,
                detail: "Would create default configuration at \(configPath)"
            )
        }

        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(Configuration.default)
            try data.write(to: URL(fileURLWithPath: configPath), options: .atomic)
            return SetupStepResult(
                id: "seashell-config",
                status: .created,
                detail: "Created default configuration at \(configPath)"
            )
        } catch {
            return SetupStepResult(
                id: "seashell-config",
                status: .failed,
                detail: "Failed to write \(configPath): \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Step 2: ~/.local/bin commands, hooks, and seashell-helper

    private func installShellCommandsAndHelper() -> SetupStepResult {
        guard let repoDir = options.repoDirectory else {
            return SetupStepResult(
                id: "shell-commands",
                status: .skipped,
                detail: "No SeaShell source checkout found (pass --repo-dir to install shell commands and hooks)"
            )
        }

        let localBin = options.homeDirectory + "/.local/bin"
        var sources: [(src: String, name: String)] = []

        let binNames = [
            "seashell-msg", "seashell-ask", "seashell-init",
            "seashell-sessions", "seashell-setup-hooks", "seashell-mirror-mcp", "hey"
        ]
        for name in binNames {
            let src = repoDir + "/examples/wave-config/bin/" + name
            if fm.fileExists(atPath: src) {
                sources.append((src, name))
            }
        }

        for hook in ["seashell-session-start", "seashell-post-tool-use"] {
            let src = repoDir + "/examples/wave-config/hooks/" + hook
            if fm.fileExists(atPath: src) {
                sources.append((src, hook))
            }
        }

        let helperSrc = repoDir + "/helper/seashell-helper"
        if fm.fileExists(atPath: helperSrc) {
            sources.append((helperSrc, "seashell-helper"))
        }

        guard !sources.isEmpty else {
            return SetupStepResult(
                id: "shell-commands",
                status: .skipped,
                detail: "No helper or command scripts found under \(repoDir)"
            )
        }

        var installedCount = 0
        var updatedCount = 0
        var unchangedCount = 0

        for item in sources {
            let dest = localBin + "/" + item.name
            guard let srcData = try? Data(contentsOf: URL(fileURLWithPath: item.src)) else { continue }

            if fm.fileExists(atPath: dest),
               let existingData = try? Data(contentsOf: URL(fileURLWithPath: dest)),
               existingData == srcData,
               fm.isExecutableFile(atPath: dest) {
                unchangedCount += 1
                continue
            }

            let existed = fm.fileExists(atPath: dest)
            if options.dryRun {
                if existed { updatedCount += 1 } else { installedCount += 1 }
                continue
            }

            do {
                try fm.createDirectory(atPath: localBin, withIntermediateDirectories: true)
                if existed {
                    try backupFileIfNeeded(dest)
                }
                try srcData.write(to: URL(fileURLWithPath: dest), options: .atomic)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest)
                if existed { updatedCount += 1 } else { installedCount += 1 }
            } catch {
                return SetupStepResult(
                    id: "shell-commands",
                    status: .failed,
                    detail: "Failed to install \(item.name): \(error.localizedDescription)"
                )
            }
        }

        if installedCount == 0 && updatedCount == 0 {
            return SetupStepResult(
                id: "shell-commands",
                status: .unchanged,
                detail: "All \(unchangedCount) command/hook/helper scripts already up to date in ~/.local/bin"
            )
        }

        if options.dryRun {
            return SetupStepResult(
                id: "shell-commands",
                status: .planned,
                detail: "Would install \(installedCount) new and update \(updatedCount) script(s) in ~/.local/bin (\(unchangedCount) unchanged)"
            )
        }

        return SetupStepResult(
            id: "shell-commands",
            status: installedCount > 0 && updatedCount == 0 ? .created : .updated,
            detail: "Installed \(installedCount) new, updated \(updatedCount), unchanged \(unchangedCount) script(s) in ~/.local/bin"
        )
    }

    // MARK: - Step 3: MCP Registration (Claude Desktop & Claude Code CLI)

    private func registerClaudeDesktopMCP() -> SetupStepResult {
        let claudeSupportDir = options.homeDirectory + "/Library/Application Support/Claude"
        let configPath = claudeSupportDir + "/claude_desktop_config.json"

        // Don't create macOS Library folders on Linux or when Claude Desktop isn't installed.
        if !options.isMacOS || (!fm.fileExists(atPath: claudeSupportDir) && !fm.fileExists(atPath: configPath)) {
            return SetupStepResult(
                id: "mcp-claude-desktop",
                status: .skipped,
                detail: options.isMacOS
                    ? "Claude Desktop directory not found (launch Claude Desktop once, then re-run)"
                    : "Claude Desktop registration is macOS-only"
            )
        }

        return mergeMCPRegistration(
            id: "mcp-claude-desktop",
            configPath: configPath,
            port: options.desktopPort
        )
    }

    private func registerClaudeCodeMCP() -> SetupStepResult {
        let configPath = options.homeDirectory + "/.claude.json"
        return mergeMCPRegistration(
            id: "mcp-claude-code",
            configPath: configPath,
            port: options.cliPort
        )
    }

    private func mergeMCPRegistration(id: String, configPath: String, port: Int) -> SetupStepResult {
        let existed = fm.fileExists(atPath: configPath)
        var root: [String: Any] = [:]

        if existed {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: configPath)),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return SetupStepResult(
                    id: id,
                    status: .failed,
                    detail: "Existing \(configPath) is not valid JSON (left untouched)"
                )
            }
            root = parsed
        }

        let desiredEntry: [String: Any] = [
            "command": options.binaryPath,
            "args": ["--port", "\(port)"]
        ]

        var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        if let current = servers["seashell"] as? [String: Any],
           (current["command"] as? String) == options.binaryPath,
           (current["args"] as? [String]) == ["--port", "\(port)"] {
            return SetupStepResult(
                id: id,
                status: .unchanged,
                detail: "SeaShell already registered in \(configPath) (port \(port))"
            )
        }

        if options.dryRun {
            return SetupStepResult(
                id: id,
                status: .planned,
                detail: "Would \(existed ? "update" : "create") mcpServers.seashell in \(configPath) -> \(options.binaryPath) --port \(port)"
            )
        }

        servers["seashell"] = desiredEntry
        root["mcpServers"] = servers

        do {
            let parentDir = (configPath as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: parentDir, withIntermediateDirectories: true)
            if existed {
                try backupFileIfNeeded(configPath)
            }
            try writePrettyJSON(root, to: configPath)
            return SetupStepResult(
                id: id,
                status: existed ? .updated : .created,
                detail: "Registered SeaShell in \(configPath) (port \(port))"
            )
        } catch {
            return SetupStepResult(
                id: id,
                status: .failed,
                detail: "Failed to update \(configPath): \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Step 4: Claude Code Hooks (~/.claude/settings.json)

    private func wireClaudeHooks() -> SetupStepResult {
        let ssHook = options.homeDirectory + "/.local/bin/seashell-session-start"
        let ptHook = options.homeDirectory + "/.local/bin/seashell-post-tool-use"

        let hooksAvailableNow = fm.isExecutableFile(atPath: ssHook) && fm.isExecutableFile(atPath: ptHook)
        let hooksAvailableViaRepo = options.dryRun && !options.skipCommands && options.repoDirectory.map {
            fm.fileExists(atPath: $0 + "/examples/wave-config/hooks/seashell-session-start")
                && fm.fileExists(atPath: $0 + "/examples/wave-config/hooks/seashell-post-tool-use")
        } == true

        guard hooksAvailableNow || hooksAvailableViaRepo else {
            return SetupStepResult(
                id: "claude-hooks",
                status: .skipped,
                detail: "Hook scripts not found in ~/.local/bin (pass --repo-dir or run examples/wave-config/install.sh first)"
            )
        }

        let settingsPath = options.homeDirectory + "/.claude/settings.json"
        let existed = fm.fileExists(atPath: settingsPath)
        var settings: [String: Any] = [:]

        if existed {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return SetupStepResult(
                    id: "claude-hooks",
                    status: .failed,
                    detail: "Existing ~/.claude/settings.json is not valid JSON (left untouched)"
                )
            }
            settings = parsed
        }

        let beforeJSON = try? serializePrettyJSON(settings)

        var hooks = (settings["hooks"] as? [String: Any]) ?? [:]
        hooks["SessionStart"] = normalizeHookEvent(
            existingValue: hooks["SessionStart"],
            targetCommand: ssHook,
            matchers: ["startup", "resume"]
        )
        hooks["PostToolUse"] = normalizeHookEvent(
            existingValue: hooks["PostToolUse"],
            targetCommand: ptHook,
            matchers: [".*"]
        )
        settings["hooks"] = hooks

        let afterJSON = try? serializePrettyJSON(settings)
        if existed, let beforeJSON, let afterJSON, beforeJSON == afterJSON {
            return SetupStepResult(
                id: "claude-hooks",
                status: .unchanged,
                detail: "SessionStart and PostToolUse hooks already configured in ~/.claude/settings.json"
            )
        }

        if options.dryRun {
            return SetupStepResult(
                id: "claude-hooks",
                status: .planned,
                detail: "Would wire SessionStart (startup, resume) and PostToolUse (.*) hooks in \(settingsPath)"
            )
        }

        do {
            let parentDir = (settingsPath as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: parentDir, withIntermediateDirectories: true)
            if existed {
                try backupFileIfNeeded(settingsPath)
            }
            try writePrettyJSON(settings, to: settingsPath)
            return SetupStepResult(
                id: "claude-hooks",
                status: existed ? .updated : .created,
                detail: "Wired SessionStart and PostToolUse hooks in \(settingsPath)"
            )
        } catch {
            return SetupStepResult(
                id: "claude-hooks",
                status: .failed,
                detail: "Failed to write \(settingsPath): \(error.localizedDescription)"
            )
        }
    }

    private func normalizeHookEvent(
        existingValue: Any?,
        targetCommand: String,
        matchers: [String]
    ) -> [[String: Any]] {
        var existing: [[String: Any]] = []
        if let arr = existingValue as? [[String: Any]] {
            existing = arr
        } else if let dict = existingValue as? [String: Any] {
            existing = [dict]
        }

        // Preserve all non-SeaShell hooks; replace any old or existing SeaShell entries cleanly.
        var cleaned = existing.filter { !isSeashellHookEntry($0, targetCommand: targetCommand) }

        for matcher in matchers {
            cleaned.append([
                "matcher": matcher,
                "hooks": [
                    ["type": "command", "command": targetCommand]
                ]
            ])
        }
        return cleaned
    }

    private func isSeashellHookEntry(_ entry: [String: Any], targetCommand: String) -> Bool {
        if let hooksArr = entry["hooks"] as? [[String: Any]] {
            return hooksArr.contains { ($0["command"] as? String) == targetCommand }
        }
        return (entry["command"] as? String) == targetCommand
    }

    // MARK: - Step 5: Optional Daemon (--with-daemon)

    private func installDaemon() -> SetupStepResult {
        guard let repoDir = options.repoDirectory else {
            return SetupStepResult(
                id: "daemon",
                status: .skipped,
                detail: "No SeaShell source checkout found to copy seashell-daemon"
            )
        }

        let daemonSrc = repoDir + "/examples/seashell-daemon/seashell-daemon"
        let plistTemplate = repoDir + "/examples/seashell-daemon/dev.seashell.daemon.plist.template"
        guard fm.fileExists(atPath: daemonSrc) else {
            return SetupStepResult(
                id: "daemon",
                status: .skipped,
                detail: "seashell-daemon script not found at \(daemonSrc)"
            )
        }

        let localBin = options.homeDirectory + "/.local/bin"
        let daemonDest = localBin + "/seashell-daemon"
        let plistDest = options.homeDirectory + "/Library/LaunchAgents/dev.seashell.daemon.plist"

        if options.dryRun {
            let note = options.isMacOS
                ? "Would install ~/.local/bin/seashell-daemon and LaunchAgent plist"
                : "Would install ~/.local/bin/seashell-daemon (LaunchAgent skipped on Linux)"
            return SetupStepResult(id: "daemon", status: .planned, detail: note)
        }

        do {
            try fm.createDirectory(atPath: localBin, withIntermediateDirectories: true)
            let binData = try Data(contentsOf: URL(fileURLWithPath: daemonSrc))
            let existedBin = fm.fileExists(atPath: daemonDest)
            if existedBin { try backupFileIfNeeded(daemonDest) }
            try binData.write(to: URL(fileURLWithPath: daemonDest), options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: daemonDest)

            if options.isMacOS && fm.fileExists(atPath: plistTemplate) {
                let launchAgentsDir = (plistDest as NSString).deletingLastPathComponent
                try fm.createDirectory(atPath: launchAgentsDir, withIntermediateDirectories: true)
                if fm.fileExists(atPath: plistDest) {
                    try backupFileIfNeeded(plistDest)
                }
                let template = try String(contentsOfFile: plistTemplate, encoding: .utf8)
                let rendered = template.replacingOccurrences(of: "REPLACE_HOME", with: options.homeDirectory)
                try rendered.write(toFile: plistDest, atomically: true, encoding: .utf8)
                return SetupStepResult(
                    id: "daemon",
                    status: existedBin ? .updated : .created,
                    detail: "Installed daemon and LaunchAgent plist (load with: launchctl load -w \(plistDest))"
                )
            }

            return SetupStepResult(
                id: "daemon",
                status: existedBin ? .updated : .created,
                detail: "Installed ~/.local/bin/seashell-daemon"
            )
        } catch {
            return SetupStepResult(
                id: "daemon",
                status: .failed,
                detail: "Failed to install daemon: \(error.localizedDescription)"
            )
        }
    }

    // MARK: - Backup & JSON Utilities

    private func backupFileIfNeeded(_ path: String) throws {
        guard fm.fileExists(atPath: path) else { return }

        let relative: String
        if path.hasPrefix(options.homeDirectory + "/") {
            relative = String(path.dropFirst(options.homeDirectory.count + 1))
        } else {
            relative = (path as NSString).lastPathComponent
        }

        let backupPath = backupRoot + "/" + relative
        let backupParent = (backupPath as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: backupParent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: backupPath) {
            try fm.removeItem(atPath: backupPath)
        }
        try fm.copyItem(atPath: path, toPath: backupPath)
        createdBackupDir = true
    }

    private func serializePrettyJSON(_ object: [String: Any]) throws -> Data {
        var data = try JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys]
        )
        data.append(0x0A) // trailing newline
        return data
    }

    private func writePrettyJSON(_ object: [String: Any], to path: String) throws {
        let data = try serializePrettyJSON(object)
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

// MARK: - CLI Subcommand

struct SetupCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Idempotent, backup-first setup helper for SeaShell config, MCP registrations, hooks, and shell commands"
    )

    @Flag(name: .long, help: "Preview planned changes without modifying any files")
    var dryRun: Bool = false

    @Flag(name: [.short, .long], help: "Skip interactive confirmation prompt")
    var yes: Bool = false

    @Flag(name: .long, help: "Output setup results as JSON")
    var json: Bool = false

    @Option(name: .long, help: "Port for Claude Desktop MCP registration (default: 9876)")
    var desktopPort: Int = 9876

    @Option(name: .long, help: "Port for Claude Code CLI MCP registration (default: 9879)")
    var cliPort: Int = 9879

    @Option(name: .long, help: "Path to the SeaShell repository checkout (auto-detected if omitted)")
    var repoDir: String?

    @Option(name: .long, help: "Override target home directory instead of $HOME")
    var home: String?

    @Flag(name: .long, help: "Skip creating ~/.seashell/config.json")
    var skipConfig: Bool = false

    @Flag(name: .long, help: "Skip registering MCP server entries")
    var skipMcp: Bool = false

    @Flag(name: .long, help: "Skip wiring Claude Code hooks")
    var skipHooks: Bool = false

    @Flag(name: .long, help: "Skip installing ~/.local/bin shell commands and helper")
    var skipCommands: Bool = false

    @Flag(name: .long, help: "Also install the optional autonomous inbox daemon")
    var withDaemon: Bool = false

    mutating func run() async throws {
        let resolvedHome = home.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
        let resolvedRepo = repoDir.map { ($0 as NSString).expandingTildeInPath }
            ?? SetupOptions.detectRepoDirectory()

        let baseOptions = SetupOptions(
            homeDirectory: resolvedHome,
            binaryPath: SetupOptions.defaultBinaryPath(),
            repoDirectory: resolvedRepo,
            desktopPort: desktopPort,
            cliPort: cliPort,
            dryRun: dryRun,
            skipConfig: skipConfig,
            skipMcp: skipMcp,
            skipHooks: skipHooks,
            skipCommands: skipCommands,
            withDaemon: withDaemon
        )

        // When interactive on a TTY (and neither --dry-run nor --yes/--json), preview and confirm first.
        if !dryRun && !yes && !json && isatty(STDIN_FILENO) != 0 {
            var previewOptions = baseOptions
            previewOptions.dryRun = true
            let preview = SetupEngine(options: previewOptions).run()
            print(preview.renderText())
            print("")
            print("Apply these changes? Existing files will be backed up first. [y/N] ", terminator: "")
            fflush(stdout)
            let answer = (readLine() ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard answer == "y" || answer == "yes" else {
                print("Setup cancelled — no files were modified.")
                return
            }
        }

        let report = SetupEngine(options: baseOptions).run()

        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            if let text = String(data: data, encoding: .utf8) {
                print(text)
            }
        } else {
            print(report.renderText())
        }

        if report.hasFailures {
            throw ExitCode(1)
        }
    }
}
