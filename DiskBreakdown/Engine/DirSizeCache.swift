import CoreServices
import Foundation

/// Remembers the total size of every big folder (500+ files inside) from the last scan, and uses the macOS
/// file-system event journal (FSEvents) to learn which folders changed since. A walk then reuses the remembered
/// total of any folder that did not change instead of reading it again, so a second scan takes seconds.
///
/// The journal is read per item (file events). A remembered folder is reused only when no item inside it changed
/// and no folder at or above it was created, removed, renamed, replaced or had its permissions changed (that is
/// how a folder moved into place is caught). Anything unsure (a different volume, dropped or wrapped events,
/// history that could not be read) throws the whole cache away.
final class DirSizeCache: @unchecked Sendable {
    struct Entry: Codable, Sendable, Equatable {
        var bytes: Int64
        var files: Int
        var unreadable: Int
        /// Newest modification time inside, seconds since 1970.
        var newest: Int
        /// What deleting it would give back (see `BulkWalker.Result.freeable`).
        /// Known limit: this can go stale without any event inside the folder. A clone or hard link shares blocks
        /// with a peer elsewhere (pnpm's store, the NuGet cache); when that peer is deleted, these blocks become
        /// private and deleting this folder would free more than remembered. It is only a number on screen (it
        /// never decides what moves), and it is right again once anything inside changes or the cache is reset.
        var freeable: Int64 = 0
    }

    /// What FSEvents reported since the saved event ID.
    struct Changes: Sendable, Equatable {
        /// Items (files, links) that changed: every folder above them has a new total.
        var changed: Set<String> = []
        /// Folders whose whole subtree must be read again (created, removed, renamed, replaced, permissions).
        var deep: Set<String> = []
        /// The history could not be trusted: forget everything.
        var invalidateAll = false
    }

    private struct Stored: Codable {
        var version = 4
        var volume: String
        var eventID: UInt64
        var entries: [String: Entry]
    }

    static let minimumFiles = 500

    private let lock = NSLock()
    private var entries: [String: Entry]
    private var fresh: [String: Entry] = [:]
    /// Every folder that contains a change (all ancestors of changed items and of deep folders).
    private let dirtyTrees: Set<String>
    private let deep: Set<String>
    private let fileURL: URL?
    private let volume: String
    private let baseline: UInt64
    /// The folder the journal was read for. Folders outside it are never reused or remembered: nothing would tell
    /// DiskBreakdown when they change. Nil means everything (tests that bring their own history).
    private let root: String?
    private(set) var reused = 0

    /// For tests and for callers that bring their own history.
    init(entries: [String: Entry], changes: Changes, fileURL: URL? = nil, volume: String = "", baseline: UInt64 = 0,
         root: String? = nil) {
        self.root = root
        self.entries = changes.invalidateAll ? [:] : entries
        var trees = Set<String>()
        for path in changes.changed.union(changes.deep) {
            var current = Substring(path)
            // Stop at an ancestor that is already in the set: its own ancestors are too.
            while trees.insert(String(current)).inserted {
                guard let slash = current.lastIndex(of: "/"), slash != current.startIndex else {
                    trees.insert("/")
                    break
                }
                current = current[..<slash]
            }
        }
        self.dirtyTrees = trees
        self.deep = changes.deep
        self.fileURL = fileURL
        self.volume = volume
        self.baseline = baseline
    }

    // MARK: Use during a walk

    /// The remembered totals of `path`, if it is safe to reuse them.
    func cached(_ path: String) -> Entry? {
        guard isValid(path) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[path] else { return nil }
        reused += 1
        return entry
    }

    /// Nothing changed inside `path`, and neither it nor any folder above it was replaced.
    private func isValid(_ path: String) -> Bool {
        guard covers(path) else { return false }
        if dirtyTrees.contains(path) { return false }
        guard !deep.isEmpty else { return true }
        var current = Substring(path)
        while true {
            if deep.contains(String(current)) { return false }
            guard let slash = current.lastIndex(of: "/"), slash != current.startIndex else { return !deep.contains("/") }
            current = current[..<slash]
        }
    }

    func store(_ path: String, _ entry: Entry) {
        guard covers(path) else { return }
        lock.lock(); defer { lock.unlock() }
        fresh[path] = entry
    }

    /// The journal watches `path` (it is the root or inside it).
    private func covers(_ path: String) -> Bool {
        guard let root, root != "/" else { return true }
        return path == root || path.hasPrefix(root + "/")
    }

    // MARK: Session

    static var defaultFile: URL { ScanCache.folder.appending(path: "folder-sizes.plist") }
    /// For the pieces of the disk DiskBreakdown doesn't clean, measured without what deleting would free.
    static var piecesFile: URL { ScanCache.folder.appending(path: "piece-sizes.plist") }
    /// For the project build folder search.
    static var projectsFile: URL { ScanCache.folder.appending(path: "project-sizes.plist") }

    /// Loads the saved sizes and asks FSEvents what changed under `root` since they were saved.
    /// Takes the new baseline first, so changes made during the scan are seen next time.
    static func begin(root: String, fileURL: URL = defaultFile) -> DirSizeCache {
        let baseline = FSEventsGetCurrentEventId()
        let volume = volumeID(of: root)
        let watched = BulkWalker.canonicalPath(root) ?? root
        guard let data = try? Data(contentsOf: fileURL),
              let stored = try? PropertyListDecoder().decode(Stored.self, from: data),
              stored.version == 4, stored.volume == volume, !volume.isEmpty, stored.eventID <= baseline else {
            return DirSizeCache(entries: [:], changes: Changes(), fileURL: fileURL, volume: volume, baseline: baseline,
                                root: watched)
        }
        let changes = FSEventsHistory.changes(under: root, since: stored.eventID)
        return DirSizeCache(entries: stored.entries, changes: changes, fileURL: fileURL, volume: volume, baseline: baseline,
                            root: watched)
    }

    /// Keeps the remembered sizes that are still valid plus everything measured now, for next time.
    func save() {
        guard let fileURL, !volume.isEmpty else { return }
        let kept = merged()
        let stored = Stored(volume: volume, eventID: baseline, entries: kept)
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListEncoder().encode(stored).write(to: fileURL, options: .atomic)
        } catch {}
    }

    /// The remembered sizes that are still valid, plus everything measured during this scan.
    func merged() -> [String: Entry] {
        lock.lock(); defer { lock.unlock() }
        var kept = entries.filter { path, _ in isValid(path) }
        kept.merge(fresh) { _, new in new }
        return kept
    }

    /// FSEvents' identity of the volume, so a cache from another disk (or a reset journal) is never used.
    private static func volumeID(of path: String) -> String {
        var info = stat()
        guard stat(path, &info) == 0, let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return "" }
        return CFUUIDCreateString(nil, uuid) as String? ?? ""
    }
}

/// Replays the FSEvents journal from an event ID up to now.
enum FSEventsHistory {
    private final class Collector: @unchecked Sendable {
        let lock = NSLock()
        var changes = DirSizeCache.Changes()
        let done = DispatchSemaphore(value: 0)
        var finished = false
    }

    static func changes(under root: String, since eventID: UInt64, timeout: TimeInterval = 15) -> DirSizeCache.Changes {
        let collector = Collector()
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(collector).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let collector = Unmanaged<Collector>.fromOpaque(info).takeUnretainedValue()
            let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            collector.lock.lock(); defer { collector.lock.unlock() }
            for i in 0..<count {
                let flag = Int(flags[i])
                if flag & kFSEventStreamEventFlagHistoryDone != 0 {
                    if !collector.finished { collector.finished = true; collector.done.signal() }
                    continue
                }
                let trouble = kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
                    | kFSEventStreamEventFlagEventIdsWrapped | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUnmount
                if flag & trouble != 0 { collector.changes.invalidateAll = true; continue }
                guard i < list.count else { continue }
                var path = list[i]
                if path.count > 1, path.hasSuffix("/") { path.removeLast() }
                let itemFlags = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                    | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified
                    | kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemChangeOwner
                    | kFSEventStreamEventFlagItemXattrMod | kFSEventStreamEventFlagItemFinderInfoMod
                    | kFSEventStreamEventFlagItemCloned
                let isFile = flag & (kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsSymlink
                    | kFSEventStreamEventFlagItemIsHardlink | kFSEventStreamEventFlagItemIsLastHardlink) != 0
                if flag & kFSEventStreamEventFlagMustScanSubDirs != 0 || flag & itemFlags == 0
                    || flag & kFSEventStreamEventFlagItemIsDir != 0 || !isFile {
                    // A folder itself changed (or the journal only knows "something in here"): read it all again.
                    collector.changes.deep.insert(path)
                } else {
                    collector.changes.changed.insert(path)
                }
            }
        }
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagNoDefer
            | kFSEventStreamCreateFlagFileEvents)
        guard let stream = FSEventStreamCreate(nil, callback, &context, [root] as CFArray, eventID, 0, flags) else {
            return DirSizeCache.Changes(invalidateAll: true)
        }
        let queue = DispatchQueue(label: "diskbreakdown.fsevents-history")
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return DirSizeCache.Changes(invalidateAll: true)
        }
        let completed = collector.done.wait(timeout: .now() + timeout) == .success
        // The callback gets the collector unretained, so it must outlive every callback: after the stream is stopped
        // and invalidated, wait for anything already queued (a late callback after a timeout) before letting it go.
        return withExtendedLifetime(collector) {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            queue.sync {}
            FSEventStreamRelease(stream)
            collector.lock.lock(); defer { collector.lock.unlock() }
            var result = collector.changes
            if !completed { result.invalidateAll = true }
            return result
        }
    }
}
