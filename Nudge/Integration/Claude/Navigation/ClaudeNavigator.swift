import Foundation

/// Brings Claude Desktop forward. Claude has no verified deep link to a session, so this only
/// activates the app; terminal and editor sessions cannot be routed to from here.
@MainActor
struct ClaudeNavigator {
    static let desktopBundleIdentifier = "com.anthropic.claudefordesktop"

    enum NavigationError: LocalizedError, Equatable {
        case notInstalled
        case activationFailed
        case unroutableHost

        var errorDescription: String? {
            switch self {
            case .notInstalled: "Claude Desktop is unavailable. Open the app, then try again."
            case .activationFailed: "Could not open Claude Desktop. Open it, then try again."
            case .unroutableHost: "Nudge cannot open a Claude Code terminal or editor session. Return to its window."
            }
        }
    }

    var workspace: CodexWorkspaceClient = SystemCodexWorkspaceClient()

    /// `hostHint` is the whitelisted hint from the hook; anything but Claude Desktop is not routable.
    func open(hostHint: String?) async throws {
        guard hostHint == "claude-desktop" else { throw NavigationError.unroutableHost }
        do {
            try await workspace.activate(bundleIdentifier: Self.desktopBundleIdentifier)
        } catch CodexNavigator.NavigationError.notInstalled {
            throw NavigationError.notInstalled
        } catch {
            throw NavigationError.activationFailed
        }
    }
}
