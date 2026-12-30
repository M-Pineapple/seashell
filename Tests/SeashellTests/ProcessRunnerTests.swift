import XCTest
import Foundation
@testable import Seashell

final class ProcessRunnerTests: XCTestCase {

    /// Regression test for #21: a subprocess writing more than 128 KB to stdout
    /// and stderr simultaneously must not deadlock on the OS pipe buffer (~64 KB).
    func testLargeStdoutAndStderrDoNotDeadlock() async throws {
        // Emit 192 KB to stdout and 160 KB to stderr from a single bash command.
        let script = """
        head -c 196608 < /dev/zero | tr '\\0' 'A'
        head -c 163840 < /dev/zero | tr '\\0' 'E' >&2
        """

        let result = try await ProcessRunner.run(
            executablePath: "/bin/bash",
            arguments: ["-c", script],
            timeout: 15
        )

        XCTAssertFalse(result.timedOut, "Subprocess should finish without timing out")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.utf8.count, 196_608)
        XCTAssertEqual(result.stderr.utf8.count, 163_840)
    }

    func testSyncRunnerHandlesLargeOutputWithoutDeadlock() throws {
        let script = "head -c 196608 < /dev/zero | tr '\\0' 'B'"
        let result = try ProcessRunner.runSync(
            executablePath: "/bin/bash",
            arguments: ["-c", script],
            timeout: 15
        )

        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.utf8.count, 196_608)
    }

    func testAsyncRunnerEnforcesTimeout() async throws {
        let start = Date()
        let result = try await ProcessRunner.run(
            executablePath: "/bin/sleep",
            arguments: ["10"],
            timeout: 0.4
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(result.timedOut, "Sleeping process should be terminated on timeout")
        XCTAssertLessThan(elapsed, 4.0, "Timeout should return promptly, took \(elapsed)s")
    }

    func testSyncRunnerEnforcesTimeout() throws {
        let start = Date()
        let result = try ProcessRunner.runSync(
            executablePath: "/bin/sleep",
            arguments: ["10"],
            timeout: 0.4
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(result.timedOut, "Sleeping process should be terminated on timeout")
        XCTAssertLessThan(elapsed, 4.0, "Timeout should return promptly, took \(elapsed)s")
    }

    func testNoRawWaitUntilExitOutsideProcessRunner() throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Seashell")
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path)
            where name.hasSuffix(".swift") && name != "ProcessRunner.swift" {
            let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
            XCTAssertFalse(
                text.contains("waitUntilExit("),
                "\(name) calls waitUntilExit() directly instead of using ProcessRunner"
            )
        }
    }
}
