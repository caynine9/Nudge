import Darwin
import Foundation
import XCTest

final class ClaudeHookInstallerTests: XCTestCase {
    private var root: URL!
    private var target: HookInstallTarget!
    private var helper: URL!
    private var backups: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nudge-claude-installer-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let home = root.appendingPathComponent("claude-home", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        target = ClaudeConfigurationResolver().target(explicitHome: home)
        helper = root.appendingPathComponent("Applications/Nudge's Build/NudgeBridge")
        backups = root.appendingPathComponent("backups", isDirectory: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    private var installer: CodexHookInstaller {
        CodexHookInstaller(claudeTarget: target, helperPath: helper, backupDirectory: backups)
    }

    private func json(_ url: URL) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }

    func testInstallRegistersEveryClaudeEventAndPreservesUnrelatedSettingsAndForeignHooks() throws {
        let foreign: [String: Any] = ["type": "command", "command": "printf foreign", "timeout": 5]
        let initial: [String: Any] = [
            "model": "opus", "permissions": ["allow": ["Bash(ls:*)"], "deny": []], "env": ["KEEP": "1"],
            "hooks": ["PreToolUse": [["matcher": "Bash", "hooks": [foreign]]],
                      "FileChanged": [["matcher": ".envrc", "hooks": [foreign]]]]
        ]
        let original = try JSONSerialization.data(withJSONObject: initial, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8)
        try original.write(to: target.file)

        guard case let .installed(backupPath) = installer.install() else { return XCTFail("install failed") }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: backupPath!)), original)
        XCTAssertTrue(URL(fileURLWithPath: backupPath!).lastPathComponent.hasPrefix("hooks-claude-"))

        let updated = try json(target.file)
        XCTAssertEqual(updated["model"] as? String, "opus")
        XCTAssertEqual((updated["env"] as? [String: String]), ["KEEP": "1"])
        XCTAssertNotNil(updated["permissions"])
        let hooks = updated["hooks"] as! [String: [[String: Any]]]
        XCTAssertEqual(Set(hooks.keys), Set(ClaudeHookEvent.allCases.map(\.rawValue)).union(["FileChanged"]))
        let preGroups = hooks["PreToolUse"]!
        XCTAssertEqual(preGroups.count, 2)
        XCTAssertEqual(preGroups[0]["matcher"] as? String, "Bash")
        XCTAssertEqual((preGroups[0]["hooks"] as? [[String: Any]])?.first?["command"] as? String, "printf foreign")
        let owned = (preGroups[1]["hooks"] as! [[String: Any]])[0]
        XCTAssertEqual(owned["command"] as? String, "'\(helper.path.replacingOccurrences(of: "'", with: "'\"'\"'"))' --provider claude --event PreToolUse")
        XCTAssertEqual(owned["timeout"] as? Int, 1)
        XCTAssertEqual(hooks["FileChanged"]?.count, 1)
    }

    func testInstallIsIdempotentAndDoesNotRewriteTheFile() throws {
        XCTAssertNoThrow(try Data("{}".utf8).write(to: target.file))
        guard case .installed = installer.install() else { return XCTFail("first install") }
        let afterFirst = try Data(contentsOf: target.file)
        XCTAssertEqual(installer.install(), .alreadyInstalled)
        XCTAssertEqual(try Data(contentsOf: target.file), afterFirst)
    }

    func testDuplicateOwnedEntriesCollapseToOneWhileForeignEntriesStay() throws {
        guard case .installed = installer.install() else { return XCTFail("install") }
        var root = try json(target.file)
        var hooks = root["hooks"] as! [String: [[String: Any]]]
        let foreign: [String: Any] = ["hooks": [["type": "command", "command": "printf foreign"]]]
        hooks["Stop"] = hooks["Stop"]! + hooks["Stop"]! + [foreign]
        root["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]).write(to: target.file)
        guard case .installed = installer.install() else { return XCTFail("repair") }
        let stop = (try json(target.file)["hooks"] as! [String: [[String: Any]]])["Stop"]!
        XCTAssertEqual(stop.count, 2)
        let commands = stop.flatMap { ($0["hooks"] as! [[String: Any]]).compactMap { $0["command"] as? String } }
        XCTAssertEqual(commands.filter { $0.contains("--provider claude") }.count, 1)
        XCTAssertTrue(commands.contains("printf foreign"))
    }

    func testMalformedDuplicateKeyAndWrongShapeConfigsAreNeverModified() throws {
        for bytes in ["{ not json", #"{"hooks":{},"hooks":{}}"#, "[1,2]"] {
            let data = Data(bytes.utf8)
            try data.write(to: target.file)
            XCTAssertEqual(installer.install(), .malformedExistingConfig, bytes)
            XCTAssertEqual(try Data(contentsOf: target.file), data, bytes)
        }
        let unsupported = Data(#"{"hooks":{"Stop":"nope"}}"#.utf8)
        try unsupported.write(to: target.file)
        guard case .unsupportedConfiguration = installer.install() else { return XCTFail("shape") }
        XCTAssertEqual(try Data(contentsOf: target.file), unsupported)
        XCTAssertFalse(FileManager.default.fileExists(atPath: backups.path), "no backup for a refused write")
    }

    func testUninstallRemovesOnlyOwnedEntriesAndDropsAnEmptyHooksKey() throws {
        let foreign: [String: Any] = ["type": "command", "command": "printf foreign"]
        try JSONSerialization.data(withJSONObject: ["model": "opus", "hooks": ["Stop": [["hooks": [foreign]]]]])
            .write(to: target.file)
        guard case .installed = installer.install() else { return XCTFail("install") }
        XCTAssertEqual(installer.uninstall(), .removed)
        let afterForeign = try json(target.file)
        XCTAssertEqual(afterForeign["model"] as? String, "opus")
        let stop = (afterForeign["hooks"] as! [String: [[String: Any]]])["Stop"]!
        XCTAssertEqual(stop.count, 1)
        XCTAssertEqual(Set((afterForeign["hooks"] as! [String: Any]).keys), ["Stop"])

        // With nothing foreign left, the hooks key disappears entirely.
        try Data(#"{"model":"opus"}"#.utf8).write(to: target.file)
        guard case .installed = installer.install() else { return XCTFail("reinstall") }
        XCTAssertEqual(installer.uninstall(), .removed)
        let cleaned = try json(target.file)
        XCTAssertNil(cleaned["hooks"])
        XCTAssertEqual(cleaned["model"] as? String, "opus")
        XCTAssertEqual(installer.uninstall(), .notInstalled)
    }

    func testClaudeInstallNeverTouchesCodexHandlersWithTheSameHelper() throws {
        let codexHome = root.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let codexTarget = CodexConfigurationTarget(host: .cli, codexHome: codexHome, confidence: "test")
        let codex = CodexHookInstaller(target: codexTarget, helperPath: helper, backupDirectory: backups)
        guard case .installed = codex.install() else { return XCTFail("codex install") }
        let hooks = try json(codexTarget.hooksFile)["hooks"] as! [String: Any]
        XCTAssertEqual(Set(hooks.keys), Set(CodexHookEvent.codexInstallable.map(\.rawValue)),
                       "Codex hooks.json must keep exactly its original seven events")
        XCTAssertFalse(hooks.keys.contains("StopFailure") || hooks.keys.contains("SessionEnd"))
        let codexBytes = try Data(contentsOf: codexTarget.hooksFile)
        guard case .installed = installer.install() else { return XCTFail("claude install") }
        XCTAssertEqual(try Data(contentsOf: codexTarget.hooksFile), codexBytes)
        // Removing Claude hooks leaves the Codex-owned file valid and installed.
        XCTAssertEqual(installer.uninstall(), .removed)
        XCTAssertEqual(codex.install(), .alreadyInstalled)
    }

    func testResolverHonorsExplicitFolderAndRejectsRelativeOrMissingEnvironment() throws {
        let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
        let resolver = ClaudeConfigurationResolver()
        let fallback = resolver.target(environment: [:], homeDirectory: home)
        XCTAssertEqual(fallback.file.path, "/Users/example/.claude/settings.json")
        XCTAssertNil(fallback.resolutionIssue)
        XCTAssertNotNil(resolver.target(environment: ["CLAUDE_CONFIG_DIR": "relative/dir"], homeDirectory: home).resolutionIssue)
        XCTAssertNotNil(resolver.target(environment: ["CLAUDE_CONFIG_DIR": "/nonexistent/nudge-test"], homeDirectory: home).resolutionIssue)
        let custom = resolver.target(environment: ["CLAUDE_CONFIG_DIR": root.path], homeDirectory: home)
        XCTAssertNil(custom.resolutionIssue)
        XCTAssertTrue(custom.confidence.contains("unverified"))
        XCTAssertEqual(resolver.target(homeDirectory: home, explicitHome: root).confidence, "user-selected")
    }
}
