import Darwin
import Foundation

/// Normalizes the JSON Claude Code feeds a status line command into a usage sample.
///
/// Privacy: only `session_id` and the two plan rate-limit windows are read. Everything else on
/// stdin (workspace paths, model, cost, transcript path, session name) is ignored and never forwarded.
struct ClaudeStatusLineAdapter {
    static let maximumInputBytes = 256 * 1024

    func envelope(from data: Data, now: Date = Date()) throws -> WireEnvelope {
        guard data.count <= Self.maximumInputBytes else { throw HookPayloadError.inputTooLarge }
        guard try !StrictJSONValidator.hasDuplicateObjectKeys(data) else { throw HookPayloadError.invalidShape }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HookPayloadError.invalidShape
        }
        guard let sessionID = Self.identifier(object["session_id"]) else { throw HookPayloadError.missingIdentity }
        guard let limits = object["rate_limits"] as? [String: Any] else { throw HookPayloadError.invalidShape }
        let usage = WireUsage(fiveHour: Self.window(limits["five_hour"]), sevenDay: Self.window(limits["seven_day"]))
        guard !usage.isEmpty else { throw HookPayloadError.invalidShape }
        let envelope = WireEnvelope(
            schemaVersion: WireEnvelope.claudeVersion, source: "claude", event: .statusSample,
            sessionID: sessionID, turnID: nil, observedAtMilliseconds: Int64(now.timeIntervalSince1970 * 1_000),
            projectLabel: nil, toolCallID: nil, tool: nil, usage: usage)
        try envelope.validate()
        return envelope
    }

    private static func identifier(_ value: Any?) -> String? {
        guard let value = value as? String, !value.isEmpty,
              value.utf8.count <= WireEnvelope.maximumIdentifierBytes,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return value
    }

    /// `used_percentage` is 0–100 and `resets_at` is Unix epoch seconds. Anything else is dropped.
    private static func window(_ value: Any?) -> WireUsageWindow? {
        guard let object = value as? [String: Any],
              let used = (object["used_percentage"] as? NSNumber)?.doubleValue,
              let resets = (object["resets_at"] as? NSNumber)?.doubleValue,
              used.isFinite, resets.isFinite, resets >= 0, resets < 4_000_000_000 else { return nil }
        return WireUsageWindow(usedPercent: Int(min(100, max(0, used.rounded()))),
                               resetsAtMilliseconds: Int64(resets * 1_000))
    }
}

/// Reads the saved original status line for the bridge. Trust boundary: the file must be a regular
/// file owned by the current user and not writable by group or others, because its command is executed.
enum ClaudeStatusLineChain {
    static let maximumCommandBytes = 8 * 1024

    static func command(atPath path: String) -> String? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o022 == 0, info.st_size <= 16 * 1024,
              let data = FileManager.default.contents(atPath: path),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "command",
              let command = object["command"] as? String, !command.isEmpty,
              command.utf8.count <= maximumCommandBytes else { return nil }
        return command
    }
}
