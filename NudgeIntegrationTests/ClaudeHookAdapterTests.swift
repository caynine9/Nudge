import Foundation
import XCTest

final class ClaudeHookAdapterTests: XCTestCase {
    private let adapter = ClaudeHookAdapter()
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: Bundle(for: Self.self).resourceURL!.appendingPathComponent("Claude/\(name).json"))
    }

    func testFixturesNormalizeToClaudeEnvelopesAndNeverForwardPrivateText() throws {
        let cases: [(String, ClaudeHookEvent, CodexHookEvent)] = [
            ("SessionStart", .sessionStart, .sessionStart),
            ("UserPromptSubmit", .userPromptSubmit, .userPromptSubmit),
            ("PreToolUse-Bash", .preToolUse, .preToolUse),
            ("PostToolUse", .postToolUse, .postToolUse),
            ("PostToolUseFailure", .postToolUseFailure, .postToolUse),
            ("PermissionRequest", .permissionRequest, .permissionRequest),
            ("Notification-idle", .notification, .idlePrompt),
            ("Stop", .stop, .stop),
            ("StopFailure", .stopFailure, .stopFailure),
            ("Interrupt", .interrupt, .interrupt),
            ("SessionEnd", .sessionEnd, .sessionEnd)
        ]
        for (name, hook, expected) in cases {
            let envelope = try adapter.envelope(from: fixture(name), expectedEvent: hook, now: now)
            XCTAssertEqual(envelope.source, "claude", name)
            XCTAssertEqual(envelope.schemaVersion, WireEnvelope.claudeVersion, name)
            XCTAssertEqual(envelope.event, expected, name)
            XCTAssertEqual(envelope.sessionID, "claude-session-1", name)
            XCTAssertEqual(envelope.projectLabel, "sample-app", name)
            let wire = String(decoding: try WireCodec.encode(envelope).dropFirst(4), as: UTF8.self)
            for forbidden in ["SYNTHETIC_SECRET", "tool_input", "tool_response", "transcript", "prompt\":"] {
                XCTAssertFalse(wire.contains(forbidden), "\(name) leaked \(forbidden)")
            }
            if hook != .sessionStart && hook != .sessionEnd { XCTAssertEqual(envelope.turnID, "prompt-1", name) }
        }
    }

    func testPromptIDIsRequiredForTurnEventsButNotForSessionBoundaries() throws {
        let missing = #"{"hook_event_name":"UserPromptSubmit","session_id":"s"}"#
        XCTAssertThrowsError(try adapter.envelope(from: Data(missing.utf8), expectedEvent: .userPromptSubmit))
        let tool = #"{"hook_event_name":"PreToolUse","session_id":"s","tool_name":"Bash","tool_use_id":"t"}"#
        XCTAssertThrowsError(try adapter.envelope(from: Data(tool.utf8), expectedEvent: .preToolUse))
        XCTAssertNoThrow(try adapter.envelope(from: fixture("SessionStart"), expectedEvent: .sessionStart))
        XCTAssertNoThrow(try adapter.envelope(from: fixture("SessionEnd"), expectedEvent: .sessionEnd))
    }

    func testBashUsesSharedClassifierWithoutLeakingTheCommand() throws {
        let envelope = try adapter.envelope(from: fixture("PreToolUse-Bash"), expectedEvent: .preToolUse, now: now)
        XCTAssertEqual(envelope.tool?.summary, "Running Xcode tests")
        XCTAssertEqual(envelope.toolName, "Bash")
        XCTAssertEqual(envelope.toolCallID, "toolu_bash_1")
        XCTAssertNil(envelope.interaction)
    }

    func testToolCategoriesCoverClaudeToolNames() {
        XCTAssertEqual(ClaudeHookAdapter.activity(for: "Edit", input: nil).summary, "Editing files")
        XCTAssertEqual(ClaudeHookAdapter.activity(for: "Read", input: nil).summary, "Reading project files")
        XCTAssertEqual(ClaudeHookAdapter.activity(for: "Grep", input: nil).summary, "Searching project files")
        XCTAssertEqual(ClaudeHookAdapter.activity(for: "WebFetch", input: nil).category, .web)
        XCTAssertEqual(ClaudeHookAdapter.activity(for: "mcp__server__tool", input: nil).summary, "Using Claude tool")
    }

    func testAskUserQuestionBecomesAQuestionWithPreview() throws {
        let envelope = try adapter.envelope(from: fixture("PreToolUse-AskUserQuestion"), expectedEvent: .preToolUse, now: now)
        XCTAssertEqual(envelope.interaction?.kind, .question)
        XCTAssertEqual(envelope.interaction?.preview, "Which database should we use?")
        XCTAssertEqual(envelope.interaction?.toolCallID, "toolu_ask_1")
    }

    func testPermissionRequestHasNoToolUseIDAndGetsAStableDistinctIdentity() throws {
        let first = try adapter.envelope(from: fixture("PermissionRequest"), expectedEvent: .permissionRequest, now: now)
        let again = try adapter.envelope(from: fixture("PermissionRequest"), expectedEvent: .permissionRequest, now: now)
        XCTAssertEqual(first.interaction?.kind, .permission)
        XCTAssertNil(first.toolCallID)
        XCTAssertNil(first.interaction?.preview, "tool input must never become a preview")
        XCTAssertEqual(first.interaction?.id, again.interaction?.id, "duplicate hook invocations must dedupe")

        let other = Data(String(decoding: try fixture("PermissionRequest"), as: UTF8.self)
            .replacingOccurrences(of: "rm -rf", with: "rm -r").utf8)
        let different = try adapter.envelope(from: other, expectedEvent: .permissionRequest, now: now)
        XCTAssertNotEqual(first.interaction?.id, different.interaction?.id)
    }

    func testPermissionForAskUserQuestionIsIgnoredBecauseTheQuestionCardCoversIt() {
        let payload = #"{"hook_event_name":"PermissionRequest","session_id":"s","prompt_id":"p","tool_name":"AskUserQuestion","tool_input":{}}"#
        XCTAssertThrowsError(try adapter.envelope(from: Data(payload.utf8), expectedEvent: .permissionRequest)) {
            XCTAssertEqual($0 as? HookPayloadError, .ignoredEvent)
        }
    }

    func testOnlyIdlePromptNotificationsAreMirrored() throws {
        XCTAssertThrowsError(try adapter.envelope(from: fixture("Notification-permission"), expectedEvent: .notification)) {
            XCTAssertEqual($0 as? HookPayloadError, .ignoredEvent)
        }
        XCTAssertEqual(try adapter.envelope(from: fixture("Notification-idle"), expectedEvent: .notification).event, .idlePrompt)
    }

    func testRejectsWrongEventNameDuplicateKeysAndOversizedInput() throws {
        XCTAssertThrowsError(try adapter.envelope(from: fixture("Stop"), expectedEvent: .interrupt))
        let duplicate = #"{"hook_event_name":"Stop","session_id":"a","session_id":"b","prompt_id":"p"}"#
        XCTAssertThrowsError(try adapter.envelope(from: Data(duplicate.utf8), expectedEvent: .stop))
        XCTAssertThrowsError(try adapter.envelope(from: Data(repeating: 0x20, count: 1_048_577), expectedEvent: .stop))
        let longID = String(repeating: "x", count: 300)
        let oversized = #"{"hook_event_name":"SessionStart","session_id":"\#(longID)"}"#
        XCTAssertThrowsError(try adapter.envelope(from: Data(oversized.utf8), expectedEvent: .sessionStart))
    }

    func testHostHintIsWhitelistedAndAbsentWhenUnrecognized() throws {
        XCTAssertEqual(ClaudeHookAdapter.hostHint(environment: ["CLAUDE_CODE_ENTRYPOINT": "claude-desktop"]), "claude-desktop")
        XCTAssertEqual(ClaudeHookAdapter.hostHint(environment: ["CLAUDE_CODE_ENTRYPOINT": "cli", "TERM_PROGRAM": "iTerm.app"]), "terminal-iterm")
        XCTAssertEqual(ClaudeHookAdapter.hostHint(environment: ["TERM_PROGRAM": "vscode"]), "vscode")
        XCTAssertNil(ClaudeHookAdapter.hostHint(environment: ["TERM_PROGRAM": "SomethingElse"]))
        XCTAssertNil(ClaudeHookAdapter.hostHint(environment: [:]))
        let envelope = try adapter.envelope(from: fixture("SessionStart"), expectedEvent: .sessionStart,
                                            environment: ["CLAUDE_CODE_ENTRYPOINT": "claude-desktop"], now: now)
        XCTAssertEqual(envelope.hostHint, "claude-desktop")
    }

    // MARK: Wire validation

    func testWireAcceptsClaudeOnlyAtItsOwnVersionAndKeepsCodexStrict() throws {
        func envelope(source: String, version: Int, event: CodexHookEvent = .stop, hint: String? = nil) -> WireEnvelope {
            WireEnvelope(schemaVersion: version, source: source, event: event, sessionID: "s", turnID: "t",
                         observedAtMilliseconds: 1, projectLabel: nil, toolCallID: nil, tool: nil, hostHint: hint)
        }
        XCTAssertNoThrow(try envelope(source: "claude", version: WireEnvelope.claudeVersion).validate())
        XCTAssertThrowsError(try envelope(source: "claude", version: WireEnvelope.currentVersion).validate())
        XCTAssertThrowsError(try envelope(source: "other", version: 3).validate())
        XCTAssertThrowsError(try envelope(source: "codex", version: 3, event: .stopFailure).validate(),
                             "Codex must not accept Claude-only events")
        XCTAssertThrowsError(try envelope(source: "codex", version: 3, hint: "vscode").validate())
        XCTAssertThrowsError(try envelope(source: "claude", version: 4, hint: "evil").validate())
        let encoded = try WireCodec.encode(envelope(source: "claude", version: 4, hint: "vscode"))
        XCTAssertEqual(try WireCodec.decode(encoded.dropFirst(4)).hostHint, "vscode")
    }

    // MARK: Bridge subprocess

    func testClaudeBridgeStaysSilentAndFastWhenNudgeIsNotListening() throws {
        let directory = URL(fileURLWithPath: "/tmp/nudge-c-\(UUID().uuidString.prefix(7))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for event in ["UserPromptSubmit", "SessionStart", "Stop"] {
            let (status, output, elapsed) = try runClaudeBridge(event: event, input: fixture(event),
                                                               socketPath: directory.appendingPathComponent("e.sock").path)
            XCTAssertEqual(status, EXIT_SUCCESS, event)
            XCTAssertTrue(output.isEmpty, "\(event) must not write stdout: Claude injects it into the model context")
            XCTAssertLessThan(elapsed, 2, event)
        }
    }

    func testClaudeBridgeForwardsOneClaudeEnvelopeToTheListener() throws {
        let directory = URL(fileURLWithPath: "/tmp/nudge-c-\(UUID().uuidString.prefix(7))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let received = expectation(description: "claude envelope received")
        let capture = EnvelopeBox()
        let server = NudgeSocketServer(path: directory.appendingPathComponent("e.sock").path) { envelope in
            capture.set(envelope)
            received.fulfill()
        }
        try server.start()
        defer { server.stop() }
        let (status, output, _) = try runClaudeBridge(event: "UserPromptSubmit", input: fixture("UserPromptSubmit"),
                                                      socketPath: directory.appendingPathComponent("e.sock").path)
        XCTAssertEqual(status, EXIT_SUCCESS)
        XCTAssertTrue(output.isEmpty)
        wait(for: [received], timeout: 3)
        XCTAssertEqual(capture.value?.source, "claude")
        XCTAssertEqual(capture.value?.turnID, "prompt-1")
    }

    private func runClaudeBridge(event: String, input: Data, socketPath: String) throws -> (Int32, Data, TimeInterval) {
        let executable = Bundle(for: Self.self).bundleURL.appendingPathComponent("Contents/MacOS/NudgeBridge")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw NSError(domain: "NudgeIntegrationTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "NudgeBridge test executable is missing."])
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--provider", "claude", "--event", event]
        process.environment = ProcessInfo.processInfo.environment.merging(["NUDGE_TEST_SOCKET_PATH": socketPath]) { _, new in new }
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let started = Date()
        try process.run()
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: watchdog)
        defer { watchdog.cancel() }
        stdin.fileHandleForWriting.write(input)
        stdin.fileHandleForWriting.closeFile()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, output, Date().timeIntervalSince(started))
    }
}

private final class EnvelopeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var envelope: WireEnvelope?
    func set(_ value: WireEnvelope) { lock.lock(); envelope = value; lock.unlock() }
    var value: WireEnvelope? { lock.lock(); defer { lock.unlock() }; return envelope }
}
