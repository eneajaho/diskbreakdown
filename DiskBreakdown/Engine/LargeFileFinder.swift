import Foundation

/// Finds large single files. Project folders are found by `ProjectFolderFinder`.
enum LargeFileFinder {
    /// Folders not worth descending into when looking for the user's own large files.
    static let skippedFolderNames: Set<String> = [".Trash", "node_modules", ".git", "DerivedData", "CoreSimulator"]

    /// Files of at least `minimumBytes` under `root`, largest first, at most `limit`.
    static func largeFiles(under root: URL, minimumBytes: Int64, limit: Int = 200) async -> [SizedItem] {
        var options = BulkWalker.Options()
        options.skipDirectoryNames = skippedFolderNames
        options.largeFileThreshold = minimumBytes
        options.maxWorkers = 6
        let result = await BulkWalker.walkAsync(root.path(percentEncoded: false), options: options)
        return result.largeFiles
            .sorted { $0.bytes > $1.bytes }
            .prefix(limit)
            .map { SizedItem(url: URL(filePath: $0.path), bytes: $0.bytes, isDirectory: false, modified: $0.modified) }
    }

    /// Development folders that exist in the home folder.
    static func defaultProjectRoots(home: URL) -> [URL] {
        // Everywhere code usually lives, including the extra checkouts coding agents make. A folder inside another
        // one in the list is dropped, so nothing is searched twice.
        let candidates = ["Desktop", "Documents", "Developer", "Projects", "Code", "code", "dev", "src", "repos", "GitHub",
                          ".t3/worktrees", ".codex/worktrees", ".cursor/worktrees"]
            .map { home.appending(path: $0, directoryHint: .isDirectory) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        let paths = candidates.map(SafetyGuard.realPath)
        return zip(candidates, paths).filter { _, path in
            !paths.contains { other in other != path && path.hasPrefix(other + "/") }
        }.map(\.0)
    }
}
