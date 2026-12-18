import Darwin
import Foundation
import Synchronization
import Testing

/// Writes `data` at `relative` inside the sandbox home, creating folders.
@discardableResult
private func write(_ box: Sandbox, _ relative: String, _ data: Data, modified: Date? = nil) throws -> URL {
    let url = box.home.appending(path: relative)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
    if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
    return url
}

private func random(_ count: Int) -> Data {
    Data((0..<count).map { _ in UInt8.random(in: 0...255) })
}

private func paths(_ group: DuplicateGroup) -> Set<String> {
    Set(group.files.map { ($0.path as NSString).lastPathComponent })
}

private func file(_ path: String, modified: TimeInterval = 0, removable: Bool = true, privateBytes: Int64 = 100) -> DuplicateFile {
    DuplicateFile(path: path, bytes: 100, modified: Date(timeIntervalSince1970: modified), device: 1, inode: 1,
                  privateBytes: privateBytes, removable: removable)
}

@Suite("DuplicateFinder")
struct DuplicateFinderTests {
    @Test func findsIdenticalFilesAndNotLookalikes() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(300_000)
        try write(box, "Documents/a.bin", content)
        try write(box, "Pictures/b.bin", content)
        try write(box, "dev/web/c.bin", content)
        // Same size, same first and last 64 KB, different middle: the quick hash matches, the full one doesn't.
        var lookalike = content
        lookalike[150_000] ^= 0xFF
        try write(box, "Documents/d.bin", lookalike)
        try write(box, "Documents/e.bin", random(300_000))

        let groups = DuplicateFinder.find(in: box.home, minimumBytes: 1)
        #expect(groups.count == 1)
        #expect(paths(groups[0]) == ["a.bin", "b.bin", "c.bin"])
        #expect(groups[0].bytes == 300_000)
        #expect(groups[0].files.allSatisfy { $0.removable })
    }

    @Test func smallFilesAreComparedWhole() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(20_000)
        try write(box, "Documents/a.txt", content)
        try write(box, "Downloads/b.txt", content)
        var other = content
        other[10_000] ^= 1
        try write(box, "Downloads/c.txt", other)
        let groups = DuplicateFinder.find(in: box.home, minimumBytes: 1)
        #expect(groups.map(paths) == [["a.txt", "b.txt"]])
    }

    @Test func hardLinksAreNotDuplicates() throws {
        let box = try Sandbox(); defer { box.remove() }
        let original = try write(box, "Documents/a.bin", random(200_000))
        let link = box.home.appending(path: "Downloads/link.bin")
        try FileManager.default.linkItem(at: original, to: link)
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1).isEmpty)

        // A real copy next to the two links is one duplicate: one name per inode.
        try write(box, "Pictures/copy.bin", Data(contentsOf: original))
        let groups = DuplicateFinder.find(in: box.home, minimumBytes: 1)
        #expect(groups.count == 1)
        #expect(groups.first?.files.count == 2)
    }

    @Test func skipsLibraryTrashToolFoldersAndPackages() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(200_000)
        try write(box, "Documents/keep.bin", content)
        for skipped in ["Library/Application Support/x.bin", ".Trash/x.bin", "dev/web/node_modules/x.bin",
                        "dev/web/.git/objects/x.bin", "dev/py/.venv/lib/x.bin", "dev/py/venv/lib/x.bin", ".ollama/models/x.bin",
                        "Pictures/Photos Library.photoslibrary/originals/x.bin",
                        "Applications/Foo.app/Contents/x.bin", "Movies/Edit.fcpbundle/x.bin"] {
            try write(box, skipped, content)
        }
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1).isEmpty)

        try write(box, "Music/other.bin", content)
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1).map(paths) == [["keep.bin", "other.bin"]])
    }

    @Test func respectsTheMinimumSize() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(300_000)
        try write(box, "Documents/a.bin", content)
        try write(box, "Downloads/b.bin", content)
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1_000_000).isEmpty)
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 300_000).count == 1)
    }

    @Test func cancelledSearchReturnsNothing() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(200_000)
        try write(box, "Documents/a.bin", content)
        try write(box, "Downloads/b.bin", content)
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1, isCancelled: { true }).isEmpty)
    }

    @Test func reportsProgressUpToTheCandidateCount() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(300_000)
        try write(box, "Documents/a.bin", content)
        try write(box, "Downloads/b.bin", content)
        try write(box, "Pictures/c.bin", random(300_000))
        let seen = Mutex<[DuplicateFinder.Progress]>([])
        _ = DuplicateFinder.find(in: box.home, minimumBytes: 1, progress: { p in seen.withLock { $0.append(p) } })
        let all = seen.withLock { $0 }
        #expect(all.first?.phase == .listing)
        #expect(all.contains(DuplicateFinder.Progress(phase: .comparing, done: 3, total: 3)))
        #expect(all.contains(DuplicateFinder.Progress(phase: .confirming, done: 2, total: 2)))
    }

    /// `cp -c` makes an APFS clone: it shares its blocks, so trashing it frees almost nothing.
    @Test func clonesHaveAlmostNoPrivateSize() throws {
        let box = try Sandbox(); defer { box.remove() }
        let original = try write(box, "Documents/a.bin", random(2_000_000))
        let clone = box.home.appending(path: "Downloads/clone.bin")
        #expect(clonefile(original.path, clone.path, 0) == 0)
        // A real copy of the bytes (FileManager.copyItem may clone).
        let copy = try write(box, "Pictures/copy.bin", Data(contentsOf: original))

        let clonePrivate = try #require(DuplicateFinder.privateSize(of: clone.path))
        let copyPrivate = try #require(DuplicateFinder.privateSize(of: copy.path))
        #expect(clonePrivate < 200_000)
        #expect(copyPrivate >= 2_000_000)

        let group = try #require(DuplicateFinder.find(in: box.home, minimumBytes: 1).first)
        #expect(group.files.count == 3)
        let byName = Dictionary(uniqueKeysWithValues: group.files.map { ($0.name, $0) })
        #expect(byName["clone.bin"]?.isClone == true)
        #expect(byName["copy.bin"]?.isClone == false)
        // Removing only the clone gives back almost nothing; removing the real copy gives back its size.
        #expect(group.reclaimable([clone.path]) < 200_000)
        #expect(group.reclaimable([copy.path]) >= 2_000_000)
    }
}

private func copy(_ path: String, bytes: Int64, privateBytes: Int64? = nil, inRepository: Bool = false) -> DuplicateFile {
    DuplicateFile(path: path, bytes: bytes, modified: Date(timeIntervalSince1970: 0), device: 1, inode: 1,
                  privateBytes: privateBytes ?? bytes, removable: true, inRepository: inRepository)
}

@Suite("Duplicates worth removing")
struct DuplicatesWorthRemovingTests {
    /// Build output is never compared: bin and obj beside a .csproj (the same file in Debug and Release, as .NET
    /// copies native libraries), target beside Cargo.toml.
    @Test func buildOutputOfProjectsIsNotSearched() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(200_000)
        try write(box, "dev/api/Api.csproj", Data("<Project />".utf8))
        try write(box, "dev/api/bin/Debug/net10.0/runtimes/win-x64/native/libSkiaSharp.pdb", content)
        try write(box, "dev/api/bin/Release/net10.0/runtimes/win-x64/native/libSkiaSharp.pdb", content)
        try write(box, "dev/api/obj/project.assets.json", Data("{}".utf8))
        try write(box, "dev/api/obj/Debug/net10.0/libSkiaSharp.pdb", content)
        try write(box, "dev/engine/Cargo.toml", Data("[package]".utf8))
        try write(box, "dev/engine/target/CACHEDIR.TAG", Data("Signature: 8a477f597d28d172789f06886806bc55\n".utf8))
        try write(box, "dev/engine/target/debug/libSkiaSharp.pdb", content)
        #expect(DuplicateFinder.find(in: box.home, minimumBytes: 1).isEmpty)

        // Copies outside the build folders are still found, and only they are listed.
        try write(box, "Documents/libSkiaSharp.pdb", content)
        try write(box, "dev/api/vendor-docs/libSkiaSharp.pdb", content)
        let groups = DuplicateFinder.find(in: box.home, minimumBytes: 1)
        #expect(groups.count == 1)
        #expect(Set(groups.first?.files.map { DisplayPathForTests.relative($0.path, box) } ?? [])
            == ["Documents/libSkiaSharp.pdb", "dev/api/vendor-docs/libSkiaSharp.pdb"])
    }

    /// A folder only named like a build folder, with no project beside it, is an ordinary folder.
    @Test func aBuildFolderWithoutAProjectIsSearched() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(200_000)
        try write(box, "Pictures/build/photo.jpg", content)
        try write(box, "Pictures/photo.jpg", content)
        try write(box, "Documents/bin/Debug/photo.jpg", content)
        try write(box, "Documents/dist/photo.jpg", content)
        let groups = DuplicateFinder.find(in: box.home, minimumBytes: 1)
        #expect(groups.count == 1)
        #expect(Set(groups.first?.files.map { DisplayPathForTests.relative($0.path, box) } ?? [])
            == ["Pictures/build/photo.jpg", "Pictures/photo.jpg", "Documents/bin/Debug/photo.jpg", "Documents/dist/photo.jpg"])
    }

    /// Clones of one file (they share their blocks) and copies that all sit in a repository (none is ticked) free
    /// almost nothing: they go to the closed section. A real copy elsewhere is listed.
    @Test func clonesAndRepositoryCopiesAreNotWorthRemoving() throws {
        let box = try Sandbox(); defer { box.remove() }
        let original = try write(box, "Movies/rehearsal.mov", random(2_000_000))
        try FileManager.default.createDirectory(at: box.home.appending(path: "Desktop"), withIntermediateDirectories: true)
        #expect(clonefile(original.path, box.home.appending(path: "Desktop/rehearsal copy.mov").path, 0) == 0)
        try FileManager.default.createDirectory(at: box.home.appending(path: "dev/site/.git"), withIntermediateDirectories: true)
        let video = random(2_000_000)
        try write(box, "dev/site/public/hero.mp4", video)
        try write(box, "dev/site/static/hero.mp4", video)
        let photos = random(2_000_000)
        try write(box, "Pictures/trip.zip", photos)
        try write(box, "Downloads/trip.zip", photos)

        let groups = DuplicateFinder.find(in: box.home, minimumBytes: 1)
        #expect(groups.count == 3)
        let (worth, notWorth) = DuplicateGroup.split(groups, keep: .shortestPath)
        #expect(worth.map { $0.files[0].name } == ["trip.zip"])
        #expect(Set(notWorth.map { $0.files[0].name }) == ["rehearsal.mov", "hero.mp4"])
        #expect(notWorth.allSatisfy { !$0.isWorthRemoving(.shortestPath) })
        for rule in DuplicateGroup.KeepRule.allCases {
            #expect(DuplicateGroup.split(groups, keep: rule).worth.count == 1, "\(rule)")
        }
    }

    /// Listed groups come most space given back first. The line is 1 MB and a tenth of one copy: a clone that
    /// changed a little (1 MB of its own in a 100 MB file) still frees almost nothing.
    @Test func worthGroupsAreSortedBySpaceFreed() {
        let mb: Int64 = 1_000_000
        let small = DuplicateGroup(id: "small", bytes: 5 * mb, files: [copy("/u/a/s.bin", bytes: 5 * mb), copy("/u/b/s.bin", bytes: 5 * mb)])
        let big = DuplicateGroup(id: "big", bytes: 20 * mb, files: [copy("/u/a/b.bin", bytes: 20 * mb), copy("/u/b/b.bin", bytes: 20 * mb),
                                                                    copy("/u/c/b.bin", bytes: 20 * mb)])
        let large = DuplicateGroup(id: "large", bytes: 30 * mb, files: [copy("/u/a/l.bin", bytes: 30 * mb), copy("/u/b/l.bin", bytes: 30 * mb)])
        let clone = DuplicateGroup(id: "clone", bytes: 100 * mb, files: [copy("/u/a/c.bin", bytes: 100 * mb, privateBytes: mb),
                                                                         copy("/u/b/c.bin", bytes: 100 * mb, privateBytes: mb)])
        let tiny = DuplicateGroup(id: "tiny", bytes: 600_000, files: [copy("/u/a/t.bin", bytes: 600_000), copy("/u/b/t.bin", bytes: 600_000)])
        let (worth, notWorth) = DuplicateGroup.split([small, clone, large, tiny, big], keep: .shortestPath)
        #expect(worth.map(\.id) == ["big", "large", "small"])
        #expect(notWorth.map(\.id) == ["clone", "tiny"])
    }

    /// One copy in a repository and one outside: the repository's copy is kept, so the other is ticked and the group
    /// frees real space instead of landing among the ones not worth removing.
    @Test func theCopyInARepositoryIsKeptWhenAnotherIsOutside() {
        let mb: Int64 = 1_000_000
        let group = DuplicateGroup(id: "x", bytes: 30 * mb, files: [
            copy("/u/Downloads/a.zip", bytes: 30 * mb),
            copy("/u/dev/site/assets/a.zip", bytes: 30 * mb, inRepository: true),
        ])
        for rule in DuplicateGroup.KeepRule.allCases {
            #expect(group.keeper(rule).path == "/u/dev/site/assets/a.zip", "\(rule)")
            #expect(group.defaultSelection(rule) == ["/u/Downloads/a.zip"], "\(rule)")
            #expect(group.isWorthRemoving(rule), "\(rule)")
        }
    }
}

private enum DisplayPathForTests {
    static func relative(_ path: String, _ box: Sandbox) -> String {
        let home = box.home.path(percentEncoded: false)
        let prefix = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }
}

@Suite("Duplicate removal")
struct DuplicateRemovalTests {
    @Test func keeperFollowsTheRuleAndPrefersProtectedCopies() {
        let group = DuplicateGroup(id: "x", bytes: 100, files: [
            file("/u/a/b/c/deep.bin", modified: 10),
            file("/u/short.bin", modified: 30),
            file("/u/a/mid.bin", modified: 20),
        ])
        #expect(group.keeper(.shortestPath).name == "short.bin")
        #expect(group.keeper(.oldest).name == "deep.bin")
        #expect(group.keeper(.newest).name == "short.bin")
        #expect(group.defaultSelection(.oldest) == ["/u/short.bin", "/u/a/mid.bin"])

        let guarded = DuplicateGroup(id: "y", bytes: 100, files: [file("/u/a.bin"), file("/u/x/y/locked.bin", removable: false)])
        #expect(guarded.keeper(.shortestPath).name == "locked.bin")
        #expect(guarded.defaultSelection(.shortestPath) == ["/u/a.bin"])
    }

    @Test func neverRemovesEveryCopy() throws {
        let group = DuplicateGroup(id: "x", bytes: 100, files: [file("/u/a.bin"), file("/u/b.bin"), file("/u/c.bin")])
        let all: Set<String> = ["/u/a.bin", "/u/b.bin", "/u/c.bin"]
        #expect(group.validated(all) == nil)
        #expect(group.reclaimable(all) == 0)
        #expect(group.validated(["/u/a.bin", "/u/b.bin"]) == ["/u/a.bin", "/u/b.bin"])
        #expect(group.validated(["/elsewhere.bin"]) == [])

        // A protected copy is never chosen, so it can't be the "last copy" loophole either.
        let guarded = DuplicateGroup(id: "y", bytes: 100, files: [file("/u/a.bin"), file("/u/b.bin", removable: false)])
        #expect(guarded.validated(["/u/a.bin", "/u/b.bin"]) == ["/u/a.bin"])

        let plan = DuplicateRemoval.plan([group], selections: ["x": all])
        #expect(plan.items.isEmpty)
        #expect(plan.refused.count == 1)
    }

    @Test func trashesChosenCopiesThroughTheGuardAndKeepsOne() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(300_000)
        try write(box, "Documents/a.bin", content)
        try write(box, "Downloads/b.bin", content)
        try write(box, "dev/web/c.bin", content)
        let group = try #require(DuplicateFinder.find(in: box.home, minimumBytes: 1).first)
        let recorder = RecordingTrasher()
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: recorder)

        // Every copy ticked: nothing moves.
        let all = Set(group.files.map(\.path))
        let refused = DuplicateRemoval.trash([group], selections: [group.id: all], home: box.home, service: service)
        #expect(refused.moved.isEmpty)
        #expect(recorder.trashed.isEmpty)

        let selection = group.defaultSelection(.shortestPath)
        #expect(selection.count == 2)
        let outcome = DuplicateRemoval.trash([group], selections: [group.id: selection], home: box.home, service: service)
        #expect(Set(outcome.moved.map(\.path)) == selection)
        #expect(outcome.refused.isEmpty)
        #expect(outcome.bytes == group.reclaimable(selection))
    }

    @Test func refusesCopiesThatChangedAndGroupsWhoseKeptCopyIsGone() throws {
        let box = try Sandbox(); defer { box.remove() }
        let content = random(300_000)
        let a = try write(box, "Documents/a.bin", content)
        let b = try write(box, "Downloads/b.bin", content)
        let c = try write(box, "Pictures/c.bin", content)
        let group = try #require(DuplicateFinder.find(in: box.home, minimumBytes: 1).first)

        // b changed after the search: it is skipped, c still goes.
        try write(box, "Downloads/b.bin", random(300_000), modified: Date(timeIntervalSinceNow: 3600))
        var plan = DuplicateRemoval.plan([group], selections: [group.id: [b.path, c.path]])
        #expect(plan.items.map(\.url.path) == [c.path])
        #expect(plan.refused.count == 1)

        // The only kept copy (a) is gone: nothing in the group moves.
        try FileManager.default.removeItem(at: a)
        plan = DuplicateRemoval.plan([group], selections: [group.id: [c.path]])
        #expect(plan.items.isEmpty)
        #expect(plan.refused.count == 1)
    }

    @Test func walkerSkipsFoldersBySuffix() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("Pictures/Lib.photoslibrary/big.bin", bytes: 50_000)
        try box.file("Pictures/plain/big.bin", bytes: 50_000)
        var options = BulkWalker.Options()
        options.skipDirectorySuffixes = [".photoslibrary"]
        options.largeFileThreshold = 1
        let result = BulkWalker.walk(box.home.appending(path: "Pictures").path, options: options)
        #expect(result.largeFiles.map { ($0.path as NSString).lastPathComponent } == ["big.bin"])
        #expect(result.largeFiles.allSatisfy { $0.path.contains("/plain/") })
    }
}
