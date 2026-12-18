# Nudge × Claude Code — Integration Contract

Research snapshot, 18 Desember 2026. Sources: https://code.claude.com/docs/en/hooks and a local probe of Claude Code **2.1.252** using a temporary `--settings` file (never `~/.claude`). Shapes marked *doc-derived* have not been observed live. Re-verify before relying on them.

| Topic | Contract used by Nudge | Evidence |
|---|---|---|
| Config | `~/.claude/settings.json`, `{"hooks": {"<Event>": [{"matcher"?, "hooks": [{"type":"command","command":…,"timeout":<seconds>}]}]}}` | docs |
| `CLAUDE_CONFIG_DIR` | Unverified candidate only; relative paths are rejected | undocumented for hooks |
| Common stdin | `session_id, prompt_id, transcript_path, cwd, permission_mode, hook_event_name` | probe |
| Turn identity | `prompt_id` (there is no `turn_id`) | probe |
| Events installed | SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, PostToolUseFailure, PermissionRequest, Notification, Stop, StopFailure, Interrupt, SessionEnd | docs; first two + StopFailure/SessionEnd probe-observed |
| `PermissionRequest` | No `tool_use_id`; Nudge derives an id from a digest of session, prompt, tool and input | docs |
| Interrupt | `Stop` does not fire on user interrupt. `Interrupt` hook exists only from v2.1.335; before that Nudge uses `Notification` with `notification_type == "idle_prompt"` | docs |
| Stdout | `SessionStart`/`UserPromptSubmit` stdout is injected into model context, so the Claude-mode bridge never writes stdout and always exits 0 | docs |
| Trust | Hooks are held until the workspace is trusted | docs |
| Host hint | `CLAUDE_CODE_ENTRYPOINT=claude-desktop` and `TERM_PROGRAM` are undocumented hints, whitelisted before leaving the bridge | probe |
| Navigation | No verified session deep link. Only Claude Desktop (`com.anthropic.claudefordesktop`) can be activated; terminal and editor sessions are not routable | — |

## Wire
`source:"claude"` requires schema **v4**; Codex stays on v1–v3 and cannot carry the Claude-only events `StopFailure`, `SessionEnd`, `IdlePrompt`. Session ids are namespaced `claude:<session_id>` so Codex and Claude never collide. Prompt text, tool input/output, assistant messages and transcript paths are never read into the envelope.

## Known limits
- Repeated identical permission request after resolution within the same prompt is not re-mirrored.
- Claude permission actions (Allow/Deny) are out of scope; mirror only.
- `idle_prompt` fallback only moves a quietly thinking turn to interrupted.
