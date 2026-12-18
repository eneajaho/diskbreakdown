import CryptoKit
import Darwin
import Foundation
import Synchronization

/// One copy in a group of identical files.
struct DuplicateFile: Sendable, Hashable, Identifiable {
    var id: String { path }
    let path: String
    /// Logical size in bytes (the same for every copy in a group).
    let bytes: Int64
    let modified: Date
    let device: Int32
    let inode: UInt64
    /// Bytes on disk that only this file uses. An APFS clone (`cp -c`, Finder's Duplicate) shares its
    /// blocks with the original, so its private size is close to zero and trashing it frees almost nothing.
    let privateBytes: Int64
    /// False when `SafetyGuard` would refuse it (it sits in a protected folder): such a copy can only be kept.
    let removable: Bool
    /// Inside a git (or Mercurial, Subversion, Jujutsu) working copy: a project may need this very file, so it is
    /// listed but never ticked by default.
    var inRepository = false

    var url: URL { URL(filePath: path) }
    var name: String { (path as NSString).lastPathComponent }
    /// True when removing this copy would free less than a tenth of its size.
    var isClone: Bool { privateBytes < bytes / 10 }
}

/// Files whose contents are byte-for-byte identical (same size, same SHA-256).
struct DuplicateGroup: Sendable, Hashable, Identifiable {
    /// The SHA-256 of the contents, in hex.
    let id: String
    /// Size of each copy.
    let bytes: Int64
    let files: [DuplicateFile]

    /// Which copy is kept by default.
    enum KeepRule: String, CaseIterable, Sendable, Identifiable {
        case shortestPath = "Shortest path"
        case oldest = "Oldest"
        case newest = "Newest"
        var id: String { rawValue }
    }

    /// The copy `rule` keeps. A copy that cannot be removed anyway (protected folder) is always preferred, then a copy
    /// inside a code repository (the project may need it there, so it is never ticked anyway): a group with one copy
    /// in a project and one in Downloads keeps the project's and ticks the other.
    func keeper(_ rule: KeepRule) -> DuplicateFile {
        let pool = files.contains { !$0.removable } ? files.filter { !$0.removable }
            : files.contains { $0.inRepository } ? files.filter { $0.inRepository } : files
        return pool.min { a, b in
            switch rule {
            case .shortestPath: Self.shorter(a.path, b.path)
            case .oldest: a.modified != b.modified ? a.modified < b.modified : Self.shorter(a.path, b.path)
            case .newest: a.modified != b.modified ? a.modified > b.modified : Self.shorter(a.path, b.path)
            }
        }!
    }

    /// The copies ticked for the Trash by default: every removable copy except the one `rule` keeps, and except
    /// copies inside a code repository (the project may need them where they are).
    func defaultSelection(_ rule: KeepRule) -> Set<String> {
        let keep = keeper(rule).path
        return Set(files.filter { $0.removable && !$0.inRepository && $0.path != keep }.map(\.path))
    }

    /// `selection` limited to removable copies of this group, or nil when it would remove every copy.
    /// DiskBreakdown never moves the last copy of a file.
    func validated(_ selection: Set<String>) -> Set<String>? {
        let chosen = Set(files.filter { $0.removable && selection.contains($0.path) }.map(\.path))
        return chosen.count < files.count ? chosen : nil
    }

    /// Space the Trash would give back once emptied: the private sizes of the copies removed.
    func reclaimable(_ selection: Set<String>) -> Int64 {
        guard let chosen = validated(selection) else { return 0 }
        return files.filter { chosen.contains($0.path) }.reduce(0) { $0 + $1.privateBytes }
    }

    /// What the copies `rule` ticks by default give back.
    func defaultReclaimable(_ rule: KeepRule) -> Int64 { reclaimable(defaultSelection(rule)) }

    /// The least a group must give back, with its default ticks, to be listed among the duplicates worth removing.
    static let worthMinimumBytes: Int64 = 1_000_000

    /// True when the copies ticked by default free real space: at least 1 MB and at least a tenth of one copy, the
    /// same tenth below which a single copy counts as an APFS clone. Not worth it: every removable copy is a clone of
    /// another (they share their blocks), or every copy sits in a code repository, so nothing is ticked.
    func isWorthRemoving(_ rule: KeepRule) -> Bool { isWorth(freeing: defaultReclaimable(rule)) }

    private func isWorth(freeing freed: Int64) -> Bool { freed >= max(Self.worthMinimumBytes, bytes / 10) }

    /// Groups worth removing, the most space given back first, and the rest, the biggest first (size times copies).
    /// Judged by the default ticks, never by the user's own, so ticking a copy by hand moves no group.
    static func split(_ groups: [DuplicateGroup], keep rule: KeepRule) -> (worth: [DuplicateGroup], notWorth: [DuplicateGroup]) {
        let freed = Dictionary(groups.map { ($0.id, $0.defaultReclaimable(rule)) }, uniquingKeysWith: { a, _ in a })
        let worth = groups.filter { $0.isWorth(freeing: freed[$0.id]!) }.sorted {
            let (a, b) = (freed[$0.id]!, freed[$1.id]!)
            return a != b ? a > b : $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.id < $1.id
        }
        let notWorth = groups.filter { !$0.isWorth(freeing: freed[$0.id]!) }.sorted {
            let (a, b) = ($0.bytes * Int64($0.files.count), $1.bytes * Int64($1.files.count))
            return a != b ? a > b : $0.id < $1.id
        }
        return (worth, notWorth)
    }

    /// Fewer folders first, then the shorter path, then alphabetical.
    static func shorter(_ a: String, _ b: String) -> Bool {
        let (ca, cb) = (a.split(separator: "/").count, b.split(separator: "/").count)
        if ca != cb { return ca < cb }
        if a.count != b.count { return a.count < b.count }
        return a < b
    }
}

/// Finds identical files in the home folder: group by size, drop hard links of one file, compare a quick
/// hash of the first and last 64 KB, then confirm with a full SHA-256. Reads run on a few GCD threads
/// (never Swift's shared pool) and stop when cancelled.
enum DuplicateFinder {
    struct Progress: Sendable, Equatable {
        enum Phase: Sendable, Equatable {
            /// Walking the home folder.
            case listing
            /// Hashing the first and last 64 KB of files that share a size.
            case comparing
            /// Hashing whole files whose quick hashes matched.
            case confirming
        }
        var phase: Phase
        var done = 0
        var total = 0
    }

    /// Folders of the home folder itself that are never searched: Library (app data and cloud folders) and the Trash.
    static let skippedHomeFolders: Set<String> = ["Library", ".Trash"]
    /// Folders that are never entered, wherever they are. Hidden folders (.git, .venv, ~/.npm…) are skipped
    /// too: they hold tools' data, where removing one file can break the tool.
    static let skippedFolderNames: Set<String> = ["node_modules", "DerivedData", "CoreSimulator", "Pods", "Carthage",
                                                  "venv", "site-packages", "__pycache__", "bower_components"]
    // Packages are never entered either: removing one file from inside one can break it. The walk skips every
    // folder named like one (`SafetyGuard.isPackageName`: the endings in `SafetyGuard.packageSuffixes` and any
    // extension macOS knows as a package, such as Keynote's or Scrivener's) and every folder marked a package only
    // by its Finder bundle bit (`BulkWalker.Options.skipPackages`). Case is ignored.
    // A project's build output and other regenerable folders (bin and obj beside a .csproj, target beside Cargo.toml,
    // dist or build beside package.json…) are not entered either: they are judged by the Project build folders rules
    // (`ProjectFolderFinder.isBuildFolder`), so a `build` folder with no project marker beside it is still searched.

    static let edgeBytes = 64 * 1024
    static let chunkBytes = 1024 * 1024
    static let hashingThreads = 4

    /// Searches `home` and returns groups of identical files, the most space to get back first.
    /// Blocks the calling thread; use `findAsync` from Swift concurrency.
    static func find(in home: URL, minimumBytes: Int64, safety: SafetyGuard? = nil,
                     progress: @escaping @Sendable (Progress) -> Void = { _ in },
                     isCancelled: @escaping @Sendable () -> Bool = { false }) -> [DuplicateGroup] {
        let safety = safety ?? SafetyGuard(home: home)
        progress(Progress(phase: .listing))
        let candidates = listCandidates(in: home, minimumBytes: minimumBytes, isCancelled: isCancelled)
        if isCancelled() { return [] }

        // Same size, and more than one distinct file (inode) of it.
        let bySize = Dictionary(grouping: candidates, by: \.bytes).values.filter { $0.count > 1 }.flatMap { $0 }
        let quick = hashAll(bySize, phase: .comparing, progress: progress, isCancelled: isCancelled) { quickHash($0) }
        if isCancelled() { return [] }

        // Files small enough to be covered by the quick hash need no second pass.
        let sameQuick = Dictionary(grouping: zip(bySize, quick).compactMap { file, hash in hash.map { (file, $0) } },
                                   by: { "\($0.0.bytes)-\($0.1)" }).values.filter { $0.count > 1 }.flatMap { $0 }
        let needFull = sameQuick.filter { $0.0.bytes > Int64(2 * edgeBytes) }.map(\.0)
        let full = hashAll(needFull, phase: .confirming, progress: progress, isCancelled: isCancelled) { fullHash($0, isCancelled: isCancelled) }
        if isCancelled() { return [] }
        var digests: [String: String] = [:]
        for (file, hash) in sameQuick where file.bytes <= Int64(2 * edgeBytes) { digests[file.path] = hash }
        for (file, hash) in zip(needFull, full) { if let hash { digests[file.path] = hash } }

        var repositories = RepositoryLookup(home: home)
        let groups = Dictionary(grouping: sameQuick.map(\.0).filter { digests[$0.path] != nil },
                                by: { "\($0.bytes)-\(digests[$0.path]!)" })
            .values.filter { $0.count > 1 }
            .map { members -> DuplicateGroup in
                let files = members.map { c in
                    DuplicateFile(path: c.path, bytes: c.bytes, modified: c.modified, device: c.device, inode: c.inode,
                                  privateBytes: privateSize(of: c.path) ?? c.allocated,
                                  removable: (try? safety.check(URL(filePath: c.path), allowedRoots: [home])) != nil,
                                  inRepository: repositories.contains(c.path))
                }.sorted { DuplicateGroup.shorter($0.path, $1.path) }
                return DuplicateGroup(id: digests[members[0].path]!, bytes: members[0].bytes, files: files)
            }
        return groups.sorted {
            let (a, b) = ($0.reclaimable($0.defaultSelection(.shortestPath)), $1.reclaimable($1.defaultSelection(.shortestPath)))
            return a != b ? a > b : $0.bytes > $1.bytes
        }
    }

    /// Runs `find` on a GCD thread and stops early when the calling task is cancelled.
    static func findAsync(in home: URL, minimumBytes: Int64,
                          progress: @escaping @Sendable (Progress) -> Void = { _ in }) async -> [DuplicateGroup] {
        let flag = CancelFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<[DuplicateGroup], Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: find(in: home, minimumBytes: minimumBytes, progress: progress,
                                                        isCancelled: { flag.isSet }))
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    // MARK: Listing

    struct Candidate: Sendable, Equatable {
        let path: String
        let bytes: Int64
        let allocated: Int64
        let modified: Date
        let device: Int32
        let inode: UInt64
    }

    /// Regular files of at least `minimumBytes` outside the skipped folders, one path per inode
    /// (hard links of one file are the same data, not duplicates), and never cloud placeholders.
    static func listCandidates(in home: URL, minimumBytes: Int64,
                               isCancelled: @escaping @Sendable () -> Bool = { false }) -> [Candidate] {
        var options = BulkWalker.Options()
        options.skipDirectoryNames = skippedFolderNames
        options.skipPackages = true
        options.skipHiddenDirectories = true
        options.skipDirectory = { ProjectFolderFinder.isBuildFolder($0) }
        // Allocated size can be a little below the logical size (compressed files), so collect generously.
        options.largeFileThreshold = max(1, minimumBytes / 2)
        let homePath = home.path(percentEncoded: false)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: homePath)) ?? []
        var paths: [String] = []
        // Names are compared ignoring case, as the Mac's disk does ("LIBRARY" is ~/Library).
        let skippedHome = Set(skippedHomeFolders.map(SafetyGuard.fold))
        let skippedNames = Set(skippedFolderNames.map(SafetyGuard.fold))
        for name in entries.sorted() where !skippedHome.contains(SafetyGuard.fold(name)) && !name.hasPrefix(".") {
            if isCancelled() { return [] }
            let path = (homePath as NSString).appendingPathComponent(name)
            if !skippedNames.contains(SafetyGuard.fold(name)), !SafetyGuard.isPackageName(name), !SafetyGuard.hasBundleBit(path),
               !ProjectFolderFinder.isBuildFolder(path) {
                paths += BulkWalker.walk(path, options: options, isCancelled: isCancelled).largeFiles.map(\.path)
            }
        }
        var seen = Set<String>()
        var result: [Candidate] = []
        for path in paths {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { continue }
            // A dataless file is a cloud placeholder: reading it would download it.
            if info.st_flags & UInt32(SF_DATALESS) != 0 { continue }
            guard Int64(info.st_size) >= minimumBytes else { continue }
            guard seen.insert("\(info.st_dev):\(info.st_ino)").inserted else { continue }
            result.append(Candidate(path: path, bytes: Int64(info.st_size), allocated: Int64(info.st_blocks) * 512,
                                    modified: DuplicateRemoval.date(info.st_mtimespec),
                                    device: info.st_dev, inode: UInt64(info.st_ino)))
        }
        return result
    }

    /// Says whether a path is inside a code repository: some folder between it and the home folder holds `.git`,
    /// `.hg`, `.svn` or `.jj`. The home folder itself doesn't count (a dotfiles repository there ignores the rest).
    struct RepositoryLookup {
        let home: String
        private var known: [String: Bool] = [:]

        /// `home` spelled as the walk spells the paths it finds.
        init(home: URL) {
            var path = home.path(percentEncoded: false)
            if path.count > 1, path.hasSuffix("/") { path.removeLast() }
            self.home = path
        }

        mutating func contains(_ path: String) -> Bool {
            var folder = (path as NSString).deletingLastPathComponent
            var visited: [String] = []
            var found = false
            while folder.count > home.count, folder.hasPrefix(home + "/") {
                if let answer = known[folder] { found = answer; break }
                visited.append(folder)
                if [".git", ".hg", ".svn", ".jj"].contains(where: { name in
                    var info = stat()
                    return lstat((folder as NSString).appendingPathComponent(name), &info) == 0
                }) { found = true; break }
                folder = (folder as NSString).deletingLastPathComponent
            }
            for seen in visited { known[seen] = found }
            return found
        }
    }

    // MARK: Hashing

    private static func hashAll(_ files: [Candidate], phase: Progress.Phase,
                                progress: @escaping @Sendable (Progress) -> Void,
                                isCancelled: @escaping @Sendable () -> Bool,
                                _ hash: @escaping @Sendable (Candidate) -> String?) -> [String?] {
        guard !files.isEmpty else { return [] }
        progress(Progress(phase: phase, done: 0, total: files.count))
        let done = Atomic<Int>(0)
        return parallelMap(files, width: hashingThreads, isCancelled: isCancelled) { file in
            let result = isCancelled() ? nil : hash(file)
            let count = done.add(1, ordering: .relaxed).newValue
            progress(Progress(phase: phase, done: count, total: files.count))
            return result
        }
    }

    /// SHA-256 of the first and last 64 KB (the whole file when it is smaller than 128 KB), plus the size.
    static func quickHash(_ file: Candidate) -> String? {
        withFile(file.path) { fd in
            var hasher = SHA256()
            let size = Int(file.bytes)
            let head = min(size, edgeBytes)
            guard let first = readExactly(fd, offset: 0, count: head) else { return nil }
            hasher.update(data: first)
            if size > head {
                let tailStart = max(head, size - edgeBytes)
                guard let last = readExactly(fd, offset: tailStart, count: size - tailStart) else { return nil }
                hasher.update(data: last)
            }
            return hex(hasher.finalize())
        }
    }

    /// SHA-256 of the whole file, read in 1 MB chunks. Nil if the file shrank, grew or could not be read.
    static func fullHash(_ file: Candidate, isCancelled: () -> Bool = { false }) -> String? {
        withFile(file.path) { fd in
            _ = fcntl(fd, F_NOCACHE, 1) // big one-off reads: don't push everything else out of memory
            var hasher = SHA256()
            var buffer = [UInt8](repeating: 0, count: chunkBytes)
            var total: Int64 = 0
            while true {
                if isCancelled() { return nil }
                let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, chunkBytes) }
                if n < 0 { return nil }
                if n == 0 { break }
                buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
                total += Int64(n)
            }
            return total == file.bytes ? hex(hasher.finalize()) : nil
        }
    }

    private static func withFile(_ path: String, _ body: (Int32) -> String?) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return body(fd)
    }

    private static func readExactly(_ fd: Int32, offset: Int, count: Int) -> Data? {
        var data = Data(count: count)
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
        return n == count ? data : nil
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Calls `body` for every item on at most `width` threads and returns the results in order.
    static func parallelMap<T: Sendable, R: Sendable>(_ items: [T], width: Int,
                                                      isCancelled: @escaping @Sendable () -> Bool,
                                                      _ body: @escaping @Sendable (T) -> R?) -> [R?] {
        let next = Atomic<Int>(0)
        let results = Mutex<[R?]>(Array(repeating: nil, count: items.count))
        DispatchQueue.concurrentPerform(iterations: max(1, min(width, items.count))) { _ in
            while !isCancelled() {
                let index = next.add(1, ordering: .relaxed).oldValue
                guard index < items.count else { return }
                let value = body(items[index])
                results.withLock { $0[index] = value }
            }
        }
        return results.withLock { $0 }
    }

    // MARK: APFS private size

    private static let cmnExtPrivateSize: UInt32 = 0x0000_0008 // ATTR_CMNEXT_PRIVATESIZE

    /// Bytes on disk used by this file alone (not shared with an APFS clone or snapshot), or nil when the
    /// volume cannot say (not APFS).
    static func privateSize(of path: String) -> Int64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.forkattr = cmnExtPrivateSize // with FSOPT_ATTR_CMN_EXTENDED this field holds ATTR_CMNEXT_* bits
        var buffer = [UInt8](repeating: 0, count: 32)
        let status = buffer.withUnsafeMutableBytes {
            getattrlist(path, &request, $0.baseAddress, $0.count, UInt32(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW))
        }
        guard status == 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            raw.loadUnaligned(as: UInt32.self) >= 12 ? raw.loadUnaligned(fromByteOffset: 4, as: Int64.self) : nil
        }
    }
}

/// Moves the chosen copies of duplicate groups to the Trash, never the last copy of anything.
enum DuplicateRemoval {
    struct Plan: Sendable, Equatable {
        /// Copies to move, each with the space it frees (its private size).
        var items: [SizedItem] = []
        var refused: [String] = []
    }

    /// Checks each group again: at least one copy stays, the kept copy is still on disk unchanged,
    /// and nothing chosen changed since the search.
    static func plan(_ groups: [DuplicateGroup], selections: [String: Set<String>]) -> Plan {
        var plan = Plan()
        for group in groups {
            let selection = selections[group.id] ?? []
            guard !selection.isEmpty else { continue }
            guard let chosen = group.validated(selection) else {
                plan.refused.append("\(group.files[0].name): every copy was ticked, so none was moved. Keep at least one.")
                continue
            }
            let kept = group.files.filter { !chosen.contains($0.path) }
            guard kept.contains(where: unchanged) else {
                plan.refused.append("\(group.files[0].name): the copy you keep changed or is gone; search again.")
                continue
            }
            for file in group.files where chosen.contains(file.path) {
                if unchanged(file) {
                    plan.items.append(SizedItem(url: file.url, bytes: file.privateBytes, isDirectory: false,
                                                modified: file.modified))
                } else {
                    plan.refused.append("\(file.name) changed since the search; search again.")
                }
            }
        }
        return plan
    }

    /// Everything goes through `TrashService` with the home folder as the only allowed root.
    static func trash(_ groups: [DuplicateGroup], selections: [String: Set<String>], home: URL,
                      service: TrashService) -> TrashOutcome {
        let plan = plan(groups, selections: selections)
        service.log?.record(plan.refused.map { .skipped(nil, reason: $0) })
        var outcome = service.moveToTrash(plan.items, allowedRoots: [home], action: "Duplicates")
        outcome.refused = plan.refused + outcome.refused
        return outcome
    }

    /// Same file (disk and inode), same size and same modification time as when it was found.
    static func unchanged(_ file: DuplicateFile) -> Bool {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return Int64(info.st_size) == file.bytes && info.st_dev == file.device && UInt64(info.st_ino) == file.inode
            && abs(Self.date(info.st_mtimespec).timeIntervalSince(file.modified)) < 0.000_01
    }

    /// Modification time with its fraction of a second, so a rewrite within the same second is noticed.
    static func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
    }
}
