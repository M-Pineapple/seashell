import XCTest
import Foundation
import Logging
import MCP
@testable import Seashell

final class ParameterHelpersTests: XCTestCase {

    func testIntArgumentAcceptsIntDoubleAndString() {
        XCTAssertEqual(intArgument(["port": .int(2222)], "port"), 2222)
        XCTAssertEqual(intArgument(["port": .double(2222.0)], "port"), 2222)
        XCTAssertEqual(intArgument(["port": .string("2222")], "port"), 2222)
        XCTAssertEqual(intArgument(["port": .string(" 45 ")], "port"), 45)
        XCTAssertNil(intArgument(["port": .string("abc")], "port"))
        XCTAssertNil(intArgument(["port": .double(.nan)], "port"))
        XCTAssertNil(intArgument(["port": .double(.infinity)], "port"))
        XCTAssertNil(intArgument(["port": .bool(true)], "port"))
        XCTAssertNil(intArgument(nil, "port"))
    }

    func testDoubleArgumentAcceptsDoubleIntAndString() {
        XCTAssertEqual(doubleArgument(["debounce_seconds": .double(0.75)], "debounce_seconds"), 0.75)
        XCTAssertEqual(doubleArgument(["debounce_seconds": .int(5)], "debounce_seconds"), 5.0)
        XCTAssertEqual(doubleArgument(["debounce_seconds": .string("3.5")], "debounce_seconds"), 3.5)
        XCTAssertNil(doubleArgument(["debounce_seconds": .string("not-a-number")], "debounce_seconds"))
        XCTAssertNil(doubleArgument(["debounce_seconds": .double(.nan)], "debounce_seconds"))
        XCTAssertNil(doubleArgument(["debounce_seconds": .double(.infinity)], "debounce_seconds"))
        XCTAssertNil(doubleArgument(["debounce_seconds": .bool(false)], "debounce_seconds"))
        XCTAssertNil(doubleArgument(nil, "debounce_seconds"))
    }

    func testSSHExecuteNumericArgumentsAcceptJSONNumbers() {
        let intArgs: [String: MCP.Value] = [
            "port": .int(2222),
            "timeout": .int(45)
        ]
        let parsedInt = parseSSHExecuteNumericArguments(intArgs)
        XCTAssertEqual(parsedInt.port, 2222)
        XCTAssertEqual(parsedInt.timeout, 45)

        let doubleArgs: [String: MCP.Value] = [
            "port": .double(2200.0),
            "timeout": .double(15.0)
        ]
        let parsedDouble = parseSSHExecuteNumericArguments(doubleArgs)
        XCTAssertEqual(parsedDouble.port, 2200)
        XCTAssertEqual(parsedDouble.timeout, 15)

        let stringArgs: [String: MCP.Value] = [
            "port": .string("2201"),
            "timeout": .string("60")
        ]
        let parsedString = parseSSHExecuteNumericArguments(stringArgs)
        XCTAssertEqual(parsedString.port, 2201)
        XCTAssertEqual(parsedString.timeout, 60)
    }

    func testSaveSSHProfileAcceptsJSONNumberPort() async {
        var logger = Logger(label: "seashell.tests.params")
        logger.logLevel = .critical

        let profileName = "test-numeric-port-\(UUID().uuidString.prefix(8))"
        defer {
            Task {
                if let saved = await SSHProfileStore.shared.getByName(profileName) {
                    _ = await SSHProfileStore.shared.delete(id: saved.id)
                }
            }
        }

        let params = CallTool.Parameters(
            name: "save_ssh_profile",
            arguments: [
                "name": .string(profileName),
                "host": .string("example.internal"),
                "username": .string("deploy"),
                "port": .int(2222)
            ]
        )

        let result = await handleSaveSSHProfile(params: params, logger: logger)
        XCTAssertEqual(result.isError, false)
        let saved = await SSHProfileStore.shared.getByName(profileName)
        XCTAssertEqual(saved?.port, 2222)

        if let saved {
            _ = await SSHProfileStore.shared.delete(id: saved.id)
        }
    }

    func testAddFileWatchDebounceAcceptsJSONNumber() {
        let parsedDouble = parseAddFileWatchArguments([
            "path": .string("/tmp"),
            "command": .string("echo changed"),
            "debounce_seconds": .double(0.5)
        ])
        XCTAssertEqual(parsedDouble?.debounceSeconds, 0.5)

        let parsedInt = parseAddFileWatchArguments([
            "path": .string("/tmp"),
            "command": .string("echo changed"),
            "debounce_seconds": .int(7)
        ])
        XCTAssertEqual(parsedInt?.debounceSeconds, 7.0)

        let parsedString = parseAddFileWatchArguments([
            "path": .string("/tmp"),
            "command": .string("echo changed"),
            "debounce_seconds": .string("4.25")
        ])
        XCTAssertEqual(parsedString?.debounceSeconds, 4.25)
    }

    func testExecuteWithStreamingTimingAcceptsJSONNumbers() {
        let parsedInt = parseStreamingTimingArguments([
            "update_interval": .int(5),
            "max_duration": .int(300)
        ])
        XCTAssertEqual(parsedInt.updateInterval, 5)
        XCTAssertEqual(parsedInt.maxDuration, 300)

        let parsedDouble = parseStreamingTimingArguments([
            "update_interval": .double(4.0),
            "max_duration": .double(90.0)
        ])
        XCTAssertEqual(parsedDouble.updateInterval, 4)
        XCTAssertEqual(parsedDouble.maxDuration, 90)

        let parsedString = parseStreamingTimingArguments([
            "update_interval": .string("3"),
            "max_duration": .string("45")
        ])
        XCTAssertEqual(parsedString.updateInterval, 3)
        XCTAssertEqual(parsedString.maxDuration, 45)
    }

    func testCleanupSessionsAcceptsJSONNumberInactiveMinutes() async {
        var logger = Logger(label: "seashell.tests.params")
        logger.logLevel = .critical

        let params = CallTool.Parameters(
            name: "cleanup_sessions",
            arguments: [
                "inactive_minutes": .double(12.0),
                "close_tabs": .bool(false)
            ]
        )

        let result = await handleCleanupSessions(params: params, logger: logger)
        XCTAssertEqual(result.isError, false)
        if case .text(let text, _, _)? = result.content.first {
            XCTAssertTrue(text.contains("12"), "Expected parsed inactive_minutes (12) in output, got: \(text)")
        } else {
            XCTFail("Expected text content")
        }
    }

    func testPortConflictDoesNotPrintToStdout() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Seashell/Seashell.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        guard let range = source.range(of: "EADDRINUSE") else {
            XCTFail("Expected EADDRINUSE handler in Seashell.swift")
            return
        }
        let endIdx = source.index(range.upperBound, offsetBy: 400, limitedBy: source.endIndex) ?? source.endIndex
        let snippet = String(source[range.lowerBound..<endIdx])
        XCTAssertFalse(snippet.contains("print("), "EADDRINUSE handler must not call stdout print():\n\(snippet)")
        XCTAssertTrue(snippet.contains("writeToStandardError("), "EADDRINUSE handler should write diagnostics to stderr")
    }
}
