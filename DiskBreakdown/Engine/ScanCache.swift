import Foundation

/// The last full scan, saved so DiskBreakdown opens with numbers instead of an empty screen and refreshes in the background.
struct ScanSnapshot: Codable, Sendable, Equatable {
    struct Target: Codable, Sendable, Equatable {
        var total: Int64
        var items: [SizedItem]
        var exists: Bool
        var unreadable: Bool
    }

    var date: Date
    var targets: [String: Target]
    /// Sizes of the pieces DiskBreakdown does not clean (`DiskPiece`); missing in files from older versions.
    var pieces: [String: DiskPieceSize]? = nil
}

/// Small JSON files in Application Support/DiskBreakdown. Failures are ignored: the cache is a nicety.
struct ScanCache: Sendable {
    let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.folder.appending(path: "last-scan.json")
    }

    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(filePath: NSTemporaryDirectory())
        return base.appending(path: "DiskBreakdown", directoryHint: .isDirectory)
    }

    func load() -> ScanSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(ScanSnapshot.self, from: data)
    }

    func save(_ snapshot: ScanSnapshot) {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(snapshot).write(to: fileURL, options: .atomic)
        } catch {}
    }
}

/// Running total of what DiskBreakdown moved to the Trash, kept across launches.
struct FreedLedger: @unchecked Sendable { // UserDefaults is thread-safe
    let defaults: UserDefaults
    static let key = "freedBytesTotal"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var total: Int64 { Int64(defaults.double(forKey: Self.key)) }
    /// How many cleanups moved something, and when the first one was.
    var cleanups: Int { defaults.integer(forKey: "freedCleanups") }
    var since: Date? { defaults.object(forKey: "freedSince") as? Date }

    @discardableResult
    func add(_ bytes: Int64) -> Int64 {
        let next = total + max(0, bytes)
        defaults.set(Double(next), forKey: Self.key)
        if bytes > 0 {
            defaults.set(cleanups + 1, forKey: "freedCleanups")
            if since == nil { defaults.set(Date.now, forKey: "freedSince") }
        }
        return next
    }

    /// Takes back bytes that were put back from the Trash.
    @discardableResult
    func subtract(_ bytes: Int64) -> Int64 {
        let next = max(0, total - max(0, bytes))
        defaults.set(Double(next), forKey: Self.key)
        return next
    }
}
