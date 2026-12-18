import CryptoKit
import Foundation

/// Hook names Claude Code sends in `hook_event_name`. These are the exact events Nudge registers.
enum ClaudeHookEvent: String, CaseIterable, Sendable {
    case sessionStart = "SessionStart"
    case userPromptSubmit = "UserPromptSubmit"
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case postToolUseFailure = "PostToolUseFailure"
    case permissionRequest = "PermissionRequest"
    case notification = "Notification"
    case stop = "Stop"
    case stopFailure = "StopFailure"
    case interrupt = "Interrupt"
    case sessionEnd = "SessionEnd"
}

/// Normalizes Claude Code hook payloads into the versioned wire envelope.
///
/// Privacy: prompts, tool responses, tool input (beyond a fixed category or a redacted
/// question preview), and assistant messages are never read into the envelope.
struct ClaudeHookAdapter {
    static let askUserQuestionTool = "AskUserQuestion"

    func envelope(from data: Data, expectedEvent: ClaudeHookEvent,
                  environment: [String: String] = ProcessInfo.processInfo.environment,
                  now: Date = Date()) throws -> WireEnvelope {
        guard data.count <= 1024 * 1024 else { throw HookPayloadError.inputTooLarge }
        guard try !StrictJSONValidator.hasDuplicateObjectKeys(data) else { throw HookPayloadError.invalidShape }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HookPayloadError.invalidShape
        }
        guard object["hook_event_name"] as? String == expectedEvent.rawValue,
              let sessionID = Self.boundedString(object["session_id"], maximumBytes: WireEnvelope.maximumIdentifierBytes) else {
            throw HookPayloadError.missingIdentity
        }
        // Claude has no turn identifier; each user prompt carries a stable `prompt_id`.
        let turnID = Self.boundedString(object["prompt_id"], maximumBytes: WireEnvelope.maximumIdentifierBytes)
        let projectLabel = (object["cwd"] as? String).flatMap(CodexHookAdapter.safeProjectLabel)

        var wireEvent: CodexHookEvent
        var toolCallID: String?
        var tool: ToolActivity?
        var toolName: String?
        var interaction: WireInteraction?

        switch expectedEvent {
        case .sessionStart:
            wireEvent = .sessionStart
        case .sessionEnd:
            wireEvent = .sessionEnd
        case .userPromptSubmit:
            wireEvent = .userPromptSubmit
            guard turnID != nil else { throw HookPayloadError.missingIdentity }
        case .stop:
            wireEvent = .stop
            guard turnID != nil else { throw HookPayloadError.missingIdentity }
        case .stopFailure:
            wireEvent = .stopFailure
            guard turnID != nil else { throw HookPayloadError.missingIdentity }
        case .interrupt:
            wireEvent = .interrupt
            guard turnID != nil else { throw HookPayloadError.missingIdentity }
        case .notification:
            // Only the idle prompt matters, and only as a fallback for hosts without an Interrupt hook.
            guard object["notification_type"] as? String == "idle_prompt" else { throw HookPayloadError.ignoredEvent }
            wireEvent = .idlePrompt
            guard turnID != nil else { throw HookPayloadError.missingIdentity }
        case .preToolUse, .postToolUse, .postToolUseFailure:
            guard turnID != nil,
                  let identifier = Self.boundedString(object["tool_use_id"], maximumBytes: WireEnvelope.maximumIdentifierBytes),
                  let rawToolName = Self.boundedString(object["tool_name"], maximumBytes: 128) else {
                throw HookPayloadError.missingIdentity
            }
            toolCallID = identifier
            toolName = rawToolName
            if expectedEvent == .preToolUse {
                wireEvent = .preToolUse
                tool = Self.activity(for: rawToolName, input: object["tool_input"])
                if rawToolName == Self.askUserQuestionTool {
                    interaction = WireInteraction(
                        id: Self.questionID(sessionID: sessionID, turnID: turnID!, toolCallID: identifier),
                        kind: .question, toolCallID: identifier, toolName: rawToolName,
                        preview: CodexHookAdapter.questionPreview(from: object["tool_input"]))
                }
            } else {
                // A failed tool is still a finished tool; the failure itself is not a turn failure.
                wireEvent = .postToolUse
            }
        case .permissionRequest:
            guard let activeTurnID = turnID,
                  let rawToolName = Self.boundedString(object["tool_name"], maximumBytes: 128) else {
                throw HookPayloadError.missingIdentity
            }
            // The question card already covers AskUserQuestion; a second permission card would double it.
            guard rawToolName != Self.askUserQuestionTool else { throw HookPayloadError.ignoredEvent }
            wireEvent = .permissionRequest
            toolName = rawToolName
            // Claude's PermissionRequest carries no tool_use_id; identity falls back to a digest of the request.
            toolCallID = Self.boundedString(object["tool_use_id"], maximumBytes: WireEnvelope.maximumIdentifierBytes)
            interaction = WireInteraction(
                id: Self.permissionID(sessionID: sessionID, turnID: activeTurnID, toolCallID: toolCallID,
                                      toolName: rawToolName, input: object["tool_input"]),
                kind: .permission, toolCallID: toolCallID, toolName: rawToolName, preview: nil)
        }

        let envelope = WireEnvelope(
            schemaVersion: WireEnvelope.claudeVersion,
            source: "claude",
            event: wireEvent,
            sessionID: sessionID,
            turnID: turnID,
            observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
            projectLabel: projectLabel,
            toolCallID: toolCallID,
            tool: tool,
            toolName: toolName,
            interaction: interaction,
            hostHint: Self.hostHint(environment: environment),
            sessionTitle: Self.sessionTitle(object["session_title"])
        )
        try envelope.validate()
        return envelope
    }

    /// Only the custom title (`--name`, `/rename`) arrives on hooks. Longer titles are trimmed to
    /// the wire limit on a character boundary rather than dropped.
    static func sessionTitle(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        var result = ""
        for character in cleaned {
            if (result + String(character)).utf8.count > WireEnvelope.maximumTitleBytes { break }
            result.append(character)
        }
        return result.isEmpty ? nil : result
    }

    /// A coarse, whitelisted guess at where the session runs. Both variables are undocumented
    /// hints, so an unrecognized value simply yields no hint.
    static func hostHint(environment: [String: String]) -> String? {
        let entrypoint = environment["CLAUDE_CODE_ENTRYPOINT"]?.lowercased() ?? ""
        if entrypoint == "claude-desktop" { return "claude-desktop" }
        if entrypoint.contains("vscode") { return "vscode" }
        switch environment["TERM_PROGRAM"] {
        case "Apple_Terminal": return "terminal-apple"
        case "iTerm.app": return "terminal-iterm"
        case "ghostty": return "terminal-ghostty"
        case "WarpTerminal": return "terminal-warp"
        case "vscode": return "vscode"
        default: return nil
        }
    }

    static func activity(for toolName: String, input: Any?) -> ToolActivity {
        switch toolName {
        case "Bash":
            return CodexHookAdapter.shellActivity(command: (input as? [String: Any])?["command"] as? String)
        case "Edit", "Write", "MultiEdit", "NotebookEdit":
            return ToolActivity(category: .edit, summary: "Editing files", symbol: "pencil")
        case "Read", "NotebookRead", "LS":
            return ToolActivity(category: .read, summary: "Reading project files", symbol: "doc.text")
        case "Grep", "Glob":
            return ToolActivity(category: .other, summary: "Searching project files", symbol: "magnifyingglass")
        case "WebFetch", "WebSearch":
            return ToolActivity(category: .web, summary: "Using the web", symbol: "globe")
        default:
            return ToolActivity(category: .other, summary: "Using Claude tool", symbol: "sparkles")
        }
    }

    private static func questionID(sessionID: String, turnID: String, toolCallID: String) -> String {
        digest(["question", sessionID, turnID, toolCallID])
    }

    private static func permissionID(sessionID: String, turnID: String, toolCallID: String?,
                                     toolName: String, input: Any?) -> String {
        var canonicalInput = ""
        if let input, JSONSerialization.isValidJSONObject(input),
           let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys]) {
            canonicalInput = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        return digest(["permission", sessionID, turnID, toolCallID ?? "", toolName, canonicalInput])
    }

    private static func digest(_ parts: [String]) -> String {
        let hash = SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))
        return String(hash.map { String(format: "%02x", $0) }.joined().prefix(32))
    }

    private static func boundedString(_ value: Any?, maximumBytes: Int) -> String? {
        guard let value = value as? String, !value.isEmpty, value.utf8.count <= maximumBytes,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return value
    }
}
