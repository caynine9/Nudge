import Darwin
import Foundation

/// Installs Nudge's usage sampler as Claude Code's `statusLine`, without losing a status line the
/// user already has. Claude supports only one `statusLine`, so an existing foreign one is saved to a
/// Nudge-owned file and re-run by the bridge on every refresh ("chaining"). Uninstall restores it.
struct ClaudeStatusLineInstaller {
    let target: HookInstallTarget
    let helperPath: URL
    /// Directory for the saved original; defaults to Application Support/Nudge.
    var stateDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Nudge", isDirectory: true)
    var backupDirectory: URL? = nil

    static let chainFileName = "claude-statusline-original.json"
    static let maximumCommandBytes = ClaudeStatusLineChain.maximumCommandBytes

    var chainFile: URL { stateDirectory.appendingPathComponent(Self.chainFileName) }

    private var ownedPrefix: String {
        "\(CodexHookInstaller.shellQuote(helperPath.path)) --provider claude --statusline"
    }

    private func isOwned(_ command: String) -> Bool {
        command == ownedPrefix || command.hasPrefix(ownedPrefix + " --chain-file ")
    }

    /// True when `settings.json` currently points its status line at Nudge. Read-only.
    func isInstalled() -> Bool {
        guard target.resolutionIssue == nil,
              let data = try? CodexHookInstaller.readRegularFileIfPresent(target.file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let line = root["statusLine"] as? [String: Any],
              let command = line["command"] as? String else { return false }
        return command.hasPrefix("\(CodexHookInstaller.shellQuote(helperPath.path)) --provider claude --statusline")
    }

    func install() -> HookInstallResult { mutate(installing: true) }
    func uninstall() -> HookInstallResult { mutate(installing: false) }

    private func mutate(installing: Bool) -> HookInstallResult {
        if let issue = target.resolutionIssue { return .unsupportedConfiguration(issue) }
        do {
            var info = stat()
            if lstat(target.home.path, &info) != 0 {
                guard errno == ENOENT else { return .permissionDenied }
                guard installing else { return .notInstalled }
                try CodexHookInstaller.ensureDirectory(target.home, mode: 0o700)
            } else if (info.st_mode & S_IFMT) != S_IFDIR || info.st_uid != getuid() {
                return .permissionDenied
            }
            let lock = try CodexHookInstaller.lockFile(target.file.appendingPathExtension("nudge.lock"))
            defer { flock(lock, LOCK_UN); Darwin.close(lock) }

            let original = try CodexHookInstaller.readRegularFileIfPresent(target.file)
            if let original {
                do { if try StrictJSONValidator.hasDuplicateObjectKeys(original) { return .malformedExistingConfig } }
                catch { return .malformedExistingConfig }
            }
            var root: [String: Any]
            if let original {
                guard let parsed = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                    return .malformedExistingConfig
                }
                root = parsed
            } else {
                root = [:]
            }
            let existing = root["statusLine"]
            if existing != nil, !(existing is [String: Any]) {
                return .unsupportedConfiguration("The statusLine entry has an unsupported shape.")
            }
            let existingLine = existing as? [String: Any]
            let existingCommand = existingLine?["command"] as? String
            let owned = existingCommand.map(isOwned) ?? false

            if installing {
                if owned, existingCommand == expectedCommand(chained: FileManager.default.fileExists(atPath: chainFile.path)) {
                    return .alreadyInstalled
                }
                var chained = false
                if let existingLine, !owned {
                    // A foreign status line must be a plain command we can chain; anything else is left alone.
                    guard existingLine["type"] as? String == "command", let command = existingCommand,
                          !command.isEmpty, command.utf8.count <= Self.maximumCommandBytes else {
                        return .unsupportedConfiguration("The existing statusLine is not a plain command, so Nudge will not replace it.")
                    }
                    try saveOriginal(existingLine)
                    chained = true
                } else if owned {
                    chained = FileManager.default.fileExists(atPath: chainFile.path)
                }
                var line: [String: Any] = ["type": "command", "command": expectedCommand(chained: chained)]
                if let padding = existingLine?["padding"] { line["padding"] = padding }
                root["statusLine"] = line
            } else {
                guard owned else { return .notInstalled }
                if let saved = try loadOriginal() { root["statusLine"] = saved } else { root.removeValue(forKey: "statusLine") }
            }

            let updated = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) + Data("\n".utf8)
            let backupPath: String?
            if let original {
                do { backupPath = try CodexHookInstaller.createBackup(original, label: "claude-statusline", directory: backupDirectory) }
                catch { return .failed("Could not create a protected configuration backup; the original was not changed.") }
            } else {
                backupPath = nil
            }
            do {
                try CodexHookInstaller.compareAndReplace(updated, at: target.file, expected: original)
            } catch FileMutationError.conflict {
                return .conflict
            } catch FileMutationError.permissionDenied {
                return .permissionDenied
            }
            if !installing { try? FileManager.default.removeItem(at: chainFile) }
            return installing ? .installed(backupPath: backupPath) : .removed
        } catch FileMutationError.permissionDenied {
            return .permissionDenied
        } catch FileMutationError.malformed {
            return .malformedExistingConfig
        } catch FileMutationError.conflict {
            return .conflict
        } catch {
            return .failed("Could not safely update the Claude status line.")
        }
    }

    private func expectedCommand(chained: Bool) -> String {
        chained ? "\(ownedPrefix) --chain-file \(CodexHookInstaller.shellQuote(chainFile.path))" : ownedPrefix
    }

    private func saveOriginal(_ line: [String: Any]) throws {
        try CodexHookInstaller.ensureDirectory(stateDirectory.deletingLastPathComponent(), mode: 0o700)
        try CodexHookInstaller.ensureDirectory(stateDirectory, mode: 0o700)
        let data = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
        // Never overwrite an existing saved original with a different value: that is the user's data.
        if let current = try CodexHookInstaller.readRegularFileIfPresent(chainFile) {
            guard current == data else { throw FileMutationError.conflict }
            return
        }
        try CodexHookInstaller.compareAndReplace(data, at: chainFile, expected: nil)
    }

    private func loadOriginal() throws -> [String: Any]? {
        guard let data = try CodexHookInstaller.readRegularFileIfPresent(chainFile) else { return nil }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FileMutationError.malformed
        }
        return object
    }
}
