import Foundation
import XCTest

final class ClaudeMonitorTests: XCTestCase {
    private let origin = Date(timeIntervalSince1970: 1_700_000_000)
    private var clock: UInt64 = 1_000

    private func claude(_ event: CodexHookEvent, session: String = "c1", turn: String? = "p1", at offset: TimeInterval,
                        toolID: String? = nil, toolName: String? = nil, project: String? = nil,
                        interaction: WireInteraction? = nil, hint: String? = nil) -> WireEnvelope {
        let isTool = event == .preToolUse || event == .postToolUse
        return WireEnvelope(
            schemaVersion: WireEnvelope.claudeVersion, source: "claude", event: event, sessionID: session, turnID: turn,
            observedAtMilliseconds: Int64((origin.timeIntervalSince1970 + offset) * 1_000), projectLabel: project,
            toolCallID: toolID,
            tool: event == .preToolUse ? ClaudeHookAdapter.activity(for: toolName ?? "Bash", input: nil) : nil,
            toolName: isTool || event == .permissionRequest ? (toolName ?? "Bash") : nil,
            interaction: interaction, hostHint: hint)
    }

    private func consume(_ monitor: CodexEventMonitor, _ envelope: WireEnvelope, at offset: TimeInterval) async -> ActivityMonitorSnapshot {
        clock += 5_000_000_000 // separate events by more than the duplicate window
        return await monitor.consume(envelope, now: origin.addingTimeInterval(offset), monotonicNow: clock)
    }

    func testClaudeTurnRunsToCompletionOnceAndCarriesProviderAndHost() async {
        let monitor = CodexEventMonitor()
        var snapshot = await consume(monitor, claude(.sessionStart, turn: nil, at: 0, project: "sample-app", hint: "claude-desktop"), at: 0)
        snapshot = await consume(monitor, claude(.userPromptSubmit, at: 1), at: 1)
        XCTAssertEqual(snapshot.focused.phase, .thinking)
        XCTAssertEqual(snapshot.focused.provider, .claude)
        XCTAssertEqual(snapshot.focused.hostHint, "claude-desktop")
        XCTAssertEqual(snapshot.focused.sessionID, "claude:c1")
        XCTAssertEqual(snapshot.focused.projectLabel, "sample-app")
        snapshot = await consume(monitor, claude(.preToolUse, at: 2, toolID: "t1"), at: 2)
        XCTAssertEqual(snapshot.focused.phase, .toolUse)
        XCTAssertEqual(snapshot.focused.detail, "Running command")
        snapshot = await consume(monitor, claude(.postToolUse, at: 3, toolID: "t1"), at: 3)
        XCTAssertEqual(snapshot.focused.phase, .thinking)
        snapshot = await consume(monitor, claude(.stop, at: 4), at: 4)
        XCTAssertEqual(snapshot.focused.phase, .completed)
        let repeated = await consume(monitor, claude(.stop, at: 5), at: 5)
        XCTAssertEqual(repeated.focused, snapshot.focused, "a repeated Stop must not change state")
    }

    func testSameRawSessionIDFromCodexAndClaudeNeverCollides() async {
        let monitor = CodexEventMonitor()
        let codex = WireEnvelope(schemaVersion: WireEnvelope.currentVersion, source: "codex", event: .userPromptSubmit,
                                 sessionID: "shared", turnID: "t", observedAtMilliseconds: Int64(origin.timeIntervalSince1970 * 1_000),
                                 projectLabel: "codex-project", toolCallID: nil, tool: nil)
        _ = await consume(monitor, codex, at: 0)
        let snapshot = await consume(monitor, claude(.userPromptSubmit, session: "shared", at: 1, project: "claude-project"), at: 1)
        XCTAssertEqual(Set(snapshot.activeSessions.map(\.sessionID)), ["shared", "claude:shared"])
        XCTAssertEqual(Set(snapshot.activeSessions.map(\.provider)), [.codex, .claude])
    }

    func testStopFailureIsAFailureNotACompletionAndLateStopIsIgnored() async {
        let monitor = CodexEventMonitor()
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        let failed = await consume(monitor, claude(.stopFailure, at: 1), at: 1)
        XCTAssertEqual(failed.focused.phase, .failed)
        let late = await consume(monitor, claude(.stop, at: 2), at: 2)
        XCTAssertEqual(late.focused.phase, .failed, "a failed turn must not be reported as completed afterwards")
    }

    func testIdleNoticeOnlyClosesAQuietlyThinkingTurn() async {
        // Quietly thinking: becomes interrupted.
        var monitor = CodexEventMonitor()
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        var snapshot = await consume(monitor, claude(.idlePrompt, at: 1), at: 1)
        XCTAssertEqual(snapshot.focused.phase, .interrupted)

        // A running tool is never closed by an idle notice.
        monitor = CodexEventMonitor()
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        _ = await consume(monitor, claude(.preToolUse, at: 1, toolID: "t"), at: 1)
        snapshot = await consume(monitor, claude(.idlePrompt, at: 2), at: 2)
        XCTAssertEqual(snapshot.focused.phase, .toolUse)

        // A completed turn stays completed.
        monitor = CodexEventMonitor()
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        _ = await consume(monitor, claude(.stop, at: 1), at: 1)
        snapshot = await consume(monitor, claude(.idlePrompt, at: 2), at: 2)
        XCTAssertEqual(snapshot.focused.phase, .completed)

        // An unanswered question stays pending.
        monitor = CodexEventMonitor()
        let question = WireInteraction(id: "q1", kind: .question, toolCallID: "ask", toolName: "AskUserQuestion", preview: "Which?")
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        _ = await consume(monitor, claude(.preToolUse, at: 1, toolID: "ask", toolName: "AskUserQuestion", interaction: question), at: 1)
        snapshot = await consume(monitor, claude(.idlePrompt, at: 2), at: 2)
        XCTAssertEqual(snapshot.focused.phase, .waitingInput)
    }

    func testSessionEndNeverCreatesAPhantomSessionButEndsAKnownOne() async {
        var monitor = CodexEventMonitor()
        var snapshot = await consume(monitor, claude(.sessionEnd, session: "ghost", turn: nil, at: 0), at: 0)
        XCTAssertTrue(snapshot.activeSessions.isEmpty)
        XCTAssertEqual(snapshot.focused, .empty)

        monitor = CodexEventMonitor()
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        _ = await consume(monitor, claude(.preToolUse, at: 1, toolID: "t"), at: 1)
        snapshot = await consume(monitor, claude(.sessionEnd, turn: nil, at: 2), at: 2)
        XCTAssertTrue(snapshot.activeSessions.isEmpty, "an ended session must not stay active")
    }

    func testPermissionWithoutToolUseIDIsMirroredAndResolvedByTheToolFinishing() async {
        let monitor = CodexEventMonitor()
        let permission = WireInteraction(id: "perm-1", kind: .permission, toolCallID: nil, toolName: "Bash", preview: nil)
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        _ = await consume(monitor, claude(.preToolUse, at: 1, toolID: "t1"), at: 1)
        var snapshot = await consume(monitor, claude(.permissionRequest, at: 2, toolName: "Bash", interaction: permission), at: 2)
        XCTAssertEqual(snapshot.focused.phase, .waitingPermission)
        XCTAssertEqual(snapshot.focused.detail, "Claude needs permission.")
        snapshot = await consume(monitor, claude(.postToolUse, at: 3, toolID: "t1"), at: 3)
        XCTAssertEqual(snapshot.focused.phase, .thinking, "tool progress must clear the stale card")
        XCTAssertTrue(snapshot.focused.pendingInteractions.isEmpty)
    }

    func testPermissionStaysPendingUntilRealProgressNotJustTime() async {
        let monitor = CodexEventMonitor()
        let permission = WireInteraction(id: "perm-2", kind: .permission, toolCallID: nil, toolName: "Bash", preview: nil)
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        _ = await consume(monitor, claude(.permissionRequest, at: 1, toolName: "Bash", interaction: permission), at: 1)
        let later = await monitor.currentSnapshot(now: origin.addingTimeInterval(60 * 20))
        XCTAssertEqual(later.focused.phase, .waitingPermission)
    }

    func testAskUserQuestionIsResolvedByItsOwnToolFinishing() async {
        let monitor = CodexEventMonitor()
        let question = WireInteraction(id: "q9", kind: .question, toolCallID: "ask", toolName: "AskUserQuestion", preview: "Which?")
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        var snapshot = await consume(monitor, claude(.preToolUse, at: 1, toolID: "ask", toolName: "AskUserQuestion", interaction: question), at: 1)
        XCTAssertEqual(snapshot.focused.phase, .waitingInput)
        XCTAssertEqual(snapshot.focused.detail, "Claude has a question.")
        snapshot = await consume(monitor, claude(.postToolUse, at: 2, toolID: "ask", toolName: "AskUserQuestion"), at: 2)
        XCTAssertNotEqual(snapshot.focused.phase, .waitingInput)
    }

    func testInterruptIsDistinctFromSuccess() async {
        let monitor = CodexEventMonitor()
        _ = await consume(monitor, claude(.userPromptSubmit, at: 0), at: 0)
        let snapshot = await consume(monitor, claude(.interrupt, at: 1), at: 1)
        XCTAssertEqual(snapshot.focused.phase, .interrupted)
    }
}
