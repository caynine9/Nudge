# Claude Code hook fixtures

Synthetic payloads shaped after the Claude Code hooks reference (read 2026-12-18) and one local
probe of Claude Code 2.1.252 (`claude -p` with a temporary `--settings` file in a sandbox folder).

Probe-observed shapes: `SessionStart`, `UserPromptSubmit` (carries `prompt_id`), `StopFailure`
(carries `error`), `SessionEnd`. The probe stopped at authentication, so tool, permission, `Stop`,
`Interrupt`, and `Notification` shapes are **documentation-derived and unverified on a live host**.

`SYNTHETIC_SECRET` marks strings the adapter must never forward. These fixtures are not evidence
of Claude Desktop or CLI compatibility; that remains a manual developer verification.
