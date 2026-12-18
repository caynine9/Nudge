import Foundation

/// Where a Claude session title came from. Lower rank wins when several are known.
enum SessionTitleSource: Int, Comparable, Sendable {
    case hook = 0        // hook `session_title` (documented; custom titles only)
    case desktop = 1     // Claude Desktop session record (undocumented, observed locally)
    case transcript = 2  // `custom-title` / `ai-title` records in the transcript (undocumented)
    case codex = 3

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct ClaudeSessionTitle: Equatable, Sendable {
    let title: String
    let source: SessionTitleSource
}

/// Read-only, bounded lookup of a Claude session's display name.
///
/// Both file formats are undocumented, so every failure (missing file, new format, oversized
/// or unreadable data) simply yields no title and the caller falls back to a short ID. Only
/// title fields are ever decoded: message content, prompts, and every other record are skipped.
actor ClaudeTitleReader {
    static let maximumTranscriptTailBytes = 2 * 1024 * 1024
    static let maximumDesktopRecordBytes = 1024 * 1024
    static let maximumIndexedDesktopRecords = 2_000
    static let indexRefreshInterval: TimeInterval = 10

    private struct DesktopRecord: Decodable {
        let cliSessionId: String?
        let title: String?
        let isArchived: Bool?
    }

    private struct TitleRecord: Decodable {
        let type: String
        let customTitle: String?
        let aiTitle: String?
    }

    private struct FileStamp: Equatable { let modified: Date; let size: Int }

    private let desktopRoot: URL
    private let fileManager = FileManager.default
    private var desktopIndex: [String: URL] = [:]
    private var desktopIndexBuiltAt: Date = .distantPast
    private var desktopCache: [URL: (stamp: FileStamp, title: String?)] = [:]
    private var transcriptCache: [URL: (stamp: FileStamp, title: String?)] = [:]
    private var transcriptLocations: [String: URL] = [:]

    init(desktopRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions", isDirectory: true)) {
        self.desktopRoot = desktopRoot
    }

    /// `sessionID` is the raw Claude `session_id` (no `claude:` namespace).
    func title(for sessionID: String, claudeHome: URL, forceRefresh: Bool = false,
               now: Date = Date()) -> ClaudeSessionTitle? {
        guard Self.isSafeSessionID(sessionID) else { return nil }
        if let title = desktopTitle(for: sessionID, forceRefresh: forceRefresh, now: now) {
            return ClaudeSessionTitle(title: title, source: .desktop)
        }
        if let title = transcriptTitle(for: sessionID, claudeHome: claudeHome) {
            return ClaudeSessionTitle(title: title, source: .transcript)
        }
        return nil
    }

    /// A raw ID becomes part of a file name, so anything but a plain identifier is refused.
    static func isSafeSessionID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
    }

    // MARK: Claude Desktop

    private func desktopTitle(for sessionID: String, forceRefresh: Bool, now: Date) -> String? {
        if desktopIndex[sessionID] == nil,
           forceRefresh || now.timeIntervalSince(desktopIndexBuiltAt) >= Self.indexRefreshInterval {
            rebuildDesktopIndex(now: now)
        }
        guard let url = desktopIndex[sessionID] else { return nil }
        guard let stamp = Self.stamp(url) else { desktopIndex[sessionID] = nil; return nil }
        if let cached = desktopCache[url], cached.stamp == stamp { return cached.title }
        let title = Self.decodeDesktopTitle(url, expecting: sessionID, maximumBytes: Self.maximumDesktopRecordBytes)
        desktopCache[url] = (stamp, title)
        return title
    }

    private func rebuildDesktopIndex(now: Date) {
        desktopIndexBuiltAt = now
        guard let enumerator = fileManager.enumerator(
            at: desktopRoot, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return }
        var index: [String: URL] = [:]
        var visited = 0
        for case let url as URL in enumerator {
            // Deleted sessions are kept in `deleted_*` folders; never read them.
            if url.lastPathComponent.hasPrefix("deleted_") { enumerator.skipDescendants(); continue }
            guard url.pathExtension == "json", url.lastPathComponent.hasPrefix("local_") else { continue }
            visited += 1
            if visited > Self.maximumIndexedDesktopRecords { break }
            guard let stamp = Self.stamp(url), stamp.size <= Self.maximumDesktopRecordBytes,
                  let id = Self.decodeDesktopID(url) else { continue }
            index[id] = url
        }
        desktopIndex = index
    }

    private static func decodeDesktopID(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let record = try? JSONDecoder().decode(DesktopRecord.self, from: data) else { return nil }
        return record.cliSessionId
    }

    private static func decodeDesktopTitle(_ url: URL, expecting sessionID: String, maximumBytes: Int) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= maximumBytes,
              let record = try? JSONDecoder().decode(DesktopRecord.self, from: data),
              record.cliSessionId == sessionID, record.isArchived != true else { return nil }
        return ClaudeHookAdapter.sessionTitle(record.title)
    }

    // MARK: Transcript

    private func transcriptTitle(for sessionID: String, claudeHome: URL) -> String? {
        guard let url = transcriptURL(for: sessionID, claudeHome: claudeHome),
              let stamp = Self.stamp(url) else { return nil }
        if let cached = transcriptCache[url], cached.stamp == stamp { return cached.title }
        let title = Self.readTranscriptTitle(url, size: stamp.size)
        transcriptCache[url] = (stamp, title)
        return title
    }

    private func transcriptURL(for sessionID: String, claudeHome: URL) -> URL? {
        if let known = transcriptLocations[sessionID], fileManager.fileExists(atPath: known.path) { return known }
        let projects = claudeHome.appendingPathComponent("projects", isDirectory: true)
        guard let folders = try? fileManager.contentsOfDirectory(
            at: projects, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
        for folder in folders {
            let candidate = folder.appendingPathComponent("\(sessionID).jsonl")
            if fileManager.fileExists(atPath: candidate.path) {
                transcriptLocations[sessionID] = candidate
                return candidate
            }
        }
        return nil
    }

    /// Scans a bounded tail for title records. A custom title beats an AI title; within each
    /// kind the last record wins. Lines are only decoded when they carry a title marker.
    private static func readTranscriptTitle(_ url: URL, size: Int) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let window = min(size, maximumTranscriptTailBytes)
        let offset = UInt64(size - window)
        guard (try? handle.seek(toOffset: offset)) != nil,
              var data = try? handle.read(upToCount: window) else { return nil }
        if offset > 0, let newline = data.firstIndex(of: 0x0A) { data = data.suffix(from: data.index(after: newline)) }
        var custom: String?
        var generated: String?
        let customMarker = Data(#""custom-title""#.utf8)
        let aiMarker = Data(#""ai-title""#.utf8)
        for line in data.split(separator: 0x0A) {
            let isCustom = line.range(of: customMarker) != nil
            let isAI = !isCustom && line.range(of: aiMarker) != nil
            guard isCustom || isAI,
                  let record = try? JSONDecoder().decode(TitleRecord.self, from: Data(line)) else { continue }
            if record.type == "custom-title", let title = ClaudeHookAdapter.sessionTitle(record.customTitle) {
                custom = title
            } else if record.type == "ai-title", let title = ClaudeHookAdapter.sessionTitle(record.aiTitle) {
                generated = title
            }
        }
        return custom ?? generated
    }

    private static func stamp(_ url: URL) -> FileStamp? {
        // `URL.resourceValues` caches per URL instance, which would hide later edits.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date,
              let size = (attributes[.size] as? NSNumber)?.intValue else { return nil }
        return FileStamp(modified: modified, size: size)
    }
}
