import Foundation
import XCTest

final class ClaudeTitleReaderTests: XCTestCase {
    private var root: URL!
    private var desktop: URL!
    private var home: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nudge-titles-\(UUID().uuidString.prefix(8))", isDirectory: true)
        desktop = root.appendingPathComponent("desktop/org/account", isDirectory: true)
        home = root.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: desktop, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("projects/-tmp-sample"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { if let root { try? FileManager.default.removeItem(at: root) } }

    private var reader: ClaudeTitleReader { ClaudeTitleReader(desktopRoot: root.appendingPathComponent("desktop")) }

    private func writeDesktop(_ name: String = "local_1.json", session: String, title: String?,
                              archived: Bool = false, folder: URL? = nil) throws {
        var object: [String: Any] = ["cliSessionId": session, "isArchived": archived,
                                     "postTurnSummary": "SYNTHETIC_SECRET", "lastPrompt": "SYNTHETIC_SECRET"]
        if let title { object["title"] = title }
        let directory = folder ?? desktop!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: directory.appendingPathComponent(name))
    }

    private func writeTranscript(session: String, lines: [String]) throws {
        let url = home.appendingPathComponent("projects/-tmp-sample/\(session).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    func testDesktopRecordGivesTheSidebarTitle() async throws {
        try writeDesktop(session: "sess-1", title: "Add Claude provider")
        let result = await reader.title(for: "sess-1", claudeHome: home)
        XCTAssertEqual(result, ClaudeSessionTitle(title: "Add Claude provider", source: .desktop))
    }

    func testArchivedDeletedAndMismatchedDesktopRecordsAreIgnored() async throws {
        try writeDesktop("local_a.json", session: "sess-a", title: "Archived", archived: true)
        try writeDesktop("local_b.json", session: "sess-b", title: "Gone",
                         folder: desktop.appendingPathComponent("deleted_xyz"))
        let r = reader
        let archived = await r.title(for: "sess-a", claudeHome: home)
        let deleted = await r.title(for: "sess-b", claudeHome: home)
        let unknown = await r.title(for: "sess-missing", claudeHome: home)
        XCTAssertNil(archived)
        XCTAssertNil(deleted)
        XCTAssertNil(unknown)
    }

    func testTranscriptCustomTitleBeatsAITitleAndLastRecordWins() async throws {
        try writeTranscript(session: "sess-2", lines: [
            #"{"type":"user","message":{"content":"SYNTHETIC_SECRET"}}"#,
            #"{"type":"ai-title","aiTitle":"Generated one","sessionId":"sess-2"}"#,
            #"{"type":"custom-title","customTitle":"First custom","sessionId":"sess-2"}"#,
            #"{"type":"ai-title","aiTitle":"Generated two","sessionId":"sess-2"}"#,
            #"{"type":"custom-title","customTitle":"Second custom","sessionId":"sess-2"}"#,
            "not json {"
        ])
        let result = await reader.title(for: "sess-2", claudeHome: home)
        XCTAssertEqual(result, ClaudeSessionTitle(title: "Second custom", source: .transcript))
    }

    func testTranscriptFallsBackToAITitleAndDesktopWinsOverTranscript() async throws {
        try writeTranscript(session: "sess-3", lines: [#"{"type":"ai-title","aiTitle":"Only generated"}"#])
        let generated = await reader.title(for: "sess-3", claudeHome: home)
        XCTAssertEqual(generated?.title, "Only generated")
        try writeDesktop(session: "sess-3", title: "Sidebar name")
        let both = await reader.title(for: "sess-3", claudeHome: home, forceRefresh: true)
        XCTAssertEqual(both, ClaudeSessionTitle(title: "Sidebar name", source: .desktop))
    }

    func testOnlyTheBoundedTailIsReadAndPartialFirstLineIsSkipped() async throws {
        let filler = String(repeating: "x", count: 1_000)
        var lines = [#"{"type":"custom-title","customTitle":"Too old"}"#]
        lines += Array(repeating: #"{"type":"assistant","text":"\#(filler)"}"#,
                       count: (ClaudeTitleReader.maximumTranscriptTailBytes / 1_000) + 20)
        try writeTranscript(session: "sess-4", lines: lines)
        let old = await reader.title(for: "sess-4", claudeHome: home)
        XCTAssertNil(old, "a title outside the tail window is not found")
        try writeTranscript(session: "sess-4", lines: lines + [#"{"type":"custom-title","customTitle":"Recent"}"#])
        let recent = await reader.title(for: "sess-4", claudeHome: home)
        XCTAssertEqual(recent?.title, "Recent")
    }

    func testUnsafeSessionIDsNeverTouchTheFilesystem() async throws {
        try writeTranscript(session: "legit", lines: [#"{"type":"custom-title","customTitle":"Nope"}"#])
        let r = reader
        for bad in ["../legit", "a/b", "", "legit\u{0}", String(repeating: "a", count: 200)] {
            let result = await r.title(for: bad, claudeHome: home)
            XCTAssertNil(result, bad)
        }
        XCTAssertFalse(ClaudeTitleReader.isSafeSessionID("../x"))
        XCTAssertTrue(ClaudeTitleReader.isSafeSessionID("5d379d69-9812-424c-bf8b-b7d7f985c193"))
    }

    func testTitlesAreSanitizedAndNeverContainOtherRecordContent() async throws {
        let long = String(repeating: "é", count: 200)
        try writeDesktop(session: "sess-5", title: "  Line\u{1}One \(long) ")
        let result = await reader.title(for: "sess-5", claudeHome: home)
        let title = try XCTUnwrap(result?.title)
        XCTAssertLessThanOrEqual(title.utf8.count, WireEnvelope.maximumTitleBytes)
        XCTAssertTrue(title.hasPrefix("LineOne"))
        XCTAssertFalse(title.contains("SYNTHETIC_SECRET"))
    }

    func testMissingRootsAndGarbageFilesFailQuietly() async throws {
        try Data("garbage".utf8).write(to: desktop.appendingPathComponent("local_bad.json"))
        let missing = ClaudeTitleReader(desktopRoot: root.appendingPathComponent("nope"))
        let a = await missing.title(for: "x", claudeHome: root.appendingPathComponent("nohome"))
        let b = await reader.title(for: "x", claudeHome: home)
        XCTAssertNil(a)
        XCTAssertNil(b)
    }

    func testChangedFileIsReReadAfterItsStampChanges() async throws {
        try writeDesktop(session: "sess-6", title: "Before")
        let r = reader
        let first = await r.title(for: "sess-6", claudeHome: home)
        XCTAssertEqual(first?.title, "Before")
        try await Task.sleep(for: .milliseconds(1_100))
        try writeDesktop(session: "sess-6", title: "After renamed")
        let second = await r.title(for: "sess-6", claudeHome: home)
        XCTAssertEqual(second?.title, "After renamed")
    }

    // MARK: Hook session_title

    func testHookSessionTitleIsTrimmedAndOnlyForClaude() throws {
        XCTAssertEqual(ClaudeHookAdapter.sessionTitle("  My chat\n"), "My chat")
        XCTAssertNil(ClaudeHookAdapter.sessionTitle(""))
        XCTAssertNil(ClaudeHookAdapter.sessionTitle(42))
        let envelope = WireEnvelope(schemaVersion: WireEnvelope.claudeVersion, source: "claude", event: .sessionStart,
                                    sessionID: "s", turnID: nil, observedAtMilliseconds: 1, projectLabel: nil,
                                    toolCallID: nil, tool: nil, sessionTitle: "My chat")
        XCTAssertNoThrow(try envelope.validate())
        let codex = WireEnvelope(schemaVersion: WireEnvelope.currentVersion, source: "codex", event: .sessionStart,
                                 sessionID: "s", turnID: nil, observedAtMilliseconds: 1, projectLabel: nil,
                                 toolCallID: nil, tool: nil, sessionTitle: "My chat")
        XCTAssertThrowsError(try codex.validate())
        let bad = WireEnvelope(schemaVersion: WireEnvelope.claudeVersion, source: "claude", event: .sessionStart,
                               sessionID: "s", turnID: nil, observedAtMilliseconds: 1, projectLabel: nil,
                               toolCallID: nil, tool: nil, sessionTitle: String(repeating: "a", count: 121))
        XCTAssertThrowsError(try bad.validate())
    }

    func testSessionTitleFromHookReachesTheSnapshotWithoutReplayingEvents() async throws {
        let monitor = CodexEventMonitor()
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        func env(_ event: CodexHookEvent, title: String?, at offset: TimeInterval) -> WireEnvelope {
            WireEnvelope(schemaVersion: WireEnvelope.claudeVersion, source: "claude", event: event, sessionID: "c9",
                         turnID: event == .sessionStart ? nil : "p1",
                         observedAtMilliseconds: Int64((origin.timeIntervalSince1970 + offset) * 1_000),
                         projectLabel: "sample-app", toolCallID: nil, tool: nil, sessionTitle: title)
        }
        _ = await monitor.consume(env(.sessionStart, title: nil, at: 0), now: origin, monotonicNow: 1_000_000_000)
        let snapshot = await monitor.consume(env(.userPromptSubmit, title: "Named chat", at: 1),
                                             now: origin.addingTimeInterval(1), monotonicNow: 6_000_000_000)
        XCTAssertEqual(snapshot.focused.titleHint, "Named chat")
        XCTAssertEqual(snapshot.focused.sessionID, "claude:c9")
    }
}
