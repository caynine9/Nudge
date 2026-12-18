import Foundation

/// Resolves where Claude Code's user-level `settings.json` lives.
///
/// `CLAUDE_CONFIG_DIR` is not documented on the hooks reference, so it is only ever shown as an
/// unverified candidate and an invalid value never silently falls back to `~/.claude`.
struct ClaudeConfigurationResolver {
    func target(environment: [String: String] = ProcessInfo.processInfo.environment,
                homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                explicitHome: URL? = nil) -> HookInstallTarget {
        let root: URL
        let confidence: String
        var issue: String?
        if let explicitHome {
            root = explicitHome.standardizedFileURL
            confidence = "user-selected"
            if !isExistingDirectory(root) {
                issue = "The selected Claude configuration folder is unavailable. Choose an existing folder before continuing."
            }
        } else if let custom = environment["CLAUDE_CONFIG_DIR"], !custom.isEmpty {
            if custom.hasPrefix("/") {
                root = URL(fileURLWithPath: custom, isDirectory: true).standardizedFileURL
                confidence = "CLAUDE_CONFIG_DIR environment candidate (unverified)"
                if !isExistingDirectory(root) {
                    issue = "CLAUDE_CONFIG_DIR points to a folder that does not exist. Create or select the intended Claude folder before continuing."
                }
            } else {
                root = homeDirectory.appendingPathComponent(".claude", isDirectory: true)
                confidence = "invalid CLAUDE_CONFIG_DIR"
                issue = "CLAUDE_CONFIG_DIR must be an absolute path. Nudge will not fall back to the default Claude folder."
            }
        } else {
            root = homeDirectory.appendingPathComponent(".claude", isDirectory: true)
            confidence = "default candidate"
        }
        return HookInstallTarget(provider: .claude, label: "claude", home: root,
                                 file: root.appendingPathComponent("settings.json", isDirectory: false),
                                 confidence: confidence, resolutionIssue: issue)
    }

    private func isExistingDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
