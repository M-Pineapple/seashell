import XCTest
import Foundation
import Logging
import MCP
@testable import Seashell

final class SessionProvidersTests: XCTestCase {

    private var tempHome: URL!

    override func setUpWithError() throws {
        tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("seashell-providers-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempHome {
            try? FileManager.default.removeItem(at: tempHome)
        }
    }

    private func writeFile(_ relativePath: String, content: String) throws -> String {
        let url = tempHome.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url.path
    }

    func testClaudeCodeProviderDiscoversPrimaryAndDesktopTitle() throws {
        let projectDir = tempHome.appendingPathComponent("workspace/alpha-app")
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let jsonl = """
        {"type":"user","cwd":"\(projectDir.path)","timestamp":"2026-12-20T10:00:00Z","message":{"role":"user","content":"Check auth tests"}}
        {"type":"assistant","cwd":"\(projectDir.path)","timestamp":"2026-12-20T10:01:00Z","message":{"role":"assistant","content":[{"type":"thinking","thinking":"..."},{"type":"text","text":"All auth tests pass."},{"type":"tool_use","name":"Bash"}]}}
        """
        _ = try writeFile(".claude/projects/-workspace-alpha-app/claude-sess-1111.jsonl", content: jsonl)
        _ = try writeFile(".claude/projects/-workspace-alpha-app/claude-sess-2222.jsonl", content: jsonl + "\n" + jsonl)
        _ = try writeFile("workspace/alpha-app/.seashell-inbox/primary-session.txt", content: "claude-sess-1111\n")

        let wrapper = """
        {"cliSessionId":"claude-sess-1111","title":"Alpha Auth Refactor","isArchived":false}
        """
        _ = try writeFile("Library/Application Support/Claude/claude-code-sessions/acct/bridge/local_1.json", content: wrapper)

        let registry = SessionDiscoveryRegistry.default(homeDirectory: tempHome.path)
        let resolved = registry.resolveByProject("alpha-app")
        XCTAssertNotNil(resolved)
        XCTAssertEqual(resolved?.sessionId, "claude-sess-1111")
        XCTAssertEqual(resolved?.usedPrimaryPointer, true)
        XCTAssertEqual(resolved?.session.providerId, "claude-code")
        XCTAssertEqual(resolved?.session.title, "Alpha Auth Refactor")

        let turns = registry.parseTurns(for: resolved!, lastN: 10)
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns[0].role, "user")
        XCTAssertEqual(turns[0].textParts, ["Check auth tests"])
        XCTAssertEqual(turns[1].role, "assistant")
        XCTAssertEqual(turns[1].textParts, ["All auth tests pass."])
        XCTAssertEqual(turns[1].toolNames, ["Bash"])
        XCTAssertTrue(turns[1].hadThinking)
    }

    func testCodexProviderDiscoversAndParsesRolloutSession() throws {
        let rollout = """
        {"type":"session_meta","timestamp":"2026-12-21T08:00:00Z","payload":{"id":"codex-uuid-9876","cwd":"/Users/dev/codex-api"}}
        {"type":"response_item","timestamp":"2026-12-21T08:01:00Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Add rate limiting"}]}}
        {"type":"response_item","timestamp":"2026-12-21T08:02:00Z","payload":{"type":"function_call","name":"shell_command"}}
        {"type":"response_item","timestamp":"2026-12-21T08:03:00Z","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Added token bucket middleware."}]}}
        """
        _ = try writeFile(".codex/sessions/2026/12/21/rollout-2026-12-21-codex-uuid-9876.jsonl", content: rollout)

        let provider = CodexSessionProvider(sessionsRoot: tempHome.path + "/.codex/sessions")
        let registry = SessionDiscoveryRegistry(providers: [provider])

        let resolved = registry.resolveByProject("codex-api")
        XCTAssertNotNil(resolved)
        XCTAssertEqual(resolved?.sessionId, "codex-uuid-9876")
        XCTAssertEqual(resolved?.session.providerId, "codex")
        XCTAssertEqual(resolved?.cwd, "/Users/dev/codex-api")

        let turns = registry.parseTurns(for: resolved!, lastN: 10)
        XCTAssertEqual(turns.count, 3)
        XCTAssertEqual(turns[0].role, "user")
        XCTAssertEqual(turns[0].textParts, ["Add rate limiting"])
        XCTAssertEqual(turns[1].toolNames, ["shell_command"])
        XCTAssertEqual(turns[2].role, "assistant")
        XCTAssertEqual(turns[2].textParts, ["Added token bucket middleware."])
    }

    func testCursorProviderDiscoversAndParsesAgentTranscript() throws {
        let transcript = """
        {"role":"user","timestamp":"2026-12-22T09:00:00Z","content":[{"type":"text","text":"Fix CSS grid overflow"}]}
        {"role":"assistant","timestamp":"2026-12-22T09:01:00Z","content":[{"type":"text","text":"Set min-width: 0 on grid children."}]}
        """
        _ = try writeFile(".cursor/projects/-Users-dev-dashboard/agent-transcripts/cursor-abc123.jsonl", content: transcript)

        let registry = SessionDiscoveryRegistry.default(homeDirectory: tempHome.path)
        let resolved = registry.resolveByProject("dashboard", providerFilter: "cursor")
        XCTAssertNotNil(resolved)
        XCTAssertEqual(resolved?.sessionId, "cursor-abc123")
        XCTAssertEqual(resolved?.session.providerId, "cursor")

        let turns = registry.parseTurns(for: resolved!, lastN: 10)
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns[0].textParts, ["Fix CSS grid overflow"])
        XCTAssertEqual(turns[1].textParts, ["Set min-width: 0 on grid children."])
    }

    func testGeminiProviderDiscoversAndNormalizesGeminiCLISession() throws {
        let geminiSession = """
        {
          "sessionId": "gemini-sess-4242",
          "projectRoot": "/Users/dev/orbit-sim",
          "title": "Orbit Propagator",
          "messages": [
            {"type": "user", "timestamp": "2026-12-23T12:00:00Z", "content": "Vectorize RK4 step"},
            {"type": "gemini", "timestamp": "2026-12-23T12:01:00Z", "content": [{"text": "Converted RK4 to SIMD."}], "thoughts": ["check precision"], "toolCalls": [{"name": "write_file"}]}
          ]
        }
        """
        _ = try writeFile(".gemini/tmp/abc123hash/chats/session-2026-12-23.json", content: geminiSession)

        let registry = SessionDiscoveryRegistry.default(homeDirectory: tempHome.path)
        let resolved = registry.resolveByProject("orbit-sim", providerFilter: "gemini")
        XCTAssertNotNil(resolved)
        XCTAssertEqual(resolved?.sessionId, "gemini-sess-4242")
        XCTAssertEqual(resolved?.session.providerId, "gemini")
        XCTAssertEqual(resolved?.session.title, "Orbit Propagator")

        let turns = registry.parseTurns(for: resolved!, lastN: 10)
        XCTAssertEqual(turns.count, 2)
        XCTAssertEqual(turns[0].role, "user")
        XCTAssertEqual(turns[1].role, "assistant")
        XCTAssertEqual(turns[1].textParts, ["Converted RK4 to SIMD."])
        XCTAssertEqual(turns[1].toolNames, ["write_file"])
        XCTAssertTrue(turns[1].hadThinking)
    }

    func testCustomProviderCanBePluggedIntoRegistryAndHandler() async {
        struct MockProvider: SessionProvider {
            let id = "custom-cli"
            let displayName = "Custom CLI"

            func discoverSessions() -> [DiscoveredSession] {
                [
                    DiscoveredSession(
                        id: "custom-0001",
                        providerId: id,
                        providerDisplayName: displayName,
                        cwd: "/Users/dev/nebula",
                        label: "nebula",
                        title: "Custom Session",
                        transcriptPath: "/nonexistent/mock",
                        sizeBytes: 128
                    )
                ]
            }

            func parseTurns(for session: DiscoveredSession, lastN: Int) -> [TranscriptTurn] {
                [
                    TranscriptTurn(timestamp: "2026-12-24T00:00:00Z", role: "user", textParts: ["Hello mock"]),
                    TranscriptTurn(timestamp: "2026-12-24T00:00:05Z", role: "assistant", textParts: ["Hi from custom provider"])
                ]
            }

            func countRecords(for session: DiscoveredSession) -> Int { 2 }
        }

        let registry = SessionDiscoveryRegistry(providers: [MockProvider()])
        var logger = Logger(label: "seashell.tests.sessions")
        logger.logLevel = .critical

        let params = CallTool.Parameters(
            name: "read_session_transcript",
            arguments: [
                "project": .string("nebula"),
                "provider": .string("custom-cli"),
                "last_n": .int(5)
            ]
        )

        let result = await handleReadSessionTranscript(params: params, logger: logger, registry: registry)
        XCTAssertEqual(result.isError, false)
        if case .text(let text, _, _)? = result.content.first {
            XCTAssertTrue(text.contains("[Custom CLI]"))
            XCTAssertTrue(text.contains("Hi from custom provider"))
        } else {
            XCTFail("Expected text content")
        }

        // Unknown provider filter should return an error
        let badParams = CallTool.Parameters(
            name: "read_session_transcript",
            arguments: [
                "project": .string("nebula"),
                "provider": .string("does-not-exist")
            ]
        )
        let badResult = await handleReadSessionTranscript(params: badParams, logger: logger, registry: registry)
        XCTAssertEqual(badResult.isError, true)
    }
}
