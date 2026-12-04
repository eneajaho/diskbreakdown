import Foundation
import Synchronization

/// A plain-text record of everything DiskBreakdown moved to the Trash, skipped, failed to move or put back,
/// kept at ~/Library/Logs/DiskBreakdown/removals.log (Console.app shows it under Log Reports) so anyone
/// debugging a clean-up can see exactly what happened and why.
///
/// Paths inside the home folder are written as `~/…`, so the log doesn't carry the user name (file and
/// project names stay). When it passes `maxBytes` it moves to `removals.1.log` (one old file kept).
///
/// The file is only readable by the user, and DiskBreakdown never follows a link on the way to it: if
/// ~/Library/Logs/DiskBreakdown or the log itself has been replaced by a link, nothing is written or read.
final class RemovalLog: Sendable {
    enum Event: Sendable, Equatable {
        /// A batch starts: what the user asked for, how many items, what removing them frees.
        case start(action: String, items: Int, frees: Int64)
        /// `checked` is the path the safety check approved (parent links resolved); it differs from
        /// `original` only when the item was reached through a link.
        case moved(original: URL, checked: URL, inTrash: URL?, bytes: Int64, frees: Int64)
        case skipped(URL?, reason: String)
        case failed(URL, error: String)
        case done(moved: Int, skipped: Int, failed: Int, frees: Int64)
        case putBack(from: URL, to: URL)
        case notPutBack(URL, reason: String)
        case command(String, status: Int32, output: String)
    }

    let file: URL
    private let home: String
    /// Every spelling of the home folder that can show up in a path or an error message, longest first.
    private let homePrefixes: [String]
    private let maxBytes: Int
    /// Whether this launch already wrote its header line.
    private let started = Mutex(false)

    static var defaultFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/DiskBreakdown/removals.log")
    }

    init(file: URL = RemovalLog.defaultFile,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         maxBytes: Int = 2_000_000) {
        self.file = file
        let literal = home.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")
        self.home = literal
        let real = SafetyGuard.realPath(home)
        let spellings = [literal, real].flatMap { ["/System/Volumes/Data" + $0, "/private" + $0, $0] }
        var unique: [String] = []
        for spelling in spellings where !unique.contains(spelling) { unique.append(spelling) }
        self.homePrefixes = unique.sorted { $0.count > $1.count }
        self.maxBytes = maxBytes
    }

    func record(_ events: RemovalLog.Event...) { record(events) }

    func record(_ events: [RemovalLog.Event]) {
        guard !events.isEmpty else { return }
        // Local time with its offset, e.g. 2026-12-04T11:42:07+01:00.
        let stamp = Date.now.ISO8601Format(.init(timeZone: .current))
        var lines = events.map { "\(stamp)  \(line($0))" }
        started.withLock { done in
            if !done {
                lines.insert("\(stamp)  ---- \(Self.appVersion), \(Self.systemVersion)", at: 0)
                done = true
            }
            append(lines.joined(separator: "\n") + "\n")
        }
    }

    /// The newest `limit` lines, oldest first.
    func tail(_ limit: Int = 2_000) -> [String] {
        guard let folder = openFolder(create: false) else { return [] }
        defer { close(folder) }
        let fd = openat(folder, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              let data = try? handle.readToEnd() else { return [] }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        return lines.suffix(limit).map(String.init)
    }

    /// `~/Library/Caches/x` instead of `/Users/name/Library/Caches/x`.
    func display(_ url: URL) -> String {
        let path = url.path(percentEncoded: false).trimmingSuffix("/")
        for prefix in homePrefixes {
            // Case-insensitive, as the disk is: an error message may spell the home folder differently.
            guard let range = path.range(of: prefix, options: [.anchored, .caseInsensitive], locale: SafetyGuard.posix) else { continue }
            let rest = path[range.upperBound...]
            if rest.isEmpty || rest.hasPrefix("/") { return Self.oneLine("~" + rest) }
        }
        return Self.oneLine(path)
    }

    // MARK: Formatting

    func line(_ event: RemovalLog.Event) -> String {
        switch event {
        case .start(let action, let items, let frees):
            return "START    \(scrub(action)): \(items) item\(items == 1 ? "" : "s"), frees \(ByteFormat.string(frees))"
        case .moved(let original, let checked, let inTrash, let bytes, let frees):
            var text = "MOVED    \(display(original))"
            if display(checked) != display(original) { text += " (checked as \(display(checked)))" }
            text += " → " + (inTrash.map(display) ?? "Trash")
            text += " · \(ByteFormat.string(bytes)) on disk"
            if frees < bytes { text += ", frees \(ByteFormat.string(frees))" }
            return text
        case .skipped(let url, let reason):
            return "SKIPPED  " + (url.map { display($0) + ": " } ?? "") + scrub(reason)
        case .failed(let url, let error):
            return "FAILED   \(display(url)): \(scrub(error))"
        case .done(let moved, let skipped, let failed, let frees):
            return "DONE     moved \(moved), skipped \(skipped), failed \(failed), frees \(ByteFormat.string(frees))"
        case .putBack(let from, let to):
            return "PUT BACK \(display(from)) → \(display(to))"
        case .notPutBack(let url, let reason):
            return "NOT PUT BACK \(display(url)): \(scrub(reason))"
        case .command(let command, let status, let output):
            let tail = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return "RUN      \(command) → exit \(status)" + (tail.isEmpty ? "" : ": " + scrub(String(tail.prefix(500))))
        }
    }

    /// Replaces the home folder in free text (error messages, refusals, app names), in any capitalisation and
    /// percent-encoded (file URLs in error messages), and keeps each event on one line.
    private func scrub(_ text: String) -> String {
        var text = text
        for prefix in homePrefixes {
            let encoded = prefix.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? prefix
            for spelling in Set([prefix, encoded]) {
                text = text.replacingOccurrences(of: spelling, with: "~", options: .caseInsensitive)
            }
        }
        return Self.oneLine(text)
    }

    /// A file or app name with a line break in it must not be able to forge a line of its own.
    static func oneLine(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let breaks = scalar.properties.generalCategory == .control || scalar == "\u{2028}" || scalar == "\u{2029}"
                || scalar == "\u{85}"
            scalars.append(breaks ? " " : scalar)
        }
        return String(scalars)
    }

    /// The error's own text plus its domain and code, which is what a bug report needs.
    static func describe(_ error: any Error) -> String {
        let ns = error as NSError
        return "\(ns.localizedDescription) (\(ns.domain) \(ns.code))"
    }

    // MARK: File

    private func append(_ text: String) {
        guard let folder = openFolder(create: true) else { return }
        defer { close(folder) }
        let name = file.lastPathComponent
        let old = file.deletingPathExtension().lastPathComponent + ".1.log"
        var info = stat()
        if fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG, Int(info.st_size) > maxBytes {
            // Both act on the names in this folder: a link named removals.1.log is removed, not what it points to.
            unlinkat(folder, old, 0)
            renameat(folder, name, folder, old)
        }
        let fd = openat(folder, name, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
        fchmod(fd, 0o600)
        let data = Data(text.utf8)
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
    }

    /// Opens the log's folder one level at a time from the home folder, refusing any link on the way
    /// (O_NOFOLLOW) and creating missing folders for this user only. Returns a descriptor the caller closes.
    private func openFolder(create: Bool) -> Int32? {
        let folder = file.deletingLastPathComponent().standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")
        let start: String
        let names: [String]
        // Case-insensitive, as the disk is: /Users/Alex and /Users/alex are one folder.
        if let range = folder.range(of: home + "/", options: [.anchored, .caseInsensitive], locale: SafetyGuard.posix) {
            start = home
            names = folder[range.upperBound...].split(separator: "/").map(String.init)
        } else {
            start = (folder as NSString).deletingLastPathComponent
            names = [(folder as NSString).lastPathComponent]
        }
        var fd = open(start, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        for name in names {
            var next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT, create, mkdirat(fd, name, 0o700) == 0 {
                next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            close(fd)
            guard next >= 0 else { return nil }
            fd = next
        }
        return fd
    }

    private static var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "DiskBreakdown \(version) (\(build))"
    }

    private static var systemVersion: String {
        "macOS " + ProcessInfo.processInfo.operatingSystemVersionString
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        count > suffix.count && hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
