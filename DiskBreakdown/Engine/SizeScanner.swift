import Foundation

/// The result of measuring one file or folder.
struct Measurement: Sendable, Equatable {
    var bytes: Int64 = 0
    /// What deleting it would give back: lower than `bytes` when files share blocks with copies elsewhere.
    var freeable: Int64 = 0
    var fileCount: Int = 0
    /// Subfolders that could not be read (usually missing Full Disk Access).
    var unreadable: Int = 0
    /// The newest modification date of any file inside.
    var newest: Date?

    init(bytes: Int64 = 0, freeable: Int64? = nil, fileCount: Int = 0, unreadable: Int = 0, newest: Date? = nil) {
        self.bytes = bytes
        self.freeable = freeable ?? bytes
        self.fileCount = fileCount
        self.unreadable = unreadable
        self.newest = newest
    }

    init(_ walk: BulkWalker.Result) {
        self.init(bytes: walk.bytes, freeable: walk.freeable, fileCount: walk.fileCount, unreadable: walk.unreadable,
                  newest: walk.newest)
    }
}

/// One measured item inside a target or folder.
struct SizedItem: Identifiable, Sendable, Equatable, Hashable, Codable {
    var id: URL { url }
    let url: URL
    let bytes: Int64
    let isDirectory: Bool
    let modified: Date?
    /// For a folder: the newest change to any file inside, which says more than the folder's own date.
    var newest: Date? = nil
    /// Folders inside that could not be read (the size may be low).
    var unreadable = 0
    /// What moving it to the Trash and emptying it gives back; nil when not known (older saved scans).
    var freeable: Int64? = nil

    var name: String { url.lastPathComponent }
    /// What removing it really frees: less than `bytes` when its files share space with copies elsewhere
    /// (pnpm's store, NuGet packages, the Photos library).
    var frees: Int64 { min(bytes, freeable ?? bytes) }
    /// When anything in it last changed.
    var lastChanged: Date? {
        switch (modified, newest) {
        case let (a?, b?): max(a, b)
        case let (a, b): a ?? b
        }
    }
}

/// Measures disk usage with `BulkWalker`. Never follows symbolic links, counts allocated (on-disk) size,
/// and counts a hard-linked file once per measured item.
enum SizeScanner {
    /// Total size of a file or folder. Runs off the main thread, limited, and stops when the task is cancelled.
    static func measure(_ url: URL, cache: DirSizeCache? = nil, freeable: Bool = true) async -> Measurement {
        var options = BulkWalker.Options()
        options.cache = cache
        options.measureFreeable = freeable
        return Measurement(await BulkWalker.walkAsync(url.path(percentEncoded: false), options: options))
    }

    /// The same, blocking the calling thread. Use it only off the main thread. `measureFreeable` false skips the
    /// slower "what would deleting free" reads when only the size or the newest change matters.
    static func measureSync(_ url: URL, measureFreeable: Bool = true) -> Measurement {
        var options = BulkWalker.Options()
        options.measureFreeable = measureFreeable
        return Measurement(BulkWalker.walk(url.path(percentEncoded: false), options: options))
    }

    /// Measures each direct child of `folder`, largest first. Symbolic links are listed with size 0.
    /// Children whose real path is in `skipping` are left out without being measured (compared ignoring case,
    /// as the Mac's disk does).
    static func children(of folder: URL, skipping: Set<String> = [], cache: DirSizeCache? = nil,
                         progress: (@Sendable (Int64) -> Void)? = nil) async -> [SizedItem] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: []) else { return [] }
        let skipped = Set(skipping.map(SafetyGuard.fold))
        let wanted = skipping.isEmpty ? entries : entries.filter { !skipped.contains(SafetyGuard.fold(SafetyGuard.realPath($0))) }
        return await withTaskGroup(of: SizedItem.self) { group in
            for entry in wanted {
                group.addTask {
                    let v = try? entry.resourceValues(forKeys: Set(keys))
                    let isLink = v?.isSymbolicLink == true
                    let m = isLink ? Measurement() : await measure(entry, cache: cache)
                    progress?(m.bytes)
                    return SizedItem(url: entry, bytes: m.bytes, isDirectory: v?.isDirectory == true && !isLink,
                                     modified: v?.contentModificationDate, newest: m.newest, unreadable: m.unreadable,
                                     freeable: m.freeable)
                }
            }
            var items: [SizedItem] = []
            for await item in group { items.append(item) }
            return items.sorted { $0.bytes > $1.bytes }
        }
    }
}

/// Free and total space of the startup volume's data partition.
struct VolumeStatus: Sendable, Equatable {
    let total: Int64
    let available: Int64
    /// What macOS can free by itself (purgeable space, local snapshots), included in "available for important usage".
    let availableForImportantUsage: Int64
    /// The disk's name as Finder shows it.
    var name = "Macintosh HD"

    var used: Int64 { total - available }
    var usedFraction: Double { total > 0 ? Double(used) / Double(total) : 0 }
    var purgeable: Int64 { max(0, availableForImportantUsage - available) }

    static func current(for url: URL = URL(filePath: NSHomeDirectory())) -> VolumeStatus? {
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
            .volumeLocalizedNameKey,
        ]
        guard let v = try? url.resourceValues(forKeys: keys), let total = v.volumeTotalCapacity,
              let available = v.volumeAvailableCapacity else { return nil }
        return VolumeStatus(total: Int64(total), available: Int64(available),
                            availableForImportantUsage: v.volumeAvailableCapacityForImportantUsage ?? Int64(available),
                            name: v.volumeLocalizedName ?? "Macintosh HD")
    }
}

/// The measured size of one `DiskPiece`.
struct DiskPieceSize: Codable, Sendable, Equatable {
    var bytes: Int64
    /// Some folders could not be read, so the size may be low.
    var partial = false

    /// Measures `roots` and takes out the cleanup-location items inside them, so nothing is counted twice.
    static func measure(roots: [URL], excluding items: [SizedItem], cache: DirSizeCache?) async -> DiskPieceSize {
        let existing = roots.filter { FileManager.default.fileExists(atPath: $0.path) }
        let measured = await withTaskGroup(of: Measurement.self) { group in
            // Only the size matters here, so skip the slower "what would deleting free" reads (the Photos library
            // alone is hundreds of thousands of cloned files). `cache` must be one used only this way.
            for root in existing { group.addTask { await SizeScanner.measure(root, cache: cache, freeable: false) } }
            var all: [Measurement] = []
            for await m in group { all.append(m) }
            return all
        }
        let realRoots = existing.map(SafetyGuard.realPath)
        let inside = items.filter { item in
            let path = SafetyGuard.realPath(item.url)
            return realRoots.contains { path.hasPrefix($0 + "/") }
        }
        let total = measured.reduce(0) { $0 + $1.bytes } - inside.reduce(0) { $0 + $1.bytes }
        return DiskPieceSize(bytes: max(0, total), partial: measured.contains { $0.unreadable > 0 })
    }
}
