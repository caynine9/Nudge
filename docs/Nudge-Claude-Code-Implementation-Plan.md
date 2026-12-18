# Nudge — Implementation Plan: Dukungan Claude Code

Tanggal: **18 Desember 2026**. Status: **diimplementasikan (build + hermetic tests lulus); verifikasi manual developer masih pending. Belum di-commit.**

Sumber kebenaran: [project brief](Nudge-Project-Brief.md) dan [AGENTS.md](../AGENTS.md). Permintaan eksplisit developer: *"tambahin supaya bisa support Claude juga"*.

> **Konflik scope yang perlu diputuskan developer.** AGENTS.md saat ini melarang provider lain di MVP ("Jangan memasukkan provider lain … ke MVP"). Instruksi eksplisit pengguna menjadi prioritas, tetapi keputusan ini harus tercatat: plan mengusulkan Claude Code sebagai **provider kedua di luar acceptance criteria MVP Codex**. Dukungan Codex Desktop/CLI tetap wajib dan tidak boleh mundur. Setelah disetujui, AGENTS.md dan brief diperbarui pada commit docs tersendiri.

```text
ATURAN PENGERJAAN — WAJIB DIBACA
JANGAN KERJAKAN SEMUA FASE SEKALIGUS.
Kerjakan SATU FASE PER SESI. Setelah satu fase selesai dan diverifikasi, berhenti dan laporkan. Tunggu instruksi sebelum lanjut ke fase berikutnya.
Fase aktif harus mengikuti scope dan Kriteria Selesai yang tertulis di AGENTS.md dan project brief, dengan instruksi eksplisit pengguna sebagai prioritas.
Kalau plan mengubah hook/config/wire schema, jelaskan compatibility, backup, dan recovery strategy sebelum implementasi.
Checklist di akhir SETIAP fase

1. Build dan tests yang relevan berhasil, atau kegagalan toolchain dijelaskan
2. Reducer, installer, dan IPC mempertahankan invariants serta test yang relevan
3. Dukungan Codex Desktop dan CLI dibuktikan terpisah untuk live integration; CLI-only tidak cukup
4. AI tidak mengubah config/data nyata atau menjalankan verifikasi manual milik developer tanpa instruksi eksplisit
5. Developer menjalankan Verifikasi manual oleh developer sesuai Kriteria Selesai fase tersebut
6. Commit terpisah per fase sesuai instruksi pengguna

Larangan umum

* Jangan mengerjakan fase berikutnya dalam sesi fase aktif tanpa instruksi eksplisit pengguna
* Jangan refactor file di luar daftar "File yang disentuh" tanpa alasan tertulis
* Jangan menganggap synthetic events atau CLI tests sebagai bukti dukungan Codex Desktop
* Jangan menganggap app-server terpisah otomatis memantau thread Desktop yang sudah berjalan
* Jangan overwrite malformed config, menghapus foreign hooks, atau memakai destructive fallback
* Jangan memblokir Codex ketika Nudge gagal atau melakukan silent auto-allow
* Jangan menambah persistent allow, bypass, atau programmatic question answering ke MVP
* Jangan persist prompt/transcript penuh atau secrets secara default
* Jangan melakukan heavy parsing/IPC/file work di main actor
* Jangan menambah dependency, provider, backend, telemetry, atau dashboard di luar scope
* Jangan copy code/artwork GPL dari Code Island
* Jangan "sekalian merapikan" kode yang tidak diminta
```

## 1. Hasil dan batas fase

Satu workflow end-to-end: **developer memasang hooks Claude Code melalui Nudge → memulai sesi di Claude Code CLI atau di tab Code pada Claude Desktop → Nudge menampilkan project, thinking/tool, pertanyaan (`AskUserQuestion`) dan permission → turn selesai, gagal, atau diinterupsi → Nudge kembali tenang**. Codex tetap bekerja persis seperti sekarang; satu notch menampilkan sesi dari kedua provider dalam daftar yang sama.

Masuk scope: adapter Claude di `NudgeBridge`, envelope v4 dengan `source: "claude"`, installer `settings.json` yang aman, label provider di UI, mirror permission/question, aktivasi app sebagai navigasi.

Di luar scope fase ini: Allow Once/Deny dari notch untuk Claude (setara M5, menunggu kontrak diverifikasi), deep link ke sesi Claude tertentu, usage/quota Claude, judul sesi dari transcript, hooks di level project (`.claude/settings.json`), plugin/marketplace Claude.

## 2. Kontrak Claude Code: snapshot dan bukti lokal

Sumber: [Claude Code hooks reference](https://code.claude.com/docs/en/hooks), dibaca 18 Desember 2026. Ditambah satu probe lokal: `claude -p` di folder sandbox dengan `--settings` sementara (tanpa menyentuh `~/.claude`), Claude Code **2.1.252**, dijalankan dari dalam Claude Desktop. Probe berhenti di autentikasi; tool events belum teramati.

| Event Claude | Field yang dipakai | Bukti lokal 2.1.252 | Event Nudge |
|---|---|---|---|
| `SessionStart` | `session_id`, `cwd`, `source` | teramati | `sessionStart` |
| `UserPromptSubmit` | `session_id`, `prompt_id`, `cwd`; `prompt` **dibuang** | teramati, `prompt_id` ada | `userPromptSubmit` |
| `PreToolUse` | `prompt_id`, `tool_name`, `tool_use_id`, `tool_input` (hanya untuk kategori/preview pertanyaan) | belum | `preToolUse`; `AskUserQuestion` → question interaction |
| `PostToolUse`, `PostToolUseFailure` | `prompt_id`, `tool_use_id`, `tool_name` | belum | `postToolUse` |
| `PermissionRequest` | `prompt_id`, `tool_name`; **tanpa** `tool_use_id` | belum | `permissionRequest` (mirror saja) |
| `Stop` | `prompt_id` | belum | `stop` |
| `StopFailure` | `prompt_id`, `error` (enum) | teramati | **baru** `stopFailure` → phase `failed` |
| `Interrupt` | `prompt_id` | v2.1.335+; tidak ada di 2.1.252 | `interrupt` |
| `Notification` `idle_prompt` | `prompt_id` | belum | fallback interrupt untuk host < 2.1.335 |
| `SessionEnd` | `reason` | teramati | **baru** `sessionEnd` → `lifecycleEnded` |

Temuan yang menentukan desain:

1. **Turn identity = `prompt_id`.** Claude tidak punya `turn_id`; `prompt_id` (UUID per prompt pengguna) berperan sama. Adapter memetakannya ke `turn_id` envelope. Event tanpa `prompt_id`, kecuali `SessionStart`/`SessionEnd`, ditolak seperti Codex menolak event tanpa `turn_id`.
2. **`Stop` tidak jalan saat interupsi.** Di versi < 2.1.335 tidak ada hook `Interrupt`, jadi turn yang di-Esc tetap terlihat "thinking". Fallback: `Notification` dengan `notification_type: idle_prompt` dan `prompt_id` turn aktif → `interrupted`. Ini sinyal eksplisit dari host ("menunggu input"), bukan expiry karena sepi, jadi tidak melanggar aturan 13. Reducer mengabaikannya bila turn sudah `completed`/`failed`, atau masih ada pending interaction.
3. **Event yang belum dikenal host tidak merusak settings.** Probe 2.1.252 dengan entri `Interrupt` di settings tetap berjalan normal. Installer tetap mendaftarkan `Interrupt` agar host yang lebih baru langsung tercakup.
4. **Stdout `SessionStart` dan `UserPromptSubmit` disuntikkan ke konteks Claude.** Bridge mode Claude **tidak pernah menulis stdout** untuk event apa pun, termasuk `Stop` (berbeda dari Codex yang menulis `{}`).
5. **Deny di dialog Claude tidak menghasilkan event.** Kartu permission dibersihkan oleh progress berikutnya (tool lain selesai, `Stop`, `StopFailure`, `Interrupt`, prompt baru). Batas ini dicatat. Kartu tidak dianggap resolved hanya karena waktu berlalu.
6. **Host Desktop vs CLI.** Child process menerima `CLAUDE_CODE_ENTRYPOINT` (`claude-desktop` atau `cli`) dan `TERM_PROGRAM`. Keduanya **tidak terdokumentasi**, sehingga hanya dipakai sebagai hint navigasi yang di-whitelist. Bila hilang, navigasi jatuh ke "kembali ke host secara manual".
7. **Trust.** Pada sesi interaktif, Claude Code menahan hooks sampai folder workspace dipercaya. Perubahan settings ditangkap file watcher tanpa restart. `/hooks` hanya untuk melihat.

## 3. Data flow dan boundary

```text
Claude Code (CLI / Desktop Code tab) hooks
  → NudgeBridge --provider claude --event <Name>
      → ClaudeHookAdapter (normalisasi, redaksi, prompt dibuang)
      → WireEnvelope v4 {source: "claude", host_hint?}
  → /tmp/nudge-<uid>.sock (tidak berubah)
  → CodexEventMonitor.event(from:)  — session key dinamespace "claude:<session_id>"
  → SessionReducer (tidak tahu provider) → ActivitySnapshot {provider}
  → AppState / UI (label provider, tombol buka host)
```

- **Wire v4:** `source ∈ {"codex","claude"}`, event baru `StopFailure`/`SessionEnd`, field opsional `host_hint ∈ {claude-desktop, terminal-apple, terminal-iterm, terminal-ghostty, terminal-warp, vscode, cursor}`. v1–v3 tetap diterima hanya untuk `codex`. Bridge lama yang masih terpasang tetap bekerja sampai helper di-refresh.
- **Event set per provider:** `CodexHookEvent.allCases` saat ini dipakai installer Codex. Daftar event Codex dipisah secara eksplisit (`CodexHookEvent.codexInstallable`) agar Codex **tidak** menerima `StopFailure`/`SessionEnd`. Ini satu-satunya perubahan pada jalur installer Codex, dan dicek dengan test yang menegaskan output Codex hooks.json byte-identik dengan sebelumnya.
- **Namespace session:** prefix `claude:` dipasang di boundary monitor. Reducer, focus policy, dan dedupe tidak berubah. `PermissionBroker`, metadata/title reader, usage, dan `CodexNavigator` di-gate ke `provider == .codex`.
- **Reducer:** tambah satu `NudgeEvent.Kind.turnFailed` (phase `failed`, sekali per turn, tanpa celebration). `lifecycleEnded` sudah ada.
- **Main actor:** tidak berubah; parsing tetap di bridge/ingress.

## 4. Installer Claude: compatibility, backup, recovery

Target: `~/.claude/settings.json`. Bila `CLAUDE_CONFIG_DIR` absolut ada di environment Nudge, ia ditampilkan sebagai kandidat bertanda *unverified* (tidak terdokumentasi di halaman hooks). Developer dapat memilih folder secara eksplisit, seperti `CODEX_HOME`.

Generalisasi `CodexHookInstaller` → mesin bersama dengan parameter `(file, events, ownershipCommand)`. Semua jaminan lama tetap berlaku: lock file, parse-before-write, tolak duplicate key/malformed, backup sebelum mutasi pertama, compare-and-swap atomik, skip bila tidak berubah, idempotent 0→1, 1→1, n→1.

Risiko khusus `settings.json`: file ini berisi konfigurasi lain milik pengguna (permissions, env, model, plugins, hooks lain dengan `matcher`). Konsekuensinya:

- **Semantik dipertahankan, format tidak.** `JSONSerialization` menulis ulang dengan kunci terurut dan pretty-print. Dialog konfirmasi menyebut hal ini, dan backup byte-asli disimpan di `~/Library/Application Support/Nudge/Backups/hooks-claude-<ts>-<uuid>.json.bak` (0600).
- Hanya kunci `hooks.<Event>` yang disentuh. Semua kunci top-level lain dan grup hooks asing (termasuk yang punya `matcher`) dipertahankan apa adanya.
- Ownership: handler `type: command` yang `command`-nya persis `'<helper>' --provider claude --event <Event>`. Uninstall hanya menghapus entri ini.
- `timeout: 1` detik untuk semua event (aman untuk budget 1,5 detik `SessionEnd`).
- Malformed JSON, komentar/JSONC, root non-object, `hooks` berbentuk tak dikenal → tidak ditulis; pesan perbaikan ditampilkan.
- Recovery: salin backup kembali ke `settings.json`, atau pilih **Remove Nudge hooks**.

## 5. Failure cases dan Nudge-unavailable

| Kasus | Perilaku |
|---|---|
| Nudge tertutup/crash, socket hilang | Bridge keluar 0 tanpa stdout dalam ≤ 250 ms; Claude jalan normal |
| Payload besar/malformed/duplicate key | Dibuang di bridge; tidak ada phantom session |
| `prompt_id` hilang pada tool event | Event dibuang (diagnostics), session tidak terkunci |
| PermissionRequest saat Nudge mati | Dialog native Claude tetap muncul; tidak pernah auto-allow |
| Esc di host < 2.1.335 | Tetap thinking sampai `idle_prompt`, prompt baru, atau `SessionEnd` |
| Deny di dialog Claude | Kartu bertahan sampai progress berikutnya (batas terdokumentasi) |
| Subagent (`agent_id`) | Tool events dihitung ke sesi utama; `SubagentStop` tidak didaftarkan dan tidak menyelesaikan turn |

## 6. File yang disentuh

- `NudgeBridge/main.swift` — argumen `--provider`, tanpa stdout untuk Claude.
- `Nudge/Integration/Claude/Hooks/ClaudeHookAdapter.swift` (baru), `ClaudeConfigurationResolver.swift` (baru).
- `Nudge/Integration/Codex/Hooks/BridgeProcessor.swift` — dispatch per provider.
- `Nudge/Integration/Codex/Hooks/CodexHookInstaller.swift` — dijadikan mesin bersama + target Claude.
- `Nudge/IPC/WireEnvelope.swift` — v4, event baru, `host_hint`.
- `Nudge/Core/Events/NudgeEvent.swift`, `Nudge/Core/Reducer/SessionReducer.swift` — `turnFailed`.
- `Nudge/Core/NudgeModels.swift` — `AgentProvider`, provider di snapshot, teks detail provider-aware.
- `Nudge/Services/CodexEventMonitor.swift` — namespace dan mapping event baru.
- `Nudge/App/AppState.swift`, `NudgeAppDelegate.swift` — host/installer Claude, gating fitur khusus Codex, navigasi Claude.
- `Nudge/UI/NotchRootView.swift`, `PlaygroundMenuView.swift` — label "Codex"/"Claude" sesuai sesi, menu integrasi Claude.
- Tests: `NudgeIntegrationTests/ClaudeHookAdapterTests.swift`, `ClaudeHookInstallerTests.swift`, fixture `Fixtures/Claude/…`; tambahan di `WireValidationTests`, `SessionReducerTests`, `BridgeFailureTests`.
- Docs: plan ini, `Nudge-Claude-Code-Contract.md`, `Nudge-Claude-Code-Verification.md`, README, serta pembaruan scope AGENTS.md/brief (commit docs terpisah).

Tidak disentuh: geometry/motion/mascot, `CodexNavigator`, `PermissionBroker` (hanya di-gate), `CodexThreadMetadataReader`.

## 7. Automated tests

- Adapter: fixture tiap event (sanitized), `prompt_id`→turn, prompt tidak pernah masuk envelope, `AskUserQuestion` → question + preview teredaksi, `PermissionRequest` tanpa `tool_use_id`, `idle_prompt` → interrupt, `StopFailure` → failed, penolakan payload tanpa identity/oversize/duplicate key, `host_hint` hanya dari whitelist.
- Wire: v4 claude diterima; v1–v3 claude ditolak; source tak dikenal ditolak; `StopFailure`/`SessionEnd` hanya v4.
- Reducer/monitor: namespace mencegah tabrakan ID Codex/Claude; failed sekali tanpa replay; idle_prompt setelah Stop tidak mengubah completed; Stop ganda (`stop_hook_active`) satu completion.
- Installer Claude: preserve semua kunci top-level & hooks asing ber-`matcher`; 0→1, 1→1, n→1; malformed/JSONC tidak disentuh; backup dibuat; uninstall hanya entri Nudge. **Regression Codex:** output hooks.json identik dengan sebelum perubahan.
- Bridge: mode Claude tidak menulis stdout untuk semua event, termasuk saat socket tidak ada.

## 8. Verifikasi manual oleh developer

1. Catat versi Claude Code CLI (`claude --version`), versi Claude Desktop dan versi Claude Code yang dibundel di tab Code, lokasi settings efektif, dan status trust folder.
2. Install hooks Claude dari Nudge pada `settings.json` uji yang berisi hooks asing ber-`matcher` dan kunci lain; bandingkan dengan backup, lalu uninstall.
3. CLI: mulai sesi, kirim prompt yang memakai Bash/Edit; cocokkan thinking → tool → done. Ulangi dengan `--resume`.
4. Desktop (tab Code): mulai sesi lokal baru dan resume; pastikan status tampil tanpa terminal.
5. Picu `AskUserQuestion` dan permission prompt di kedua host; jawab di Claude dan pastikan kartu bersih. Uji Deny dan catat kapan kartu hilang.
6. Tekan Esc di tengah turn; catat apakah `Interrupt` (≥ 2.1.335) atau fallback `idle_prompt` yang membersihkan state.
7. Jalankan Codex dan Claude bersamaan; pastikan keduanya muncul di daftar expanded dengan label provider yang benar, dan fitur khusus Codex (usage, permission actions, deep link) tidak muncul untuk Claude.
8. Tutup Nudge saat Claude bekerja; pastikan Claude tidak tertahan dan tidak ada teks Nudge masuk ke konteks.

## 9. Risiko

- **Config:** `settings.json` adalah file serbaguna milik pengguna; reformat mitigasi dengan backup + konfirmasi.
- **Kontrak:** `prompt_id` pada tool events, `CLAUDE_CODE_ENTRYPOINT`, dan versi Claude Code di dalam Desktop belum dibuktikan lokal.
- **Privacy:** `prompt`, `tool_input` (selain kategori/teks pertanyaan teredaksi), `tool_response`, `last_assistant_message` tidak pernah keluar dari bridge.
- **Scope:** provider kedua menambah permukaan pengujian; acceptance Codex tetap gate utama.
