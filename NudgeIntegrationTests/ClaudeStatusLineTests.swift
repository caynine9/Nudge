import Foundation
import XCTest

final class ClaudeStatusLineTests: XCTestCase {
    private var root: URL!
    private var target: HookInstallTarget!
    private var helper: URL!
    private var state: URL!
    private var backups: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nudge-statusline-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let home = root.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        target = ClaudeConfigurationResolver().target(explicitHome: home)
        helper = root.appendingPathComponent("App Support/NudgeBridge")
        state = root.appendingPathComponent("state", isDirectory: true)
        backups = root.appendingPathComponent("backups", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var installer: ClaudeStatusLineInstaller {
        ClaudeStatusLineInstaller(target: target, helperPath: helper, stateDirectory: state, backupDirectory: backups)
    }

    private func settings() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: target.file)) as! [String: Any]
    }

    private func write(_ object: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: target.file)
    }

    // MARK: Adapter

    private func sample(_ json: String) throws -> WireEnvelope {
        try ClaudeStatusLineAdapter().envelope(from: Data(json.utf8), now: Date(timeIntervalSince1970: 1_000))
    }

    func testAdapterKeepsOnlySessionAndUsageAndIgnoresEverythingElse() throws {
        let envelope = try sample("""
        {"session_id":"s1","session_name":"secret chat","cwd":"/Users/x/private","transcript_path":"/Users/x/t.jsonl",
         "cost":{"total_cost_usd":1.2},
         "rate_limits":{"five_hour":{"used_percentage":23.5,"resets_at":1738425600},
                        "seven_day":{"used_percentage":41.2,"resets_at":1738857600}}}
        """)
        XCTAssertEqual(envelope.event, .statusSample)
        XCTAssertEqual(envelope.usage?.fiveHour, WireUsageWindow(usedPercent: 24, resetsAtMilliseconds: 1_738_425_600_000))
        XCTAssertEqual(envelope.usage?.sevenDay?.usedPercent, 41)
        XCTAssertNil(envelope.sessionTitle)
        XCTAssertNil(envelope.projectLabel)
        let encoded = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
        for leaked in ["secret chat", "/Users/x", "total_cost"] { XCTAssertFalse(encoded.contains(leaked)) }
    }

    func testAdapterAcceptsOneWindowAndRejectsMissingOrInvalidUsage() throws {
        let one = try sample(#"{"session_id":"s","rate_limits":{"seven_day":{"used_percentage":5,"resets_at":1738857600}}}"#)
        XCTAssertNil(one.usage?.fiveHour)
        XCTAssertEqual(one.usage?.sevenDay?.usedPercent, 5)
        XCTAssertThrowsError(try sample(#"{"session_id":"s"}"#))
        XCTAssertThrowsError(try sample(#"{"session_id":"s","rate_limits":{}}"#))
        XCTAssertThrowsError(try sample(#"{"session_id":"s","rate_limits":{"five_hour":{"used_percentage":"high","resets_at":1}}}"#))
        XCTAssertThrowsError(try sample(#"{"rate_limits":{"five_hour":{"used_percentage":1,"resets_at":1738857600}}}"#))
        // Out-of-range percentages are clamped rather than rejected.
        let clamped = try sample(#"{"session_id":"s","rate_limits":{"five_hour":{"used_percentage":180,"resets_at":1738857600}}}"#)
        XCTAssertEqual(clamped.usage?.fiveHour?.usedPercent, 100)
    }

    func testWireRejectsUsageOnCodexAndOnNonSampleEvents() throws {
        let usage = WireUsage(fiveHour: WireUsageWindow(usedPercent: 1, resetsAtMilliseconds: 5), sevenDay: nil)
        let codex = WireEnvelope(schemaVersion: WireEnvelope.currentVersion, source: "codex", event: .statusSample,
                                 sessionID: "s", turnID: nil, observedAtMilliseconds: 1, projectLabel: nil,
                                 toolCallID: nil, tool: nil, usage: usage)
        XCTAssertThrowsError(try codex.validate())
        let misplaced = WireEnvelope(schemaVersion: WireEnvelope.claudeVersion, source: "claude", event: .sessionStart,
                                     sessionID: "s", turnID: nil, observedAtMilliseconds: 1, projectLabel: nil,
                                     toolCallID: nil, tool: nil, usage: usage)
        XCTAssertThrowsError(try misplaced.validate())
    }

    // MARK: Installer

    func testInstallIntoSettingsWithoutStatusLineAddsOwnedEntryAndPreservesTheRest() throws {
        try write(["model": "opus", "env": ["KEEP": "1"]])
        guard case .installed = installer.install() else { return XCTFail("expected install") }
        let root = try settings()
        XCTAssertEqual(root["model"] as? String, "opus")
        let line = try XCTUnwrap(root["statusLine"] as? [String: Any])
        XCTAssertTrue((line["command"] as? String)?.contains("--provider claude --statusline") == true)
        XCTAssertFalse((line["command"] as? String)?.contains("--chain-file") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.chainFile.path))
        XCTAssertEqual(installer.install(), .alreadyInstalled)
        XCTAssertTrue(installer.isInstalled())
    }

    func testForeignStatusLineIsChainedThenRestoredExactly() throws {
        let foreign: [String: Any] = ["type": "command", "command": "~/.claude/my-line.sh --fancy", "padding": 2]
        try write(["statusLine": foreign, "model": "opus"])
        guard case .installed = installer.install() else { return XCTFail("expected install") }
        let installed = try XCTUnwrap(try settings()["statusLine"] as? [String: Any])
        XCTAssertTrue((installed["command"] as? String)?.contains("--chain-file") == true)
        XCTAssertEqual(installed["padding"] as? Int, 2)
        XCTAssertEqual(ClaudeStatusLineChain.command(atPath: installer.chainFile.path), "~/.claude/my-line.sh --fancy")
        XCTAssertEqual(installer.install(), .alreadyInstalled)

        XCTAssertEqual(installer.uninstall(), .removed)
        let restored = try settings()
        XCTAssertTrue(NSDictionary(dictionary: restored["statusLine"] as! [String: Any]).isEqual(to: foreign))
        XCTAssertEqual(restored["model"] as? String, "opus")
        XCTAssertFalse(FileManager.default.fileExists(atPath: installer.chainFile.path))
        XCTAssertEqual(installer.uninstall(), .notInstalled)
    }

    func testUninstallWithoutPriorStatusLineRemovesTheKey() throws {
        try write(["model": "opus"])
        _ = installer.install()
        XCTAssertEqual(installer.uninstall(), .removed)
        XCTAssertNil(try settings()["statusLine"])
        XCTAssertEqual(try settings()["model"] as? String, "opus")
    }

    func testMalformedAndUnsupportedSettingsAreNeverChanged() throws {
        let bad = Data("{ not json".utf8)
        try bad.write(to: target.file)
        XCTAssertEqual(installer.install(), .malformedExistingConfig)
        XCTAssertEqual(try Data(contentsOf: target.file), bad)

        try write(["statusLine": "just a string"])
        let before = try Data(contentsOf: target.file)
        guard case .unsupportedConfiguration = installer.install() else { return XCTFail("expected unsupported") }
        XCTAssertEqual(try Data(contentsOf: target.file), before)

        try write(["statusLine": ["type": "other", "command": "x"]])
        let beforeType = try Data(contentsOf: target.file)
        guard case .unsupportedConfiguration = installer.install() else { return XCTFail("expected unsupported") }
        XCTAssertEqual(try Data(contentsOf: target.file), beforeType)
    }

    func testChainFileIsRefusedWhenWritableByOthers() throws {
        try write(["statusLine": ["type": "command", "command": "echo hi"]])
        _ = installer.install()
        XCTAssertNotNil(ClaudeStatusLineChain.command(atPath: installer.chainFile.path))
        chmod(installer.chainFile.path, 0o666)
        XCTAssertNil(ClaudeStatusLineChain.command(atPath: installer.chainFile.path))
    }

    // MARK: Snapshot expiry

    func testWindowsDisappearAfterTheirResetTime() {
        let now = Date()
        let snapshot = ClaudeUsageSnapshot(
            fiveHour: ClaudeUsageWindow(usedPercent: 90, resetsAt: now.addingTimeInterval(-1), observedAt: now),
            weekly: ClaudeUsageWindow(usedPercent: 10, resetsAt: now.addingTimeInterval(3_600), observedAt: now), observedAt: now)
        XCTAssertNil(snapshot.current(at: now)?.fiveHour)
        XCTAssertEqual(snapshot.current(at: now)?.weekly?.usedPercent, 10)
        XCTAssertNil(snapshot.current(at: now.addingTimeInterval(7_200)))
    }
}

final class ClaudeStatusLineIngressTests: XCTestCase {
    func testStatusSampleReachesUsageHandlerAndNeverCreatesASession() async throws {
        let envelope = try ClaudeStatusLineAdapter().envelope(from: Data(
            #"{"session_id":"s1","rate_limits":{"five_hour":{"used_percentage":12,"resets_at":1999999999}}}"#.utf8))
        let usage = expectation(description: "usage")
        let snapshots = SnapshotCounter()
        let ingress = CodexEventIngress(monitor: CodexEventMonitor(), onUsage: { received in
            XCTAssertEqual(received.usage?.fiveHour?.usedPercent, 12)
            usage.fulfill()
        }, onSnapshot: { _, _, _ in await snapshots.bump() })
        ingress.submit(envelope)
        await fulfillment(of: [usage], timeout: 2)
        let snapshot = await ingress.snapshotAfterPendingEvents()
        XCTAssertTrue(snapshot.activeSessions.isEmpty)
        let count = await snapshots.value
        XCTAssertEqual(count, 0)
    }
}

private actor SnapshotCounter {
    var value = 0
    func bump() { value += 1 }
}

final class ClaudeDesktopUsageReaderTests: XCTestCase {
    private var directory: URL!
    private var file: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("nudge-desktop-usage-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = directory.appendingPathComponent("plan-usage-history.json")
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func write(_ json: String) throws { try Data(json.utf8).write(to: file) }

    func testReadsNewestSampleAndNeverExposesTheOrganization() async throws {
        try write(#"{"version":1,"samples":[{"t":1700000100000,"org":"ORG-SECRET","u":{"fh":30,"sd":60}},{"t":1700000200000,"org":"ORG-SECRET","u":{"fh":31,"sd":61}},{"t":1700000000000,"org":"x","u":{"fh":1,"sd":2}}]}"#)
        let latest = await ClaudeDesktopUsageReader(file: file).latest()
        let sample = try XCTUnwrap(latest)
        XCTAssertEqual(sample.fiveHour, 31)
        XCTAssertEqual(sample.sevenDay, 61)
        XCTAssertEqual(sample.observedAt, Date(timeIntervalSince1970: 1_700_000_200))
        XCTAssertFalse(String(describing: sample).contains("ORG-SECRET"))
    }

    func testSecondsEpochMissingGarbageAndOutOfRangeYieldNothing() async throws {
        let reader = ClaudeDesktopUsageReader(file: file)
        let none = await reader.latest()
        XCTAssertNil(none)
        try write(#"{"samples":[{"t":1700000200,"org":"o","u":{"fh":5,"sd":6}}]}"#)
        let seconds = await reader.latest()
        XCTAssertEqual(seconds?.observedAt, Date(timeIntervalSince1970: 1_700_000_200))
        try write("not json at all, but longer")
        let garbage = await reader.latest()
        XCTAssertNil(garbage)
        try write(#"{"samples":[{"t":1700000200,"org":"o","u":{"fh":500,"sd":6}}]}"#)
        let range = await reader.latest()
        XCTAssertNil(range)
    }

    func testRefusesOversizedFiles() async throws {
        try write(String(repeating: " ", count: ClaudeDesktopUsageReader.maximumFileBytes + 1))
        let sample = await ClaudeDesktopUsageReader(file: file).latest()
        XCTAssertNil(sample)
    }

    func testWindowsWithoutResetTimeExpireByAge() {
        let now = Date()
        let fresh = ClaudeUsageWindow(usedPercent: 10, resetsAt: nil, observedAt: now.addingTimeInterval(-3_600))
        let old = ClaudeUsageWindow(usedPercent: 10, resetsAt: nil, observedAt: now.addingTimeInterval(-7 * 3_600))
        let snapshot = ClaudeUsageSnapshot(fiveHour: old, weekly: fresh, observedAt: now)
        XCTAssertNil(snapshot.current(at: now)?.fiveHour)
        XCTAssertEqual(snapshot.current(at: now)?.weekly?.usedPercent, 10)
    }
}
