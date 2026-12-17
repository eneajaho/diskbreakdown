import Foundation

/// Moves items to the Trash. DiskBreakdown never deletes anything itself: everything it removes can be
/// put back from the Trash in Finder until the user empties it.
protocol Trasher: Sendable {
    func trash(_ url: URL) throws -> URL?
}

struct FinderTrasher: Trasher {
    func trash(_ url: URL) throws -> URL? {
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        return resulting as URL?
    }
}

/// One item DiskBreakdown moved to the Trash, and where it landed, so "Put back" can return it.
struct TrashedItem: Sendable, Equatable {
    let original: URL
    let inTrash: URL
    let bytes: Int64
    /// What landed in the Trash (disk, inode, kind, size), read right after the move. Put back returns the item
    /// only while the same one is still there: after the Trash is emptied, another item can land at the same path.
    let identity: FileIdentity?

    /// `identity` defaults to whatever is at `inTrash` now, so create the record right after the move.
    init(original: URL, inTrash: URL, bytes: Int64, identity: FileIdentity?? = nil) {
        self.original = original
        self.inTrash = inTrash
        self.bytes = bytes
        self.identity = identity ?? FileIdentity(of: inTrash)
    }
}

/// Which file or folder is at a path: the same disk and inode, the same kind, and for a file the same size.
struct FileIdentity: Sendable, Equatable {
    let device: Int32
    let inode: UInt64
    let kind: UInt16
    /// Only compared for regular files (a folder's own size changes with what is inside).
    let size: Int64

    /// Nil when nothing is at `url` (links are not followed).
    init?(of url: URL) {
        var info = stat()
        guard lstat(url.path(percentEncoded: false), &info) == 0 else { return nil }
        device = info.st_dev
        inode = UInt64(info.st_ino)
        kind = UInt16(info.st_mode & S_IFMT)
        size = kind == UInt16(S_IFREG) ? Int64(info.st_size) : 0
    }
}

struct TrashOutcome: Sendable, Equatable {
    var moved: [URL] = []
    var trashed: [TrashedItem] = []
    var bytes: Int64 = 0
    var refused: [String] = []
    var failed: [String] = []
}

struct TrashService: Sendable {
    let safety: SafetyGuard
    let trasher: any Trasher
    /// Where every move, refusal and failure is written; nil in tests that don't look at it.
    let log: RemovalLog?

    init(safety: SafetyGuard = SafetyGuard(), trasher: any Trasher = FinderTrasher(), log: RemovalLog? = nil) {
        self.safety = safety
        self.trasher = trasher
        self.log = log
    }

    /// Checks every item first; trashes only those the guard accepts. `action` names what the user
    /// asked for ("npm cache", "Quick Clean · Yarn cache", "Duplicates") in the removal log. `refuse` is a last
    /// check of the caller's own (an app that is open, a folder another location owns): a reason skips the item.
    func moveToTrash(_ items: [SizedItem], allowedRoots: [URL], action: String = "Move to Trash",
                     refuse: (URL) -> String? = { _ in nil }) -> TrashOutcome {
        var outcome = TrashOutcome()
        var events: [RemovalLog.Event] = [.start(action: action, items: items.count, frees: items.reduce(0) { $0 + $1.frees })]
        for item in items {
            // Move the path the guard checked (parent links already resolved), not the original spelling. This
            // narrows the gap between check and move; `trashItem` works by path, so it can't close it entirely.
            let checked: URL
            do {
                checked = URL(filePath: try safety.check(item.url, allowedRoots: allowedRoots))
            } catch {
                outcome.refused.append(error.description)
                events.append(.skipped(item.url, reason: error.description))
                continue
            }
            if let reason = refuse(item.url) {
                outcome.refused.append(reason)
                events.append(.skipped(item.url, reason: reason))
                continue
            }
            do {
                let landed = try trasher.trash(checked)
                outcome.moved.append(item.url)
                if let landed { outcome.trashed.append(TrashedItem(original: checked, inTrash: landed, bytes: item.frees)) }
                outcome.bytes += item.frees
                events.append(.moved(original: item.url, checked: checked, inTrash: landed, bytes: item.bytes, frees: item.frees))
            } catch {
                outcome.failed.append("\(item.name): \(error.localizedDescription)")
                events.append(.failed(item.url, error: RemovalLog.describe(error)))
            }
        }
        events.append(.done(moved: outcome.moved.count, skipped: outcome.refused.count, failed: outcome.failed.count,
                            frees: outcome.bytes))
        log?.record(events)
        return outcome
    }
}

extension TrashService {
    /// Moves items back from the Trash to where they were. Skips an item whose original place is taken again
    /// or that is no longer in the Trash. Returns the items put back.
    static func putBack(_ items: [TrashedItem], log: RemovalLog? = nil) -> [TrashedItem] {
        var restored: [TrashedItem] = []
        var events: [RemovalLog.Event] = []
        let manager = FileManager.default
        func exists(_ url: URL) -> Bool {
            var info = stat()
            return lstat(url.path(percentEncoded: false), &info) == 0
        }
        for item in items {
            guard exists(item.inTrash) else {
                events.append(.notPutBack(item.original, reason: "no longer in the Trash"))
                continue
            }
            // The Trash may have been emptied and something else moved there under the same name since.
            guard let identity = item.identity, FileIdentity(of: item.inTrash) == identity else {
                events.append(.notPutBack(item.original, reason: "what is in the Trash under that name is no longer the item DiskBreakdown moved"))
                continue
            }
            guard !exists(item.original) else {
                events.append(.notPutBack(item.original, reason: "something new is in its place"))
                continue
            }
            // It goes back exactly where it was checked; if the way there now runs through a link, it stays put.
            let parent = item.original.deletingLastPathComponent()
            guard !SafetyGuard.isLinked(parent) else {
                events.append(.notPutBack(item.original, reason: "the folder it came from is now a link to somewhere else"))
                continue
            }
            do {
                try manager.createDirectory(at: item.original.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.moveItem(at: item.inTrash, to: item.original)
                restored.append(item)
                events.append(.putBack(from: item.inTrash, to: item.original))
            } catch {
                events.append(.notPutBack(item.original, reason: RemovalLog.describe(error)))
            }
        }
        log?.record(events)
        return restored
    }
}

/// Runs one of the fixed `SafeCommand`s. No shell, no user-supplied arguments.
enum CommandRunner {
    struct Result: Sendable { let status: Int32; let output: String }

    /// What to tell the user after `command` ran: what it freed (measured again afterwards), or why it failed.
    static func summary(_ command: SafeCommand, result: Result, freed: Int64) -> String {
        if result.status != 0 {
            return "\(command.displayString) failed (\(result.status)): \(result.output.prefix(300))"
        }
        return freed > 0 ? "Done. Removed \(ByteFormat.string(freed))." : "Done. There was nothing to remove."
    }

    /// Needs Xcode or the Command Line Tools: without them `xcrun` only opens Apple's installer, so it never runs then.
    static func run(_ command: SafeCommand, toolsInstalled: Bool = GitInspector.isInstalled) async -> Result {
        guard toolsInstalled else {
            return Result(status: -1, output: "This needs Xcode or the Command Line Tools, which aren't installed on this Mac.")
        }
        return await Task.detached(priority: .userInitiated) {
            runFixed(executable: command.executable, arguments: command.arguments)
        }.value
    }

    /// Runs a fixed program with a fixed environment, no input, a timeout (terminate, then kill) and at most
    /// `maxOutput` bytes of output kept. Blocks: call it off the main thread.
    static func runFixed(executable: String, arguments: [String], timeout: TimeInterval = 60,
                         maxOutput: Int = 64 * 1024) -> Result {
        // A fixed environment: nothing inherited (such as DEVELOPER_DIR) can point xcrun at other tools.
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        if let home = ProcessInfo.processInfo.environment["HOME"] { environment["HOME"] = home }
        switch ProcessRunner.run(executable: executable, arguments: arguments, environment: environment,
                                 timeout: timeout, maxOutput: maxOutput, includeErrors: true, failOnOverflow: false) {
        case .success(let output):
            return Result(status: output.status, output: String(decoding: output.data, as: UTF8.self))
        case .failure(.couldNotStart(let reason)):
            return Result(status: -1, output: reason)
        case .failure(.timedOut):
            return Result(status: -1, output: "It didn't finish within \(Int(timeout)) seconds and was stopped.")
        case .failure(.tooMuchOutput):
            return Result(status: -1, output: "It printed more than expected and was stopped.")
        }
    }
}
