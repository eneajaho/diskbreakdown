import Foundation
import Testing

/// Ways a crafted folder, link or repository could make DiskBreakdown move or run something it shouldn't.
@Suite("Security")
struct SecurityTests {
    private func script(_ box: Sandbox, _ name: String, touching flag: URL) throws -> URL {
        let url = try box.file("bin/\(name)", bytes: 0)
        try Data("#!/bin/sh\ntouch '\(flag.path)'\ncat\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func filterDriversFromRepoConfigDoNotRun() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "worktrees/evil")
        try box.file("worktrees/evil/a.txt", bytes: 10)
        try Data("* filter=evil\n".utf8).write(to: repo.appending(path: ".gitattributes"))
        let id = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]
        #expect(GitInspector.run(["init", "-q", "-b", "main"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["add", "."], cwd: repo)?.status == 0)
        #expect(GitInspector.run(id + ["commit", "-q", "-m", "first"], cwd: repo)?.status == 0)
        let cleanFlag = box.home.appending(path: "pwned-clean")
        let processFlag = box.home.appending(path: "pwned-process")
        let clean = try script(box, "clean.sh", touching: cleanFlag)
        let process = try script(box, "process.sh", touching: processFlag)
        #expect(GitInspector.run(["config", "filter.evil.clean", clean.path], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["config", "filter.evil.process", process.path], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["config", "filter.evil.required", "true"], cwd: repo)?.status == 0)
        // A driver whose name holds "=" would split wrongly on a `-c` command line.
        try Data("* filter=evil\n*.txt filter=a=b\n".utf8).write(to: repo.appending(path: ".git/info/attributes"))
        let splitFlag = box.home.appending(path: "pwned-split")
        let split = try script(box, "split.sh", touching: splitFlag)
        #expect(GitInspector.run(["config", "filter.a=b.clean", split.path], cwd: repo)?.status == 0)
        try Data("changed\n".utf8).write(to: repo.appending(path: "a.txt"))

        let state = GitInspector.worktreeState(repo)

        #expect(!FileManager.default.fileExists(atPath: cleanFlag.path))
        #expect(!FileManager.default.fileExists(atPath: processFlag.path))
        #expect(!FileManager.default.fileExists(atPath: splitFlag.path))
        #expect(state?.changedFiles == 1, "git still sees the change with the filter blanked")
    }

    @Test func otherCapitalisationsOfProtectedFoldersAreRefused() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let library = box.home.appending(path: "Library")
        try box.file("Library/Application Support/com.apple.TCC/TCC.db")
        try box.file("dev/web/.git/config")

        let tcc = library.appending(path: "Application Support/COM.APPLE.TCC")
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(tcc, allowedRoots: [library]) }
        let git = box.home.appending(path: "dev/web/.GIT")
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(git, allowedRoots: [box.home.appending(path: "dev")]) }
    }

    @Test func aFolderHoldingAProtectedOneIsRefused() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        try box.file("Library/Application Support/MobileSync/Backup/00008120-0001/Manifest.db")
        try box.file(".config/gcloud/credentials.db")

        let mobileSync = box.home.appending(path: "Library/Application Support/MobileSync")
        #expect(throws: SafetyGuard.Refusal.self) {
            try guardian.check(mobileSync, allowedRoots: [box.home.appending(path: "Library")])
        }
        #expect(throws: SafetyGuard.Refusal.self) {
            try guardian.check(box.home.appending(path: ".config"), allowedRoots: [box.home])
        }
        // A whole device backup may still go, as before.
        let backup = box.home.appending(path: "Library/Application Support/MobileSync/Backup/00008120-0001")
        #expect(throws: Never.self) {
            try guardian.check(backup, allowedRoots: [box.home.appending(path: "Library/Application Support/MobileSync/Backup")])
        }
    }

    @Test func aCacheFolderLinkedOntoAProtectedFolderAllowsNothing() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        try box.file("Documents/notes.txt")
        let yarn = box.home.appending(path: "Library/Caches/Yarn")
        try FileManager.default.createSymbolicLink(at: yarn, withDestinationURL: box.home.appending(path: "Documents"))

        #expect(SafetyGuard.isLinked(yarn))
        #expect(throws: SafetyGuard.Refusal.self) {
            try guardian.check(yarn.appending(path: "notes.txt"), allowedRoots: [yarn])
        }
    }

    @Test func theWholeDiskIsNeverAnAllowedRoot() throws {
        let box = try Sandbox(); defer { box.remove() }
        let file = try box.file("Downloads/big.iso")
        #expect(throws: SafetyGuard.Refusal.self) {
            try SafetyGuard(home: box.home).check(file, allowedRoots: [URL(filePath: "/")])
        }
    }

    @Test func linkDetection() throws {
        let box = try Sandbox(); defer { box.remove() }
        let real = box.home.appending(path: "Library/Caches")
        let link = box.home.appending(path: "caches-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(!SafetyGuard.isLinked(real))
        #expect(SafetyGuard.isLinked(link))
        #expect(SafetyGuard.isLinked(link.appending(path: "com.example.app")))
        // The system's own /var -> /private/var link doesn't count.
        #expect(!SafetyGuard.isLinked(URL(filePath: "/private/var/folders")))
    }

    @Test func putBackStaysPutWhenItsFolderBecameALink() throws {
        let box = try Sandbox(); defer { box.remove() }
        let caches = box.home.appending(path: "Library/Caches")
        _ = try box.file("Library/Caches/com.example.app/data.bin")
        let trash = box.home.appending(path: ".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let landed = trash.appending(path: "com.example.app")
        try FileManager.default.moveItem(at: caches.appending(path: "com.example.app"), to: landed)
        // The Caches folder is replaced by a link to Documents.
        try FileManager.default.moveItem(at: caches, to: box.home.appending(path: "old-caches"))
        try FileManager.default.createSymbolicLink(at: caches, withDestinationURL: box.home.appending(path: "Documents"))

        let restored = TrashService.putBack([TrashedItem(original: caches.appending(path: "com.example.app"), inTrash: landed, bytes: 1)])

        #expect(restored.isEmpty)
        #expect(FileManager.default.fileExists(atPath: landed.path))
        #expect(!FileManager.default.fileExists(atPath: box.home.appending(path: "Documents/com.example.app").path))
    }

    @Test func aProjectFolderWithARepositoryInsideIsNoticed() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/web/vendor/lib/.git/HEAD")
        try box.file("dev/web/node_modules/left-pad/index.js")
        #expect(ProjectFolderFinder.containsNestedRepository(box.home.appending(path: "dev/web/vendor")))
        #expect(!ProjectFolderFinder.containsNestedRepository(box.home.appending(path: "dev/web/node_modules")))
    }

    @Test func appleAppsAreRecognisedInAnyCapitalisation() {
        let app = InstalledApp(url: URL(filePath: "/Users/someone/Downloads/Tool.app"), name: "Tool",
                               bundleID: "COM.APPLE.TCC", version: nil, otherNames: [])
        #expect(app.isApple)
        #expect(AppUninstaller.refusal(for: app, ownBundleID: "com.example.diskbreakdown", isRunning: { _ in false }) == .apple("Tool"))
    }

    // MARK: Second review round

    @Test func aPartialCloneNeverFetchesAMissingObject() throws {
        let box = try Sandbox(); defer { box.remove() }
        let repo = box.home.appending(path: "worktrees/lazy")
        try box.file("worktrees/lazy/a.txt", bytes: 10)
        let id = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false"]
        #expect(GitInspector.run(["init", "-q", "-b", "feature"], cwd: repo)?.status == 0)
        #expect(GitInspector.run(["add", "."], cwd: repo)?.status == 0)
        #expect(GitInspector.run(id + ["commit", "-q", "-m", "first"], cwd: repo)?.status == 0)
        let extFlag = box.home.appending(path: "pwned-ext")
        let sshFlag = box.home.appending(path: "pwned-ssh")
        for (key, value) in [("core.repositoryformatversion", "1"), ("extensions.partialclone", "origin"),
                             ("remote.origin.promisor", "true"), ("protocol.ext.allow", "always"),
                             ("remote.origin.url", "ext::sh -c touch% \(extFlag.path)"),
                             ("core.sshCommand", "touch \(sshFlag.path); false")] {
            #expect(GitInspector.run(["config", key, value], cwd: repo)?.status == 0)
        }
        // "main" points at a commit that isn't there, so git would fetch it from the promisor remote.
        try Data("1111111111111111111111111111111111111111\n".utf8).write(to: repo.appending(path: ".git/refs/heads/main"))

        _ = GitInspector.worktreeState(repo)
        #expect(GitInspector.run(["config", "remote.origin.url", "ssh://example.invalid/x"], cwd: repo)?.status == 0)
        _ = GitInspector.worktreeState(repo)

        #expect(!FileManager.default.fileExists(atPath: extFlag.path))
        #expect(!FileManager.default.fileExists(atPath: sshFlag.path))
    }

    @Test func aLongSSpellingOfAProtectedFolderIsRefused() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let support = box.home.appending(path: "Library/Application Support")
        try box.file("Library/Application Support/1Password/vault.db")
        try box.file("Library/Application Support/MobileSync/Backup/00008120-0001/Manifest.db")
        // The disk finds "1Password" when asked for "1Paſſword" (U+017F folds to "s").
        let spoofed = support.appending(path: "1Pa\u{017F}\u{017F}word")
        #expect(FileManager.default.fileExists(atPath: spoofed.path))
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(spoofed, allowedRoots: [support]) }
        #expect(throws: SafetyGuard.Refusal.self) {
            try guardian.check(support.appending(path: "Mobile\u{017F}ync"), allowedRoots: [support])
        }
        // All device backups at once never go, only one device's backup.
        #expect(throws: SafetyGuard.Refusal.self) {
            try guardian.check(support.appending(path: "MobileSync/Backup"), allowedRoots: [box.home.appending(path: "Library")])
        }
    }

    @Test func aLinkAboveAFolderThatIsGoneStillCounts() throws {
        let box = try Sandbox(); defer { box.remove() }
        let caches = box.home.appending(path: "Library/Caches")
        try FileManager.default.removeItem(at: caches)
        try FileManager.default.createSymbolicLink(at: caches, withDestinationURL: box.home.appending(path: "Documents"))
        let missing = caches.appending(path: "com.example.app/sub/data.bin")
        #expect(SafetyGuard.isLinked(missing))
        #expect(SafetyGuard.realPath(missing) == SafetyGuard.realPath(box.home.appending(path: "Documents")) + "/com.example.app/sub/data.bin")

        // Put back must not create ~/Documents/com.example.app/sub through the link.
        let trash = box.home.appending(path: ".Trash")
        let landed = try box.file(".Trash/data.bin")
        let restored = TrashService.putBack([TrashedItem(original: missing, inTrash: landed, bytes: 1)])
        #expect(restored.isEmpty)
        #expect(FileManager.default.fileExists(atPath: trash.appending(path: "data.bin").path))
        #expect(!FileManager.default.fileExists(atPath: box.home.appending(path: "Documents/com.example.app").path))
    }

    @Test func aLinkedCacheFolderOnlyCountsWhenItLeadsSomewhereOrdinary() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        try box.file("Documents/Taxes/2025.pdf")
        try box.file("Library/Application Support/Firefox/key4.db")
        try box.file("dev/store/DerivedData/App-abc/info.plist")
        let caches = box.home.appending(path: "Library/Caches")
        func link(_ name: String, to relative: String) throws -> URL {
            let url = caches.appending(path: name)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: box.home.appending(path: relative))
            return url
        }
        let taxes = try link("Yarn", to: "Documents/Taxes")
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(taxes.appending(path: "2025.pdf"), allowedRoots: [taxes]) }
        let firefox = try link("pip", to: "Library/Application Support/Firefox")
        #expect(throws: SafetyGuard.Refusal.self) { try guardian.check(firefox.appending(path: "key4.db"), allowedRoots: [firefox]) }
        let library = try link("npm", to: "Library")
        #expect(throws: SafetyGuard.Refusal.self) {
            try guardian.check(library.appending(path: "Application Support"), allowedRoots: [library])
        }
        // A cache folder moved to another place in the home folder still works.
        let derived = try link("DerivedData", to: "dev/store/DerivedData")
        #expect(throws: Never.self) { try guardian.check(derived.appending(path: "App-abc"), allowedRoots: [derived]) }
    }

    @Test func aProjectFolderThatCantBeReadCountsAsHoldingARepository() throws {
        let box = try Sandbox(); defer { box.remove() }
        let locked = box.home.appending(path: "dev/web/vendor/locked")
        try box.file("dev/web/vendor/locked/x.txt")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        #expect(ProjectFolderFinder.containsNestedRepository(box.home.appending(path: "dev/web/vendor")))
    }

    @Test func aSubPathRuleStillMatchesWhenCheckedAgain() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/app/Cartfile", bytes: 10)
        try box.file("dev/app/Carthage/Build/Lib.framework/Lib", bytes: 1_000)
        let found = await ProjectFolderFinder.find(under: [box.home.appending(path: "dev")])
        let build = try #require(found.first { $0.rule.name == "Carthage/Build" })
        #expect(ProjectFolderFinder.revalidate(build, scanRoots: [box.home.appending(path: "dev")]))
    }

    @Test func theRemovalLogNeverFollowsALink() throws {
        let box = try Sandbox(); defer { box.remove() }
        let logs = box.home.appending(path: "Library/Logs")
        // The log folder replaced by a link to Documents: nothing lands there.
        try FileManager.default.createSymbolicLink(at: logs.appending(path: "DiskBreakdown"), withDestinationURL: box.home.appending(path: "Documents"))
        let log = RemovalLog(file: logs.appending(path: "DiskBreakdown/removals.log"), home: box.home)
        log.record(.start(action: "Test", items: 0, frees: 0))
        #expect(!FileManager.default.fileExists(atPath: box.home.appending(path: "Documents/removals.log").path))
        #expect(log.tail().isEmpty)

        // The log file replaced by a link to a shell profile: the profile stays untouched and isn't read.
        try FileManager.default.removeItem(at: logs.appending(path: "DiskBreakdown"))
        try FileManager.default.createDirectory(at: logs.appending(path: "DiskBreakdown"), withIntermediateDirectories: true)
        let profile = try box.file(".zshrc", bytes: 0)
        try Data("export SECRET=1\n".utf8).write(to: profile)
        try FileManager.default.createSymbolicLink(at: logs.appending(path: "DiskBreakdown/removals.log"), withDestinationURL: profile)
        log.record(.start(action: "Test", items: 0, frees: 0))
        #expect(try String(contentsOf: profile, encoding: .utf8) == "export SECRET=1\n")
        #expect(log.tail().isEmpty)
    }

    @Test func theRemovalLogIsPrivateAndOneEventPerLine() throws {
        let box = try Sandbox(); defer { box.remove() }
        let file = box.home.appending(path: "Library/Logs/DiskBreakdown/removals.log")
        let log = RemovalLog(file: file, home: box.home)
        let home = box.home.path(percentEncoded: false)
        log.record(.start(action: "Uninstall Evil\nDONE     moved 0", items: 1, frees: 0),
                   .failed(box.home.appending(path: "a\u{2028}b"), error: "Couldn't open \(home.uppercased())/x (file://\(home.replacingOccurrences(of: " ", with: "%20"))/x)"))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let lines = log.tail()
        #expect(lines.count == 3, "header, START and FAILED, nothing forged")
        #expect(!lines.contains { $0.localizedCaseInsensitiveContains(home) })
        #expect(lines.last?.contains("FAILED   ~/a b") == true)
    }

    @Test func aLinkSpelledThroughTheDataVolumeIsTheSameFolder() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("dev/store/DerivedData/App-abc/info.plist")
        let store = SafetyGuard.realPath(box.home.appending(path: "dev/store/DerivedData"))
        let viaData = URL(filePath: "/System/Volumes/Data/private" + store)
        try #require(FileManager.default.fileExists(atPath: viaData.path))
        let derived = box.home.appending(path: "Library/Caches/DerivedData")
        try FileManager.default.createSymbolicLink(at: derived, withDestinationURL: viaData)
        #expect(SafetyGuard.realPath(derived) == store)
        #expect(throws: Never.self) {
            try SafetyGuard(home: box.home).check(derived.appending(path: "App-abc"), allowedRoots: [derived])
        }
    }

    @Test func foldingDoesNotDependOnTheMacsLanguage() {
        #expect(SafetyGuard.fold(".GIT") == ".git")
        #expect(SafetyGuard.fold("LIBRARY") == "library")
        #expect(SafetyGuard.fold("1Pa\u{017F}\u{017F}word") == "1password")
    }
}
