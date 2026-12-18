import Darwin
import Foundation
import Synchronization

/// Walks a folder tree with `getattrlistbulk(2)`: one system call returns the name, type, size, link count and
/// modification date of many entries at once, which is several times faster than `FileManager`'s enumerator
/// (one `URL` and several `stat` calls per file). Large trees are walked by a few threads that share one queue
/// of folders. Symbolic links are never followed. A file with several hard links counts its share at each link
/// (size divided by the number of links), so every link together adds up to the file once, and a folder's total
/// does not depend on what else the walk saw. That keeps remembered totals exact (see `DirSizeCache`).
final class BulkWalker: @unchecked Sendable {
    struct Options: Sendable {
        /// Folders with these names are not entered (their size is not counted). Case is ignored, as on the Mac's disk.
        var skipDirectoryNames: Set<String> = []
        /// Folders whose names end with one of these (for example ".photoslibrary") are not entered either; case ignored.
        var skipDirectorySuffixes: [String] = []
        /// When true, packages (apps, libraries, virtual machines, document bundles; see `SafetyGuard.isPackageName`)
        /// are not entered: a file inside one is part of it, never a file of its own. That includes a folder marked
        /// a package only by its Finder bundle bit, read in the same bulk call (no extra system call per folder).
        /// Judged by name, so every folder ending in `.app` is skipped, even one that only looks like an app by name
        /// (`linear.app`): skipping more than the last check refuses only hides files, never offers a wrong one.
        var skipPackages = false
        /// When true, folders whose names start with "." are not entered.
        var skipHiddenDirectories = false
        /// Asked about every folder the other options let through, with its full path: true means it is not entered.
        /// It runs once per folder on the walk's threads, so it must answer from the name alone whenever it can
        /// (as `ProjectFolderFinder.isBuildFolder` does).
        var skipDirectory: (@Sendable (_ path: String) -> Bool)?
        /// Files of at least this many bytes are collected in `Result.largeFiles`.
        var largeFileThreshold: Int64?
        /// Threads that may share one walk (the calling thread included).
        var maxWorkers = 8
        /// Also work out what deleting would free (`Result.freeable`). Costs a second read of folders with cloned
        /// files; turn it off where only the size matters. A cache must only ever be used with one setting.
        var measureFreeable = true
        /// Remembered folder sizes: unchanged folders are not read again. Used only for plain measuring
        /// (no skipped folders, no large-file list), where a folder's total does not depend on the options.
        var cache: DirSizeCache?
    }

    struct LargeFile: Sendable, Equatable {
        let path: String
        let bytes: Int64
        let modified: Date
    }

    struct Result: Sendable, Equatable {
        var bytes: Int64 = 0
        /// What deleting everything would give back. Lower than `bytes` when files share space with copies
        /// elsewhere: APFS clones (pnpm's `node_modules`, NuGet packages in .NET `bin`, photos imported into
        /// Photos) report their full size but only their private blocks come back.
        var freeable: Int64 = 0
        var fileCount = 0
        /// Folders that could not be opened (usually missing Full Disk Access).
        var unreadable = 0
        /// The newest modification date of any file inside, or nil if there are no files.
        var newest: Date?
        var largeFiles: [LargeFile] = []
        /// False when the walk was cancelled before it finished: the numbers are then incomplete.
        var complete = true
    }

    // Attribute bits from <sys/attr.h>, spelled out so their Swift types are fixed.
    private static let cmnName: UInt32 = 0x0000_0001
    private static let cmnObjType: UInt32 = 0x0000_0008
    private static let cmnModTime: UInt32 = 0x0000_0400
    private static let cmnError: UInt32 = 0x2000_0000
    private static let cmnReturnedAttrs: UInt32 = 0x8000_0000
    private static let fileLinkCount: UInt32 = 0x0000_0001
    private static let fileAllocSize: UInt32 = 0x0000_0004
    /// ATTR_CMNEXT_PRIVATESIZE: the blocks of a file no clone or snapshot shares (asked with FSOPT_ATTR_CMN_EXTENDED).
    private static let extPrivateSize: UInt32 = 0x0000_0008
    /// ATTR_CMNEXT_EXT_FLAGS, and its EF_MAY_SHARE_BLOCKS bit: cheap to read, set on files that are or were clones.
    private static let extFlags: UInt32 = 0x0000_0200
    private static let mayShareBlocks: UInt64 = 0x0000_0001
    private static let optionExtended: UInt64 = 0x0000_0020
    private static let typeRegular: UInt32 = 1   // VREG
    private static let typeDirectory: UInt32 = 2 // VDIR
    private static let bufferSize = 256 * 1024

    /// One folder of the walk. A folder's totals are final once its own entries and every subfolder are done;
    /// then they are added to its parent (and remembered in the cache when the folder is big).
    private final class Node {
        let path: String
        let parent: Node?
        /// Own scan + unfinished subfolders.
        var pending = 1
        var bytes: Int64 = 0
        var freeable: Int64 = 0
        var files = 0
        var unreadable = 0
        var newest = 0

        init(path: String, parent: Node?) {
            self.path = path
            self.parent = parent
        }
    }

    private let options: Options
    /// `options.skipDirectoryNames` and `skipDirectorySuffixes`, case-folded once.
    private let foldedNames: Set<String>
    private let foldedSuffixes: [String]
    private var cache: DirSizeCache?
    private let isCancelled: @Sendable () -> Bool
    private let condition = NSCondition()
    private var pending: [Node] = []
    private var busy = 0
    private var workers = 1
    private var result = Result()
    private var rootDone = false
    private let helpers = DispatchGroup()

    private init(options: Options, isCancelled: @escaping @Sendable () -> Bool) {
        self.options = options
        self.foldedNames = Set(options.skipDirectoryNames.map(SafetyGuard.fold))
        self.foldedSuffixes = options.skipDirectorySuffixes.map(SafetyGuard.fold)
        let plain = options.skipDirectoryNames.isEmpty && options.skipDirectorySuffixes.isEmpty
            && !options.skipHiddenDirectories && !options.skipPackages && options.largeFileThreshold == nil
            && options.skipDirectory == nil
        self.cache = plain ? options.cache : nil
        self.isCancelled = isCancelled
    }

    /// Walks `path` on the calling thread (plus helpers for big trees) and returns when done or cancelled.
    /// `path` may be a file, in which case only that file is measured.
    static func walk(_ path: String, options: Options = Options(),
                     isCancelled: @escaping @Sendable () -> Bool = { false }) -> Result {
        var info = stat()
        guard lstat(path, &info) == 0 else { return Result() }
        let kind = info.st_mode & S_IFMT
        if kind == S_IFLNK { return Result() }
        if kind != S_IFDIR {
            guard kind == S_IFREG else { return Result() }
            let bytes = Int64(info.st_blocks) * 512
            let links = Int64(max(1, info.st_nlink))
            let modified = Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))
            var single = Result(bytes: bytes / links, freeable: min(bytes, privateSize(of: path) ?? bytes) / links,
                                fileCount: 1, newest: modified)
            if let threshold = options.largeFileThreshold, bytes >= threshold {
                single.largeFiles = [LargeFile(path: path, bytes: bytes, modified: modified)]
            }
            return single
        }
        let walker = BulkWalker(options: options, isCancelled: isCancelled)
        var root = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        if walker.cache != nil {
            // The cache is keyed by the path the FSEvents journal uses: real case, symbolic links resolved
            // ("/tmp" is "/private/tmp"). Without it, a change could go unnoticed, so skip the cache.
            if let canonical = canonicalPath(root) { root = canonical } else { walker.cache = nil }
        }
        walker.pending = [Node(path: root, parent: nil)]
        walker.work()
        walker.helpers.wait()
        if !walker.rootDone { walker.result.complete = false }
        return walker.result
    }

    /// The blocks of one file that no clone or snapshot shares, or nil when the file system can't tell.
    static func privateSize(of path: String) -> Int64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = cmnReturnedAttrs
        request.forkattr = extPrivateSize
        var buffer = [UInt8](repeating: 0, count: 64)
        guard getattrlist(path, &request, &buffer, buffer.count, UInt32(optionExtended) | UInt32(FSOPT_NOFOLLOW)) == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> Int64? in
            let returned = raw.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            guard returned.forkattr & extPrivateSize != 0 else { return nil }
            return raw.loadUnaligned(fromByteOffset: 4 + MemoryLayout<attribute_set_t>.size, as: Int64.self)
        }
    }

    /// The path of a folder as the file system spells it (`F_GETPATH`).
    static func canonicalPath(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) != -1 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: Workers

    private func work() {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        while true {
            condition.lock()
            while pending.isEmpty && busy > 0 { condition.wait() }
            if pending.isEmpty || isCancelled() {
                pending.removeAll()
                condition.broadcast()
                condition.unlock()
                return
            }
            let node = pending.removeLast()
            busy += 1
            condition.unlock()

            // An unchanged folder whose size is remembered is not read again.
            if let cached = cache?.cached(node.path) {
                condition.lock()
                node.bytes = cached.bytes
                node.freeable = cached.freeable
                node.files = cached.files
                node.unreadable = cached.unreadable
                node.newest = cached.newest
                busy -= 1
                finish(node, reused: true)
                condition.broadcast()
                condition.unlock()
                continue
            }

            let found = scan(node.path, buffer: buffer)

            condition.lock()
            node.bytes += found.bytes
            node.freeable += found.freeable
            node.files += found.files
            node.unreadable += found.unreadable
            node.newest = max(node.newest, found.newest)
            result.largeFiles += found.large
            node.pending += found.folders.count
            pending += found.folders.map { Node(path: $0, parent: node) }
            busy -= 1
            finish(node, reused: false)
            let spawn = pending.count > 1 && workers < options.maxWorkers
            if spawn { workers += 1 }
            condition.broadcast()
            condition.unlock()
            if spawn {
                DispatchQueue.global(qos: .utility).async(group: helpers) { self.work() }
            }
        }
    }

    /// Marks one unit of a folder's work as done (call with the lock held). When the folder is complete, its
    /// totals go into the cache (if big) and into its parent, which may complete in turn.
    private func finish(_ start: Node, reused: Bool) {
        var node: Node? = start
        var fromCache = reused
        while let current = node {
            current.pending -= 1
            guard current.pending == 0 else { return }
            // Only complete totals are remembered: nothing unreadable inside, not cancelled.
            if !fromCache, current.files >= DirSizeCache.minimumFiles, current.unreadable == 0, !isCancelled() {
                cache?.store(current.path, .init(bytes: current.bytes, files: current.files,
                                                 unreadable: current.unreadable, newest: current.newest,
                                                 freeable: current.freeable))
            }
            fromCache = false
            guard let parent = current.parent else {
                result.bytes = current.bytes
                result.freeable = current.freeable
                result.fileCount = current.files
                result.unreadable = current.unreadable
                result.newest = current.newest > 0 ? Date(timeIntervalSince1970: TimeInterval(current.newest)) : nil
                rootDone = true
                return
            }
            parent.bytes += current.bytes
            parent.freeable += current.freeable
            parent.files += current.files
            parent.unreadable += current.unreadable
            parent.newest = max(parent.newest, current.newest)
            node = parent
        }
    }

    private struct Found {
        var bytes: Int64 = 0
        var freeable: Int64 = 0
        var files = 0
        var unreadable = 0
        var newest = 0
        var folders: [String] = []
        var large: [LargeFile] = []
    }

    /// Reads one folder's entries in bulk. Subfolders are returned, not entered.
    private func scan(_ folder: String, buffer: UnsafeMutableRawPointer) -> Found {
        var found = Found()
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            found.unreadable = 1
            return found
        }
        defer { close(fd) }

        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = Self.cmnReturnedAttrs | Self.cmnName | Self.cmnError | Self.cmnObjType
            | Self.cmnModTime | (options.skipPackages ? SafetyGuard.finderInfoAttribute : 0)
        request.fileattr = Self.fileLinkCount | Self.fileAllocSize
        // Reading every file's private size is slow (APFS checks each block), so first only the cheap "may share
        // blocks" flag; folders that have such files are read a second time for their private sizes.
        request.forkattr = options.measureFreeable ? Self.extFlags : 0
        var shared = false
        let prefix = folder.hasSuffix("/") ? folder : folder + "/"

        while true {
            let count = getattrlistbulk(fd, &request, buffer, Self.bufferSize, Self.optionExtended)
            if count < 0 { found.unreadable += 1; break }
            if count == 0 { break }
            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += length }
                var field = entry + 4
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size
                if returned.commonattr & Self.cmnError != 0 {
                    let error = field.loadUnaligned(as: UInt32.self)
                    field += 4
                    if error != 0 { found.unreadable += 1; continue }
                }
                var name: UnsafePointer<CChar>?
                if returned.commonattr & Self.cmnName != 0 {
                    let offset = Int(field.loadUnaligned(as: Int32.self))
                    name = (field + offset).assumingMemoryBound(to: CChar.self)
                    field += MemoryLayout<attrreference_t>.size
                }
                var type: UInt32 = 0
                if returned.commonattr & Self.cmnObjType != 0 {
                    type = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var modified = 0
                if returned.commonattr & Self.cmnModTime != 0 {
                    modified = field.loadUnaligned(as: Int.self) // timespec.tv_sec
                    field += MemoryLayout<timespec>.size
                }
                var bundleBit = false
                if returned.commonattr & SafetyGuard.finderInfoAttribute != 0 {
                    // 32 bytes of Finder info, after the dates.
                    bundleBit = SafetyGuard.bundleFlag(ArraySlice(UnsafeRawBufferPointer(start: field, count: 32)))
                    field += 32
                }
                guard let name else { continue }

                if type == Self.typeDirectory {
                    let folderName = String(cString: name)
                    if options.skipHiddenDirectories, folderName.hasPrefix(".") { continue }
                    if !foldedNames.isEmpty || !foldedSuffixes.isEmpty {
                        let folded = SafetyGuard.fold(folderName)
                        if foldedNames.contains(folded) { continue }
                        if foldedSuffixes.contains(where: { folded.hasSuffix($0) }) { continue }
                    }
                    if options.skipPackages, bundleBit || SafetyGuard.isPackageName(folderName) { continue }
                    if let skip = options.skipDirectory, skip(prefix + folderName) { continue }
                    found.folders.append(prefix + folderName)
                    continue
                }
                guard type == Self.typeRegular else { continue } // links, sockets, devices
                var links: UInt32 = 1
                if returned.fileattr & Self.fileLinkCount != 0 {
                    links = field.loadUnaligned(as: UInt32.self)
                    field += 4
                }
                var bytes: Int64 = 0
                if returned.fileattr & Self.fileAllocSize != 0 {
                    bytes = field.loadUnaligned(as: Int64.self)
                    field += 8
                }
                var mayShare = false
                if returned.forkattr & Self.extFlags != 0 {
                    mayShare = field.loadUnaligned(as: UInt64.self) & Self.mayShareBlocks != 0
                    field += 8
                }
                found.files += 1
                found.newest = max(found.newest, modified)
                found.bytes += links > 1 ? bytes / Int64(links) : bytes
                if mayShare { shared = true } else { found.freeable += links > 1 ? bytes / Int64(links) : bytes }
                if let threshold = options.largeFileThreshold, bytes >= threshold {
                    found.large.append(LargeFile(path: prefix + String(cString: name), bytes: bytes,
                                                 modified: Date(timeIntervalSince1970: TimeInterval(modified))))
                }
            }
        }
        if shared { found.freeable += privateBytesOfSharedFiles(in: folder, buffer: buffer) }
        return found
    }

    /// The private bytes (shared by links like `bytes`) of the files in one folder that may share blocks.
    private func privateBytesOfSharedFiles(in folder: String, buffer: UnsafeMutableRawPointer) -> Int64 {
        let fd = open(folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = Self.cmnReturnedAttrs | Self.cmnError | Self.cmnObjType
        request.fileattr = Self.fileLinkCount | Self.fileAllocSize
        request.forkattr = Self.extPrivateSize | Self.extFlags
        var total: Int64 = 0
        while true {
            let count = getattrlistbulk(fd, &request, buffer, Self.bufferSize, Self.optionExtended)
            if count <= 0 { break }
            var entry = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += length }
                var field = entry + 4
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size
                if returned.commonattr & Self.cmnError != 0 {
                    let error = field.loadUnaligned(as: UInt32.self)
                    field += 4
                    if error != 0 { continue }
                }
                guard returned.commonattr & Self.cmnObjType != 0, field.loadUnaligned(as: UInt32.self) == Self.typeRegular else { continue }
                field += 4
                var links: UInt32 = 1
                if returned.fileattr & Self.fileLinkCount != 0 { links = field.loadUnaligned(as: UInt32.self); field += 4 }
                var bytes: Int64 = 0
                if returned.fileattr & Self.fileAllocSize != 0 { bytes = field.loadUnaligned(as: Int64.self); field += 8 }
                var own = bytes
                if returned.forkattr & Self.extPrivateSize != 0 { own = min(bytes, field.loadUnaligned(as: Int64.self)); field += 8 }
                guard returned.forkattr & Self.extFlags != 0,
                      field.loadUnaligned(as: UInt64.self) & Self.mayShareBlocks != 0 else { continue }
                total += links > 1 ? own / Int64(links) : own
            }
        }
        return total
    }
}

/// Limits how many walks run at once, so a full scan doesn't start hundreds of threads.
actor WalkLimiter {
    static let shared = WalkLimiter(limit: max(2, min(6, ProcessInfo.processInfo.activeProcessorCount / 2)))

    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}

/// A flag a GCD thread can read to learn that the Swift task that started it was cancelled.
final class CancelFlag: Sendable {
    private let value = Atomic<Bool>(false)
    func cancel() { value.store(true, ordering: .relaxed) }
    var isSet: Bool { value.load(ordering: .relaxed) }
}

extension BulkWalker {
    /// Runs a walk on a GCD thread (it blocks on disk I/O, so it must stay off Swift's shared thread pool),
    /// limited by `WalkLimiter`, and stops early when the calling task is cancelled.
    static func walkAsync(_ path: String, options: Options = Options(),
                          limiter: WalkLimiter = .shared) async -> Result {
        await limited(limiter) { flag in walk(path, options: options, isCancelled: { flag.isSet }) }
    }

    /// Runs blocking disk work on a GCD thread, at most `limiter`'s number at once, with a flag that is set
    /// when the calling task is cancelled.
    static func limited<T: Sendable>(_ limiter: WalkLimiter = .shared,
                                     _ work: @escaping @Sendable (CancelFlag) -> T) async -> T {
        await limiter.acquire()
        let flag = CancelFlag()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: work(flag))
                }
            }
        } onCancel: {
            flag.cancel()
        }
        await limiter.release()
        return result
    }
}
