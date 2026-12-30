// SessionTranscript.swift
//
// Pineapple 🍍
//
// MCP tool: read_session_transcript
//
// Purpose: let Claude Desktop (or any MCP client) peek at an AI coding session's
// transcript without resuming it. Session discovery is abstracted behind the
// `SessionProvider` protocol so Claude Code, Codex CLI, Cursor, and
// Gemini / Antigravity sessions can be discovered and read uniformly.
//
// Resolution order:
//   1. If `session_id` is given (full UUID or prefix), match across enabled providers.
//   2. Else if `project` is given:
//        a. Discover sessions across enabled providers (excluding archived sessions).
//        b. Fuzzy-match `project` against each session's label, title, and cwd.
//        c. Best project match -> check `<cwd>/.seashell-inbox/primary-session.txt`.
//           If the pointer matches a discovered session, use it.
//           Otherwise pick the largest/most recent transcript for that project.
//   3. Else: error.
//
// Tier A — read-only, no approval needed.

import Foundation
import MCP
import Logging

// MARK: - Core Types & Provider Protocol

/// Normalized conversational turn from any agent session transcript.
public struct TranscriptTurn: Equatable, Sendable {
    public let timestamp: String
    public let role: String        // "user" | "assistant"
    public let textParts: [String] // pre-rendered text blobs
    public let toolNames: [String] // names of tools used in this turn
    public let hadThinking: Bool

    public init(
        timestamp: String,
        role: String,
        textParts: [String],
        toolNames: [String] = [],
        hadThinking: Bool = false
    ) {
        self.timestamp = timestamp
        self.role = role
        self.textParts = textParts
        self.toolNames = toolNames
        self.hadThinking = hadThinking
    }
}

/// Metadata for a discovered agent session from any `SessionProvider`.
public struct DiscoveredSession: Equatable, Sendable {
    public let id: String
    public let providerId: String
    public let providerDisplayName: String
    public let cwd: String
    public let label: String
    public let title: String?
    public let transcriptPath: String
    public let sizeBytes: Int
    public let lastModified: Date
    public let isArchived: Bool

    public init(
        id: String,
        providerId: String,
        providerDisplayName: String,
        cwd: String,
        label: String,
        title: String? = nil,
        transcriptPath: String,
        sizeBytes: Int,
        lastModified: Date = .distantPast,
        isArchived: Bool = false
    ) {
        self.id = id
        self.providerId = providerId
        self.providerDisplayName = providerDisplayName
        self.cwd = cwd
        self.label = label
        self.title = title
        self.transcriptPath = transcriptPath
        self.sizeBytes = sizeBytes
        self.lastModified = lastModified
        self.isArchived = isArchived
    }
}

/// A resolved session ready to render.
public struct ResolvedSession: Equatable, Sendable {
    public let session: DiscoveredSession
    public let totalTurns: Int
    public let usedPrimaryPointer: Bool

    public var sessionId: String { session.id }
    public var cwd: String { session.cwd }
    public var label: String { session.label }
    public var jsonlPath: String { session.transcriptPath }
}

/// Protocol implemented by each AI coding CLI session backend.
public protocol SessionProvider: Sendable {
    /// Stable lowercase identifier (e.g. "claude-code", "codex", "cursor", "gemini").
    var id: String { get }
    /// Human-readable display name (e.g. "Claude Code", "Codex CLI").
    var displayName: String { get }
    /// Discover all sessions stored on disk by this provider.
    func discoverSessions() -> [DiscoveredSession]
    /// Parse the last `lastN` normalized user/assistant turns for `session`.
    func parseTurns(for session: DiscoveredSession, lastN: Int) -> [TranscriptTurn]
    /// Count total message/event records in `session`'s transcript file.
    func countRecords(for session: DiscoveredSession) -> Int
}

public extension SessionProvider {
    func countRecords(for session: DiscoveredSession) -> Int {
        guard let text = try? String(contentsOfFile: session.transcriptPath, encoding: .utf8) else {
            return 0
        }
        return text.split(separator: "\n", omittingEmptySubsequences: true).count
    }
}

// MARK: - Shared Helpers

/// Decode an encoded project directory name like `-Users-me-Github-myapp`
/// back into `/Users/me/Github/myapp`.
func decodeEncodedProjectDir(_ name: String) -> String {
    var s = name
    if s.hasPrefix("-") { s.removeFirst() }
    return "/" + s.replacingOccurrences(of: "-", with: "/")
}

private func fileStats(at path: String) -> (size: Int, modified: Date) {
    let attrs = try? FileManager.default.attributesOfItem(atPath: path)
    let size = (attrs?[.size] as? Int) ?? ((attrs?[.size] as? NSNumber)?.intValue ?? 0)
    let modified = (attrs?[.modificationDate] as? Date) ?? .distantPast
    return (size, modified)
}

private func readPrimaryPointer(for cwd: String) -> String? {
    guard !cwd.isEmpty else { return nil }
    let pointerPath = cwd + "/.seashell-inbox/primary-session.txt"
    guard let raw = try? String(contentsOfFile: pointerPath, encoding: .utf8) else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

private func normalizeRole(_ raw: String) -> String? {
    switch raw.lowercased() {
    case "user", "human":
        return "user"
    case "assistant", "model", "gemini", "agent":
        return "assistant"
    default:
        return nil
    }
}

private func extractTextAndTools(from content: Any?) -> (texts: [String], tools: [String], hadThinking: Bool) {
    var texts: [String] = []
    var tools: [String] = []
    var hadThinking = false

    if let str = content as? String {
        if !str.isEmpty { texts.append(str) }
    } else if let blocks = content as? [[String: Any]] {
        for block in blocks {
            let bType = (block["type"] as? String)?.lowercased() ?? ""
            switch bType {
            case "text", "input_text", "output_text", "":
                if let t = block["text"] as? String, !t.isEmpty {
                    texts.append(t)
                }
            case "thinking", "reasoning":
                hadThinking = true
            case "tool_use", "function_call", "tool_call":
                if let name = block["name"] as? String, !name.isEmpty {
                    tools.append(name)
                }
            case "tool_result":
                continue
            default:
                if let t = block["text"] as? String, !t.isEmpty {
                    texts.append(t)
                }
            }
        }
    } else if let dict = content as? [String: Any] {
        if let t = dict["text"] as? String, !t.isEmpty {
            texts.append(t)
        }
    }

    return (texts, tools, hadThinking)
}

private func parseGenericJSONLTurns(at path: String, lastN: Int) -> [TranscriptTurn] {
    guard let blob = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
    let lines = blob.split(separator: "\n", omittingEmptySubsequences: true).map { String($0) }

    var turns: [TranscriptTurn] = []
    for line in lines {
        guard let data = line.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            continue
        }

        let timestamp = (any["timestamp"] as? String)
            ?? (any["created_at"] as? String)
            ?? (any["time"] as? String)
            ?? ""

        // Claude-style or Cursor-style: {"type": "user"|"assistant", "message": {"role": ..., "content": ...}}
        if let message = any["message"] as? [String: Any] {
            let rawRole = (message["role"] as? String) ?? (any["type"] as? String) ?? (any["role"] as? String) ?? ""
            guard let role = normalizeRole(rawRole) else { continue }
            let extracted = extractTextAndTools(from: message["content"] ?? message["parts"])
            if extracted.texts.isEmpty && extracted.tools.isEmpty && !extracted.hadThinking { continue }
            turns.append(TranscriptTurn(
                timestamp: timestamp,
                role: role,
                textParts: extracted.texts,
                toolNames: extracted.tools,
                hadThinking: extracted.hadThinking
            ))
            continue
        }

        // Flat JSONL message: {"role": "user"|"assistant"|"model", "content": ...}
        if let rawRole = (any["role"] as? String) ?? (any["type"] as? String),
           let role = normalizeRole(rawRole) {
            let extracted = extractTextAndTools(from: any["content"] ?? any["text"] ?? any["parts"])
            if extracted.texts.isEmpty && extracted.tools.isEmpty && !extracted.hadThinking { continue }
            turns.append(TranscriptTurn(
                timestamp: timestamp,
                role: role,
                textParts: extracted.texts,
                toolNames: extracted.tools,
                hadThinking: extracted.hadThinking
            ))
        }
    }

    if turns.count > lastN {
        return Array(turns.suffix(lastN))
    }
    return turns
}

// MARK: - Provider 1: Claude Code

/// Discovers sessions from `~/.claude/projects/<encoded-cwd>/<uuid>.jsonl`
/// and optionally enriches titles/archived flags from Claude Desktop wrapper files.
public struct ClaudeCodeSessionProvider: SessionProvider {
    public let id = "claude-code"
    public let displayName = "Claude Code"

    private let projectsRoot: String
    private let desktopWrappersRoot: String

    public init(homeDirectory: String = NSHomeDirectory()) {
        self.projectsRoot = homeDirectory + "/.claude/projects"
        self.desktopWrappersRoot = homeDirectory + "/Library/Application Support/Claude/claude-code-sessions"
    }

    public init(projectsRoot: String, desktopWrappersRoot: String = "") {
        self.projectsRoot = projectsRoot
        self.desktopWrappersRoot = desktopWrappersRoot
    }

    private struct DesktopWrapperMeta {
        let title: String?
        let isArchived: Bool
    }

    private func loadDesktopWrappers() -> [String: DesktopWrapperMeta] {
        guard !desktopWrappersRoot.isEmpty,
              let enumerator = FileManager.default.enumerator(atPath: desktopWrappersRoot) else {
            return [:]
        }
        var result: [String: DesktopWrapperMeta] = [:]
        while let rel = enumerator.nextObject() as? String {
            let filename = (rel as NSString).lastPathComponent
            guard filename.hasPrefix("local_") && filename.hasSuffix(".json") else { continue }
            let fullPath = desktopWrappersRoot + "/" + rel
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: fullPath)),
                  let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let cliId = dict["cliSessionId"] as? String, !cliId.isEmpty else {
                continue
            }
            let title = (dict["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let archived = (dict["isArchived"] as? Bool) ?? false
            result[cliId] = DesktopWrapperMeta(title: title, isArchived: archived)
        }
        return result
    }

    /// Inspect the first few lines of a Claude Code jsonl for an explicit `"cwd"` field
    /// (preserves hyphenated repo names that naive `-` -> `/` decoding loses).
    private func extractCwdFromJSONL(at path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 8192),
              let prefix = String(data: data, encoding: .utf8) else {
            return nil
        }
        for line in prefix.split(separator: "\n", omittingEmptySubsequences: true).prefix(10) {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let cwd = obj["cwd"] as? String, !cwd.isEmpty else {
                continue
            }
            return cwd
        }
        return nil
    }

    public func discoverSessions() -> [DiscoveredSession] {
        guard let projectDirs = try? FileManager.default.contentsOfDirectory(atPath: projectsRoot) else {
            return []
        }

        let wrappers = loadDesktopWrappers()
        var discovered: [DiscoveredSession] = []

        for dirName in projectDirs {
            let dirPath = projectsRoot + "/" + dirName
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dirPath, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let fallbackCwd = decodeEncodedProjectDir(dirName)
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: dirPath) else {
                continue
            }

            for file in files where file.hasSuffix(".jsonl") {
                let path = dirPath + "/" + file
                let stats = fileStats(at: path)
                let sessionId = String(file.dropLast(".jsonl".count))
                let cwd = extractCwdFromJSONL(at: path) ?? fallbackCwd
                let label = (cwd as NSString).lastPathComponent
                let wrapper = wrappers[sessionId]

                discovered.append(DiscoveredSession(
                    id: sessionId,
                    providerId: id,
                    providerDisplayName: displayName,
                    cwd: cwd,
                    label: label.isEmpty ? dirName : label,
                    title: wrapper?.title,
                    transcriptPath: path,
                    sizeBytes: stats.size,
                    lastModified: stats.modified,
                    isArchived: wrapper?.isArchived ?? false
                ))
            }
        }

        return discovered
    }

    public func parseTurns(for session: DiscoveredSession, lastN: Int) -> [TranscriptTurn] {
        parseGenericJSONLTurns(at: session.transcriptPath, lastN: lastN)
    }
}

// MARK: - Provider 2: OpenAI Codex CLI

/// Discovers sessions from `~/.codex/sessions/**/*.jsonl` (or `$CODEX_HOME/sessions`).
public struct CodexSessionProvider: SessionProvider {
    public let id = "codex"
    public let displayName = "Codex CLI"

    private let sessionsRoot: String

    public init(homeDirectory: String = NSHomeDirectory(), environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let codexHome = environment["CODEX_HOME"], !codexHome.isEmpty {
            self.sessionsRoot = codexHome + "/sessions"
        } else {
            self.sessionsRoot = homeDirectory + "/.codex/sessions"
        }
    }

    public init(sessionsRoot: String) {
        self.sessionsRoot = sessionsRoot
    }

    private func extractMetadata(at path: String, fallbackId: String) -> (id: String, cwd: String, title: String?) {
        var sessionId = fallbackId
        var cwd = ""
        var title: String? = nil

        guard let handle = FileHandle(forReadingAtPath: path) else {
            return (sessionId, cwd, title)
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16_384),
              let prefix = String(data: data, encoding: .utf8) else {
            return (sessionId, cwd, title)
        }

        for line in prefix.split(separator: "\n", omittingEmptySubsequences: true).prefix(20) {
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            let type = obj["type"] as? String
            if type == "session_meta", let payload = obj["payload"] as? [String: Any] {
                if let pid = payload["id"] as? String, !pid.isEmpty { sessionId = pid }
                if let pcwd = payload["cwd"] as? String, !pcwd.isEmpty { cwd = pcwd }
                if let ptitle = payload["title"] as? String, !ptitle.isEmpty { title = ptitle }
                break
            }
            if type == "turn_context", let payload = obj["payload"] as? [String: Any],
               let pcwd = payload["cwd"] as? String, !pcwd.isEmpty, cwd.isEmpty {
                cwd = pcwd
            }
            // Legacy top-level header format
            if cwd.isEmpty, let topCwd = obj["cwd"] as? String, !topCwd.isEmpty {
                cwd = topCwd
            }
            if let topId = obj["id"] as? String, !topId.isEmpty, sessionId == fallbackId {
                sessionId = topId
            }
        }

        return (sessionId, cwd, title)
    }

    public func discoverSessions() -> [DiscoveredSession] {
        guard FileManager.default.fileExists(atPath: sessionsRoot),
              let enumerator = FileManager.default.enumerator(atPath: sessionsRoot) else {
            return []
        }

        var discovered: [DiscoveredSession] = []
        while let rel = enumerator.nextObject() as? String {
            guard rel.hasSuffix(".jsonl") else { continue }
            let path = sessionsRoot + "/" + rel
            let stats = fileStats(at: path)
            let filename = (rel as NSString).lastPathComponent
            let stem = String(filename.dropLast(".jsonl".count))
            let meta = extractMetadata(at: path, fallbackId: stem)
            let label = meta.cwd.isEmpty ? stem : (meta.cwd as NSString).lastPathComponent

            discovered.append(DiscoveredSession(
                id: meta.id,
                providerId: id,
                providerDisplayName: displayName,
                cwd: meta.cwd,
                label: label.isEmpty ? stem : label,
                title: meta.title,
                transcriptPath: path,
                sizeBytes: stats.size,
                lastModified: stats.modified,
                isArchived: false
            ))
        }

        return discovered
    }

    public func parseTurns(for session: DiscoveredSession, lastN: Int) -> [TranscriptTurn] {
        guard let blob = try? String(contentsOfFile: session.transcriptPath, encoding: .utf8) else {
            return []
        }
        let lines = blob.split(separator: "\n", omittingEmptySubsequences: true).map { String($0) }
        var turns: [TranscriptTurn] = []

        for line in lines {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            let timestamp = (obj["timestamp"] as? String) ?? ""
            let topType = (obj["type"] as? String) ?? ""

            if topType == "response_item", let payload = obj["payload"] as? [String: Any] {
                let pType = (payload["type"] as? String) ?? ""
                if pType == "message",
                   let rawRole = payload["role"] as? String,
                   let role = normalizeRole(rawRole) {
                    let extracted = extractTextAndTools(from: payload["content"])
                    if !extracted.texts.isEmpty || !extracted.tools.isEmpty || extracted.hadThinking {
                        turns.append(TranscriptTurn(
                            timestamp: timestamp,
                            role: role,
                            textParts: extracted.texts,
                            toolNames: extracted.tools,
                            hadThinking: extracted.hadThinking
                        ))
                    }
                } else if (pType == "function_call" || pType == "custom_tool_call"),
                          let name = payload["name"] as? String, !name.isEmpty {
                    turns.append(TranscriptTurn(
                        timestamp: timestamp,
                        role: "assistant",
                        textParts: [],
                        toolNames: [name],
                        hadThinking: false
                    ))
                } else if pType == "reasoning" {
                    turns.append(TranscriptTurn(
                        timestamp: timestamp,
                        role: "assistant",
                        textParts: [],
                        toolNames: [],
                        hadThinking: true
                    ))
                }
                continue
            }

            if topType == "event_msg", let payload = obj["payload"] as? [String: Any] {
                let pType = (payload["type"] as? String) ?? ""
                if pType == "user_message", let msg = payload["message"] as? String, !msg.isEmpty {
                    turns.append(TranscriptTurn(timestamp: timestamp, role: "user", textParts: [msg]))
                } else if pType == "agent_message", let msg = payload["message"] as? String, !msg.isEmpty {
                    turns.append(TranscriptTurn(timestamp: timestamp, role: "assistant", textParts: [msg]))
                } else if pType == "agent_reasoning" {
                    turns.append(TranscriptTurn(timestamp: timestamp, role: "assistant", textParts: [], hadThinking: true))
                }
                continue
            }

            // Fallback to generic role/content lines
            if let rawRole = obj["role"] as? String, let role = normalizeRole(rawRole) {
                let extracted = extractTextAndTools(from: obj["content"] ?? obj["text"])
                if !extracted.texts.isEmpty || !extracted.tools.isEmpty || extracted.hadThinking {
                    turns.append(TranscriptTurn(
                        timestamp: timestamp,
                        role: role,
                        textParts: extracted.texts,
                        toolNames: extracted.tools,
                        hadThinking: extracted.hadThinking
                    ))
                }
            }
        }

        if turns.count > lastN {
            return Array(turns.suffix(lastN))
        }
        return turns
    }
}

// MARK: - Provider 3: Cursor

/// Discovers sessions from `~/.cursor/projects/*/agent-transcripts/*.{jsonl,json}`
/// and `~/.cursor/sessions/*.{jsonl,json}`.
public struct CursorSessionProvider: SessionProvider {
    public let id = "cursor"
    public let displayName = "Cursor"

    private let projectsRoot: String
    private let sessionsRoot: String

    public init(homeDirectory: String = NSHomeDirectory()) {
        self.projectsRoot = homeDirectory + "/.cursor/projects"
        self.sessionsRoot = homeDirectory + "/.cursor/sessions"
    }

    public init(projectsRoot: String, sessionsRoot: String) {
        self.projectsRoot = projectsRoot
        self.sessionsRoot = sessionsRoot
    }

    private func inspectTranscriptHeader(at path: String, fallbackCwd: String, fallbackId: String) -> (id: String, cwd: String, title: String?) {
        if path.hasSuffix(".json"),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let sid = (obj["sessionId"] as? String) ?? (obj["id"] as? String) ?? fallbackId
            let cwd = (obj["cwd"] as? String) ?? (obj["workspacePath"] as? String) ?? (obj["projectRoot"] as? String) ?? fallbackCwd
            let title = (obj["title"] as? String) ?? (obj["name"] as? String)
            return (sid, cwd, title)
        }

        if let handle = FileHandle(forReadingAtPath: path) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: 8192),
               let prefix = String(data: data, encoding: .utf8) {
                for line in prefix.split(separator: "\n", omittingEmptySubsequences: true).prefix(10) {
                    if let lineData = line.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                        let cwd = (obj["cwd"] as? String) ?? (obj["workspacePath"] as? String) ?? fallbackCwd
                        let sid = (obj["sessionId"] as? String) ?? fallbackId
                        let title = obj["title"] as? String
                        if cwd != fallbackCwd || sid != fallbackId || title != nil {
                            return (sid, cwd, title)
                        }
                    }
                }
            }
        }

        return (fallbackId, fallbackCwd, nil)
    }

    public func discoverSessions() -> [DiscoveredSession] {
        var discovered: [DiscoveredSession] = []

        // 1. ~/.cursor/projects/<encoded-cwd>/agent-transcripts/*.{jsonl,json}
        if let projectDirs = try? FileManager.default.contentsOfDirectory(atPath: projectsRoot) {
            for dirName in projectDirs {
                let transcriptsDir = projectsRoot + "/" + dirName + "/agent-transcripts"
                guard let files = try? FileManager.default.contentsOfDirectory(atPath: transcriptsDir) else {
                    continue
                }
                let fallbackCwd = decodeEncodedProjectDir(dirName)
                for file in files where file.hasSuffix(".jsonl") || file.hasSuffix(".json") {
                    let path = transcriptsDir + "/" + file
                    let stats = fileStats(at: path)
                    let stem = (file as NSString).deletingPathExtension
                    let meta = inspectTranscriptHeader(at: path, fallbackCwd: fallbackCwd, fallbackId: stem)
                    let label = meta.cwd.isEmpty ? stem : (meta.cwd as NSString).lastPathComponent
                    discovered.append(DiscoveredSession(
                        id: meta.id,
                        providerId: id,
                        providerDisplayName: displayName,
                        cwd: meta.cwd,
                        label: label.isEmpty ? dirName : label,
                        title: meta.title,
                        transcriptPath: path,
                        sizeBytes: stats.size,
                        lastModified: stats.modified,
                        isArchived: false
                    ))
                }
            }
        }

        // 2. ~/.cursor/sessions/*.{jsonl,json}
        if let files = try? FileManager.default.contentsOfDirectory(atPath: sessionsRoot) {
            for file in files where file.hasSuffix(".jsonl") || file.hasSuffix(".json") {
                let path = sessionsRoot + "/" + file
                let stats = fileStats(at: path)
                let stem = (file as NSString).deletingPathExtension
                let meta = inspectTranscriptHeader(at: path, fallbackCwd: "", fallbackId: stem)
                let label = meta.cwd.isEmpty ? stem : (meta.cwd as NSString).lastPathComponent
                discovered.append(DiscoveredSession(
                    id: meta.id,
                    providerId: id,
                    providerDisplayName: displayName,
                    cwd: meta.cwd,
                    label: label.isEmpty ? stem : label,
                    title: meta.title,
                    transcriptPath: path,
                    sizeBytes: stats.size,
                    lastModified: stats.modified,
                    isArchived: false
                ))
            }
        }

        return discovered
    }

    public func parseTurns(for session: DiscoveredSession, lastN: Int) -> [TranscriptTurn] {
        if session.transcriptPath.hasSuffix(".json") {
            return parseJSONConversation(at: session.transcriptPath, lastN: lastN)
        }
        return parseGenericJSONLTurns(at: session.transcriptPath, lastN: lastN)
    }

    public func countRecords(for session: DiscoveredSession) -> Int {
        if session.transcriptPath.hasSuffix(".json") {
            return countJSONMessages(at: session.transcriptPath)
        }
        guard let text = try? String(contentsOfFile: session.transcriptPath, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n", omittingEmptySubsequences: true).count
    }
}

// MARK: - Provider 4: Gemini CLI / Antigravity

/// Discovers sessions from Gemini CLI (`~/.gemini/tmp/*/chats/session-*.json`)
/// and Gemini / Antigravity session directories (`~/.gemini/sessions/`,
/// `~/.gemini/antigravity/conversations/`).
public struct GeminiSessionProvider: SessionProvider {
    public let id = "gemini"
    public let displayName = "Gemini / Antigravity"

    private let geminiRoot: String

    public init(homeDirectory: String = NSHomeDirectory()) {
        self.geminiRoot = homeDirectory + "/.gemini"
    }

    public init(geminiRoot: String) {
        self.geminiRoot = geminiRoot
    }

    private func collectCandidateFiles() -> [String] {
        var paths: [String] = []
        let fm = FileManager.default

        // 1. Gemini CLI chats: ~/.gemini/tmp/<project-hash>/chats/*.{json,jsonl}
        let tmpDir = geminiRoot + "/tmp"
        if let hashes = try? fm.contentsOfDirectory(atPath: tmpDir) {
            for hash in hashes {
                let chatsDir = tmpDir + "/" + hash + "/chats"
                if let files = try? fm.contentsOfDirectory(atPath: chatsDir) {
                    for file in files where file.hasSuffix(".json") || file.hasSuffix(".jsonl") {
                        paths.append(chatsDir + "/" + file)
                    }
                }
            }
        }

        // 2. ~/.gemini/sessions/*.{json,jsonl} and ~/.gemini/antigravity/conversations/*.{json,jsonl}
        for subdir in ["sessions", "antigravity/conversations"] {
            let dir = geminiRoot + "/" + subdir
            if let files = try? fm.contentsOfDirectory(atPath: dir) {
                for file in files where file.hasSuffix(".json") || file.hasSuffix(".jsonl") {
                    paths.append(dir + "/" + file)
                }
            }
        }

        return paths
    }

    private func inspectSessionFile(at path: String) -> (id: String, cwd: String, title: String?) {
        let filename = (path as NSString).lastPathComponent
        let stem = (filename as NSString).deletingPathExtension

        if path.hasSuffix(".json"),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let sid = (obj["sessionId"] as? String) ?? (obj["id"] as? String) ?? stem
            let cwd = (obj["projectRoot"] as? String)
                ?? (obj["workspacePath"] as? String)
                ?? (obj["cwd"] as? String)
                ?? ""
            let title = (obj["title"] as? String) ?? (obj["summary"] as? String)
            return (sid, cwd, title)
        }

        if let handle = FileHandle(forReadingAtPath: path) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: 8192),
               let prefix = String(data: data, encoding: .utf8) {
                for line in prefix.split(separator: "\n", omittingEmptySubsequences: true).prefix(10) {
                    if let lineData = line.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] {
                        let cwd = (obj["projectRoot"] as? String)
                            ?? (obj["workspacePath"] as? String)
                            ?? (obj["cwd"] as? String)
                            ?? ""
                        let sid = (obj["sessionId"] as? String) ?? (obj["id"] as? String) ?? stem
                        let title = obj["title"] as? String
                        if !cwd.isEmpty || sid != stem || title != nil {
                            return (sid, cwd, title)
                        }
                    }
                }
            }
        }

        return (stem, "", nil)
    }

    public func discoverSessions() -> [DiscoveredSession] {
        var discovered: [DiscoveredSession] = []
        for path in collectCandidateFiles() {
            let stats = fileStats(at: path)
            let meta = inspectSessionFile(at: path)
            let parentName = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
            let label = meta.cwd.isEmpty
                ? (meta.title ?? parentName)
                : (meta.cwd as NSString).lastPathComponent

            discovered.append(DiscoveredSession(
                id: meta.id,
                providerId: id,
                providerDisplayName: displayName,
                cwd: meta.cwd,
                label: label.isEmpty ? meta.id : label,
                title: meta.title,
                transcriptPath: path,
                sizeBytes: stats.size,
                lastModified: stats.modified,
                isArchived: false
            ))
        }
        return discovered
    }

    public func parseTurns(for session: DiscoveredSession, lastN: Int) -> [TranscriptTurn] {
        if session.transcriptPath.hasSuffix(".json") {
            return parseJSONConversation(at: session.transcriptPath, lastN: lastN)
        }
        return parseGenericJSONLTurns(at: session.transcriptPath, lastN: lastN)
    }

    public func countRecords(for session: DiscoveredSession) -> Int {
        if session.transcriptPath.hasSuffix(".json") {
            return countJSONMessages(at: session.transcriptPath)
        }
        guard let text = try? String(contentsOfFile: session.transcriptPath, encoding: .utf8) else { return 0 }
        return text.split(separator: "\n", omittingEmptySubsequences: true).count
    }
}

// MARK: - Shared JSON Conversation Parsing (Cursor / Gemini)

private func extractMessagesArray(from obj: [String: Any]) -> [[String: Any]] {
    if let messages = obj["messages"] as? [[String: Any]] { return messages }
    if let conversation = obj["conversation"] as? [[String: Any]] { return conversation }
    if let turns = obj["turns"] as? [[String: Any]] { return turns }
    return []
}

private func countJSONMessages(at path: String) -> Int {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return 0
    }
    return extractMessagesArray(from: obj).count
}

private func parseJSONConversation(at path: String, lastN: Int) -> [TranscriptTurn] {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return []
    }

    let messages = extractMessagesArray(from: obj)
    var turns: [TranscriptTurn] = []

    for msg in messages {
        let rawRole = (msg["role"] as? String) ?? (msg["type"] as? String) ?? ""
        guard let role = normalizeRole(rawRole) else { continue }
        let timestamp = (msg["timestamp"] as? String) ?? (msg["createdAt"] as? String) ?? ""

        let extracted = extractTextAndTools(from: msg["content"] ?? msg["text"] ?? msg["parts"])
        var tools = extracted.tools
        var hadThinking = extracted.hadThinking

        if let toolCalls = msg["toolCalls"] as? [[String: Any]] {
            for call in toolCalls {
                if let name = call["name"] as? String, !name.isEmpty {
                    tools.append(name)
                }
            }
        }
        if let thoughts = msg["thoughts"] as? [Any], !thoughts.isEmpty {
            hadThinking = true
        }

        if extracted.texts.isEmpty && tools.isEmpty && !hadThinking { continue }
        turns.append(TranscriptTurn(
            timestamp: timestamp,
            role: role,
            textParts: extracted.texts,
            toolNames: tools,
            hadThinking: hadThinking
        ))
    }

    if turns.count > lastN {
        return Array(turns.suffix(lastN))
    }
    return turns
}

// MARK: - Discovery Registry

/// Aggregates multiple `SessionProvider` backends and resolves sessions by ID or project name.
public struct SessionDiscoveryRegistry: Sendable {
    public let providers: [any SessionProvider]

    public init(providers: [any SessionProvider]) {
        self.providers = providers
    }

    /// Default registry wiring Claude Code, Codex CLI, Cursor, and Gemini / Antigravity.
    public static func `default`(homeDirectory: String = NSHomeDirectory()) -> SessionDiscoveryRegistry {
        SessionDiscoveryRegistry(providers: [
            ClaudeCodeSessionProvider(homeDirectory: homeDirectory),
            CodexSessionProvider(homeDirectory: homeDirectory),
            CursorSessionProvider(homeDirectory: homeDirectory),
            GeminiSessionProvider(homeDirectory: homeDirectory),
        ])
    }

    public func activeProviders(filter providerFilter: String?) -> [any SessionProvider] {
        guard let raw = providerFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty,
              raw != "all" else {
            return providers
        }
        return providers.filter { $0.id.lowercased() == raw }
    }

    /// Discover sessions across all active providers.
    public func discoverAll(providerFilter: String? = nil) -> [DiscoveredSession] {
        activeProviders(filter: providerFilter).flatMap { $0.discoverSessions() }
    }

    /// Summarize session counts per provider (used by `seashell doctor`).
    public func providerSummaries() -> [(id: String, displayName: String, sessionCount: Int)] {
        providers.map { provider in
            (provider.id, provider.displayName, provider.discoverSessions().count)
        }
    }

    public func provider(for id: String) -> (any SessionProvider)? {
        providers.first { $0.id == id }
    }

    /// Fuzzy-match score against project label, optional title, and cwd.
    public static func fuzzyScore(query: String, session: DiscoveredSession) -> Int {
        let q = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return 0 }
        let qCompact = q.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "")
        let label = session.label.lowercased()
        let labelCompact = label.replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "")
        let title = (session.title ?? "").lowercased()
        let cwd = session.cwd.lowercased()

        if q == label { return 100 }
        if !qCompact.isEmpty && labelCompact == qCompact { return 90 }
        if label.hasPrefix(q) { return 85 }
        if label.contains(q) { return 75 }
        if !title.isEmpty && title.contains(q) { return 70 }
        if cwd.contains(q) { return 50 }
        return 0
    }

    /// Resolve a session by exact ID or prefix across active providers.
    public func resolveById(_ idOrPrefix: String, providerFilter: String? = nil) -> ResolvedSession? {
        let active = activeProviders(filter: providerFilter)
        // Prefer exact match before prefix match.
        for provider in active {
            for session in provider.discoverSessions() where session.id == idOrPrefix {
                return ResolvedSession(
                    session: session,
                    totalTurns: provider.countRecords(for: session),
                    usedPrimaryPointer: false
                )
            }
        }
        for provider in active {
            for session in provider.discoverSessions() where session.id.hasPrefix(idOrPrefix) {
                return ResolvedSession(
                    session: session,
                    totalTurns: provider.countRecords(for: session),
                    usedPrimaryPointer: false
                )
            }
        }
        return nil
    }

    /// Resolve a session by fuzzy project name across active providers.
    /// Honors `<cwd>/.seashell-inbox/primary-session.txt` when present.
    public func resolveByProject(_ query: String, providerFilter: String? = nil) -> ResolvedSession? {
        let active = activeProviders(filter: providerFilter)
        var candidates: [(score: Int, session: DiscoveredSession, provider: any SessionProvider)] = []

        for provider in active {
            for session in provider.discoverSessions() {
                if session.isArchived { continue }
                let score = Self.fuzzyScore(query: query, session: session)
                if score > 0 {
                    candidates.append((score, session, provider))
                }
            }
        }

        guard let topScore = candidates.map(\.score).max() else { return nil }
        let topMatches = candidates.filter { $0.score == topScore }

        // Check primary-session pointer on any top-matched project cwd.
        let uniqueCwds = Array(Set(topMatches.map(\.session.cwd).filter { !$0.isEmpty }))
        for cwd in uniqueCwds {
            if let primaryId = readPrimaryPointer(for: cwd),
               let pinned = topMatches.first(where: { $0.session.id == primaryId || $0.session.id.hasPrefix(primaryId) }) {
                return ResolvedSession(
                    session: pinned.session,
                    totalTurns: pinned.provider.countRecords(for: pinned.session),
                    usedPrimaryPointer: true
                )
            }
        }

        // Fallback: largest transcript among top matches (tie-break by most recent).
        guard let best = topMatches.max(by: { lhs, rhs in
            if lhs.session.sizeBytes != rhs.session.sizeBytes {
                return lhs.session.sizeBytes < rhs.session.sizeBytes
            }
            return lhs.session.lastModified < rhs.session.lastModified
        }) else {
            return nil
        }

        return ResolvedSession(
            session: best.session,
            totalTurns: best.provider.countRecords(for: best.session),
            usedPrimaryPointer: false
        )
    }

    public func parseTurns(for resolved: ResolvedSession, lastN: Int) -> [TranscriptTurn] {
        guard let provider = provider(for: resolved.session.providerId) else {
            return []
        }
        return provider.parseTurns(for: resolved.session, lastN: lastN)
    }
}

// MARK: - Rendering

private func formatTimestamp(_ iso: String) -> String {
    let parser = ISO8601DateFormatter()
    if let date = parser.date(from: iso) {
        let display = DateFormatter()
        display.dateFormat = "yyyy-MM-dd HH:mm 'UTC'"
        display.timeZone = TimeZone(identifier: "UTC")
        return display.string(from: date)
    }
    return iso
}

private func renderTurn(_ turn: TranscriptTurn, maxBodyChars: Int) -> String {
    var lines: [String] = []
    let ts = formatTimestamp(turn.timestamp)
    lines.append("[\(ts)] \(turn.role):")

    if turn.hadThinking {
        lines.append("    [thought]")
    }

    for part in turn.textParts {
        var body = part
        if body.count > maxBodyChars {
            let prefix = body.prefix(maxBodyChars)
            body = String(prefix) + "… (truncated, \(part.count - maxBodyChars) more chars)"
        }
        let indented = body
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "    \($0)" }
            .joined(separator: "\n")
        lines.append(indented)
    }

    if !turn.toolNames.isEmpty {
        let unique = Array(Set(turn.toolNames)).sorted()
        lines.append("    [used: \(unique.joined(separator: ", "))]")
    }

    return lines.joined(separator: "\n")
}

// MARK: - Tool Entry Point

/// Read the most recent N turns of an agent session transcript across supported providers.
/// Tier A — read-only.
func handleReadSessionTranscript(
    params: CallTool.Parameters,
    logger: Logger,
    registry: SessionDiscoveryRegistry = .default()
) async -> CallTool.Result {
    var lastN = 30
    var maxBodyChars = 800
    var projectQuery: String? = nil
    var sessionId: String? = nil
    var providerFilter: String? = nil

    if let arguments = params.arguments {
        if case .string(let s)? = arguments["project"], !s.isEmpty { projectQuery = s }
        if case .string(let s)? = arguments["session_id"], !s.isEmpty { sessionId = s }
        if case .string(let s)? = arguments["provider"], !s.isEmpty { providerFilter = s }
        if let n = intArgument(arguments, "last_n") {
            lastN = max(1, min(n, 200))
        }
        if let n = intArgument(arguments, "max_body_chars") {
            maxBodyChars = max(80, min(n, 5000))
        }
    }

    // Validate provider filter if specified
    if let filter = providerFilter, filter.lowercased() != "all",
       registry.activeProviders(filter: filter).isEmpty {
        let valid = registry.providers.map(\.id).joined(separator: ", ")
        return CallTool.Result(
            content: [.text("✗ Unknown provider '\(filter)'. Available providers: all, \(valid).")],
            isError: true
        )
    }

    // Resolve target session
    let resolved: ResolvedSession?
    if let sid = sessionId {
        resolved = registry.resolveById(sid, providerFilter: providerFilter)
    } else if let q = projectQuery {
        resolved = registry.resolveByProject(q, providerFilter: providerFilter)
    } else {
        return CallTool.Result(
            content: [.text("Missing required parameter: provide either `project` (project name) or `session_id`.")],
            isError: true
        )
    }

    guard let resolvedSession = resolved else {
        let target = sessionId ?? projectQuery ?? "(none)"
        return CallTool.Result(
            content: [.text("✗ No session matched '\(target)'. Try `seashell doctor` or `seashell-sessions list` to see available sessions.")],
            isError: true
        )
    }

    let turns = registry.parseTurns(for: resolvedSession, lastN: lastN)
    let session = resolvedSession.session
    let headerLabel = session.title.map { "\(session.label) — \($0)" } ?? session.label

    if turns.isEmpty {
        return CallTool.Result(
            content: [.text("📜 Session \(session.id.prefix(8)) [\(session.providerDisplayName)] — \(headerLabel)\n   No user/assistant turns found in transcript.")],
            isError: false
        )
    }

    let cwdDisplay = session.cwd.isEmpty ? "unknown" : session.cwd
    var output = "📜 Session \(session.id.prefix(8)) [\(session.providerDisplayName)] — \(headerLabel) (cwd: \(cwdDisplay))\n"
    output += "Showing last \(turns.count) turn\(turns.count == 1 ? "" : "s")"
    if resolvedSession.totalTurns > turns.count {
        output += " (of \(resolvedSession.totalTurns) total records)"
    }
    if resolvedSession.usedPrimaryPointer {
        output += "  ★ resolved via primary-session pointer"
    }
    output += "\n" + String(repeating: "─", count: 60) + "\n\n"
    output += turns.map { renderTurn($0, maxBodyChars: maxBodyChars) }.joined(separator: "\n\n")

    return CallTool.Result(content: [.text(output)], isError: false)
}
