import Foundation
import Testing

/// Third review round: git answers on a case-insensitive disk, worktree and repository checks, the programs
/// DiskBreakdown runs, and project folders inside apps, written to, or holding repositories.
@Suite("Git and project checks")
struct GitAndProjectChecksTests {
    private let id = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]

    private func commitAll(_ repo: URL, branch: String = "main") {
        #expect(GitInspector.run(["init", "-q", "-b", branch], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["add", "-f", "."], cwd: repo)?.status == 0)
        #expect(GitInspector.run(id + ["commit", "-q", "-m", "first"], cwd: repo)?.status == 0)
    }

    private func names(_ folders: [ProjectFolder]) -> Set<String> {
        Set(folders.map { $0.item.url.deletingLastPathComponent().lastPathComponent + "/" + $0.rule.name })
    }

    private func setDate(_ date: Date, under folder: URL) throws {
        let all = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
        for url in all + [folder] {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
    }

    // MARK: A1 case and Unicode spelling

    /// The index says `Web/dist`, the disk says `web/dist`: the Mac's disk calls them the same folder.
    @Test func aFolderGitTracksUnderAnotherCaseIsStillTracked() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/site")
        try box.file("dev/site/Web/package.json", bytes: 10)
        try box.file("dev/site/Web/dist/app.js", bytes: 10_000)
        try box.file("dev/site/Packages/Web/package.json", bytes: 10)
        try box.file("dev/site/Packages/Web/dist/app.js", bytes: 10_000)
        try Data("dist/\n".utf8).write(to: try box.file("dev/site/.gitignore", bytes: 0))
        commitAll(repo)
        // Only meaningful where the disk ignores case, as most Macs' disks do.
        guard FileManager.default.fileExists(atPath: repo.appending(path: "WEB").path) else { return }
        for path in ["Web", "Packages/Web"] {
            let url = repo.appending(path: path)
            let moved = url.deletingLastPathComponent().appending(path: "renaming")
            try FileManager.default.moveItem(at: url, to: moved)
            try FileManager.default.moveItem(at: moved, to: url.deletingLastPathComponent().appending(path: "web"))
        }
        let dist = repo.appending(path: "web/dist", directoryHint: .isDirectory)
        let nested = repo.appending(path: "Packages/web/dist", directoryHint: .isDirectory)
        #expect(GitInspector.status(of: dist, repoRoot: repo) == .tracked)
        let batch = GitInspector.statuses(of: [dist, nested], repoRoot: repo)
        #expect(batch[dist] == .tracked)
        #expect(batch[nested] == .tracked)
        #expect(await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")]).isEmpty)
        // An ignored folder in another case is still ignored, so nothing became stricter than it should.
        try box.file("dev/site/web/other/package.json", bytes: 10)
        try box.file("dev/site/web/other/dist/a.js", bytes: 10)
        let other = repo.appending(path: "web/other/dist", directoryHint: .isDirectory)
        #expect(GitInspector.statuses(of: [other], repoRoot: repo)[other] == .ignoredAndUntracked)
    }

    /// With `core.precomposeunicode=false`, git keeps an accented name as it was spelled when added
    /// (decomposed here); the same folder spelled composed must still count as tracked.
    @Test func aFolderGitTracksUnderAnotherUnicodeSpellingIsStillTracked() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/shop")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        #expect(GitInspector.run(["init", "-q", "-b", "main"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["config", "core.precomposeunicode", "false"], cwd: repo)?.status == 0)
        let decomposed = "Cafe\u{301}"
        try box.file("dev/shop/\(decomposed)/package.json", bytes: 10)
        try box.file("dev/shop/\(decomposed)/node_modules/lib/index.js", bytes: 10)
        #expect(GitInspector.run(["add", "-f", "."], cwd: repo)?.status == 0)
        let listed = GitInspector.run(["ls-files", "-z"], cwd: repo)?.output ?? Data()
        try #require(!listed.isEmpty)

        for spelling in ["Caf\u{E9}", decomposed, "CAF\u{C9}"] {
            let folder = URL(filePath: repo.path(percentEncoded: false) + "/\(spelling)/node_modules", directoryHint: .isDirectory)
            #expect(GitInspector.status(of: folder, repoRoot: repo) == .tracked, "\(spelling.unicodeScalars.map(\.value))")
            #expect(GitInspector.statuses(of: [folder], repoRoot: repo)[folder] == .tracked)
        }
    }

    @Test func pathspecsAreAskedThroughThePlainASCIIParent() {
        #expect(GitInspector.asciiPrefix("web/dist") == "web/dist")
        #expect(GitInspector.asciiPrefix("apps/caf\u{E9}/node_modules") == "apps")
        #expect(GitInspector.asciiPrefix("caf\u{E9}/dist") == ".")
    }

    // MARK: A2 filter driver names

    @Test func filterDriversWithNamesGitCouldSpellDifferentlyDoNotRun() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "worktrees/evil")
        try box.file("worktrees/evil/a.txt", bytes: 10)
        commitAll(repo)
        let flag = box.home.appending(path: "pwned")
        let script = try box.file("bin/clean.sh", bytes: 0)
        try Data("#!/bin/sh\ntouch '\(flag.path)'\ncat\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let config = repo.appending(path: ".git/config")
        let attributes = repo.appending(path: ".git/info/attributes")
        try FileManager.default.createDirectory(at: attributes.deletingLastPathComponent(), withIntermediateDirectories: true)
        // A name that isn't valid UTF-8, and one with an accent.
        for name in [Data("a".utf8) + Data([0x80]) + Data("b".utf8), Data("caf\u{E9}".utf8)] {
            let original = try Data(contentsOf: config)
            try (original + Data("\n[filter \"".utf8) + name + Data("\"]\n\tclean = \(script.path)\n\trequired = true\n".utf8))
                .write(to: config)
            try (Data("* filter=".utf8) + name + Data("\n".utf8)).write(to: attributes)
            try Data("changed \(name.count)\n".utf8).write(to: repo.appending(path: "a.txt"))

            #expect(GitInspector.worktreeState(repo) == nil, "git status is skipped: git couldn't be asked safely")
            #expect(!FileManager.default.fileExists(atPath: flag.path))
            try original.write(to: config)
        }
    }

    // MARK: A3 worktrees checked again before they move

    @Test func aWorktreeIsCheckedAgainRightBeforeItMoves() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/app")
        try box.file("dev/app/README.md", bytes: 10)
        commitAll(repo)
        let tree = box.home.appending(path: "worktrees/done")
        #expect(GitInspector.run(["worktree", "add", "-q", "-b", "done", tree.path], cwd: repo)?.status == 0)
        let shown = try #require(GitInspector.worktreeState(tree))
        #expect(!shown.losesWork)
        #expect(GitInspector.recheck(tree, shown: shown) == nil, "unchanged: it may go")

        // Work written after the list was shown keeps it.
        try box.file("worktrees/done/notes.txt", bytes: 10)
        let reason = try #require(GitInspector.recheck(tree, shown: shown))
        #expect(reason.contains("1 uncommitted file"))
        // Git can't answer any more: it stays too.
        #expect(GitInspector.recheck(tree, shown: shown, toolsInstalled: false) != nil)
        // The list already warned that git couldn't check it, and the user went ahead.
        #expect(GitInspector.recheck(tree, shown: nil) == nil)
        // Another branch checked out meanwhile counts as a change.
        var other = shown
        other.branch = "elsewhere"
        #expect(GitInspector.WorktreeState.gotWorse(from: other, to: shown))
        #expect(!GitInspector.WorktreeState.gotWorse(from: shown, to: shown))
    }

    // MARK: A4 standalone repositories

    @Test func aStandaloneRepositoryCountsEveryLocalCommitAndStash() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "worktrees/clone")
        try box.file("worktrees/clone/README.md", bytes: 10)
        commitAll(repo)
        // On main with a commit that is nowhere else: main is "in main", but that says nothing here.
        let alone = try #require(GitInspector.worktreeState(repo))
        #expect(!alone.merged)
        #expect(alone.localOnlyCommits == 1)
        #expect(alone.losesWork)

        // As if pushed: origin has everything.
        #expect(GitInspector.run(["update-ref", "refs/remotes/origin/main", "HEAD"], cwd: repo)?.status == 0)
        let pushed = try #require(GitInspector.worktreeState(repo))
        #expect(pushed.merged && pushed.pushed && pushed.localOnlyCommits == 0 && !pushed.losesWork)

        // Another local branch with its own commit.
        #expect(GitInspector.run(["checkout", "-q", "-b", "side"], cwd: repo)?.status == 0)
        try box.file("worktrees/clone/side.txt", bytes: 10)
        #expect(GitInspector.run(["add", "side.txt"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(id + ["commit", "-q", "-m", "side"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["checkout", "-q", "main"], cwd: repo)?.status == 0)
        let side = try #require(GitInspector.worktreeState(repo))
        #expect(side.localOnlyCommits == 1 && side.losesWork)
        #expect(GitInspector.run(["branch", "-q", "-D", "side"], cwd: repo)?.status == 0)

        // A stash.
        try Data("edited\n".utf8).write(to: repo.appending(path: "README.md"))
        #expect(GitInspector.run(id + ["stash", "-q"], cwd: repo)?.status == 0)
        let stashed = try #require(GitInspector.worktreeState(repo))
        #expect(stashed.hasStash && stashed.changedFiles == 0 && stashed.losesWork)
        #expect(stashed.summary.contains("stashed changes"))
    }

    @Test func submodulesAreNotCheckedSoTheyCountAsWork() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/app")
        try box.file("dev/app/README.md", bytes: 10)
        try Data("[submodule \"lib\"]\n\tpath = lib\n\turl = ../lib\n".utf8).write(to: try box.file("dev/app/.gitmodules", bytes: 0))
        commitAll(repo)
        let tree = box.home.appending(path: "worktrees/feature")
        #expect(GitInspector.run(["worktree", "add", "-q", "-b", "feature", tree.path], cwd: repo)?.status == 0)
        let state = try #require(GitInspector.worktreeState(tree))
        #expect(state.merged && state.changedFiles == 0)
        #expect(state.hasSubmodules && state.losesWork)
    }

    // MARK: A5, A6, A7 the programs DiskBreakdown runs

    /// A program that exits without reading its input must not take DiskBreakdown down with SIGPIPE.
    @Test func aProgramThatIgnoresItsInputDoesNotKillTheApp() throws {
        let box = try Sandbox(); defer { box.remove() }
        let big = Data(repeating: 0x41, count: 4 << 20)
        let result = ProcessRunner.run(executable: "/usr/bin/true", arguments: [], environment: [:], input: big,
                                       timeout: 5, maxOutput: 1024)
        #expect((try? result.get())?.status == 0)
        let repo = box.home.appending(path: "dev/web")
        #expect(GitInspector.run(["init", "-q"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["rev-parse", "--git-dir"], cwd: repo, input: big)?.status == 0)
        // Give the writing thread time to hit the closed pipe.
        Thread.sleep(forTimeInterval: 0.5)
    }

    @Test func gitOutputIsCappedAndATooLongAnswerIsNoAnswer() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "dev/web")
        try box.file("dev/web/a.txt", bytes: 10)
        try box.file("dev/web/b.txt", bytes: 10)
        commitAll(repo)
        #expect(GitInspector.run(["ls-files", "-z"], cwd: repo)?.output.count == 12)
        #expect(GitInspector.run(["ls-files", "-z"], cwd: repo, maxOutput: 8) == nil)
        let flood = ProcessRunner.run(executable: "/usr/bin/yes", arguments: [], environment: [:], timeout: 10, maxOutput: 1 << 20)
        #expect(flood == .failure(.tooMuchOutput))
    }

    @Test func theFixedCommandHasNoInputATimeoutAndACap() async throws {
        let refused = await CommandRunner.run(.deleteUnavailableSimulators, toolsInstalled: false)
        #expect(refused.status != 0 && refused.output.contains("Xcode"))
        // stdin is /dev/null: cat ends at once instead of waiting for the app's input.
        let cat = CommandRunner.runFixed(executable: "/bin/cat", arguments: [], timeout: 5)
        #expect(cat.status == 0 && cat.output.isEmpty)
        let started = Date.now
        let slow = CommandRunner.runFixed(executable: "/bin/sleep", arguments: ["30"], timeout: 1)
        #expect(slow.status != 0 && Date.now.timeIntervalSince(started) < 10)
        let long = CommandRunner.runFixed(executable: "/usr/bin/head", arguments: ["-c", "500000", "/dev/zero"], maxOutput: 64 * 1024)
        #expect(long.status == 0 && long.output.utf8.count == 64 * 1024)
    }

    // MARK: A8 packages

    @Test func nothingInsideAnAppIsListedOrMoved() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let app = "Desktop/Tool.app/Contents/Resources/app"
        try box.file("\(app)/package.json", bytes: 10)
        try box.file("\(app)/node_modules/.package-lock.json", bytes: 10)
        try box.file("\(app)/node_modules/lib/index.js", bytes: 50_000)
        try box.file("Desktop/web/package.json", bytes: 10)
        try box.file("Desktop/web/node_modules/.package-lock.json", bytes: 10)
        try box.file("Desktop/web/node_modules/lib/index.js", bytes: 50_000)
        let roots = [box.home.appending(path: "Desktop")]
        let found = await ProjectFolderFinder.find(under: roots)
        #expect(names(found) == ["web/node_modules"])

        let inside = box.home.appending(path: "\(app)/node_modules", directoryHint: .isDirectory)
        let rule = try #require(ProjectFolderFinder.matchedRule(for: inside, parent: inside.deletingLastPathComponent()))
        let folder = ProjectFolder(item: SizedItem(url: inside, bytes: 50_000, isDirectory: true, modified: nil),
                                   rule: rule, git: .notInRepository, recentlyChanged: false)
        #expect(ProjectFolderFinder.isInsidePackage(inside))
        #expect(!ProjectFolderFinder.revalidate(folder, scanRoots: roots))
        #expect(!ProjectFolderFinder.isInsidePackage(box.home.appending(path: "Desktop/web/node_modules")))
        // Another capitalisation of the suffix is the same package.
        #expect(ProjectFolderFinder.isPackage(box.home.appending(path: "Desktop/Tool.APP")))
    }

    // MARK: A9 written to recently, deep inside

    @Test func aBuildWritingDeepInsideIsNotPreselectedAndStopsTheMove() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let project = box.home.appending(path: "dev/rs")
        try box.file("dev/rs/Cargo.toml", bytes: 10)
        try Data("Signature: 8a477f597d28d172789f06886806bc55\n".utf8).write(to: box.file("dev/rs/target/CACHEDIR.TAG", bytes: 0))
        try box.file("dev/rs/target/debug/deps/libold.rlib", bytes: 10_000)
        let target = project.appending(path: "target", directoryHint: .isDirectory)
        let roots = [box.home.appending(path: "dev")]
        let longAgo = Date.now.addingTimeInterval(-86_400)
        try setDate(longAgo, under: target)

        let quiet = try #require(await ProjectFolderFinder.find(under: roots).first)
        #expect(!quiet.recentlyChanged && quiet.preselect)
        #expect(ProjectFolderFinder.revalidate(quiet, scanRoots: roots))

        // A build writes a file deep inside; the top folder's own date doesn't move.
        try box.file("dev/rs/target/debug/deps/libnew.rlib", bytes: 10_000)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: target.path)
        #expect(!ProjectFolderFinder.revalidate(quiet, scanRoots: roots), "written to since the search")
        let busy = try #require(await ProjectFolderFinder.find(under: roots).first)
        #expect(busy.recentlyChanged && !busy.preselect)
    }

    // MARK: A10 repositories inside

    @Test func repositoriesInsideAreFoundAtAnyDepthButToolCheckoutsDoNotCount() async throws {
        let box = try Sandbox(); defer { box.remove() }
        // SwiftPM's and Xcode's own clones of packages.
        try box.file("dev/pkg/Package.swift", bytes: 10)
        try box.file("dev/pkg/.build/workspace-state.json", bytes: 10)
        try box.file("dev/pkg/.build/checkouts/swift-log/.git/HEAD", bytes: 10)
        try box.file("dev/pkg/.build/checkouts/swift-log/Sources/Log.swift", bytes: 10_000)
        try box.file("dev/app/App.xcodeproj/project.pbxproj", bytes: 10)
        try box.file("dev/app/DerivedData/Build/Products/app.o", bytes: 10_000)
        try box.file("dev/app/DerivedData/SourcePackages/checkouts/lib/.git/HEAD", bytes: 10)
        // A repository someone works in, deep inside a build folder.
        try box.file("dev/web/package.json", bytes: 10)
        try box.file("dev/web/node_modules/.package-lock.json", bytes: 10)
        try box.file("dev/web/node_modules/@me/lib/packages/core/.git/HEAD", bytes: 10)
        try box.file("dev/web/node_modules/@me/lib/packages/core/index.js", bytes: 10_000)
        try box.file("dev/go/vendor/github.com/me/lib/.git/HEAD", bytes: 10)

        let build = box.home.appending(path: "dev/pkg/.build")
        #expect(!ProjectFolderFinder.containsNestedRepository(build))
        #expect(!ProjectFolderFinder.containsNestedRepository(box.home.appending(path: "dev/app/DerivedData")))
        #expect(ProjectFolderFinder.containsNestedRepository(box.home.appending(path: "dev/web/node_modules")))
        #expect(ProjectFolderFinder.containsNestedRepository(box.home.appending(path: "dev/go/vendor")))
        // A checkouts folder anywhere else is an ordinary folder.
        try box.file("dev/other/checkouts/mine/.git/HEAD", bytes: 10)
        #expect(ProjectFolderFinder.containsNestedRepository(box.home.appending(path: "dev/other")))

        // The search lists only what the last check accepts.
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(names(found) == ["pkg/.build", "app/DerivedData"])
    }

    // MARK: A12 Unity

    @Test func unityFoldersNeedBothUnityFoldersSpelledAsUnityDoes() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/site/assets/logo.png", bytes: 10)
        try box.file("dev/site/Temp/upload.bin", bytes: 10_000)
        try box.file("dev/half/Assets/Scene.unity", bytes: 10)
        try box.file("dev/half/Temp/a.bin", bytes: 10_000)
        try box.file("dev/game/Assets/Scene.unity", bytes: 10)
        try box.file("dev/game/ProjectSettings/ProjectVersion.txt", bytes: 10)
        try box.file("dev/game/Temp/a.bin", bytes: 10_000)
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(names(found) == ["game/Temp"])
    }
}
