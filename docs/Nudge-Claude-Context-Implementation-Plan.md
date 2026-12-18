# Nudge — Claude Context & Provider-Neutral Display: Implementation Plan

Tanggal: **18 Desember 2026**. Status: **Fase A selesai dan diverifikasi developer (commit 384de7a). Fase B diimplementasikan (build + 111 test hermetic lulus; verifikasi manual pending, belum di-commit). Fase C belum dikerjakan.** Lanjutan dari [`Nudge-Claude-Code-Implementation-Plan.md`](Nudge-Claude-Code-Implementation-Plan.md) (commit `b9969cb`).

Acuan desain: `PRODUCT.md`, `DESIGN.md`, `.impeccable/design.json`, dan `.impeccable/surfaces/nudge-ui-notchrootview-swift.md` (Impeccable). Ketiganya masih menulis "Codex only, no multi-provider fleet, no quota dashboard"; plan ini mengubah arah tersebut atas instruksi eksplisit pengguna, jadi dokumen Impeccable ikut diperbarui (Fase C).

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

## 1. Masalah saat ini

Screenshot expanded monitor (versi `b9969cb`) menunjukkan informasi yang masih Codex-sentris:

| Elemen | Sekarang | Masalah |
|---|---|---|
| Usage strip | Ikon Codex · `5h 0% … │ 7d 100% …` | Hanya usage Codex, ditampilkan walau yang aktif sesi Claude |
| Header | `Codex` (atau `Codex · Claude`) | Label provider dipakai sebagai judul daftar |
| Empty state | "Waiting for local Codex or Claude activity." | OK, tapi bisa lebih ringkas |
| Judul baris | `thread.name` dari Codex app-server; Claude jatuh ke `Claude session 3f2a…` | Claude tidak punya nama chat |
| Identitas provider per baris | Tidak ada | Sesi Codex dan Claude dalam satu project tidak bisa dibedakan |
| Collapsed / attention | Judul fokus = project; host badge Codex | Tidak tahu provider mana yang sedang bekerja |
| Settings/menu | "Codex hooks" dan "Claude Code hooks" terpisah, status listener/observed hooks Codex-only | Diagnostik Claude belum ada |

## 2. Sumber data Claude (diverifikasi 18 Des 2026, Claude Code 2.1.252)

### 2.1 Nama chat / sesi — urutan prioritas

| # | Sumber | Isi | Status | Kapan tersedia |
|---|---|---|---|---|
| T1 | Hook input `session_title` pada `SessionStart` / `UserPromptSubmit` | Hanya judul custom (`--name`, `/rename`, SDK `renameSession()`) | **Dokumentasi resmi** (hooks) | Saat prompt dikirim |
| T2 | Claude Desktop `~/Library/Application Support/Claude/claude-code-sessions/<org>/<acct>/local_*.json`: `cliSessionId` → `title`, `titleSource` | Nama persis di sidebar Claude Desktop | **Tidak terdokumentasi**, teramati lokal | Sesi Desktop saja |
| T3 | Transcript `~/.claude/projects/<encoded-cwd>/<session_id>.jsonl`, record `{"type":"custom-title","customTitle"}` dan `{"type":"ai-title","aiTitle"}` (record terakhir menang) | Judul custom atau AI-generated | **Tidak terdokumentasi**, teramati lokal | CLI + Desktop, setelah judul dibuat |
| T4 | statusLine stdin `session_name` | Judul custom atau AI-generated | **Dokumentasi resmi** (statusline) | Hanya jika statusLine Nudge dipasang (Fase B) |
| — | Fallback | `Session 3f2a91c0` | — | Selalu |

Keputusan:
- **T1 wajib** (resmi, murah, tidak membaca file). Wire envelope Claude mendapat field opsional `session_title` (≤ 120 byte UTF-8, control char dibuang). Tetap v4; field opsional baru hanya diterima untuk `source:"claude"`.
- **T2 dan T3 opt-in "Read Claude session titles"** (default ON seperti `thread.name` Codex, bisa dimatikan di menu). Pembaca read-only di actor terpisah: T2 hanya decode key `cliSessionId`, `title`, `isArchived`; T3 hanya membaca baris yang mengandung `"type":"custom-title"` atau `"type":"ai-title"` dengan scan mundur bounded (≤ 2 MiB dari ekor file, ≤ 1 file per sesi, cache per `(path, mtime, size)`). **Tidak pernah** men-decode `message`, `lastPrompt`, atau record lain. Gagal parse → diam, fallback ke ID. Format tidak resmi, jadi setiap kegagalan hanya menghilangkan judul, tidak pernah status.
- Path T3 diturunkan di app dari `session_id` (glob `projects/*/<session_id>.jsonl` di bawah Claude config dir yang dipilih), **bukan** dari `transcript_path` di wire. Bridge tetap tidak meneruskan path.
- Judul hanya disimpan di memori (`sessionTitles`), tidak di-persist.

### 2.2 Usage / rate limit

| Opsi | Sumber | Status | Keputusan |
|---|---|---|---|
| U1 | statusLine stdin `rate_limits.five_hour` / `seven_day` (`used_percentage` 0–100, `resets_at` epoch detik) | **Dokumentasi resmi**; hanya Pro/Max/Ultra (atau gateway spend limit); muncul setelah respons API pertama | **Direkomendasikan, opt-in** |
| U2 | Claude Desktop `plan-usage-history.json` | Tidak terdokumentasi, berisi org id, Desktop-only | Ditolak (rapuh, privasi) |
| U3 | Endpoint OAuth usage + token Keychain | Tidak terdokumentasi, butuh credential | **Ditolak** (melanggar batas credential/privasi) |
| U4 | `/usage` interaktif | Tidak ada output mesin | Tidak bisa dipakai |

U1 butuh Nudge memasang **statusLine** di `settings.json`. Claude hanya mendukung **satu** `statusLine`, dan stdout-nya ditampilkan di status line pengguna. Strategi:
- Command: `'<helper>' --provider claude --statusline`. Bridge membaca stdin (≤ 256 KiB, deadline 250 ms), mengekstrak **hanya** `session_id`, `session_name`, `rate_limits.{five_hour,seven_day}.{used_percentage,resets_at}`, mengirim envelope `StatusSample` (event baru, Claude-only, v4) ke socket, lalu exit 0.
- **Chaining:** jika pengguna sudah punya statusLine, installer menyimpan command lama di `nudge.chainedStatusLine` di settings yang sama dan bridge meneruskan stdin asli ke command itu lalu menyalin stdout-nya apa adanya (timeout mengikuti `refreshInterval`/2 s). Tanpa statusLine lama, bridge mencetak **string kosong** sehingga status line tetap kosong seperti sekarang. Uninstall mengembalikan statusLine lama byte-identik.
- Bila chaining dianggap terlalu berisiko, alternatif minimal: installer menolak memasang statusLine ketika sudah ada statusLine asing, dan menu menampilkan cara manual.
- Mesin kamu saat ini: **tidak ada `statusLine`**, jadi tidak ada konflik.

Model app: `ProviderUsageSnapshot { provider, fiveHour, weekly, observedAt, source }` menggantikan `CodexUsageSnapshot` di AppState (Codex tetap diisi dari `account/rateLimits/read`). Sampel Claude disimpan per akun tidak diketahui → satu snapshot global "Claude", sampel terbaru menang, dianggap **stale** setelah `resets_at` lewat atau 30 menit tanpa sampel (ditampilkan abu-abu dengan "last seen").

## 3. Desain informasi baru (mengikuti DESIGN.md / Impeccable)

Prinsip tetap: shell hitam opak, direct rows, satu konteks fokus saat collapsed, warna hanya semantik, tidak ada dashboard. Yang berubah: provider menjadi **atribut kecil** di setiap baris, bukan judul.

### 3.1 Expanded monitor (480 pt, viewport tetap 160/170 pt)

```text
 [Codex] 5h 0% · 4h 54m   7d 100% · 4d 11h   [Claude] 5h 32% · 2h 10m   7d 61% · 3d
 ─────────────────────────────────────────────────────────────────────────────
 📁 Nudge                                                          2 sessions
    ✳ Add Claude provider support                         Working
      Running Xcode tests
    ◎ Fix notch hover hysteresis                          Turn finished
 📁 sample-app
    ✳ Session 3f2a91c0                                     Needs permission
```

- **Usage strip provider-aware.** Satu segmen per provider yang *punya data* (bukan per provider yang terpasang). Format segmen: ikon 18 pt + `5h n%` + `7d n%`; waktu reset pindah ke tooltip/VoiceOver bila dua provider tampil, agar tetap satu baris di 480 pt. Satu provider → format sekarang (dengan waktu reset). Tidak ada data → segmen disembunyikan, bukan "unavailable" (unavailable hanya di tooltip/menu).
- **Ikon provider.** Codex: aset yang ada. Claude: diambil runtime dari `NSWorkspace.icon(forFile:)` Claude.app bila terpasang, fallback SF Symbol netral (`sparkle`). Tidak membundel aset merek baru.
- **Header** `Codex`/`Codex · Claude` dihapus; navigasi-feedback icon tetap di baris usage (kanan). Ruang yang hemat dipakai untuk 1 baris sesi tambahan.
- **Baris sesi:** glyph provider 10 pt di kiri judul (ikon yang sama, monochrome secondary) + label aksesibilitas "Claude" / "Codex". Judul dari §2.1; fallback ID monospaced seperti sekarang (tanpa prefix "Claude session" karena glyph sudah menandai provider).
- **Empty state:** "Waiting for agent activity."
- Urutan grup/sesi tidak berubah (atensi dulu, lalu turn terbaru); provider bukan kriteria urutan.

### 3.2 Collapsed & attention

- Collapsed tetap satu konteks; VoiceOver label menyebut provider ("Claude, Nudge, Working").
- Attention card: judul "Claude has a question" / "Permission needed" (sudah), tambah glyph provider di samping badge project; tombol "Answer in Claude Desktop" / "Return to Claude window" (sudah).
- Completion/failure toast: tidak berubah.

### 3.3 Menu bar

- Gabungkan jadi submenu **Integrations ▸ Codex / Claude Code**; tiap submenu: path config, status hook observed (per provider), install/remove, toggle "Read session titles", dan untuk Claude: "Usage via status line (opt-in)" install/remove.
- `observedHookEvents` dipisah per provider (sekarang Claude dibuang agar status Codex tidak tercampur).

## 4. Fase

### Fase A — Nama sesi Claude + tampilan provider-neutral (tanpa usage)
Scope: T1 (wire `session_title`), T2/T3 reader opt-in, `sessionTitles` untuk Claude, glyph provider per baris, header dihapus, empty state, VoiceOver, observed hooks per provider, menu Integrations.
Kriteria selesai: sesi Claude Desktop menampilkan nama chat yang sama dengan sidebar Desktop; sesi CLI menampilkan judul `/rename` atau AI title bila ada; Codex tidak berubah perilaku (judul, urutan, usage); reader tidak pernah membaca konten pesan; semua kegagalan jatuh ke ID.

### Fase B — Usage Claude via statusLine (opt-in)
Scope: event `StatusSample`, bridge `--statusline` dengan chaining, installer statusLine (backup, parse-before-write, restore byte-identik), `ProviderUsageSnapshot`, usage strip dua provider, staleness.
Kriteria selesai: pada akun Pro/Max, strip Claude terisi setelah respons pertama; status line pengguna (kosong atau milik pengguna) tidak berubah tampilannya; Nudge mati → status line tetap berfungsi tanpa delay terasa; uninstall mengembalikan konfigurasi.

### Fase C — Dokumen desain & scope
Perbarui `PRODUCT.md`, `DESIGN.md`, `.impeccable/surfaces/nudge-ui-notchrootview-swift.md`, `.impeccable/design.json` (komponen usage segment, provider glyph), README, AGENTS.md/brief (Claude sebagai provider kedua, usage ringkas bukan dashboard). Commit `docs` terpisah.

## 5. Data flow & boundary

```text
Claude hooks ─┐                      ┌─ ClaudeTitleReader (actor; T2/T3, read-only, bounded)
              ├→ NudgeBridge → socket → CodexEventMonitor → SessionReducer → snapshot
statusLine ───┘   (--statusline)     └─ UsageStore (actor; Codex app-server + Claude StatusSample)
                                              ↓ @MainActor
                                     AppState.sessionTitles / providerUsage → NotchRootView
```
- `Core` tetap bebas format provider; `session_title` dinormalisasi di adapter menjadi `NudgeEvent.sessionTitle` (bounded) dan hanya mengisi judul bila belum ada judul dengan prioritas lebih tinggi.
- File I/O (T2/T3) dan decode statusLine di luar main actor.

## 6. Failure cases

| Kasus | Perilaku |
|---|---|
| Format T2/T3 berubah di versi Claude baru | Judul hilang → ID; diagnostics "title source unavailable"; status tetap jalan |
| File transcript besar / dikunci | Scan ekor bounded; timeout 200 ms; skip |
| statusLine milik pengguna gagal/timeout | Bridge tetap mengirim sampel, stdout kosong, exit 0 |
| Nudge tidak jalan | Bridge statusLine selesai < 300 ms, chained output tetap tampil |
| `settings.json` malformed | Tidak ditulis; pesan perbaikan |
| Plan tanpa `rate_limits` (API key, Team tanpa data) | Segmen Claude disembunyikan; menu: "Claude usage not reported for this plan" |
| Dua sesi Claude dengan sampel berbeda | Sampel terbaru (`observedAt`) menang |

## 7. File yang disentuh

Fase A: `Nudge/IPC/WireEnvelope.swift`, `Nudge/Integration/Claude/Hooks/ClaudeHookAdapter.swift`, baru `Nudge/Integration/Claude/Metadata/ClaudeTitleReader.swift`, `Nudge/Core/Events/NudgeEvent.swift`, `Nudge/Core/Reducer/SessionReducer.swift`, `Nudge/Services/CodexEventMonitor.swift`, `Nudge/App/NudgeAppDelegate.swift`, `Nudge/App/AppState.swift`, `Nudge/UI/NotchRootView.swift`, `Nudge/UI/NotchComponents.swift` (glyph provider), `Nudge/UI/PlaygroundMenuView.swift`, `Nudge.xcodeproj/project.pbxproj`, tests + fixtures `NudgeIntegrationTests/Fixtures/Claude/Titles/`.
Fase B: `NudgeBridge/main.swift`, `Nudge/Integration/Codex/Hooks/BridgeProcessor.swift`, baru `Nudge/Integration/Claude/StatusLine/ClaudeStatusLineAdapter.swift` + `ClaudeStatusLineInstaller.swift`, baru `Nudge/Services/UsageStore.swift`, `AppState.swift`, `NotchRootView.swift`, `PlaygroundScenario` (demo dua provider), tests.
Fase C: dokumen di atas saja.

## 8. Tests otomatis (hermetic, temp dirs)

- Adapter: `session_title` bounded/sanitized; tidak ada `session_title` untuk Codex; prompt sentinel tetap tidak bocor.
- TitleReader: fixture Desktop JSON (hanya key relevan + sentinel di key lain → tidak terbaca), transcript fixture dengan `custom-title` setelah `ai-title` (custom menang, record terakhir menang), file > 2 MiB, baris rusak, file hilang, archived.
- Reducer/AppState: prioritas T1 > T2 > T3 > ID; judul tidak bocor antar provider dengan raw ID sama.
- StatusLine: ekstraksi field whitelist, sentinel di `cwd`/`transcript_path`/`workspace` tidak keluar; chaining meneruskan stdin dan stdout byte-identik; Nudge mati → selesai < 1 s.
- Installer statusLine: 0→1, idempotent, statusLine asing disimpan & dipulihkan byte-identik, malformed tidak disentuh, backup 0600.
- Usage: staleness, sembunyikan segmen tanpa data, format satu vs dua provider.
- Regression: seluruh suite Codex tetap hijau.

## 9. Verifikasi manual oleh developer

Fase A:
1. Buka sesi di Claude Desktop yang sudah punya judul di sidebar; pastikan baris Nudge menampilkan judul yang sama.
2. Di CLI, jalankan `/rename Coba Nudge`; pastikan judul berubah setelah prompt berikutnya.
3. Sesi CLI baru tanpa rename: catat apakah AI title muncul dan kapan.
4. Jalankan Codex + Claude dalam project yang sama; pastikan glyph provider membedakan baris dan VoiceOver menyebut provider.
5. Matikan "Read session titles"; pastikan judul Claude jatuh ke ID tanpa error.
6. Pastikan tampilan dan judul sesi Codex tidak berubah dari sebelumnya.

Fase B:
1. Pasang usage statusLine dari menu; pastikan backup dibuat dan status line Claude tetap kosong (atau tetap milik kamu bila ada).
2. Kirim satu prompt; segmen Claude muncul dengan persen 5h/7d yang sama dengan `/usage`.
3. Tutup Nudge, pakai Claude; status line tidak lambat atau error.
4. Uji dengan statusLine custom sementara (mis. `echo hi`): tetap tampil "hi" dan Nudge tetap menerima sampel.
5. Uninstall: `statusLine` kembali persis seperti semula.

## 10. Risiko

- **Format tidak resmi (T2/T3)** bisa berubah tanpa pemberitahuan → dibatasi ke judul saja, opt-out, fallback aman, versi Claude dicatat di diagnostics.
- **statusLine bersifat tunggal & terlihat pengguna** → opt-in, chaining, restore byte-identik; stdout tidak pernah berisi teks Nudge.
- **Privasi:** reader membaca file lokal yang juga berisi prompt; mitigasi dengan pencocokan baris tipe sebelum decode, tanpa persist, tanpa log konten.
- **Scope produk:** usage multi-provider bergeser dari "no quota dashboard"; dibatasi ke satu baris ringkas, tanpa histori/grafik, dan didokumentasikan di Fase C.
- **Ruang 480 pt:** dua provider × dua jendela + reset time tidak muat → reset time pindah ke tooltip saat dua provider tampil.
