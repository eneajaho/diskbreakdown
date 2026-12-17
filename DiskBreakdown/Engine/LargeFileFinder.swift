import Foundation

/// Finds large single files. Project folders are found by `ProjectFolderFinder`.
enum LargeFileFinder {
    /// Folders not worth descending into when looking for the user's own large files.
    static let skippedFolderNames: Set<String> = [".Trash", "node_modules", ".git", "DerivedData", "CoreSimulator"]

    /// Files of at least `minimumBytes` under `root`, largest first, at most `limit`. Packages (virtual machines,
    /// libraries, apps, document bundles) are not entered, and a file the safety guard would refuse (Docker's virtual
    /// disk, cloud-drive storage, anything in a protected folder) is not listed: it could only be refused later.
    static func largeFiles(under root: URL, minimumBytes: Int64, limit: Int = 200, safety: SafetyGuard? = nil) async -> [SizedItem] {
        var options = BulkWalker.Options()
        options.skipDirectoryNames = skippedFolderNames
        options.skipPackages = true
        options.largeFileThreshold = minimumBytes
        options.maxWorkers = 6
        let result = await BulkWalker.walkAsync(root.path(percentEncoded: false), options: options)
        let safety = safety ?? SafetyGuard(home: root)
        return result.largeFiles
            .sorted { $0.bytes > $1.bytes }
            .lazy.filter { (try? safety.check(URL(filePath: $0.path), allowedRoots: [root])) != nil }
            .prefix(limit)
            .map { SizedItem(url: URL(filePath: $0.path), bytes: $0.bytes, isDirectory: false, modified: $0.modified) }
    }

    /// Development folders that exist in the home folder, each once and spelled as on disk.
    static func defaultProjectRoots(home: URL) -> [URL] {
        // Everywhere code usually lives, including the extra checkouts coding agents make. Most Macs don't tell
        // upper and lower case apart, so "Code" and "code" can be one folder: each is kept once (by its canonical
        // path), with the name the disk uses. A folder inside another one in the list is dropped, so nothing is
        // searched twice. The path stays as written otherwise, so a root reached through a link still counts as linked.
        var seen = Set<String>()
        let candidates = ["Desktop", "Documents", "Developer", "Projects", "Code", "code", "dev", "src", "repos", "GitHub",
                          ".t3/worktrees", ".codex/worktrees", ".cursor/worktrees"]
            .map { home.appending(path: $0, directoryHint: .isDirectory) }
            .compactMap { url -> URL? in
                guard let canonical = try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath,
                      seen.insert(canonical).inserted else { return nil }
                let diskName = (canonical as NSString).lastPathComponent
                guard diskName != url.lastPathComponent,
                      SafetyGuard.fold(diskName) == SafetyGuard.fold(url.lastPathComponent) else { return url }
                return url.deletingLastPathComponent().appending(path: diskName, directoryHint: .isDirectory)
            }
        let paths = candidates.map(SafetyGuard.realPath)
        return zip(candidates, paths).filter { _, path in
            !paths.contains { other in other != path && path.hasPrefix(other + "/") }
        }.map(\.0)
    }
}
