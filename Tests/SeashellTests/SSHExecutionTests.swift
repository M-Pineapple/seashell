import XCTest
import Foundation
import Logging
import MCP
@testable import Seashell

final class SSHExecutionTests: XCTestCase {

    func testLeadingHyphenUsernameIsRejected() {
        XCTAssertThrowsError(
            try buildSSHArguments(
                host: "example.com",
                username: "-oProxyCommand=id",
                command: "uptime"
            )
        ) { error in
            guard case SSHError.invalidTarget(let reason) = error else {
                return XCTFail("Expected SSHError.invalidTarget, got \(error)")
            }
            XCTAssertTrue(reason.contains("username"))
        }
    }

    func testLeadingHyphenHostIsRejected() {
        XCTAssertThrowsError(
            try buildSSHArguments(
                host: "-oProxyCommand=id",
                username: "alice",
                command: "uptime"
            )
        ) { error in
            guard case SSHError.invalidTarget(let reason) = error else {
                return XCTFail("Expected SSHError.invalidTarget, got \(error)")
            }
            XCTAssertTrue(reason.contains("host"))
        }
    }

    func testWhitespaceAndControlCharsInTargetAreRejected() {
        let invalidInputs: [(host: String, username: String)] = [
            ("example.com", "alice bob"),
            ("example.com", "alice\nbob"),
            ("example.com", "alice\tbob"),
            ("example.com", "alice\u{0000}bob"),
            ("example.com ", "alice"),
            ("bad\nhost", "alice"),
            ("bad\rhost", "alice"),
            ("user@host", "alice"),
            ("", "alice"),
            ("example.com", ""),
        ]

        for input in invalidInputs {
            XCTAssertThrowsError(
                try buildSSHArguments(host: input.host, username: input.username, command: "ls"),
                "Expected rejection for host=\(input.host.debugDescription) username=\(input.username.debugDescription)"
            )
        }
    }

    func testInvalidPortAndTimeoutAreRejected() {
        XCTAssertThrowsError(
            try buildSSHArguments(host: "example.com", username: "alice", command: "ls", port: 0)
        )
        XCTAssertThrowsError(
            try buildSSHArguments(host: "example.com", username: "alice", command: "ls", port: 70000)
        )
        XCTAssertThrowsError(
            try buildSSHArguments(host: "example.com", username: "alice", command: "ls", timeout: 0)
        )
    }

    func testValidArgumentsIncludeDashLAndEndOfOptionsSeparator() throws {
        let args = try buildSSHArguments(
            host: "prod.example.com",
            username: "deploy",
            command: "df -h",
            port: 2222,
            identityFile: "/fake/id_ed25519",
            timeout: 15,
            fileExists: { _ in true }
        )

        XCTAssertTrue(args.contains("-p"))
        XCTAssertTrue(args.contains("2222"))
        XCTAssertTrue(args.contains("-i"))
        XCTAssertTrue(args.contains("/fake/id_ed25519"))

        // Verify trailing sequence is: -l deploy -- prod.example.com "df -h"
        let tail = Array(args.suffix(5))
        XCTAssertEqual(tail, ["-l", "deploy", "--", "prod.example.com", "df -h"])
    }

    func testSSHExecuteHandlerRejectsOptionInjection() async {
        var logger = Logger(label: "seashell.tests.ssh")
        logger.logLevel = .critical

        let params = CallTool.Parameters(
            name: "ssh_execute",
            arguments: [
                "host": .string("example.com"),
                "username": .string("-oProxyCommand=touch /tmp/pwned"),
                "command": .string("echo hi")
            ]
        )

        let result = await handleSSHExecute(params: params, logger: logger, config: Configuration())
        XCTAssertEqual(result.isError, true)
        if case .text(let text, _, _)? = result.content.first {
            XCTAssertTrue(text.contains("Invalid SSH target"), "Unexpected message: \(text)")
        } else {
            XCTFail("Expected error message")
        }
    }

    func testSaveSSHProfileRejectsOptionInjection() async {
        var logger = Logger(label: "seashell.tests.ssh")
        logger.logLevel = .critical

        let params = CallTool.Parameters(
            name: "save_ssh_profile",
            arguments: [
                "name": .string("bad-profile"),
                "host": .string("-oProxyCommand=id"),
                "username": .string("deploy")
            ]
        )

        let result = await handleSaveSSHProfile(params: params, logger: logger)
        XCTAssertEqual(result.isError, true)
    }
}
