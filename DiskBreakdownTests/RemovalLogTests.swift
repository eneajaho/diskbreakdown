import Foundation
import Testing

private struct FailingTrasher: Trasher {
    func trash(_ url: URL) throws -> URL? {
        throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
                      userInfo: [NSLocalizedDescriptionKey: "You don't have permission."])
    }
}

/// Moves into a folder inside the sandbox, so put-back can be tested for real.
private struct FolderTrasher: Trasher {
    let trash: URL
    func trash(_ url: URL) throws -> URL? {
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let target = trash.appending(path: url.lastPathComponent)
        try FileManager.default.moveItem(at: url, to: target)
        return target
    }
}

@Suite("RemovalLog")
struct RemovalLogTests {
    private func log(_ box: Sandbox, maxBytes: Int = 2_000_000) -> RemovalLog {
        RemovalLog(file: box.home.appending(path: "Library/Logs/DiskBreakdown/removals.log"), home: box.home, maxBytes: maxBytes)
    }

    @Test func recordsMovesAndRefusalsWithHomeAsTilde() throws {
        let box = try Sandbox(); defer { box.remove() }
        let caches = box.home.appending(path: "Library/Caches")
        _ = try box.file("Library/Caches/com.example.app/data.bin")
        let doc = try box.file("Documents/keep.txt")
        let log = log(box)
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: RecordingTrasher(), log: log)

        _ = service.moveToTrash([
            SizedItem(url: caches.appending(path: "com.example.app"), bytes: 100, isDirectory: true, modified: nil),
            SizedItem(url: doc, bytes: 50, isDirectory: false, modified: nil),
        ], allowedRoots: [caches], action: "App caches")

        let lines = log.tail()
        #expect(lines.first?.contains("---- DiskBreakdown") == true)
        #expect(lines.contains { $0.contains("START    App caches: 2 items") })
        #expect(lines.contains { $0.contains("MOVED    ~/Library/Caches/com.example.app → Trash") })
        #expect(lines.contains { $0.contains("SKIPPED  ~/Documents/keep.txt: ~/Documents/keep.txt is outside the folders DiskBreakdown may clean.") })
        #expect(lines.contains { $0.contains("DONE     moved 1, skipped 1, failed 0") })
        let home = box.home.path(percentEncoded: false)
        #expect(!lines.contains { $0.contains(home) }, "the user's home path must not appear in the log")
    }

    @Test func notesThePathTheGuardCheckedWhenReachedThroughALink() throws {
        let box = try Sandbox(); defer { box.remove() }
        let caches = box.home.appending(path: "Library/Caches")
        _ = try box.file("Library/Caches/real/item/data.bin")
        try FileManager.default.createSymbolicLink(at: caches.appending(path: "alias"), withDestinationURL: caches.appending(path: "real"))
        let log = log(box)
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: RecordingTrasher(), log: log)

        _ = service.moveToTrash([SizedItem(url: caches.appending(path: "alias/item"), bytes: 10, isDirectory: true, modified: nil)],
                                allowedRoots: [caches])

        #expect(log.tail().contains { $0.contains("MOVED    ~/Library/Caches/alias/item (checked as ~/Library/Caches/real/item)") })
    }

    @Test func recordsFailuresWithTheErrorDomainAndCode() throws {
        let box = try Sandbox(); defer { box.remove() }
        let caches = box.home.appending(path: "Library/Caches")
        _ = try box.file("Library/Caches/locked/data.bin")
        let log = log(box)
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: FailingTrasher(), log: log)

        let outcome = service.moveToTrash([SizedItem(url: caches.appending(path: "locked"), bytes: 10, isDirectory: true, modified: nil)],
                                          allowedRoots: [caches])

        #expect(outcome.failed.count == 1)
        #expect(log.tail().contains { $0.contains("FAILED   ~/Library/Caches/locked: You don't have permission. (NSCocoaErrorDomain 513)") })
    }

    @Test func recordsWhatWasPutBackAndWhatWasNot() throws {
        let box = try Sandbox(); defer { box.remove() }
        let caches = box.home.appending(path: "Library/Caches")
        _ = try box.file("Library/Caches/one/data.bin")
        _ = try box.file("Library/Caches/two/data.bin")
        let log = log(box)
        let service = TrashService(safety: SafetyGuard(home: box.home),
                                   trasher: FolderTrasher(trash: box.home.appending(path: ".Trash")), log: log)
        let outcome = service.moveToTrash(["one", "two"].map {
            SizedItem(url: caches.appending(path: $0), bytes: 10, isDirectory: true, modified: nil)
        }, allowedRoots: [caches])
        // Something new took the second folder's place.
        _ = try box.file("Library/Caches/two/new.bin")

        let restored = TrashService.putBack(outcome.trashed, log: log)

        #expect(restored.count == 1)
        let lines = log.tail()
        #expect(lines.contains { $0.contains("PUT BACK ~/.Trash/one → ~/Library/Caches/one") })
        #expect(lines.contains { $0.contains("NOT PUT BACK ~/Library/Caches/two: something new is in its place") })
    }

    @Test func startsANewFileWhenTheLogGetsBig() throws {
        let box = try Sandbox(); defer { box.remove() }
        let log = log(box, maxBytes: 200)
        for index in 0..<10 { log.record(.skipped(nil, reason: "reason number \(index) with some padding text")) }

        let old = log.file.deletingPathExtension().appendingPathExtension("1.log")
        #expect(FileManager.default.fileExists(atPath: old.path))
        let size = (try FileManager.default.attributesOfItem(atPath: log.file.path)[.size] as? Int) ?? .max
        #expect(size < 600)
        #expect(log.tail().last?.contains("reason number 9") == true)
    }
}
