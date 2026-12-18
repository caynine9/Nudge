# Claude Code — Verifikasi manual oleh developer

Status: **pending**. Hermetic unit/integration tests lulus; tidak satu pun langkah di bawah dijalankan oleh AI.

1. Catat versi Claude Desktop dan Claude Code CLI (`claude --version`), lokasi `settings.json` efektif, dan status trust workspace masing-masing.
2. Di Nudge, buka **Claude Code hooks** → install. Pastikan `~/.claude/settings.json` hanya bertambah entry Nudge (foreign hooks dan setting lain utuh) dan backup dibuat.
3. Mulai sesi baru di Claude Desktop pada project yang dipercaya, kirim prompt yang memakai tool: status berubah thinking → working → selesai tepat sekali.
4. Ulangi di Claude Code CLI; catat event coverage Desktop dan CLI terpisah.
5. Picu permission dan `AskUserQuestion`: kartu attention muncul, tombol membuka Claude Desktop (tombol disabled untuk sesi terminal), dan kartu bersih setelah dijawab di Claude.
6. Tekan Esc saat Claude bekerja: catat apakah `Interrupt` (≥ 2.1.335) atau `idle_prompt` yang muncul dan apakah Nudge menampilkan interrupted, bukan success.
7. Picu error API/auth: Nudge menampilkan failed. Tutup sesi: sesi hilang dari daftar.
8. Tutup Nudge saat Claude bekerja: Claude tetap lanjut tanpa delay atau output aneh.
9. Jalankan Codex dan Claude bersamaan: kedua sesi tampil di daftar tanpa tabrakan.
10. Remove hooks dari menu: hanya entry Nudge terhapus; Codex hooks tidak berubah.
