import Foundation
import Testing

/// Second review of 0.2.1: the worktree confirmation list, what counts as a package, paths with a combining mark
/// after "/", repositories inside project folders, warnings on the confirmation list, and skipped folders.
@Suite("Second review")
struct SecondReviewTests {
    private let id = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]

    private func item(_ url: URL) -> SizedItem { SizedItem(url: url, bytes: 100, isDirectory: true, modified: nil) }

    private func folder(_ box: Sandbox, _ relative: String) throws -> URL {
        let url = box.home.appending(path: relative, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: The worktree confirmation list

    /// A worktree ticked while git checks the ticked ones isn't on the list, and each line says what git said
    /// in this check, not an older answer.
    @Test func theConfirmationListsTheWorktreesTickedWhenTheUserAsked() {
        let a = URL(filePath: "/w/a"), b = URL(filePath: "/w/b"), c = URL(filePath: "/w/c")
        var items = [item(a), item(b), item(c)]
        var selected: Set<URL> = [a, c]
        let confirmation = WorktreeConfirmation(items: items, selected: selected)
        // Meanwhile: b is ticked, c unticked, and a rescan reorders the list.
        selected = [a, b]
        items.reverse()
        _ = (items, selected)

        let clean = GitInspector.WorktreeState(branch: "main", changedFiles: 0, merged: true, pushed: true)
        let dirty = GitInspector.WorktreeState(branch: "wip", changedFiles: 3, merged: false, pushed: false)
        let fresh = [a: clean, b: dirty]
        let lines = confirmation.lines(fresh: fresh)
        #expect(lines.map(\.item.url) == [a, c])
        #expect(lines[0].text == clean.summary && !lines[0].warning)
        // c: git gave no answer in this check, so it is a warning, whatever was known before.
        #expect(lines[1].warning && lines[1].text.hasPrefix("git couldn't check"))
        let shown = confirmation.shown(fresh: fresh)
        #expect(Set(shown.keys) == [a, c])
        #expect(shown[a] == Optional(Optional(clean)))
        #expect(shown[c] == Optional(Optional<GitInspector.WorktreeState>.none))
        #expect(WorktreeConfirmation.note(nil, checked: false).text.hasPrefix("Not checked with git yet"))
    }

    // MARK: Packages

    @Test func namesThatOnlyEndLikeAPackageAreOrdinaryFolders() {
        for name in [".bundle", ".app", ".swiftpm", ".BUNDLE", "build.dist", "app.dist", "x.DIST"] {
            #expect(!SafetyGuard.isPackageName(name), "\(name)")
        }
        for name in ["Foo.bundle", "Tool.APP", "Talk.key", "Helper.xpc", "Game.swiftpm", "Setup.pkg"] {
            #expect(SafetyGuard.isPackageName(name), "\(name)")
        }
    }

    @Test func aFolderNamedLikeAnAppIsAPackageOnlyWhenItLooksLikeOne() throws {
        let box = try Sandbox(); defer { box.remove() }
        let plain = try folder(box, "dev/linear.app")
        try box.file("dev/linear.app/package.json", bytes: 10)
        let data = try folder(box, "Library/Application Support/com.foo.app")
        let mac = try box.file("Applications/Foo.app/Contents/Info.plist", bytes: 10).deletingLastPathComponent().deletingLastPathComponent()
        let phone = try box.file("dev/Build/Products/Debug-iphonesimulator/Bar.app/Info.plist", bytes: 10).deletingLastPathComponent()
        let bundler = try folder(box, "dev/web/.bundle")
        let dotApp = try folder(box, "dev/web/.app")
        let dist = try folder(box, "dev/py/app.dist")
        let marked = try folder(box, "Documents/Thing")
        var values = URLResourceValues()
        values.isPackage = true
        var markedURL = marked
        try markedURL.setResourceValues(values)

        func isPackage(_ url: URL) -> Bool { SafetyGuard.isPackage(url.path(percentEncoded: false)) }
        for url in [plain, data, bundler, dotApp, dist] {
            #expect(!isPackage(url), "\(url.lastPathComponent)")
            #expect(!ProjectFolderFinder.isPackage(url), "\(url.lastPathComponent)")
        }
        for url in [mac, phone, marked] {
            #expect(isPackage(url), "\(url.lastPathComponent)")
            #expect(ProjectFolderFinder.isPackage(url), "\(url.lastPathComponent)")
        }
        // Nothing there to look into: still treated as an app.
        #expect(isPackage(box.home.appending(path: "Applications/Gone.app")))

        // The last check: inside a real app nothing moves on its own; inside the look-alikes it may.
        let guardian = SafetyGuard(home: box.home)
        let dev = box.home.appending(path: "dev")
        func insidePackage(_ url: URL, _ roots: [URL]) -> Bool {
            do { try guardian.check(url, allowedRoots: roots) } catch {
                if case .insidePackage = error { return true }
            }
            return false
        }
        #expect(insidePackage(mac.appending(path: "Contents/Info.plist"), [box.home.appending(path: "Applications")]))
        #expect(insidePackage(phone.appending(path: "Info.plist"), [dev]))
        #expect((try? guardian.check(plain.appending(path: "package.json"), allowedRoots: [dev])) != nil)
        try box.file("dev/web/.bundle/config", bytes: 10)
        #expect((try? guardian.check(bundler.appending(path: "config"), allowedRoots: [dev])) != nil)
        try box.file("dev/py/app.dist/main.bin", bytes: 10)
        #expect((try? guardian.check(dist.appending(path: "main.bin"), allowedRoots: [dev])) != nil)
    }

    @Test func aProjectNamedLikeAnAppIsSearched() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/linear.app/package.json", bytes: 10)
        try box.file("dev/linear.app/node_modules/.package-lock.json", bytes: 10)
        try box.file("dev/linear.app/node_modules/lib/index.js", bytes: 50_000)
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(found.map { $0.item.url.deletingLastPathComponent().lastPathComponent } == ["linear.app"])
    }

    /// A folder that is a package only because of its Finder bundle bit: its files can't be moved on their own,
    /// so Duplicates doesn't list them.
    @Test func duplicatesSkipFoldersMarkedAsPackages() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = Data((0..<200_000).map { _ in UInt8.random(in: 0...255) })
        for path in ["Documents/Thing/a.bin", "Music/b.bin"] {
            let url = box.home.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url)
        }
        var values = URLResourceValues()
        values.isPackage = true
        var thing = box.home.appending(path: "Documents/Thing", directoryHint: .isDirectory)
        try thing.setResourceValues(values)
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1).isEmpty)
        // A folder only named like a package (here, an installer distribution file) is searched.
        let plain = box.home.appending(path: "Documents/app.dist/c.bin")
        try FileManager.default.createDirectory(at: plain.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: plain)
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1).map { Set($0.files.map(\.url.lastPathComponent)) } == [["b.bin", "c.bin"]])
    }

    @Test func duplicatesSkipFoldersWhateverTheirCapitals() throws {
        let box = try Sandbox(); defer { box.remove() }
        try FileManager.default.removeItem(at: box.home.appending(path: "Library"))
        let content = Data((0..<200_000).map { _ in UInt8.random(in: 0...255) })
        for path in ["Documents/keep.bin", "LIBRARY/Caches/x.bin", "dev/web/NODE_MODULES/lib/x.bin", "dev/ios/PODS/x.bin"] {
            let url = box.home.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: box.home.path).contains("LIBRARY"))
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1).isEmpty)
    }

    // MARK: A combining mark after "/"

    @Test func aLinkBeforeACombiningMarkIsStillALink() throws {
        let box = try Sandbox(); defer { box.remove() }
        let real = try folder(box, "real")
        let link = box.home.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try FileManager.default.createDirectory(at: real.appending(path: "\u{301}x"), withIntermediateDirectories: true)
        let through = URL(filePath: link.path(percentEncoded: false) + "/\u{301}x", directoryHint: .isDirectory)
        #expect(FileManager.default.fileExists(atPath: through.path))
        #expect(SafetyGuard.isLinked(through))
        #expect(!SafetyGuard.isLinked(URL(filePath: real.path(percentEncoded: false) + "/\u{301}x")))
    }

    @Test func aFolderHoldingAFileWhoseNameStartsWithACombiningMarkIsTracked() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = try folder(box, "dev/site")
        try box.file("dev/site/dist/\u{301}x/app.js", bytes: 10)
        #expect(GitInspector.run(["init", "-q", "-b", "main"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["add", "-f", "."], cwd: repo)?.status == 0)
        #expect(GitInspector.run(id + ["commit", "-q", "-m", "first"], cwd: repo)?.status == 0)
        let dist = repo.appending(path: "dist", directoryHint: .isDirectory)
        #expect(GitInspector.statuses(of: [dist], repoRoot: repo)[dist] == .tracked)
        #expect(GitInspector.asciiPrefix("dist/\u{301}x/build") == "dist")
    }

    // MARK: Repositories inside

    /// Links inside are never followed: a loop can't trap the search, and a repository a link points at is not
    /// inside the folder.
    @Test func linksInsideAFolderAreNotFollowedWhenLookingForRepositories() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/web/package.json", bytes: 10)
        try box.file("dev/web/node_modules/.package-lock.json", bytes: 10)
        try box.file("dev/web/node_modules/lib/index.js", bytes: 50_000)
        try box.file("elsewhere/repo/.git/HEAD", bytes: 10)
        let modules = box.home.appending(path: "dev/web/node_modules", directoryHint: .isDirectory)
        try FileManager.default.createSymbolicLink(atPath: modules.appending(path: "loop").path, withDestinationPath: "..")
        try FileManager.default.createSymbolicLink(at: modules.appending(path: "lib/self"), withDestinationURL: modules)
        try FileManager.default.createSymbolicLink(at: modules.appending(path: "linked"),
                                                   withDestinationURL: box.home.appending(path: "elsewhere/repo"))
        #expect(!ProjectFolderFinder.containsNestedRepository(modules))
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        #expect(found.map(\.item.url.lastPathComponent) == ["node_modules"])
        // A search that is stopped can't say there is none.
        #expect(ProjectFolderFinder.containsNestedRepository(modules, isCancelled: { true }))
    }

    // MARK: Warnings on the confirmation list

    @Test func aLineReachedThroughALinkKeepsItsOtherWarnings() throws {
        let box = try Sandbox(); defer { box.remove() }
        let real = try folder(box, "real-caches")
        try box.file("real-caches/com.example.app/x.bin", bytes: 10)
        let link = box.home.appending(path: "caches")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let item = item(link.appending(path: "com.example.app"))
        let line = TrashRequest.Line(item, warning: "Example is open and writes here.")
        let warning = try #require(line.warning)
        #expect(warning.contains("Example is open"))
        #expect(warning.contains("Reached through a link"))
        let flagged = TrashRequest.Line(item).adding(warning: "Example is open and writes here.")
        #expect(flagged.warning?.contains("Example is open") == true && flagged.warning?.contains("Reached through a link") == true)
        #expect(TrashRequest.Line.combined(nil, nil) == nil)
    }
}
