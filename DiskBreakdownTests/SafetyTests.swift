import Foundation
import Testing


/// A throwaway home folder per test.
struct Sandbox {
    let home: URL

    init() throws {
        home = FileManager.default.temporaryDirectory
            .appending(path: "diskbreakdown-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        for folder in ["Library/Caches/com.example.app", "Library/Logs", "Documents", "Downloads", "dev/web"] {
            try FileManager.default.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
    }

    @discardableResult
    func file(_ relative: String, bytes: Int = 10_000) throws -> URL {
        let url = home.appending(path: relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: home) }
}

final class RecordingTrasher: Trasher, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var trashed: [URL] = []

    func trash(_ url: URL) throws -> URL? {
        lock.withLock { trashed.append(url) }
        return nil
    }
}

@Suite("SafetyGuard")
struct SafetyGuardTests {
    @Test func acceptsItemInsideRoot() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let caches = box.home.appending(path: "Library/Caches")
        let item = caches.appending(path: "com.example.app")
        #expect(throws: Never.self) { try guardian.check(item, allowedRoots: [caches]) }
    }

    @Test func refusesTheRootItself() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let logs = box.home.appending(path: "Library/Logs")
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(logs, allowedRoots: [logs]) }
    }

    @Test func refusesProtectedFolders() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        for name in ["Documents", "Downloads", "Library"] {
            let url = box.home.appending(path: name)
            #expect(throws: SafetyGuard.Refusal.protectedLocation(url.path(percentEncoded: false))) {
                try guardian.check(url, allowedRoots: [box.home])
            }
        }
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(box.home, allowedRoots: [box.home]) }
    }

    @Test func refusesItemsOutsideRoots() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let doc = try box.file("Documents/thesis.pdf")
        #expect(throws: SafetyGuard.Refusal.self) {
            try guardian.check(doc, allowedRoots: [box.home.appending(path: "Library/Caches")])
        }
    }

    @Test func refusesDotDotEscapes() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        try box.file("Documents/secret.txt")
        let sneaky = URL(filePath: box.home.path + "/Library/Caches/../../Documents/secret.txt")
        #expect(throws: SafetyGuard.Refusal.self) {
            try guardian.check(sneaky, allowedRoots: [box.home.appending(path: "Library/Caches")])
        }
    }

    @Test func linkedFolderCannotSmuggleOutsidePath() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let caches = box.home.appending(path: "Library/Caches")
        try box.file("Documents/important.txt")
        // Caches/linked -> ~/Documents ; ~/Library/Caches/linked/important.txt is really ~/Documents/important.txt
        try FileManager.default.createSymbolicLink(at: caches.appending(path: "linked"),
                                                   withDestinationURL: box.home.appending(path: "Documents"))
        let throughLink = caches.appending(path: "linked/important.txt")
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(throughLink, allowedRoots: [caches]) }
        // The link itself may go (it is trashed as a link, the folder it points to is untouched).
        #expect(throws: Never.self) { try guardian.check(caches.appending(path: "linked"), allowedRoots: [caches]) }
    }

    @Test func refusesEverythingInsideProtectedTrees() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let icloud = try box.file("Library/Mobile Documents/com~apple~CloudDocs/report.pdf")
        let gitObject = try box.file("dev/web/.git/objects/ab/cdef")
        let credentials = try box.file(".aws/credentials")
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(icloud, allowedRoots: [box.home]) }
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(gitObject, allowedRoots: [box.home.appending(path: "dev")]) }
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(credentials, allowedRoots: [box.home]) }
    }

    @Test func backupsGoWholeNeverFileByFile() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let root = box.home.appending(path: "Library/Application Support/MobileSync/Backup")
        let inner = try box.file("Library/Application Support/MobileSync/Backup/0000-ABCD/Manifest.db")
        #expect(throws: Never.self) { try guardian.check(root.appending(path: "0000-ABCD"), allowedRoots: [root]) }
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(inner, allowedRoots: [root]) }
    }

    @Test func refusesMissingItems() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let caches = box.home.appending(path: "Library/Caches")
        #expect(throws: SafetyGuard.Refusal.self) {
            try guardian.check(caches.appending(path: "gone"), allowedRoots: [caches])
        }
    }
}

@Suite("TrashService")
struct TrashServiceTests {
    @Test func trashesOnlyWhatTheGuardAccepts() throws {
        let box = try Sandbox(); defer { box.remove() }
        let caches = box.home.appending(path: "Library/Caches")
        let cacheItem = SizedItem(url: caches.appending(path: "com.example.app"), bytes: 100, isDirectory: true, modified: nil)
        let doc = try box.file("Documents/keep.txt")
        let docItem = SizedItem(url: doc, bytes: 50, isDirectory: false, modified: nil)
        let trasher = RecordingTrasher()
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: trasher)

        let outcome = service.moveToTrash([cacheItem, docItem], allowedRoots: [caches])

        #expect(trasher.trashed.map(\.path) == [SafetyGuard.realPath(cacheItem.url)])
        #expect(outcome.bytes == 100)
        #expect(outcome.refused.count == 1)
        #expect(FileManager.default.fileExists(atPath: doc.path))
    }

    @Test func movesThePathTheGuardChecked() throws {
        // An item spelled through a linked parent is moved by its checked real path, so a parent
        // swapped for a link after the check can't redirect the move somewhere else.
        let box = try Sandbox(); defer { box.remove() }
        let caches = box.home.appending(path: "Library/Caches")
        _ = try box.file("Library/Caches/real/item/data.bin")
        try FileManager.default.createSymbolicLink(at: caches.appending(path: "alias"),
                                                   withDestinationURL: caches.appending(path: "real"))
        let item = SizedItem(url: caches.appending(path: "alias/item"), bytes: 10, isDirectory: true, modified: nil)
        let trasher = RecordingTrasher()
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: trasher)

        _ = service.moveToTrash([item], allowedRoots: [caches])

        #expect(trasher.trashed.map(\.path) == [SafetyGuard.realPath(caches.appending(path: "real/item"))])
    }
}

@Suite("SizeScanner")
struct SizeScannerTests {
    @Test func measuresFilesAndSkipsLinks() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/web/a.bin", bytes: 100_000)
        try box.file("dev/web/sub/b.bin", bytes: 200_000)
        try FileManager.default.createSymbolicLink(at: box.home.appending(path: "dev/web/link"),
                                                   withDestinationURL: box.home.appending(path: "Documents"))
        let m = await SizeScanner.measure(box.home.appending(path: "dev/web"))
        #expect(m.fileCount == 2)
        #expect(m.bytes >= 300_000)
        #expect(m.bytes < 400_000)
    }

    @Test func countsHardLinksOnce() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let original = try box.file("dev/web/big.bin", bytes: 500_000)
        try FileManager.default.linkItem(at: original, to: box.home.appending(path: "dev/web/big-link.bin"))
        let m = await SizeScanner.measure(box.home.appending(path: "dev/web"))
        #expect(m.bytes < 1_000_000)
    }

    @Test func aFileLinkedFromElsewhereCountsItsShare() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let original = try box.file("dev/web/big.bin", bytes: 800_000)
        try FileManager.default.linkItem(at: original, to: box.home.appending(path: "dev/store-link.bin"))
        let inside = await SizeScanner.measure(box.home.appending(path: "dev/web"))
        let whole = await SizeScanner.measure(box.home.appending(path: "dev"))
        #expect(inside.bytes >= 400_000 && inside.bytes < 500_000)
        #expect(whole.bytes >= 800_000 && whole.bytes < 900_000)
    }

    @Test func childrenAreSortedLargestFirst() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/web/small.bin", bytes: 10_000)
        try box.file("dev/web/large.bin", bytes: 900_000)
        let items = await SizeScanner.children(of: box.home.appending(path: "dev/web"))
        #expect(items.first?.name == "large.bin")
    }
}

@Suite("Finders")
struct FinderTests {
    @Test func findsLargeFiles() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("Downloads/movie.mov", bytes: 3_000_000)
        try box.file("Downloads/note.txt", bytes: 1_000)
        let found = await LargeFileFinder.largeFiles(under: box.home, minimumBytes: 1_000_000)
        #expect(found.map(\.name) == ["movie.mov"])
    }
}

@Suite("ProjectFolderFinder")
struct ProjectFolderTests {
    private func names(_ folders: [ProjectFolder]) -> Set<String> {
        Set(folders.map { $0.item.url.deletingLastPathComponent().lastPathComponent + "/" + $0.rule.name })
    }

    @Test func nodeModulesNeedsPackageJsonAndASignature() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/web/package.json", bytes: 10)
        try box.file("dev/web/node_modules/.package-lock.json", bytes: 10)
        try box.file("dev/web/node_modules/lib/index.js", bytes: 50_000)
        try box.file("dev/loose/node_modules/lib/index.js", bytes: 50_000) // no package.json: not listed
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(names(found) == ["web/node_modules"])
        #expect(found.first?.safety == .safe)
    }

    @Test func binOnlyCountsNextToADotNetProject() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/cli/package.json", bytes: 10)
        try box.file("dev/cli/bin/run.js", bytes: 10_000)                 // a Node CLI's checked-in scripts
        try box.file("dev/api/Api.csproj", bytes: 10)
        try box.file("dev/api/bin/Debug/Api.dll", bytes: 10_000)
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(names(found) == ["api/bin"])
        #expect(found.first?.safety == .review) // not in git: generic name needs review
    }

    @Test func venvNeedsPyvenvCfg() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/a/requirements.txt", bytes: 10)
        try box.file("dev/a/.venv/lib/site.py", bytes: 10_000)            // no pyvenv.cfg
        try box.file("dev/b/requirements.txt", bytes: 10)
        try box.file("dev/b/.venv/pyvenv.cfg", bytes: 10)
        try box.file("dev/b/.venv/lib/site.py", bytes: 10_000)
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(names(found) == ["b/.venv"])
    }

    @Test func targetNeedsCargoOrMaven() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/web/package.json", bytes: 10)
        try box.file("dev/web/target/data.bin", bytes: 10_000)
        try box.file("dev/rs/Cargo.toml", bytes: 10)
        try Data("Signature: 8a477f597d28d172789f06886806bc55\n".utf8).write(to: box.file("dev/rs/target/CACHEDIR.TAG", bytes: 0))
        try box.file("dev/rs/target/debug/app", bytes: 10_000)
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(names(found) == ["rs/target"])
    }

    @Test func gitTrackedFoldersAreNeverListedAndIgnoredOnesAreSafe() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/lib")
        try box.file("dev/lib/package.json", bytes: 10)
        try box.file("dev/lib/.gitignore", bytes: 0)
        try Data("dist/\n".utf8).write(to: repo.appending(path: ".gitignore"))
        try box.file("dev/lib/dist/out.js", bytes: 10_000)
        #expect(GitInspector.run(["init", "-q"], cwd: repo)?.status == 0)

        var found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(names(found) == ["lib/dist"])
        #expect(found.first?.git == .ignoredAndUntracked)
        #expect(found.first?.safety == .safe)

        #expect(GitInspector.run(["add", "-f", "dist/out.js"], cwd: repo)?.status == 0)
        found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(found.isEmpty)
    }

    @Test func repoConfigCannotMakeGitRunAProgram() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/evil")
        try box.file("dev/evil/package.json", bytes: 10)
        #expect(GitInspector.run(["init", "-q"], cwd: repo)?.status == 0)
        let flag = box.home.appending(path: "pwned")
        let script = try box.file("dev/evil/monitor.sh", bytes: 0)
        try Data("#!/bin/sh\ntouch '\(flag.path)'\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let config = repo.appending(path: ".git/config")
        let original = try String(contentsOf: config, encoding: .utf8)
        try (original + "\n[core]\n\tfsmonitor = \(script.path)\n").write(to: config, atomically: true, encoding: .utf8)
        try box.file("dev/evil/dist/a.js", bytes: 10)

        _ = GitInspector.status(of: repo.appending(path: "dist"), repoRoot: repo)
        _ = GitInspector.statuses(of: [repo.appending(path: "dist")], repoRoot: repo)
        #expect(!FileManager.default.fileExists(atPath: flag.path))
    }

    @Test func worktreeStateSaysWhatDeletingWouldLose() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/app")
        try box.file("dev/app/README.md", bytes: 10)
        let id = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]
        #expect(GitInspector.run(["init", "-q", "-b", "main"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["add", "README.md"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(id + ["commit", "-q", "-m", "first"], cwd: repo)?.status == 0)
        for name in ["done", "dirty", "ahead"] {
            let path = box.home.appending(path: "worktrees/\(name)").path
            #expect(GitInspector.run(["worktree", "add", "-q", "-b", name, path], cwd: repo)?.status == 0)
        }
        try box.file("worktrees/dirty/notes.txt", bytes: 10)
        try box.file("worktrees/ahead/feature.txt", bytes: 10)
        let ahead = box.home.appending(path: "worktrees/ahead")
        #expect(GitInspector.run(["add", "feature.txt"], cwd: ahead)?.status == 0)
        #expect(GitInspector.run(id + ["commit", "-q", "-m", "wip"], cwd: ahead)?.status == 0)

        let done = try #require(GitInspector.worktreeState(box.home.appending(path: "worktrees/done")))
        #expect(done.branch == "done" && done.merged && done.changedFiles == 0 && !done.losesWork)
        let dirty = try #require(GitInspector.worktreeState(box.home.appending(path: "worktrees/dirty")))
        #expect(dirty.changedFiles == 1 && dirty.losesWork)
        let unmerged = try #require(GitInspector.worktreeState(ahead))
        #expect(!unmerged.merged && !unmerged.pushed && unmerged.losesWork)
        #expect(unmerged.summary == "branch ahead · not merged or pushed · nothing uncommitted")
        #expect(GitInspector.worktreeState(box.home.appending(path: "Documents")) == nil)
    }

    @Test func batchStatusMatchesOneByOne() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/mono")
        try box.file("dev/mono/package.json", bytes: 10)
        try Data("dist/\nout/\n".utf8).write(to: try box.file("dev/mono/.gitignore", bytes: 0))
        try box.file("dev/mono/dist/a.js", bytes: 10)          // ignored
        try box.file("dev/mono/build/a.js", bytes: 10)         // not ignored, not tracked
        try box.file("dev/mono/vendor/lib.js", bytes: 10)      // tracked
        try box.file("dev/mono/out/[x]/a.js", bytes: 10)       // ignored, glob characters in the name
        try box.file("dev/mono/packages/ui/dist/b.js", bytes: 10)
        #expect(GitInspector.run(["init", "-q"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["add", "vendor/lib.js"], cwd: repo)?.status == 0)
        let folders = ["dist", "build", "vendor", "out/[x]", "packages/ui/dist"].map { repo.appending(path: $0, directoryHint: .isDirectory) }
        let batch = GitInspector.statuses(of: folders, repoRoot: repo)
        for folder in folders {
            #expect(batch[folder] == GitInspector.status(of: folder, repoRoot: repo), "\(folder.lastPathComponent)")
        }
        #expect(batch[folders[2]] == .tracked)
        #expect(batch[folders[0]] == .ignoredAndUntracked)
        #expect(batch[folders[1]] == .untrackedNotIgnored)
    }

    @Test func oneFolderIsNotSearchedTwiceOnACaseInsensitiveDisk() throws {
        let box = try Sandbox(); defer { box.remove() }
        try FileManager.default.createDirectory(at: box.home.appending(path: "code"), withIntermediateDirectories: true)
        // Only meaningful where the disk ignores case, as most Macs' disks do.
        guard FileManager.default.fileExists(atPath: box.home.appending(path: "Code").path) else { return }
        let roots = LargeFileFinder.defaultProjectRoots(home: box.home)
        #expect(roots.filter { $0.lastPathComponent.lowercased() == "code" }.count == 1, "\(roots)")
        #expect(roots.contains { $0.lastPathComponent == "code" }) // the name as it is on disk
    }

    @Test func overlappingSearchFoldersListEachFolderOnce() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/web/package.json", bytes: 10)
        try box.file("dev/web/node_modules/.package-lock.json", bytes: 10)
        try box.file("dev/web/node_modules/lib/index.js", bytes: 50_000)
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev"), box.home.appending(path: "dev/web")])
        #expect(names(found) == ["web/node_modules"])
        #expect(found.count == 1)
    }

    /// The search folder may be a subfolder of a repository: what git tracks there is still off limits.
    @Test func trackedFoldersAreNotListedWhenTheSearchStartsInsideTheRepository() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/mono")
        try box.file("dev/mono/packages/web/package.json", bytes: 10)
        try box.file("dev/mono/packages/web/dist/out.js", bytes: 10_000)
        #expect(GitInspector.run(["init", "-q"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["add", "-f", "."], cwd: repo)?.status == 0)
        let found = await ProjectFolderFinder.find(under: [repo.appending(path: "packages")])
        #expect(found.isEmpty)
    }

    /// Looking up the repository goes to "/" and stops there, whatever form the folder's URL has.
    @Test(.timeLimit(.minutes(1))) func lookingForARepositoryAlwaysStops() throws {
        let box = try Sandbox(); defer { box.remove() }
        let listed = try FileManager.default.contentsOfDirectory(at: box.home.appending(path: "dev"), includingPropertiesForKeys: nil)
        let web = try #require(listed.first { $0.lastPathComponent == "web" })
        #expect(GitInspector.repositoryRoot(for: web) == nil)
        #expect(GitInspector.run(["init", "-q"], cwd: box.home.appending(path: "dev"))?.status == 0)
        let root = try #require(GitInspector.repositoryRoot(for: web))
        #expect(SafetyGuard.realPath(root) == SafetyGuard.realPath(box.home.appending(path: "dev")))
    }

    /// The same through a link into a repository. The search lists nothing reached through a link (the folders
    /// the disk lists are spelled where they really are), so the last check before the Trash is what must see it.
    @Test func trackedFoldersAreRefusedThroughALinkedFolder() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/mono")
        try box.file("dev/mono/packages/web/package.json", bytes: 10)
        try box.file("dev/mono/packages/web/dist/out.js", bytes: 10_000)
        #expect(GitInspector.run(["init", "-q"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["add", "-f", "."], cwd: repo)?.status == 0)
        let link = box.home.appending(path: "linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: repo.appending(path: "packages"))
        let web = link.appending(path: "web", directoryHint: .isDirectory)
        #expect(await ProjectFolderFinder.find(under: [web]).isEmpty)

        let dist = web.appending(path: "dist", directoryHint: .isDirectory)
        let rule = try #require(ProjectFolderFinder.matchedRule(for: dist, parent: web))
        let folder = ProjectFolder(item: SizedItem(url: dist, bytes: 10_000, isDirectory: true, modified: nil),
                                   rule: rule, git: .notInRepository, recentlyChanged: false)
        #expect(!ProjectFolderFinder.revalidate(folder, scanRoots: [link]))
        // Once git no longer tracks it, the same folder passes, so the check did reach it.
        #expect(GitInspector.run(["rm", "-r", "-q", "--cached", "packages/web/dist"], cwd: repo)?.status == 0)
        #expect(ProjectFolderFinder.revalidate(folder, scanRoots: [link]))
    }

    /// A worktree or submodule has a `.git` file, not a folder: it still marks the repository.
    @Test func aWorktreeSearchedFromInsideStillCountsAsARepository() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/app")
        try box.file("dev/app/README.md", bytes: 10)
        let id = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]
        #expect(GitInspector.run(["init", "-q", "-b", "main"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["add", "README.md"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(id + ["commit", "-q", "-m", "first"], cwd: repo)?.status == 0)
        let tree = box.home.appending(path: "trees/feature")
        #expect(GitInspector.run(["worktree", "add", "-q", "-b", "feature", tree.path], cwd: repo)?.status == 0)
        try box.file("trees/feature/packages/web/package.json", bytes: 10)
        try box.file("trees/feature/packages/web/dist/out.js", bytes: 10_000)
        #expect(GitInspector.run(["add", "-f", "."], cwd: tree)?.status == 0)
        let found = await ProjectFolderFinder.find(under: [tree.appending(path: "packages")])
        #expect(found.isEmpty)
    }

    /// People keep dotfiles in a repository at the home folder that ignores everything else.
    /// "Ignored" there says nothing about a project, so it must not turn a generic name into "safe".
    @Test func aDotfilesRepositoryDoesNotMakeGenericFoldersSafe() async throws {
        let box = try Sandbox(); defer { box.remove() }
        #expect(GitInspector.run(["init", "-q"], cwd: box.home)?.status == 0)
        try Data("*\n".utf8).write(to: box.home.appending(path: ".gitignore"))
        try box.file("dev/web/package.json", bytes: 10)
        try box.file("dev/web/dist/out.js", bytes: 10_000)
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")], home: box.home)
        #expect(names(found) == ["web/dist"])
        #expect(found.first?.git == .notInRepository)
        #expect(found.first?.safety == .review)
        // What the dotfiles repository tracks stays off limits.
        #expect(GitInspector.run(["add", "-f", "dev/web/dist/out.js"], cwd: box.home)?.status == 0)
        #expect(await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")], home: box.home).isEmpty)
    }

    /// In a repository where git gives no answer, nothing is known, so nothing may be called safe.
    @Test func aRepositoryGitCannotReadIsReviewOnly() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/web/package.json", bytes: 10)
        try box.file("dev/web/node_modules/.package-lock.json", bytes: 10)
        try box.file("dev/web/node_modules/lib/index.js", bytes: 50_000)
        try box.file("dev/web/.git/HEAD", bytes: 3) // a broken repository
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(names(found) == ["web/node_modules"])
        #expect(found.first?.git == .unanswered)
        #expect(found.first?.safety == .review)
        #expect(found.first?.preselect == false)
        // Outside any repository the rule's own level applies.
        try FileManager.default.removeItem(at: box.home.appending(path: "dev/web/.git"))
        let plain = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(plain.first?.git == .notInRepository)
        #expect(plain.first?.safety == .safe)
    }

    /// On a Mac without Xcode or the Command Line Tools, /usr/bin/git opens Apple's installer. It must not run then,
    /// and a folder in a repository counts as unanswered, never as "not in a repository".
    @Test func withoutDeveloperToolsGitNeverRunsAndNothingInARepositoryIsSafe() async throws {
        let box = try Sandbox(); defer { box.remove() }
        #expect(!GitInspector.developerToolsInstalled(checker: "/usr/bin/false"))
        #expect(!GitInspector.developerToolsInstalled(checker: box.home.appending(path: "missing").path))
        #expect(GitInspector.developerToolsInstalled(checker: "/usr/bin/true"))

        let empty = box.home.appending(path: "dev/empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        #expect(GitInspector.run(["init", "-q"], cwd: empty, toolsInstalled: false) == nil)
        #expect(!FileManager.default.fileExists(atPath: empty.appending(path: ".git").path))

        let repo = box.home.appending(path: "dev/lib")
        try box.file("dev/lib/package.json", bytes: 10)
        try Data("dist/\n".utf8).write(to: try box.file("dev/lib/.gitignore", bytes: 0))
        try box.file("dev/lib/dist/out.js", bytes: 10_000)
        try box.file("dev/loose/package.json", bytes: 10)
        try box.file("dev/loose/dist/out.js", bytes: 10_000)
        #expect(GitInspector.run(["init", "-q"], cwd: repo)?.status == 0)
        let dist = repo.appending(path: "dist", directoryHint: .isDirectory)
        #expect(GitInspector.status(of: dist, repoRoot: repo, toolsInstalled: false) == .unanswered)
        #expect(GitInspector.statuses(of: [dist], repoRoot: repo, toolsInstalled: false)[dist] == .unanswered)
        #expect(GitInspector.worktreeState(repo, toolsInstalled: false) == nil)

        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")], toolsInstalled: false)
        let lib = try #require(found.first { $0.item.url.path.contains("/lib/") })
        let loose = try #require(found.first { $0.item.url.path.contains("/loose/") })
        #expect(lib.git == .unanswered && lib.safety == .review && !lib.preselect)
        #expect(loose.git == .notInRepository)
        // With git available the same folder is known to be ignored, so it is safe.
        let withGit = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(withGit.first { $0.item.url.path.contains("/lib/") }?.safety == .safe)
        // The last check before the Trash says the same.
        #expect(!ProjectFolderFinder.revalidate(try #require(withGit.first { $0.item.url.path.contains("/lib/") }),
                                                scanRoots: [box.home.appending(path: "dev")], toolsInstalled: false))
    }

    @Test func theLastCheckAcceptsWhatTheSearchFoundAndRefusesWhatChanged() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/ng/angular.json", bytes: 10)
        try box.file("dev/ng/.angular/cache/21.0.0/a.bin", bytes: 10_000)   // a rule with a sub-path
        try box.file("dev/web/package.json", bytes: 10)
        try box.file("dev/web/node_modules/.package-lock.json", bytes: 10)
        try box.file("dev/web/node_modules/lib/index.js", bytes: 50_000)
        let roots = [box.home.appending(path: "dev")]
        let found = await ProjectFolderFinder.find(under: roots)
        #expect(names(found) == ["web/node_modules", ".angular/.angular/cache"])
        #expect(found.allSatisfy { ProjectFolderFinder.revalidate($0, scanRoots: roots) })

        try FileManager.default.removeItem(at: box.home.appending(path: "dev/web/package.json"))
        let web = try #require(found.first { $0.rule.name == "node_modules" })
        #expect(!ProjectFolderFinder.revalidate(web, scanRoots: roots))
    }

    @Test func cacheDirTagMustBeExact() throws {
        let box = try Sandbox(); defer { box.remove() }
        let good = try box.file("dev/a/CACHEDIR.TAG", bytes: 0)
        try Data("Signature: 8a477f597d28d172789f06886806bc55\n# made by a tool".utf8).write(to: good)
        let bad = try box.file("dev/b/CACHEDIR.TAG", bytes: 0)
        try Data("Signature: nope".utf8).write(to: bad)
        #expect(ProjectFolderFinder.isValidCacheDirTag(good))
        #expect(!ProjectFolderFinder.isValidCacheDirTag(bad))
    }
}

@Suite("Catalog")
struct CatalogTests {
    @Test func idsAreUnique() {
        let ids = CleanupTarget.catalog.map(\.id)
        #expect(Set(ids).count == ids.count)
    }

    @Test func noTargetRootIsProtected() {
        let home = URL(filePath: "/Users/someone", directoryHint: .isDirectory)
        let guardian = SafetyGuard(home: home)
        for target in CleanupTarget.catalog {
            for root in target.roots(home: home) {
                // A root may be a protected folder (its items are cleaned, never the folder itself),
                // but never the home folder or ~/Library as a whole, which would put everything in reach.
                let real = SafetyGuard.realPath(root)
                #expect(real != SafetyGuard.realPath(home), "\(target.id) root is the home folder")
                #expect(real != SafetyGuard.realPath(home.appending(path: "Library")), "\(target.id) root is ~/Library")
                #expect(guardian.protectedPaths.isEmpty == false)
                #expect(!root.path.contains(".."))
            }
        }
    }

    /// A fixed command decides itself what it removes, so the folder's size is not what comes back.
    @Test func onlyWhatCanGoToTheTrashCountsAsReclaimable() {
        for target in CleanupTarget.catalog {
            #expect(target.countsAsReclaimable == (target.action == .trashChildren && target.safety != .manual), "\(target.id)")
            if case .command = target.action { #expect(target.safety != .safe, "\(target.id)") }
        }
        let simulators = CleanupTarget.catalog.first { $0.id == "simulator-unavailable" }
        #expect(simulators?.safety == .review)
        #expect(simulators?.countsAsReclaimable == false)
    }

    /// The safe and review totals add up only what the Trash can take.
    @Test func totalsCountOnlyReclaimableTargets() {
        let catalog = CleanupTarget.catalog
        let everyGigabyte: (CleanupTarget) -> Int64 = { _ in 1_000_000_000 }
        let safe = CleanupTarget.reclaimable(.safe, in: catalog, frees: everyGigabyte)
        let review = CleanupTarget.reclaimable(.review, in: catalog, frees: everyGigabyte)
        let expected = Int64(catalog.filter(\.countsAsReclaimable).count) * 1_000_000_000
        #expect(safe + review == expected)
        // Simulator devices (a fixed command) and manual places add nothing, however big they are.
        let onlyUnreclaimable: (CleanupTarget) -> Int64 = { $0.countsAsReclaimable ? 0 : 50_000_000_000 }
        #expect(CleanupTarget.reclaimable(.safe, in: catalog, frees: onlyUnreclaimable) == 0)
        #expect(CleanupTarget.reclaimable(.review, in: catalog, frees: onlyUnreclaimable) == 0)
        #expect(CleanupTarget.reclaimable(.manual, in: catalog, frees: everyGigabyte) == 0)
    }

    /// The overview's bar counts a command-cleaned place (Simulator devices) in its own colour, the way the treemap
    /// draws it, instead of under "Your files, apps and macOS"; what can be freed still leaves it out.
    @Test func theBarShowsCommandPlacesInTheirOwnColour() {
        let catalog = CleanupTarget.catalog
        let simulators = 27_000_000_000 as Int64
        let total: (CleanupTarget) -> Int64 = { $0.id == "simulator-unavailable" ? simulators : 1_000_000_000 }
        let frees: (CleanupTarget) -> Int64 = { _ in 1_000_000_000 }
        let review = CleanupTarget.space(.review, in: catalog, frees: frees, total: total)
        #expect(review == CleanupTarget.reclaimable(.review, in: catalog, frees: frees) + simulators)
        #expect(CleanupTarget.space(.safe, in: catalog, frees: frees, total: total)
                == CleanupTarget.reclaimable(.safe, in: catalog, frees: frees))
        let manual = Int64(catalog.filter { $0.safety == .manual }.count) * 1_000_000_000
        #expect(CleanupTarget.space(.manual, in: catalog, frees: frees, total: total) == manual)
        // Every measured byte lands in exactly one colour when nothing is shared with copies elsewhere.
        let all = catalog.reduce(0) { $0 + total($1) }
        let colours = [Safety.safe, .review, .manual].reduce(0) { $0 + CleanupTarget.space($1, in: catalog, frees: total, total: total) }
        #expect(colours == all)
    }

    @Test func aCommandSaysWhatItFreed() {
        let ok = CommandRunner.Result(status: 0, output: "")
        #expect(CommandRunner.summary(.deleteUnavailableSimulators, result: ok, freed: 2_000_000_000).hasPrefix("Done. Removed "))
        #expect(CommandRunner.summary(.deleteUnavailableSimulators, result: ok, freed: 0) == "Done. There was nothing to remove.")
        #expect(CommandRunner.summary(.deleteUnavailableSimulators, result: ok, freed: -5) == "Done. There was nothing to remove.")
        let failed = CommandRunner.Result(status: 72, output: "xcrun: error")
        #expect(CommandRunner.summary(.deleteUnavailableSimulators, result: failed, freed: 0)
                == "xcrun simctl delete unavailable failed (72): xcrun: error")
    }

    @Test func theDiskHasItsRealName() {
        let volume = VolumeStatus.current()
        #expect(volume?.name.isEmpty == false)
        #expect(VolumeStatus(total: 1, available: 1, availableForImportantUsage: 1).name == "Macintosh HD")
    }

    @Test func manualTargetsHaveNoAction() {
        for target in CleanupTarget.catalog where target.safety == .manual {
            #expect(target.action == .none)
        }
    }
}

@Suite("Disk pieces and new locations")
struct DiskPieceTests {
    @Test func pieceSizeLeavesOutCleanupItemsInsideIt() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("Library/Application Support/Notes/data.bin", bytes: 300_000)
        try box.file("Library/Application Support/Code/Cache/blob.bin", bytes: 200_000)
        let cacheItem = SizedItem(url: box.home.appending(path: "Library/Application Support/Code/Cache/blob.bin"),
                                  bytes: 200_704, isDirectory: false, modified: nil)
        let elsewhere = SizedItem(url: box.home.appending(path: "Library/Caches/x"), bytes: 999_999, isDirectory: true, modified: nil)
        let size = await DiskPieceSize.measure(roots: [box.home.appending(path: "Library/Application Support")],
                                               excluding: [cacheItem, elsewhere], cache: nil)
        let whole = await SizeScanner.measure(box.home.appending(path: "Library/Application Support"))
        #expect(size.bytes == whole.bytes - 200_704)
        #expect(!size.partial)
    }

    @Test func hiddenPieceListsOnlyDotFolders() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file(".nvm/versions/node.bin")
        try box.file(".zshrc")
        let hidden = try #require(DiskPiece.catalog.first { $0.id == "hidden" })
        let names = hidden.roots(home: box.home).map(\.lastPathComponent)
        #expect(names == [".nvm"])
    }

    @Test func worktreeLocationsAreEachWorktreeFolder() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file(".t3/worktrees/shop/fix-a/README.md")
        try box.file(".t3/worktrees/shop/fix-b/README.md")
        try box.file(".t3/worktrees/blog/draft/README.md")
        try box.file(".t3/worktrees/stray.txt")
        let target = try #require(CleanupTarget.catalog.first { $0.id == "agent-worktrees" })
        let roots = target.roots(home: box.home).map { $0.path(percentEncoded: false) }
        #expect(roots.map { URL(filePath: $0).lastPathComponent } == ["blog", "shop"])
        // Each worktree inside is an item that may go; the repository folder itself may not.
        let guardian = SafetyGuard(home: box.home)
        let allowed = target.roots(home: box.home)
        #expect(throws: Never.self) { try guardian.check(box.home.appending(path: ".t3/worktrees/shop/fix-a"), allowedRoots: allowed) }
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(box.home.appending(path: ".t3/worktrees/shop"), allowedRoots: allowed) }
    }

    @Test func wallpaperCacheIsInTheUserCacheFolder() throws {
        let target = try #require(CleanupTarget.catalog.first { $0.id == "wallpaper-cache" })
        let cache = try #require(CleanupTarget.userCacheFolder)
        #expect(target.roots(home: URL(filePath: "/Users/someone")) == [cache.appending(path: "com.apple.wallpaper.caches", directoryHint: .isDirectory)])
        #expect(cache.path.hasPrefix("/private/var/folders/") || cache.path.hasPrefix("/var/folders/"))
    }

    @Test func folderSizeCacheIgnoresFoldersOutsideTheWatchedRoot() {
        let cache = DirSizeCache(entries: ["/Applications": .init(bytes: 5, files: 600, unreadable: 0, newest: 0),
                                           "/Users/me/dev": .init(bytes: 7, files: 600, unreadable: 0, newest: 0)],
                                 changes: .init(), root: "/Users/me")
        #expect(cache.cached("/Applications") == nil)
        #expect(cache.cached("/Users/me/dev")?.bytes == 7)
        cache.store("/opt/tools", .init(bytes: 1, files: 600, unreadable: 0, newest: 0))
        #expect(cache.merged()["/opt/tools"] == nil)
        #expect(cache.merged()["/Applications"] == nil)
    }
}

@Suite("What removing frees")
struct FreeableTests {
    @Test func aClonedCopyFreesAlmostNothingAndAnOriginalFreesItAll() throws {
        let box = try Sandbox(); defer { box.remove() }
        let original = try box.file("dev/orig/data.bin", bytes: 4_000_000)
        try FileManager.default.createDirectory(at: box.home.appending(path: "dev/clone"), withIntermediateDirectories: true)
        // On APFS, a Finder-style copy is a clone: it shares the original's blocks, like pnpm's node_modules.
        #expect(clonefile(original.path, box.home.appending(path: "dev/clone/data.bin").path, 0) == 0)
        try box.file("dev/plain/own.bin", bytes: 3_000_000)
        let clone = BulkWalker.walk(box.home.appending(path: "dev/clone").path)
        let plain = BulkWalker.walk(box.home.appending(path: "dev/plain").path)
        #expect(clone.bytes >= 4_000_000)
        #expect(clone.freeable < 100_000)
        #expect(plain.freeable == plain.bytes)
        let item = SizedItem(url: original, bytes: clone.bytes, isDirectory: false, modified: nil, freeable: clone.freeable)
        #expect(item.frees == clone.freeable)
        #expect(SizedItem(url: original, bytes: 10, isDirectory: false, modified: nil).frees == 10)
    }

    @Test func rememberedFoldersKeepWhatTheyFree() throws {
        let box = try Sandbox(); defer { box.remove() }
        for i in 0..<520 { try box.file("dev/k/c/f\(i).txt", bytes: 10) }
        let original = try box.file("dev/k/orig.bin", bytes: 2_000_000)
        #expect(clonefile(original.path, box.home.appending(path: "dev/k/c/copy.bin").path, 0) == 0)
        let root = BulkWalker.canonicalPath(box.home.appending(path: "dev/k").path)!
        var options = BulkWalker.Options()
        let first = DirSizeCache(entries: [:], changes: .init())
        options.cache = first
        let before = BulkWalker.walk(root + "/c", options: options)
        let second = DirSizeCache(entries: first.merged(), changes: .init())
        options.cache = second
        let after = BulkWalker.walk(root + "/c", options: options)
        #expect(second.reused == 1)
        #expect(after.freeable == before.freeable)
        #expect(after.freeable < after.bytes - 1_000_000)
    }

    @Test func findsAScriptsXcodeBuildFolder() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/shop/ios/project.yml", bytes: 100)
        try box.file("dev/shop/ios/build/DerivedData/Build/Products/app.bin", bytes: 50_000)
        try box.file("dev/shop/ios/build/test-run.log", bytes: 1_000)
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        let build = try #require(found.first { $0.item.url.lastPathComponent == "build" })
        #expect(build.rule.ecosystem == "Xcode")
        #expect(build.item.bytes >= 50_000)
        #expect(build.safety == .review)
    }

    @Test func projectSearchCoversCodeFoldersAndWorktreesOnce() throws {
        let box = try Sandbox(); defer { box.remove() }
        for folder in ["Desktop/dev", "Desktop/work", ".t3/worktrees/shop", "GitHub"] {
            try FileManager.default.createDirectory(at: box.home.appending(path: folder), withIntermediateDirectories: true)
        }
        let roots = LargeFileFinder.defaultProjectRoots(home: box.home).map { $0.path(percentEncoded: false) }
        let relative = roots.map { String($0.dropFirst(box.home.path(percentEncoded: false).count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        #expect(Set(relative) == ["Desktop", "Documents", "dev", "GitHub", ".t3/worktrees"], "\(relative)")
    }
}

@Suite("BulkWalker")
struct BulkWalkerTests {
    @Test func readsManyEntriesAcrossSeveralBulkCalls() throws {
        let box = try Sandbox(); defer { box.remove() }
        for i in 0..<3_000 { try box.file("dev/many/f\(i)-with-a-fairly-long-name-to-fill-the-buffer.txt", bytes: 10) }
        for i in 0..<20 { try box.file("dev/many/sub\(i)/deeper/x.bin", bytes: 5_000) }
        let result = BulkWalker.walk(box.home.appending(path: "dev/many").path)
        #expect(result.fileCount == 3_020)
        #expect(result.unreadable == 0)
        let slow = SizeScannerReference.allocated(box.home.appending(path: "dev/many"))
        #expect(result.bytes == slow)
    }

    @Test func reportsNewestChangeInside() throws {
        let box = try Sandbox(); defer { box.remove() }
        let old = try box.file("dev/app/old.bin", bytes: 10)
        let recent = try box.file("dev/app/nested/new.bin", bytes: 10)
        let then = Date(timeIntervalSince1970: 1_600_000_000)
        let later = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: then], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: recent.path)
        let result = BulkWalker.walk(box.home.appending(path: "dev/app").path)
        #expect(result.newest == later)
    }

    @Test func countsUnreadableFoldersAndSkipsNamedOnes() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/x/ok.bin", bytes: 1_000)
        try box.file("dev/x/node_modules/dep.bin", bytes: 900_000)
        let locked = box.home.appending(path: "dev/x/locked")
        try box.file("dev/x/locked/secret.bin", bytes: 1_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        var options = BulkWalker.Options()
        options.skipDirectoryNames = ["node_modules"]
        let result = BulkWalker.walk(box.home.appending(path: "dev/x").path, options: options)
        #expect(result.fileCount == 1)
        #expect(result.unreadable == 1)
    }

    @Test func childrenSkipsGivenPathsWithoutMeasuringThem() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("Library/Caches/Yarn/a.bin", bytes: 100_000)
        try box.file("Library/Caches/com.example/b.bin", bytes: 100_000)
        let skip = Set([SafetyGuard.realPath(box.home.appending(path: "Library/Caches/Yarn"))])
        let items = await SizeScanner.children(of: box.home.appending(path: "Library/Caches"), skipping: skip)
        #expect(!items.map(\.name).contains("Yarn"))
        #expect(items.map(\.name).contains("com.example"))
        #expect(items.first { $0.name == "com.example" }?.newest != nil)
    }

    @Test func freedLedgerAddsUp() {
        let defaults = UserDefaults(suiteName: "diskbreakdown-tests-\(UUID().uuidString)")!
        let ledger = FreedLedger(defaults: defaults)
        ledger.add(1_000)
        ledger.add(-5)
        #expect(ledger.add(2_000) == 3_000)
    }

    @Test func scanCacheRoundTrips() throws {
        let box = try Sandbox(); defer { box.remove() }
        let cache = ScanCache(fileURL: box.home.appending(path: "cache.json"))
        let item = SizedItem(url: box.home.appending(path: "x"), bytes: 42, isDirectory: true, modified: nil, newest: .now)
        let snapshot = ScanSnapshot(date: .now, targets: ["npm-cache": .init(total: 42, items: [item], exists: true, unreadable: false)])
        cache.save(snapshot)
        #expect(cache.load()?.targets["npm-cache"]?.items.first?.bytes == 42)
    }
}

/// The original FileManager-based measurement, kept only to check BulkWalker against it.
enum SizeScannerReference {
    static func allocated(_ url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey]
        var total: Int64 = 0
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys)
        while let item = e?.nextObject() as? URL {
            guard let v = try? item.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, v.isSymbolicLink != true else { continue }
            total += Int64(v.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}

@Suite("Formatting and insights")
struct InsightTests {
    @Test func bytesAreShortAndComparable() {
        #expect(ByteFormat.string(0) == "0 KB")
        #expect(ByteFormat.string(142_150_000_000).hasPrefix("142"))
        #expect(ByteFormat.string(142_150_000_000).hasSuffix(" GB"))
        #expect(!ByteFormat.string(142_150_000_000).contains(where: { $0 == "," || $0 == "." }))
        #expect(ByteFormat.string(4_900_000_000).hasSuffix(" GB"))
        #expect(ByteFormat.string(4_900_000_000).count == 6) // "4.9 GB" or "4,9 GB"
        #expect(ByteFormat.string(999_700_000).hasSuffix(" GB"))
        #expect(ByteFormat.string(150_000_000) == "150 MB")
    }

    @Test func agoReadsLikeAConclusion() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(Ago.usage(now.addingTimeInterval(-3_600), now: now) == "changed today")
        #expect(Ago.usage(now.addingTimeInterval(-86_400 * 5), now: now) == "changed 5 days ago")
        #expect(Ago.usage(now.addingTimeInterval(-86_400 * 21), now: now) == "changed 3 weeks ago")
        #expect(Ago.usage(now.addingTimeInterval(-86_400 * 245), now: now) == "untouched for 8 months")
        #expect(Ago.usage(now.addingTimeInterval(-86_400 * 800), now: now) == "untouched for 2 years")
        #expect(Ago.usage(nil, now: now) == nil)
    }

    @Test func lowSpaceAlertFiresOncePerDay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(LowSpacePolicy.shouldAlert(freeShare: 0.06, lastAlert: nil, now: now))
        #expect(!LowSpacePolicy.shouldAlert(freeShare: 0.06, lastAlert: now.addingTimeInterval(-3_600), now: now))
        #expect(LowSpacePolicy.shouldAlert(freeShare: 0.06, lastAlert: now.addingTimeInterval(-90_000), now: now))
        #expect(!LowSpacePolicy.shouldAlert(freeShare: 0.2, lastAlert: nil, now: now))
    }

    @Test func squarifiedAreasMatchValues() {
        let rect = CGRect(x: 0, y: 0, width: 600, height: 300)
        let values: [Double] = [50, 25, 12, 8, 5]
        let rects = Squarify.layout(values, in: rect)
        #expect(rects.count == values.count)
        let area = Double(rect.width * rect.height)
        for (value, r) in zip(values, rects) {
            let expected: Double = value / 100 * area
            let actual = Double(r.width * r.height)
            #expect(abs(actual - expected) < 1)
            #expect(rect.insetBy(dx: -0.5, dy: -0.5).contains(r))
        }
    }

    @Test func putBackReturnsItemsFromTheTrash() throws {
        let box = try Sandbox(); defer { box.remove() }
        let original = try box.file("Library/Caches/com.example.app/data.bin", bytes: 1_000)
        let fakeTrash = box.home.appending(path: ".Trash/data.bin")
        try FileManager.default.createDirectory(at: fakeTrash.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: original, to: fakeTrash)
        let restored = TrashService.putBack([TrashedItem(original: original, inTrash: fakeTrash, bytes: 1_000)])
        #expect(restored.count == 1)
        #expect(FileManager.default.fileExists(atPath: original.path))
        // A second put back does nothing: the item is no longer in the Trash.
        #expect(TrashService.putBack([TrashedItem(original: original, inTrash: fakeTrash, bytes: 1_000)]).isEmpty)
    }
}

@Suite("DirSizeCache")
struct DirSizeCacheTests {
    private func makeTree(_ box: Sandbox) throws -> String {
        for i in 0..<520 { try box.file("dev/cache/a/f\(i).txt", bytes: 10) }
        for i in 0..<520 { try box.file("dev/cache/b/f\(i).txt", bytes: 10) }
        return BulkWalker.canonicalPath(box.home.appending(path: "dev/cache").path)!
    }

    private func walk(_ path: String, _ cache: DirSizeCache) -> BulkWalker.Result {
        var options = BulkWalker.Options()
        options.cache = cache
        return BulkWalker.walk(path, options: options)
    }

    private func cold(_ path: String) -> BulkWalker.Result { BulkWalker.walk(path) }

    @Test func unchangedFoldersAreReusedWithTheSameTotals() throws {
        let box = try Sandbox(); defer { box.remove() }
        let root = try makeTree(box)
        let first = DirSizeCache(entries: [:], changes: .init())
        let fresh = walk(root, first)
        #expect(first.reused == 0)
        let second = DirSizeCache(entries: first.merged(), changes: .init())
        let again = walk(root, second)
        #expect(second.reused == 1) // the root itself
        #expect(again == fresh)
    }

    @Test func aChangedFileMakesItsFoldersReadAgain() throws {
        let box = try Sandbox(); defer { box.remove() }
        let root = try makeTree(box)
        let first = DirSizeCache(entries: [:], changes: .init())
        let before = walk(root, first)
        try box.file("dev/cache/a/new.bin", bytes: 400_000)
        let second = DirSizeCache(entries: first.merged(), changes: .init(changed: [root + "/a/new.bin"]))
        let after = walk(root, second)
        #expect(second.reused == 1) // b only
        #expect(after.fileCount == before.fileCount + 1)
        #expect(after == cold(root))
    }

    /// A folder replaced by another one (rename onto it) kept the old size of its subfolders.
    @Test func aReplacedFolderForgetsEverythingInside() throws {
        let box = try Sandbox(); defer { box.remove() }
        for i in 0..<520 { try box.file("dev/r/mid/big/f\(i).txt", bytes: 10) }
        for i in 0..<520 { try box.file("dev/r/other/big/f\(i).txt", bytes: 20_000) }
        let root = BulkWalker.canonicalPath(box.home.appending(path: "dev/r").path)!
        let first = DirSizeCache(entries: [:], changes: .init())
        _ = walk(root, first)
        let fm = FileManager.default
        _ = try fm.replaceItemAt(URL(filePath: root + "/mid"), withItemAt: URL(filePath: root + "/other"))
        // What the journal reports for a rename: both folders, as folder events.
        let second = DirSizeCache(entries: first.merged(), changes: .init(deep: [root + "/mid", root + "/other"]))
        let after = walk(root, second)
        #expect(after == cold(root))
        #expect(after.bytes > 10_000_000)
    }

    @Test func unreadablePartsAreNotRemembered() throws {
        let box = try Sandbox(); defer { box.remove() }
        for i in 0..<520 { try box.file("dev/h/c/f\(i).txt", bytes: 10) }
        let locked = box.home.appending(path: "dev/h/c/locked")
        try box.file("dev/h/c/locked/x.bin", bytes: 10)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let root = BulkWalker.canonicalPath(box.home.appending(path: "dev/h").path)!
        let first = DirSizeCache(entries: [:], changes: .init())
        _ = walk(root, first)
        #expect(first.merged()[root + "/c"] == nil)
    }

    /// A hard link in a reused folder and in a freshly read one was counted twice.
    @Test func hardLinksAcrossReusedAndFreshPartsCountOnce() throws {
        let box = try Sandbox(); defer { box.remove() }
        for i in 0..<520 { try box.file("dev/h/a/f\(i).txt", bytes: 10) }
        for i in 0..<520 { try box.file("dev/h/b/f\(i).txt", bytes: 10) }
        let big = try box.file("dev/h/a/big.bin", bytes: 8_000_000)
        try FileManager.default.linkItem(at: big, to: box.home.appending(path: "dev/h/b/big-link.bin"))
        let root = BulkWalker.canonicalPath(box.home.appending(path: "dev/h").path)!
        let first = DirSizeCache(entries: [:], changes: .init())
        let before = walk(root, first)
        #expect(before == cold(root))
        // Only "a" changed: "b" (with its link) may be reused, "a" is read fresh and meets the same file.
        try box.file("dev/h/a/extra.txt", bytes: 10)
        let second = DirSizeCache(entries: first.merged(), changes: .init(changed: [root + "/a/extra.txt"]))
        let after = walk(root, second)
        #expect(after == cold(root))
    }

    @Test func anUnchangedHardLinkedFolderIsReusedWhole() throws {
        let box = try Sandbox(); defer { box.remove() }
        for i in 0..<520 { try box.file("dev/h/a/f\(i).txt", bytes: 10) }
        let big = try box.file("dev/h/a/big.bin", bytes: 800_000)
        try FileManager.default.linkItem(at: big, to: box.home.appending(path: "dev/elsewhere-link.bin"))
        let root = BulkWalker.canonicalPath(box.home.appending(path: "dev/h").path)!
        let first = DirSizeCache(entries: [:], changes: .init())
        let before = walk(root, first)
        let second = DirSizeCache(entries: first.merged(), changes: .init())
        let after = walk(root, second)
        #expect(second.reused == 1)
        #expect(after == before)
    }

    @Test func untrustedHistoryForgetsEverything() throws {
        let box = try Sandbox(); defer { box.remove() }
        let root = try makeTree(box)
        let first = DirSizeCache(entries: [:], changes: .init())
        _ = walk(root, first)
        let second = DirSizeCache(entries: first.merged(), changes: .init(invalidateAll: true))
        _ = walk(root, second)
        #expect(second.reused == 0)
    }

    @Test func aCancelledWalkSaysSo() throws {
        let box = try Sandbox(); defer { box.remove() }
        let root = try makeTree(box)
        let result = BulkWalker.walk(root, isCancelled: { true })
        #expect(!result.complete)
    }
}
