import XCTest
import Foundation
import ArgumentParser
@testable import Seashell

final class SetupAndDoctorTests: XCTestCase {

    private var tempHome: URL!
    private var fakeBinary: URL!

    private var repoRoot: String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
    }

    override func setUpWithError() throws {
        tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("seashell-setup-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)

        // Create a dummy executable binary so doctor binary-exists checks can validate it.
        fakeBinary = tempHome.appendingPathComponent("bin/seashell")
        try FileManager.default.createDirectory(at: fakeBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: fakeBinary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBinary.path)
    }

    override func tearDownWithError() throws {
        if let tempHome {
            try? FileManager.default.removeItem(at: tempHome)
        }
    }

    func testCLISubcommandsPreserveDefaultMCPServerInvocation() throws {
        // Default invocation with no args or MCP flags still resolves to root Seashell command.
        let rootDefault = try Seashell.parseAsRoot([])
        XCTAssertTrue(rootDefault is Seashell)

        let rootWithPort = try Seashell.parseAsRoot(["--port", "9879", "--verbose"])
        guard let serverCmd = rootWithPort as? Seashell else {
            return XCTFail("Expected Seashell root command for --port 9879")
        }
        XCTAssertEqual(serverCmd.port, 9879)
        XCTAssertTrue(serverCmd.verbose)

        let doctorCmd = try Seashell.parseAsRoot(["doctor", "--json"])
        guard let doctor = doctorCmd as? DoctorCommand else {
            return XCTFail("Expected DoctorCommand")
        }
        XCTAssertTrue(doctor.json)

        let setupCmd = try Seashell.parseAsRoot(["setup", "--dry-run", "--yes", "--cli-port", "9888"])
        guard let setup = setupCmd as? SetupCommand else {
            return XCTFail("Expected SetupCommand")
        }
        XCTAssertTrue(setup.dryRun)
        XCTAssertTrue(setup.yes)
        XCTAssertEqual(setup.cliPort, 9888)
    }

    func testDoctorIsReadOnlyOnFreshProfile() throws {
        let waveDir = tempHome.appendingPathComponent(".config/waveterm")
        try FileManager.default.createDirectory(at: waveDir, withIntermediateDirectories: true)
        try "{}".write(to: waveDir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)

        let env = DoctorEnvironment(
            homeDirectory: tempHome.path,
            pathEntries: [tempHome.path + "/.local/bin"],
            isMacOS: true,
            isPortListening: { _ in false },
            isLaunchAgentLoaded: { _ in false }
        )

        let beforeItems = try FileManager.default.contentsOfDirectory(atPath: tempHome.path).sorted()
        let report = DoctorEngine(env: env).run()
        let afterItems = try FileManager.default.contentsOfDirectory(atPath: tempHome.path).sorted()

        XCTAssertEqual(beforeItems, afterItems, "Doctor must be strictly read-only")
        XCTAssertFalse(report.hasFailures, "Fresh profile should produce warnings/info, not failures")
        XCTAssertEqual(report.checks.first(where: { $0.id == "wave-config" })?.status, .ok)
        XCTAssertEqual(report.checks.first(where: { $0.id == "seashell-config" })?.status, .warn)
        XCTAssertEqual(report.checks.first(where: { $0.id == "claude-hooks" })?.status, .warn)
    }

    func testSetupDryRunDoesNotModifyFilesystem() throws {
        let options = SetupOptions(
            homeDirectory: tempHome.path,
            binaryPath: fakeBinary.path,
            repoDirectory: repoRoot,
            dryRun: true,
            isMacOS: true
        )

        let report = SetupEngine(options: options).run()
        XCTAssertTrue(report.dryRun)
        XCTAssertNil(report.backupDirectory)
        XCTAssertFalse(report.hasFailures)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempHome.path + "/.seashell/config.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempHome.path + "/.claude.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempHome.path + "/.claude/settings.json"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempHome.path + "/.local/bin/hey"))
    }

    func testCleanInstallOnFreshWaveProfileIsIdempotentAndPassesDoctor() throws {
        // Simulate a fresh Wave + Claude Desktop profile
        let waveDir = tempHome.appendingPathComponent(".config/waveterm")
        let claudeDesktopDir = tempHome.appendingPathComponent("Library/Application Support/Claude")
        let fishDir = tempHome.appendingPathComponent(".config/fish")
        try FileManager.default.createDirectory(at: waveDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: claudeDesktopDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fishDir, withIntermediateDirectories: true)

        let originalWaveSettings = "{\"term:theme\":\"nord\"}\n"
        let originalFishConfig = "# user custom fish config\n"
        try originalWaveSettings.write(to: waveDir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
        try originalFishConfig.write(to: fishDir.appendingPathComponent("config.fish"), atomically: true, encoding: .utf8)

        let options = SetupOptions(
            homeDirectory: tempHome.path,
            binaryPath: fakeBinary.path,
            repoDirectory: repoRoot,
            desktopPort: 9876,
            cliPort: 9879,
            dryRun: false,
            isMacOS: true
        )

        // First setup run
        let firstReport = SetupEngine(options: options).run()
        XCTAssertFalse(firstReport.hasFailures, firstReport.renderText())
        XCTAssertEqual(firstReport.steps.first(where: { $0.id == "seashell-config" })?.status, .created)
        XCTAssertEqual(firstReport.steps.first(where: { $0.id == "shell-commands" })?.status, .created)
        XCTAssertEqual(firstReport.steps.first(where: { $0.id == "mcp-claude-desktop" })?.status, .created)
        XCTAssertEqual(firstReport.steps.first(where: { $0.id == "mcp-claude-code" })?.status, .created)
        XCTAssertEqual(firstReport.steps.first(where: { $0.id == "claude-hooks" })?.status, .created)

        // User dotfiles must be completely untouched
        XCTAssertEqual(try String(contentsOf: waveDir.appendingPathComponent("settings.json"), encoding: .utf8), originalWaveSettings)
        XCTAssertEqual(try String(contentsOf: fishDir.appendingPathComponent("config.fish"), encoding: .utf8), originalFishConfig)

        // Second setup run must be completely idempotent
        let secondReport = SetupEngine(options: options).run()
        XCTAssertFalse(secondReport.hasFailures)
        XCTAssertNil(secondReport.backupDirectory, "No backups needed when nothing changed")
        for step in secondReport.steps {
            XCTAssertEqual(step.status, .unchanged, "Step \(step.id) should be unchanged on re-run: \(step.detail)")
        }

        // Doctor should now pass cleanly across all configured components
        let doctorEnv = DoctorEnvironment(
            homeDirectory: tempHome.path,
            pathEntries: [tempHome.path + "/.local/bin"],
            isMacOS: true,
            isPortListening: { $0 == 9877 },
            isLaunchAgentLoaded: { _ in false }
        )
        let doctorReport = DoctorEngine(env: doctorEnv).run()
        XCTAssertFalse(doctorReport.hasFailures, doctorReport.renderText())
        XCTAssertEqual(doctorReport.checks.first(where: { $0.id == "seashell-config" })?.status, .ok)
        XCTAssertEqual(doctorReport.checks.first(where: { $0.id == "wave-config" })?.status, .ok)
        XCTAssertEqual(doctorReport.checks.first(where: { $0.id == "wave-helper" })?.status, .ok)
        XCTAssertEqual(doctorReport.checks.first(where: { $0.id == "mcp-claude-desktop" })?.status, .ok)
        XCTAssertEqual(doctorReport.checks.first(where: { $0.id == "mcp-claude-code" })?.status, .ok)
        XCTAssertEqual(doctorReport.checks.first(where: { $0.id == "claude-hooks" })?.status, .ok)
        XCTAssertEqual(doctorReport.checks.first(where: { $0.id == "shell-commands" })?.status, .ok)
    }

    func testSetupBacksUpAndPreservesExistingUserConfigKeysAndHooks() throws {
        let claudeDesktopDir = tempHome.appendingPathComponent("Library/Application Support/Claude")
        let claudeDir = tempHome.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: claudeDesktopDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)

        let existingDesktop = """
        {
          "theme": "dark",
          "mcpServers": {
            "other-tool": {
              "command": "/usr/local/bin/other",
              "args": ["--flag"]
            }
          }
        }
        """
        let desktopPath = claudeDesktopDir.appendingPathComponent("claude_desktop_config.json")
        try existingDesktop.write(to: desktopPath, atomically: true, encoding: .utf8)

        let existingSettings = """
        {
          "model": "claude-sonnet-4",
          "hooks": {
            "SessionStart": [
              {
                "matcher": "startup",
                "hooks": [{"type": "command", "command": "/usr/local/bin/my-custom-hook"}]
              }
            ]
          }
        }
        """
        let settingsPath = claudeDir.appendingPathComponent("settings.json")
        try existingSettings.write(to: settingsPath, atomically: true, encoding: .utf8)

        let options = SetupOptions(
            homeDirectory: tempHome.path,
            binaryPath: fakeBinary.path,
            repoDirectory: repoRoot,
            isMacOS: true
        )

        let report = SetupEngine(options: options).run()
        XCTAssertFalse(report.hasFailures, report.renderText())
        guard let backupDir = report.backupDirectory else {
            return XCTFail("Expected backup directory to be created when modifying existing files")
        }

        // Verify backups exist and match originals verbatim
        let desktopBackup = backupDir + "/Library/Application Support/Claude/claude_desktop_config.json"
        let settingsBackup = backupDir + "/.claude/settings.json"
        XCTAssertEqual(try String(contentsOfFile: desktopBackup, encoding: .utf8), existingDesktop)
        XCTAssertEqual(try String(contentsOfFile: settingsBackup, encoding: .utf8), existingSettings)

        // Verify unrelated keys and hooks were preserved alongside SeaShell entries
        let updatedDesktopData = try Data(contentsOf: desktopPath)
        let updatedDesktop = try JSONSerialization.jsonObject(with: updatedDesktopData) as? [String: Any]
        XCTAssertEqual(updatedDesktop?["theme"] as? String, "dark")
        let servers = updatedDesktop?["mcpServers"] as? [String: Any]
        XCTAssertNotNil(servers?["other-tool"])
        XCTAssertNotNil(servers?["seashell"])

        let updatedSettingsData = try Data(contentsOf: settingsPath)
        let updatedSettings = try JSONSerialization.jsonObject(with: updatedSettingsData) as? [String: Any]
        XCTAssertEqual(updatedSettings?["model"] as? String, "claude-sonnet-4")
        let hooks = updatedSettings?["hooks"] as? [String: Any]
        let sessionStart = hooks?["SessionStart"] as? [[String: Any]] ?? []
        XCTAssertEqual(sessionStart.count, 3, "Should preserve 1 custom hook + add 2 SeaShell matchers (startup, resume)")
        let allCommands = sessionStart.flatMap { entry -> [String] in
            (entry["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
        }
        XCTAssertTrue(allCommands.contains("/usr/local/bin/my-custom-hook"))
        XCTAssertTrue(allCommands.contains(tempHome.path + "/.local/bin/seashell-session-start"))
    }

    func testSetupRefusesToOverwriteCorruptJSON() throws {
        let claudeJson = tempHome.appendingPathComponent(".claude.json")
        let corrupt = "{ not valid json"
        try corrupt.write(to: claudeJson, atomically: true, encoding: .utf8)

        let options = SetupOptions(
            homeDirectory: tempHome.path,
            binaryPath: fakeBinary.path,
            repoDirectory: repoRoot,
            isMacOS: false
        )

        let report = SetupEngine(options: options).run()
        XCTAssertTrue(report.hasFailures)
        XCTAssertEqual(report.steps.first(where: { $0.id == "mcp-claude-code" })?.status, .failed)
        XCTAssertEqual(try String(contentsOf: claudeJson, encoding: .utf8), corrupt)
    }
}
