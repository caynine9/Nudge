import AppKit
import SwiftUI

struct PlaygroundMenuView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Text(appState.isDemoMode ? "Nudge Playground" : "Nudge")
            .font(.headline)
        Text(appState.isDemoMode ? "Simulated session · Demo" : appState.socketStatus)
            .font(.caption)
            .foregroundStyle(.secondary)

        Divider()

        Toggle("Demo playground", isOn: Binding(
            get: { appState.isDemoMode },
            set: { appState.setDemoMode($0) }
        ))

        Toggle("Precise thread navigation (experimental)", isOn: Binding(
            get: { appState.usePreciseThreadNavigation },
            set: { appState.setPreciseThreadNavigation($0) }
        ))
        .disabled(appState.isOpeningHost)
        Text("Opens the selected local session link in Codex Desktop when its ID is available.")
            .font(.caption)

        Toggle("Permission actions (experimental)", isOn: Binding(
            get: { appState.permissionActionsEnabled },
            set: { appState.setPermissionActionsEnabled($0) }
        ))
        Text("Off by default. Refresh Codex hooks after changing this. Runtime support must be verified separately for Desktop and CLI.")
            .font(.caption)

        Button(appState.wantsPanelVisible ? "Expand Nudge" : "Show Nudge") {
            appState.showPanel()
        }
        .keyboardShortcut("o")

        if appState.isDemoMode {
            Button("Monitor preview") {
                appState.choose(.toolUse)
                appState.showPanel()
            }
            Button("Approval preview") { appState.choose(.waitingPermission) }
            Button("Question preview") { appState.choose(.waitingInput) }
            Button("Minimized preview") {
                appState.choose(.thinking)
                appState.dispatch(.collapse)
            }
            Menu("Preview host") {
                ForEach(CodexHost.allCases) { host in
                    Button(host.title) { appState.host = host }
                }
            }
            Menu("Simulate phase") {
                ForEach(SessionPhase.allCases) { phase in
                    Button {
                        appState.choose(phase)
                    } label: {
                        if appState.presentation.snapshot.phase == phase {
                            Label(phase.title, systemImage: "checkmark")
                        } else {
                            Text(phase.title)
                        }
                    }
                }
            }

            Button("New simulated turn", systemImage: "arrow.clockwise") {
                appState.beginNewTurn()
            }
        }

        Menu("Integrations") {
        Menu("Codex") {
            Picker("Host configuration", selection: $appState.integrationHost) {
                ForEach(CodexHost.allCases) { host in Text(host.title).tag(host) }
            }
            let target = appState.configurationTarget(for: appState.integrationHost)
            Text("\(target.confidence): \(target.hooksFile.path)")
                .font(.caption)
            if let issue = target.resolutionIssue {
                Text(issue).font(.caption).foregroundStyle(.orange)
            }
            Text("Nudge manages hooks.json. Codex may also load hooks from config.toml and merge both sources.")
                .font(.caption)
            Text("Listener: \(appState.socketStatus)")
                .font(.caption)
            Text(appState.hookObservationStatus)
                .font(.caption)
            Text(appState.toolObservationStatus)
                .font(.caption)
            Text(appState.integrationStatus)
                .font(.caption)
            Button("Choose configuration folder…") { appState.chooseConfigurationFolder() }
            if target.confidence == "user-selected" {
                Button("Use default candidate") { appState.resetConfigurationFolder() }
            }
            Button("Install or refresh hooks for \(appState.integrationHost.title)") { appState.installCodexHooks() }
            Button("Remove Nudge hooks from selected config") { appState.removeCodexHooks() }
        }

        Menu("Claude Code") {
            let target = appState.claudeConfigurationTarget()
            Text("\(target.confidence): \(target.file.path)")
                .font(.caption)
            if let issue = target.resolutionIssue {
                Text(issue).font(.caption).foregroundStyle(.orange)
            }
            Text("Nudge manages the hooks entry in settings.json and keeps every other setting. Claude runs hooks only after you trust the workspace; restart running sessions after installing.")
                .font(.caption)
            Text("Listener: \(appState.socketStatus)")
                .font(.caption)
            Text(appState.claudeHookObservationStatus)
                .font(.caption)
            Text(appState.integrationStatus)
                .font(.caption)
            Toggle("Show Claude chat names", isOn: Binding(
                get: { appState.readsClaudeTitles },
                set: { appState.setReadsClaudeTitles($0) }
            ))
            Text("Reads only title fields from Claude's local session records. Off: names come from /rename only.")
                .font(.caption)
            Toggle("Show Claude Desktop usage", isOn: Binding(
                get: { appState.readsClaudeDesktopUsage },
                set: { appState.setReadsClaudeDesktopUsage($0) }
            ))
            Text("Reads only the usage percentages Claude Desktop records locally (no reset time).")
                .font(.caption)
            Divider()
            Text(appState.isClaudeStatusLineInstalled ? "Claude usage: on" : "Claude usage: off")
                .font(.caption)
            Button("Show Claude usage in Nudge…") { appState.installClaudeStatusLine() }
            Button("Stop showing Claude usage…") { appState.removeClaudeStatusLine() }
            Divider()
            Button("Choose configuration folder…") { appState.chooseClaudeConfigurationFolder() }
            if target.confidence == "user-selected" {
                Button("Use default candidate") { appState.resetClaudeConfigurationFolder() }
            }
            Button("Install or refresh Claude Code hooks") { appState.installClaudeHooks() }
            Button("Remove Nudge hooks from Claude settings") { appState.removeClaudeHooks() }
        }
        }

        Button(appState.wantsPanelVisible ? "Hide overlay" : "Show overlay") {
            appState.togglePanel()
        }

        Divider()

        Button("Quit Nudge") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}
