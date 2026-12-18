import Foundation

/// Plan usage as Claude Desktop last recorded it. Percentages only: the file has no reset times.
struct ClaudeDesktopUsageSample: Equatable, Sendable {
    let fiveHour: Int
    let sevenDay: Int
    let observedAt: Date
}

/// Read-only reader for Claude Desktop's local `plan-usage-history.json` (undocumented format, so every
/// failure just means "no sample"). Only `t` and `u.fh`/`u.sd` of the newest sample are decoded; the
/// organization id and everything else in the file is never decoded or kept. Claude Desktop's Code tab
/// does not run the status line, so this is the only local source of its usage.
actor ClaudeDesktopUsageReader {
    static let maximumFileBytes = 256 * 1024

    private struct File: Decodable { let samples: [Sample] }
    private struct Sample: Decodable {
        struct Usage: Decodable { let fh: Int; let sd: Int }
        let t: Int64
        let u: Usage
    }

    private let file: URL
    private var stamp: (modified: Date, size: Int)?
    private var cached: ClaudeDesktopUsageSample?

    init(file: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/plan-usage-history.json")) {
        self.file = file
    }

    func latest() -> ClaudeDesktopUsageSample? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, size > 0, size <= Self.maximumFileBytes,
              let modified = attributes[.modificationDate] as? Date else {
            stamp = nil
            cached = nil
            return nil
        }
        if let stamp, stamp.modified == modified, stamp.size == size { return cached }
        stamp = (modified, size)
        cached = Self.parse(file)
        return cached
    }

    private static func parse(_ file: URL) -> ClaudeDesktopUsageSample? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let decoded = try? JSONDecoder().decode(File.self, from: data),
              let newest = decoded.samples.max(by: { $0.t < $1.t }),
              (0...100).contains(newest.u.fh), (0...100).contains(newest.u.sd), newest.t > 0 else { return nil }
        // Millisecond epochs are above 1e11; anything smaller is seconds.
        let seconds = newest.t > 100_000_000_000 ? TimeInterval(newest.t) / 1_000 : TimeInterval(newest.t)
        return ClaudeDesktopUsageSample(fiveHour: newest.u.fh, sevenDay: newest.u.sd,
                                        observedAt: Date(timeIntervalSince1970: seconds))
    }
}
