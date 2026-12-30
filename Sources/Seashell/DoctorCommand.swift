import Foundation
import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Doctor Models

public enum DoctorStatus: String, Codable, Sendable {
    case ok
    case warn
    case fail
    case info
}

public struct DoctorCheck: Codable, Equatable, Sendable {
    public let id: String
    public let category: String
    public let status: DoctorStatus
    public let summary: String
    public let remediation: String?

    public init(
        id: String,
        category: String,
        status: DoctorStatus,
        summary: String,
        remediation: String? = nil
    ) {
        self.id = id
        self.category = category
        self.status = status
        self.summary = summary
        self.remediation = remediation
    }
}

public struct DoctorReport: Codable, Equatable, Sendable {
    public let homeDirectory: String
    public let platform: String
    public let checks: [DoctorCheck]

    public var failureCount: Int { checks.filter { $0.status == .fail }.count }
    public var warningCount: Int { checks.filter { $0.status == .warn }.count }
    public var okCount: Int { checks.filter { $0.status == .ok }.count }
    public var hasFailures: Bool { failureCount > 0 }

    public func renderText() -> String {
        var lines: [String] = []
        lines.append("SeaShell Doctor (read-only diagnostics)")
        lines.append("Home: \(homeDirectory)  Platform: \(platform)")
        lines.append(String(repeating: "─", count: 60))

        for check in checks {
            let icon: String
            switch check.status {
            case .ok:   icon = "✓"
            case .warn: icon = "⚠"
            case .fail: icon = "✗"
            case .info: icon = "ℹ"
            }
            lines.append("[\(icon)] \(check.category) / \(check.id): \(check.summary)")
            if let remediation = check.remediation, !remediation.isEmpty {
                lines.append("      Fix: \(remediation)")
            }
        }

        lines.append(String(repeating: "─", count: 60))
        lines.append("Summary: \(okCount) ok, \(warningCount) warning(s), \(failureCount) failure(s)")
        return lines.joined(separator: "\n")
    }
}

// MARK: - Environment Injection

public struct DoctorEnvironment: Sendable {
    public let homeDirectory: String
    public let pathEntries: [String]
    public let isMacOS: Bool
    public let isPortListening: @Sendable (Int) -> Bool
    public let isLaunchAgentLoaded: @Sendable (String) -> Bool

    public init(
        homeDirectory: String = NSHomeDirectory(),
        pathEntries: [String] = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init),
        isMacOS: Bool = {
            #if os(macOS)
            return true
            #else
            return false
            #endif
        }(),
        isPortListening: @escaping @Sendable (Int) -> Bool = DoctorEnvironment.defaultPortProbe,
        isLaunchAgentLoaded: @escaping @Sendable (String) -> Bool = DoctorEnvironment.defaultLaunchAgentProbe
    ) {
        self.homeDirectory = homeDirectory
        self.pathEntries = pathEntries
        self.isMacOS = isMacOS
        self.isPortListening = isPortListening
        self.isLaunchAgentLoaded = isLaunchAgentLoaded
    }

    public static func defaultPortProbe(_ port: Int) -> Bool {
        guard (1...65535).contains(port) else { return false }
        #if canImport(Darwin)
        let sockType = SOCK_STREAM
        #elseif canImport(Glibc)
        let sockType = Int32(SOCK_STREAM.rawValue)
        #else
        return false
        #endif

        let fd = socket(AF_INET, sockType, 0)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if result == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, 150)
        guard ready > 0 else { return false }

        var soError: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 {
            return soError == 0
        }
        return false
    }

    public static func defaultLaunchAgentProbe(_ label: String) -> Bool {
        #if os(macOS)
        guard let result = try? ProcessRunner.runSync(
            executablePath: "/bin/launchctl",
            arguments: ["list"],
            timeout: 5
        ) else {
            return false
        }
        return !result.timedOut && result.exitCode == 0 && result.stdout.contains(label)
        #else
        return false
        #endif
    }
}

// MARK: - Doctor Engine (Read-Only)

public struct DoctorEngine: Sendable {
    public let env: DoctorEnvironment

    public init(env: DoctorEnvironment = DoctorEnvironment()) {
        self.env = env
    }

    public func run() -> DoctorReport {
        var checks: [DoctorCheck] = []

        let (configCheck, loadedConfig) = checkSeashellConfig()
        checks.append(configCheck)
        checks.append(checkWaveConfig(config: loadedConfig))
        checks.append(checkWaveCLI())
        checks.append(checkWaveHelper(port: loadedConfig?.wave.helperPort ?? 9877))
        checks.append(checkClaudeDesktopMCP())
        checks.append(checkClaudeCodeMCP())
        checks.append(checkClaudeHooks())
        checks.append(checkShellCommands())
        checks.append(checkDaemon())
        checks.append(checkSessionProviders())

        return DoctorReport(
            homeDirectory: env.homeDirectory,
            platform: env.isMacOS ? "macOS" : "Linux",
            checks: checks
        )
    }

    // MARK: - Individual Checks

    private func checkSeashellConfig() -> (DoctorCheck, Configuration?) {
        let configPath = env.homeDirectory + "/.seashell/config.json"
        let fm = FileManager.default
        guard fm.fileExists(atPath: configPath) else {
            return (
                DoctorCheck(
                    id: "seashell-config",
                    category: "Config",
                    status: .warn,
                    summary: "No config file at ~/.seashell/config.json (defaults will be used)",
                    remediation: "Run `seashell setup` to initialize ~/.seashell/config.json"
                ),
                nil
            )
        }

        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: configPath))
            let config = try JSONDecoder().decode(Configuration.self, from: data)
            var errors: [String] = []
            if config.port < 1024 || config.port > 65535 {
                errors.append("port \(config.port) out of range 1024-65535")
            }
            if config.output.captureTimeout < 1 {
                errors.append("captureTimeout must be >= 1")
            }
            if !errors.isEmpty {
                return (
                    DoctorCheck(
                        id: "seashell-config",
                        category: "Config",
                        status: .fail,
                        summary: "Invalid ~/.seashell/config.json: \(errors.joined(separator: "; "))",
                        remediation: "Fix ~/.seashell/config.json or run `seashell --validate-config`"
                    ),
                    config
                )
            }
            return (
                DoctorCheck(
                    id: "seashell-config",
                    category: "Config",
                    status: .ok,
                    summary: "Valid config at ~/.seashell/config.json (port \(config.port), helper port \(config.wave.helperPort))"
                ),
                config
            )
        } catch {
            return (
                DoctorCheck(
                    id: "seashell-config",
                    category: "Config",
                    status: .fail,
                    summary: "Could not parse ~/.seashell/config.json: \(error.localizedDescription)",
                    remediation: "Repair invalid JSON in ~/.seashell/config.json"
                ),
                nil
            )
        }
    }

    private func checkWaveConfig(config: Configuration?) -> DoctorCheck {
        let fm = FileManager.default
        let configuredDir = config?.wave.configDir ?? ""
        let xdgPath = env.homeDirectory + "/.config/waveterm"
        let legacyPath = env.homeDirectory + "/.waveterm"

        let waveDir: String?
        if !configuredDir.isEmpty {
            let expanded = (configuredDir as NSString).expandingTildeInPath
            waveDir = fm.fileExists(atPath: expanded) ? expanded : nil
        } else if fm.fileExists(atPath: xdgPath) {
            waveDir = xdgPath
        } else if fm.fileExists(atPath: legacyPath) {
            waveDir = legacyPath
        } else {
            waveDir = nil
        }

        guard let dir = waveDir else {
            return DoctorCheck(
                id: "wave-config",
                category: "Wave",
                status: env.isMacOS ? .warn : .info,
                summary: "Wave Terminal config directory not found (~/.config/waveterm or ~/.waveterm)",
                remediation: env.isMacOS ? "Install and launch Wave Terminal once (https://www.waveterm.dev/)" : nil
            )
        }

        var invalidFiles: [String] = []
        var presentFiles: [String] = []
        for file in ["settings.json", "widgets.json"] {
            let path = dir + "/" + file
            if fm.fileExists(atPath: path) {
                presentFiles.append(file)
                if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                   (try? JSONSerialization.jsonObject(with: data)) == nil {
                    invalidFiles.append(file)
                }
            }
        }

        if !invalidFiles.isEmpty {
            return DoctorCheck(
                id: "wave-config",
                category: "Wave",
                status: .fail,
                summary: "Invalid JSON in Wave config (\(invalidFiles.joined(separator: ", "))) at \(dir)",
                remediation: "Fix JSON syntax in \(dir)/\(invalidFiles[0])"
            )
        }

        let filesDesc = presentFiles.isEmpty ? "no settings/widgets yet" : presentFiles.joined(separator: ", ")
        return DoctorCheck(
            id: "wave-config",
            category: "Wave",
            status: .ok,
            summary: "Wave config directory found at \(dir) (\(filesDesc))"
        )
    }

    private func checkWaveCLI() -> DoctorCheck {
        let fm = FileManager.default
        let macWshPath = env.homeDirectory + "/Library/Application Support/waveterm/bin/wsh"
        if fm.isExecutableFile(atPath: macWshPath) {
            return DoctorCheck(
                id: "wave-cli",
                category: "Wave",
                status: .ok,
                summary: "Wave CLI (wsh) found at \(macWshPath)"
            )
        }
        if let onPath = findExecutable("wsh") {
            return DoctorCheck(
                id: "wave-cli",
                category: "Wave",
                status: .ok,
                summary: "Wave CLI (wsh) found on PATH at \(onPath)"
            )
        }
        return DoctorCheck(
            id: "wave-cli",
            category: "Wave",
            status: env.isMacOS ? .warn : .info,
            summary: "Wave CLI (wsh) not found",
            remediation: env.isMacOS ? "Launch Wave Terminal so it installs wsh into ~/Library/Application Support/waveterm/bin/wsh" : nil
        )
    }

    private func checkWaveHelper(port: Int) -> DoctorCheck {
        let helperBin = env.homeDirectory + "/.local/bin/seashell-helper"
        let helperInstalled = FileManager.default.isExecutableFile(atPath: helperBin)
        let listening = env.isPortListening(port)

        if helperInstalled && listening {
            return DoctorCheck(
                id: "wave-helper",
                category: "Wave",
                status: .ok,
                summary: "seashell-helper installed and listening on 127.0.0.1:\(port)"
            )
        }
        if helperInstalled && !listening {
            return DoctorCheck(
                id: "wave-helper",
                category: "Wave",
                status: .info,
                summary: "seashell-helper installed at ~/.local/bin/seashell-helper (not listening on port \(port) right now — starts inside Wave)",
                remediation: nil
            )
        }
        return DoctorCheck(
            id: "wave-helper",
            category: "Wave",
            status: .warn,
            summary: "seashell-helper not installed at ~/.local/bin/seashell-helper",
            remediation: "Run `seashell setup` from the SeaShell checkout to install helper and shell commands"
        )
    }

    private func checkClaudeDesktopMCP() -> DoctorCheck {
        let path = env.homeDirectory + "/Library/Application Support/Claude/claude_desktop_config.json"
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            return DoctorCheck(
                id: "mcp-claude-desktop",
                category: "MCP",
                status: env.isMacOS ? .warn : .info,
                summary: "Claude Desktop config not found at ~/Library/Application Support/Claude/claude_desktop_config.json",
                remediation: env.isMacOS ? "Run `seashell setup` to register SeaShell in Claude Desktop" : nil
            )
        }
        return inspectMCPConfigFile(path: path, id: "mcp-claude-desktop", clientName: "Claude Desktop")
    }

    private func checkClaudeCodeMCP() -> DoctorCheck {
        let path = env.homeDirectory + "/.claude.json"
        let fm = FileManager.default
        let claudeBin = findExecutable("claude")

        if !fm.fileExists(atPath: path) {
            let cliNote = claudeBin.map { "claude CLI at \($0), but " } ?? ""
            return DoctorCheck(
                id: "mcp-claude-code",
                category: "MCP",
                status: .warn,
                summary: "\(cliNote)~/.claude.json not found (SeaShell MCP not registered for Claude Code CLI)",
                remediation: "Run `seashell setup` or `claude mcp add --scope user seashell /path/to/seashell -- --port 9879`"
            )
        }
        return inspectMCPConfigFile(path: path, id: "mcp-claude-code", clientName: "Claude Code CLI")
    }

    private func inspectMCPConfigFile(path: String, id: String, clientName: String) -> DoctorCheck {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return DoctorCheck(
                id: id,
                category: "MCP",
                status: .fail,
                summary: "\(clientName) config at \(path) contains invalid JSON",
                remediation: "Repair JSON syntax in \(path)"
            )
        }

        guard let servers = root["mcpServers"] as? [String: Any],
              let entry = servers["seashell"] as? [String: Any],
              let command = entry["command"] as? String, !command.isEmpty else {
            return DoctorCheck(
                id: id,
                category: "MCP",
                status: .warn,
                summary: "SeaShell is not registered in \(clientName) (\(path))",
                remediation: "Run `seashell setup` to register SeaShell safely"
            )
        }

        let expandedCommand = (command as NSString).expandingTildeInPath
        let binaryExists = FileManager.default.isExecutableFile(atPath: expandedCommand)
            || (!command.contains("/") && findExecutable(command) != nil)
        if !binaryExists {
            return DoctorCheck(
                id: id,
                category: "MCP",
                status: .fail,
                summary: "\(clientName) registers SeaShell at '\(command)', but that executable does not exist",
                remediation: "Run `seashell setup` to update the registered binary path"
            )
        }

        let args = (entry["args"] as? [String])?.joined(separator: " ") ?? ""
        let suffix = args.isEmpty ? "" : " (\(args))"
        return DoctorCheck(
            id: id,
            category: "MCP",
            status: .ok,
            summary: "\(clientName) MCP registered -> \(command)\(suffix)"
        )
    }

    private func checkClaudeHooks() -> DoctorCheck {
        let fm = FileManager.default
        let ssHook = env.homeDirectory + "/.local/bin/seashell-session-start"
        let ptHook = env.homeDirectory + "/.local/bin/seashell-post-tool-use"
        let settingsPath = env.homeDirectory + "/.claude/settings.json"

        var missingScripts: [String] = []
        if !fm.isExecutableFile(atPath: ssHook) { missingScripts.append("seashell-session-start") }
        if !fm.isExecutableFile(atPath: ptHook) { missingScripts.append("seashell-post-tool-use") }

        if !fm.fileExists(atPath: settingsPath) {
            return DoctorCheck(
                id: "claude-hooks",
                category: "Hooks",
                status: .warn,
                summary: "~/.claude/settings.json not found (Claude Code hooks not wired)",
                remediation: "Run `seashell setup` (or `seashell-setup-hooks`) to wire SessionStart and PostToolUse hooks"
            )
        }

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: settingsPath)),
              let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return DoctorCheck(
                id: "claude-hooks",
                category: "Hooks",
                status: .fail,
                summary: "~/.claude/settings.json contains invalid JSON",
                remediation: "Fix JSON syntax in ~/.claude/settings.json"
            )
        }

        let hooks = settings["hooks"] as? [String: Any] ?? [:]
        let ssWired = hasValidHookEntry(in: hooks["SessionStart"], command: ssHook)
        let ptWired = hasValidHookEntry(in: hooks["PostToolUse"], command: ptHook)

        if ssWired && ptWired && missingScripts.isEmpty {
            return DoctorCheck(
                id: "claude-hooks",
                category: "Hooks",
                status: .ok,
                summary: "SessionStart and PostToolUse hooks wired in ~/.claude/settings.json and scripts executable"
            )
        }

        var issues: [String] = []
        if !missingScripts.isEmpty {
            issues.append("missing executable(s) in ~/.local/bin: \(missingScripts.joined(separator: ", "))")
        }
        if !ssWired { issues.append("SessionStart not wired") }
        if !ptWired { issues.append("PostToolUse not wired") }

        return DoctorCheck(
            id: "claude-hooks",
            category: "Hooks",
            status: .warn,
            summary: "Claude hooks incomplete: \(issues.joined(separator: "; "))",
            remediation: "Run `seashell setup` to install and wire Claude Code hooks"
        )
    }

    private func hasValidHookEntry(in eventValue: Any?, command: String) -> Bool {
        guard let entries = eventValue as? [[String: Any]] else { return false }
        for entry in entries {
            guard let hooksArr = entry["hooks"] as? [[String: Any]] else { continue }
            if hooksArr.contains(where: { ($0["command"] as? String) == command }) {
                return true
            }
        }
        return false
    }

    private func checkShellCommands() -> DoctorCheck {
        let localBin = env.homeDirectory + "/.local/bin"
        let expected = [
            "hey", "seashell-msg", "seashell-ask", "seashell-init",
            "seashell-sessions", "seashell-setup-hooks", "seashell-mirror-mcp"
        ]
        let fm = FileManager.default
        let missing = expected.filter { !fm.isExecutableFile(atPath: localBin + "/" + $0) }
        let onPath = env.pathEntries.contains { ($0 as NSString).expandingTildeInPath == localBin }

        if missing.isEmpty && onPath {
            return DoctorCheck(
                id: "shell-commands",
                category: "Shell",
                status: .ok,
                summary: "All \(expected.count) shell commands installed in ~/.local/bin and on PATH"
            )
        }

        var notes: [String] = []
        if !missing.isEmpty {
            notes.append("missing \(missing.count)/\(expected.count) (\(missing.joined(separator: ", ")))")
        }
        if !onPath {
            notes.append("~/.local/bin is not in PATH")
        }

        return DoctorCheck(
            id: "shell-commands",
            category: "Shell",
            status: .warn,
            summary: "Shell toolkit incomplete: \(notes.joined(separator: "; "))",
            remediation: "Run `seashell setup` from the SeaShell repo and ensure ~/.local/bin is on PATH"
        )
    }

    private func checkDaemon() -> DoctorCheck {
        let fm = FileManager.default
        let daemonBin = env.homeDirectory + "/.local/bin/seashell-daemon"
        let plistPath = env.homeDirectory + "/Library/LaunchAgents/dev.seashell.daemon.plist"
        let hasBin = fm.isExecutableFile(atPath: daemonBin)
        let hasPlist = fm.fileExists(atPath: plistPath)

        if !env.isMacOS {
            return DoctorCheck(
                id: "daemon",
                category: "Daemon",
                status: .info,
                summary: hasBin
                    ? "seashell-daemon binary present (LaunchAgent auto-start is macOS-only)"
                    : "Optional autonomous daemon not installed (LaunchAgent is macOS-only)"
            )
        }

        if !hasBin && !hasPlist {
            return DoctorCheck(
                id: "daemon",
                category: "Daemon",
                status: .info,
                summary: "Optional autonomous daemon not installed",
                remediation: "Install with `seashell setup --with-daemon` or `examples/seashell-daemon/install.sh`"
            )
        }

        if hasPlist && !hasBin {
            return DoctorCheck(
                id: "daemon",
                category: "Daemon",
                status: .warn,
                summary: "Daemon LaunchAgent plist exists, but ~/.local/bin/seashell-daemon is missing",
                remediation: "Re-run `examples/seashell-daemon/install.sh` or `seashell setup --with-daemon`"
            )
        }

        let loaded = env.isLaunchAgentLoaded("dev.seashell.daemon")
        if loaded {
            return DoctorCheck(
                id: "daemon",
                category: "Daemon",
                status: .ok,
                summary: "Autonomous daemon installed and loaded (dev.seashell.daemon)"
            )
        } else {
            return DoctorCheck(
                id: "daemon",
                category: "Daemon",
                status: .warn,
                summary: "Daemon files installed, but dev.seashell.daemon LaunchAgent is not loaded",
                remediation: "Load with `launchctl load -w ~/Library/LaunchAgents/dev.seashell.daemon.plist`"
            )
        }
    }

    private func checkSessionProviders() -> DoctorCheck {
        let registry = SessionDiscoveryRegistry.default(homeDirectory: env.homeDirectory)
        let summaries = registry.providerSummaries()
        let total = summaries.reduce(0) { $0 + $1.sessionCount }
        let breakdown = summaries.map { "\($0.displayName): \($0.sessionCount)" }.joined(separator: ", ")

        return DoctorCheck(
            id: "session-providers",
            category: "Sessions",
            status: total > 0 ? .ok : .info,
            summary: "\(total) session(s) discovered (\(breakdown))"
        )
    }

    private func findExecutable(_ name: String) -> String? {
        let fm = FileManager.default
        for dir in env.pathEntries where !dir.isEmpty {
            let expanded = (dir as NSString).expandingTildeInPath
            let candidate = expanded + "/" + name
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

// MARK: - CLI Subcommand

struct DoctorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Read-only health check of Wave config, CLI/helper, hooks, MCP registrations, daemon, and session providers"
    )

    @Flag(name: .long, help: "Output diagnostic report as JSON")
    var json: Bool = false

    @Option(name: .long, help: "Inspect a custom home directory instead of $HOME")
    var home: String?

    mutating func run() async throws {
        let resolvedHome = home.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
        let engine = DoctorEngine(env: DoctorEnvironment(homeDirectory: resolvedHome))
        let report = engine.run()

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
