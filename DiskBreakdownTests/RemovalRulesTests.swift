import Darwin
import Foundation
import Testing

/// Regression tests for the second review round: what may be listed, ticked and moved in the catalog, Large files,
/// Duplicates, the uninstaller and Put back.
private func target(_ id: String) throws -> CleanupTarget {
    try #require(CleanupTarget.catalog.first { $0.id == id })
}

private func refused(_ guardian: SafetyGuard, _ url: URL, _ roots: [URL]) -> Bool {
    (try? guardian.check(url, allowedRoots: roots)) == nil
}

@discardableResult
private func makeApp(_ box: Sandbox, _ relative: String, id: String) throws -> URL {
    let app = box.home.appending(path: relative, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
    let info: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": "1.0"]
    try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: app.appending(path: "Contents/Info.plist"))
    try Data(repeating: 1, count: 4_000).write(to: app.appending(path: "Contents/MacOS/binary"))
    return app
}

@Suite("Catalog: what each location may list and move")
struct CatalogRulesTests {
    /// B1: JetBrains keeps Local History inside its cache folder. It is never listed, never moved, and neither is
    /// the IDE folder that holds it; the real caches beside it still go.
    @Test func jetBrainsLocalHistoryIsNeverListedOrMoved() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("Library/Caches/JetBrains/IntelliJIdea2024.1/LocalHistory/changes.storageData")
        try box.file("Library/Caches/JetBrains/IntelliJIdea2024.1/caches/content.dat")
        try box.file("Library/Caches/JetBrains/IntelliJIdea2024.1/index/ids.dat")
        let jetbrains = try target("jetbrains-cache")
        let ide = box.home.appending(path: "Library/Caches/JetBrains/IntelliJIdea2024.1", directoryHint: .isDirectory)
        #expect(jetbrains.roots(home: box.home).map(SafetyGuard.realPath) == [SafetyGuard.realPath(ide)])

        let skip = jetbrains.childrenLeftOut(among: CleanupTarget.catalog, home: box.home)
        let listed = await SizeScanner.children(of: ide, skipping: skip).map(\.name)
        #expect(Set(listed) == ["caches", "index"])

        let guardian = SafetyGuard(home: box.home)
        let caches = box.home.appending(path: "Library/Caches")
        let roots = jetbrains.roots(home: box.home)
        #expect(!refused(guardian, ide.appending(path: "caches"), roots))
        #expect(refused(guardian, ide.appending(path: "LocalHistory"), roots))
        #expect(refused(guardian, ide.appending(path: "localhistory/changes.storageData"), roots))
        // The IDE folder and the JetBrains folder hold Local History, so they never go as a whole either.
        #expect(refused(guardian, ide, [caches.appending(path: "JetBrains")]))
        #expect(refused(guardian, caches.appending(path: "JetBrains"), [caches]))
        #expect(refused(guardian, caches.appending(path: "jetbrains"), [caches]))
        #expect(jetbrains.moveRefusal(ide.appending(path: "LocalHistory"), among: CleanupTarget.catalog, home: box.home, running: [:]) != nil)
    }

    /// B2: no location may offer, as one of its items, a folder that is (or holds) another location's folder.
    /// Every location's folders are made in a sandbox home, plus Poetry's virtualenvs, and every location is listed.
    @Test func noLocationSwallowsAnothersFolder() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let catalog = CleanupTarget.catalog
        for target in catalog {
            for path in target.relativePaths where !path.hasPrefix(CleanupTarget.userCachePrefix) {
                let folder = path.hasSuffix("/*") ? String(path.dropLast(2)) + "/example" : path
                try FileManager.default.createDirectory(at: box.home.appending(path: folder), withIntermediateDirectories: true)
                try box.file(folder + "/data.bin", bytes: 1_000)
            }
        }
        try box.file("Library/Caches/pypoetry/virtualenvs/app-py3.12/lib/site.py", bytes: 1_000)

        let homeReal = SafetyGuard.realPath(box.home)
        let claimed = catalog.map { target in
            (target, target.claimedPaths(home: box.home).map { SafetyGuard.fold(SafetyGuard.realPath($0)) })
        }
        var offered: [String] = []
        for target in catalog {
            let skip = target.childrenLeftOut(among: catalog, home: box.home)
            for root in target.roots(home: box.home) where SafetyGuard.realPath(root).hasPrefix(homeReal + "/") {
                for item in await SizeScanner.children(of: root, skipping: skip) {
                    let path = SafetyGuard.fold(SafetyGuard.realPath(item.url))
                    offered.append(path)
                    for (other, folders) in claimed where other.id != target.id {
                        for folder in folders {
                            #expect(!SafetyGuard.same(path, folder) && !SafetyGuard.isInside(folder, path),
                                    "\(target.id) offers \(item.url.path), which is or holds \(other.id)'s \(folder)")
                        }
                    }
                }
            }
        }
        #expect(!offered.contains { $0.hasSuffix("/pypoetry") || $0.contains("/virtualenvs") })
        // The last check before a move says the same, for items from an older saved scan.
        let userCaches = try target("user-caches")
        let poetry = box.home.appending(path: "Library/Caches/pypoetry")
        #expect(userCaches.moveRefusal(poetry, among: catalog, home: box.home, running: [:]) != nil)
        #expect(userCaches.moveRefusal(box.home.appending(path: "Library/Caches/com.example.app"), among: catalog,
                                       home: box.home, running: [:]) == nil)
    }

    /// B2, statically: a location inside another's folder is only allowed where the outer one leaves it out.
    @Test func nestedLocationsAreLeftOutOfTheOuterOne() throws {
        let home = URL(filePath: "/Users/someone", directoryHint: .isDirectory)
        let catalog = CleanupTarget.catalog
        for outer in catalog {
            let leftOut = outer.childrenLeftOut(among: catalog, home: home)
            for root in outer.roots(home: home).map({ SafetyGuard.fold(SafetyGuard.realPath($0)) }) {
                for inner in catalog where inner.id != outer.id {
                    for folder in inner.claimedPaths(home: home).map({ SafetyGuard.fold(SafetyGuard.realPath($0)) })
                    where SafetyGuard.isInside(folder, root) {
                        let child = root + "/" + SafetyGuard.components(folder)[SafetyGuard.components(root).count]
                        #expect(leftOut.contains(child), "\(outer.id) would offer \(child), which holds \(inner.id)")
                    }
                }
            }
        }
    }

    /// B9: a location an open app writes to is not ticked, and its items are skipped right before the move.
    @Test func cachesOfOpenAppsAreNotTickedAndNotMoved() throws {
        let box = try Sandbox(); defer { box.remove() }
        let xcode = try target("xcode-derived-data")
        let derived = try box.file("Library/Developer/Xcode/DerivedData/App-abc/info.plist").deletingLastPathComponent()
        let item = SizedItem(url: derived, bytes: 1, isDirectory: true, modified: nil)
        #expect(xcode.mayPreselect(item, running: [:]))
        #expect(!xcode.mayPreselect(item, running: ["com.apple.dt.Xcode": "Xcode"]))
        #expect(xcode.moveRefusal(derived, among: CleanupTarget.catalog, home: box.home,
                                  running: ["com.apple.dt.Xcode": "Xcode"])?.contains("Xcode is open") == true)

        // A vendor folder in ~/Library/Caches: Google is Chrome's, in any channel.
        let userCaches = try target("user-caches")
        let google = SizedItem(url: box.home.appending(path: "Library/Caches/Google"), bytes: 1, isDirectory: true, modified: nil)
        #expect(userCaches.mayPreselect(google, running: [:]))
        #expect(!userCaches.mayPreselect(google, running: ["com.google.Chrome.canary": "Chrome Canary"]))
        #expect(!userCaches.mayPreselect(google, running: ["COM.GOOGLE.CHROME": "Chrome"]))
        #expect(userCaches.mayPreselect(google, running: ["com.google.Chromeless": "Other"]))
        // JetBrains Toolbox stays open in the menu bar; it doesn't block the IDEs' caches.
        let jetbrains = try target("jetbrains-cache")
        let index = SizedItem(url: box.home.appending(path: "Library/Caches/JetBrains/WebStorm2024.2/index"), bytes: 1,
                              isDirectory: true, modified: nil)
        #expect(jetbrains.mayPreselect(index, running: ["com.jetbrains.toolbox": "JetBrains Toolbox"]))
        #expect(!jetbrains.mayPreselect(index, running: ["com.jetbrains.WebStorm": "WebStorm"]))

        // TrashService honours the last check.
        let recorder = RecordingTrasher()
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: recorder)
        let roots = xcode.roots(home: box.home)
        let outcome = service.moveToTrash([item], allowedRoots: roots) {
            xcode.moveRefusal($0, among: CleanupTarget.catalog, home: box.home, running: ["com.apple.dt.Xcode": "Xcode"])
        }
        #expect(recorder.trashed.isEmpty)
        #expect(outcome.refused.count == 1)
        _ = service.moveToTrash([item], allowedRoots: roots)
        #expect(recorder.trashed.count == 1)
    }

    /// B10: "Select none" (or any change) survives the next scan; untouched locations start from the defaults.
    @Test func theUsersTicksSurviveARescan() {
        let a = URL(filePath: "/x/a"), b = URL(filePath: "/x/b"), c = URL(filePath: "/x/c")
        let defaults: Set<URL> = [a, b, c]
        #expect(SelectionMemory.next(previous: [], userChose: true, available: [a, b, c]) { defaults }.isEmpty)
        #expect(SelectionMemory.next(previous: [a], userChose: true, available: [a, b, c]) { defaults } == [a])
        #expect(SelectionMemory.next(previous: [a, b], userChose: true, available: [b, c]) { defaults } == [b])
        #expect(SelectionMemory.next(previous: [], userChose: false, available: [a, b, c]) { defaults } == defaults)
    }

    /// B13: an opened Mail attachment may hold edits saved only there, so it is never ticked by default.
    @Test func openedMailAttachmentsAreReviewFirst() throws {
        #expect(try target("mail-downloads").safety == .review)
    }
}

@Suite("SafetyGuard: packages, virtual disks and odd spellings")
struct GuardRulesTests {
    /// B3: Docker's virtual disk, cloud-drive storage and container VMs are never moved, nor what holds them.
    @Test func virtualDisksAndCloudStorageAreProtected() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        for path in ["Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw",
                     "Library/Application Support/FileProvider/123/wharf/file.bin",
                     ".orbstack/data/data.img", ".colima/default/disk.img", ".docker/config.json"] {
            let file = try box.file(path)
            #expect(refused(guardian, file, [box.home]), "\(path)")
        }
        #expect(refused(guardian, box.home.appending(path: "Library/Containers/com.docker.docker"), [box.home.appending(path: "Library")]))
    }

    /// B3: a file inside a package (virtual machine, document, app) never goes on its own; the package may go whole.
    @Test func nothingInsideAPackageMovesOnItsOwn() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        for path in ["Documents/Windows.UTM/Data/disk.qcow2", "Documents/Talk.key/Data/clip.mov",
                     "Movies/Edit.FCPBundle/Media/clip.mov", "Desktop/Tool.app/Contents/Resources/app.asar",
                     "Documents/Book.scriv/Files/Data/content.mov", "Documents/VM.vmwarevm/disk.vmdk"] {
            let file = try box.file(path)
            #expect(refused(guardian, file, [box.home]), "\(path)")
            #expect((try? guardian.check(file, allowedRoots: [box.home])) == nil)
        }
        #expect(!refused(guardian, box.home.appending(path: "Documents/Windows.UTM"), [box.home]))
        #expect(!refused(guardian, try box.file("Documents/notes.v2/big.bin"), [box.home]))
    }

    /// B3: Large files never lists a file inside a package or in a protected folder.
    @Test func largeFilesSkipsPackagesAndProtectedFolders() async throws {
        let box = try Sandbox(); defer { box.remove() }
        for path in ["Documents/Windows.UTM/Data/disk.qcow2", "Movies/Talk.KEY/Data/clip.mov",
                     "Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw",
                     "Library/Application Support/FileProvider/123/file.bin", "Documents/plain/big.bin"] {
            try box.file(path, bytes: 300_000)
        }
        let found = await LargeFileFinder.largeFiles(under: box.home, minimumBytes: 200_000).map(\.name)
        #expect(found == ["big.bin"])
    }

    /// B12: a name that starts with a combining accent must not hide that it is inside .ssh or a repository.
    @Test func aLeadingCombiningMarkDoesNotHideAProtectedFolder() throws {
        let box = try Sandbox(); defer { box.remove() }
        let guardian = SafetyGuard(home: box.home)
        let key = try box.file(".ssh/\u{301}id_ed25519")
        #expect(refused(guardian, key, [box.home]))
        let object = try box.file("dev/web/.git/\u{301}objects/pack.bin")
        #expect(refused(guardian, object, [box.home.appending(path: "dev")]))
        let keychain = try box.file("Library/Keychains/\u{301}login.keychain-db")
        #expect(refused(guardian, keychain, [box.home.appending(path: "Library")]))
        // An ordinary accented name is still fine.
        #expect(!refused(guardian, try box.file("Library/Caches/\u{301}cache"), [box.home.appending(path: "Library/Caches")]))
    }
}

@Suite("Duplicates: packages and repositories")
struct DuplicateRulesTests {
    /// B7: copies inside packages (any spelling) are not even listed; a copy inside a code repository is listed but
    /// never ticked.
    @Test func packagesAreSkippedAndRepositoryCopiesAreNotTicked() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = Data((0..<200_000).map { _ in UInt8.random(in: 0...255) })
        func write(_ path: String) throws {
            let url = box.home.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url)
        }
        for path in ["Documents/Talk.key/Data/clip.mov", "Documents/Book.scriv/Files/Data/content.mov",
                     "Movies/Windows.UTM/Data/clip.mov", "Movies/Edit.FCPBundle/Media/clip.mov", "Movies/Vendor.App/x.mov"] {
            try write(path)
        }
        try write("Movies/clip.mov")
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1).isEmpty)

        try FileManager.default.createDirectory(at: box.home.appending(path: "dev/game/.git"), withIntermediateDirectories: true)
        try write("dev/game/assets/clip.mov")
        let groups = DuplicateFinder.find(in: box.home, minimumBytes: 1)
        let group = try #require(groups.first)
        #expect(groups.count == 1 && group.files.count == 2)
        #expect(group.files.first { $0.path.contains("/dev/game/") }?.inRepository == true)
        #expect(group.files.first { $0.path.hasSuffix("Movies/clip.mov") }?.inRepository == false)
        for rule in DuplicateGroup.KeepRule.allCases {
            #expect(group.defaultSelection(rule).allSatisfy { !$0.contains("/dev/game/") }, "\(rule)")
        }
    }
}

@Suite("Uninstaller: shared identifiers and apps that stay")
struct UninstallerRulesTests {
    /// B4: two apps with one identifier (Blender and Blender 3.6) share their data: nothing is ticked.
    @Test func anotherAppWithTheSameIdentifierTicksNothing() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("Library/Application Support/org.blenderfoundation.blender/config.bin")
        try box.file("Library/Caches/org.blenderfoundation.blender/cache.bin")
        let blender = try #require(AppCatalog.app(at: try makeApp(box, "Applications/Blender.app", id: "org.blenderfoundation.blender")))
        let older = try #require(AppCatalog.app(at: try makeApp(box, "Applications/Blender 3.6.app", id: "ORG.blenderfoundation.Blender")))
        let other = try #require(AppCatalog.app(at: try makeApp(box, "Applications/Other.app", id: "org.other.app")))
        let found = AppLeftovers.find(bundleID: blender.bundleID, names: blender.names, home: box.home)
        #expect(found.filter(\.preselect).count == 2)

        let sharing = AppLeftovers.appsSharingData(with: blender, among: [blender, older, other])
        #expect(sharing.map(\.name) == ["Blender 3.6"])
        #expect(AppLeftovers.preselected(found, installed: true, appCanMove: true, sharingWith: sharing).isEmpty)
        #expect(AppLeftovers.preselected(found, installed: true, appCanMove: true, sharingWith: []).count == 2)
    }

    /// B5: an installed app DiskBreakdown can't move (App Store, installer) keeps its data: nothing ticked,
    /// and leftovers asked for are refused while it is installed.
    @Test func anAppThatCantBeMovedKeepsItsData() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("Library/Application Support/com.foo.app/state.db")
        try box.file("Library/Caches/com.foo.app/cache.bin")
        var app = try #require(AppCatalog.app(at: try makeApp(box, "Applications/Foo.app", id: "com.foo.app")))
        app.needsFinderToMove = true
        let leftovers = AppLeftovers.find(bundleID: app.bundleID, names: app.names, home: box.home)
        #expect(AppLeftovers.preselected(leftovers, installed: true, appCanMove: false, sharingWith: []).isEmpty)

        let recorder = RecordingTrasher()
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: recorder)
        let appRoots = [box.home.appending(path: "Applications")]
        let outcome = AppUninstaller.uninstall(app, includeApp: false, leftovers: leftovers, home: box.home,
                                               appRoots: appRoots, service: service)
        #expect(recorder.trashed.isEmpty)
        #expect(outcome.trash.refused.count == 1)

        // Once it is gone (dragged to the Trash in Finder), its leftovers may go.
        try FileManager.default.removeItem(at: app.url)
        _ = AppUninstaller.uninstall(app, includeApp: false, leftovers: leftovers, home: box.home, appRoots: appRoots, service: service)
        #expect(recorder.trashed.count == leftovers.filter { !$0.isProtected }.count)
    }
}

@Suite("Put back")
struct PutBackRulesTests {
    /// B8: after the Trash is emptied and another item lands under the same name, Put back leaves it alone.
    @Test func putBackRefusesADifferentItemAtTheSamePlaceInTheTrash() throws {
        let box = try Sandbox(); defer { box.remove() }
        let original = try box.file("dev/one/node_modules/a.js", bytes: 1_000).deletingLastPathComponent()
        let trash = box.home.appending(path: ".Trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let landed = trash.appending(path: "node_modules")
        try FileManager.default.moveItem(at: original, to: landed)
        let record = TrashedItem(original: original, inTrash: landed, bytes: 1_000)

        // The Trash is emptied, then another project's node_modules is trashed under the same name.
        try FileManager.default.removeItem(at: landed)
        let second = try box.file("dev/two/node_modules/b.js", bytes: 1_000).deletingLastPathComponent()
        try FileManager.default.moveItem(at: second, to: landed)

        #expect(TrashService.putBack([record]).isEmpty)
        #expect(FileManager.default.fileExists(atPath: landed.appending(path: "b.js").path))
        #expect(!FileManager.default.fileExists(atPath: original.path))

        // The real item, recorded right after its move, still comes back.
        let fresh = TrashedItem(original: second, inTrash: landed, bytes: 1_000)
        #expect(TrashService.putBack([fresh]).count == 1)
        #expect(FileManager.default.fileExists(atPath: second.appending(path: "b.js").path))
    }
}
