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
