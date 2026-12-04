import Foundation
import Testing

/// Fails to trash app bundles, like a root-owned app from the App Store or an installer.
private final class RootOwnedAppTrasher: Trasher, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var trashed: [URL] = []

    func trash(_ url: URL) throws -> URL? {
        if url.path.contains("/Applications/") { throw CocoaError(.fileWriteNoPermission) }
        lock.withLock { trashed.append(url) }
        return nil
    }
}

@discardableResult
private func makeApp(_ box: Sandbox, _ relative: String, id: String?, name: String? = nil) throws -> URL {
    let app = box.home.appending(path: relative, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: app.appending(path: "Contents/MacOS"), withIntermediateDirectories: true)
    var info: [String: Any] = ["CFBundleShortVersionString": "1.2"]
    if let id { info["CFBundleIdentifier"] = id }
    if let name { info["CFBundleName"] = name }
    let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try data.write(to: app.appending(path: "Contents/Info.plist"))
    try Data(repeating: 1, count: 40_000).write(to: app.appending(path: "Contents/MacOS/binary"))
    return app
}

private func names(_ items: [Leftover]) -> Set<String> { Set(items.map(\.name)) }

/// Leftovers of `com.foo.app` ("Foo") next to look-alikes of `com.foo.app2` ("Foo Pro").
private func makeLibrary(_ box: Sandbox) throws {
    for path in ["Library/Application Support/com.foo.app/state.db", "Library/Application Support/Foo/data.json",
                 "Library/Application Support/Foo Pro/data.json", "Library/Application Support/Foobar/data.json",
                 "Library/Application Support/com.foo.app2/state.db",
                 "Library/Caches/com.foo.app/cache.bin", "Library/Caches/com.foo.app2/cache.bin",
                 "Library/Caches/com.foo.application/cache.bin",
                 "Library/HTTPStorages/com.foo.app/storage", "Library/WebKit/com.foo.app/data",
                 "Library/Saved Application State/com.foo.app.savedState/windows.plist",
                 "Library/Saved Application State/com.foo.app2.savedState/windows.plist",
                 "Library/Logs/Foo/log.txt", "Library/Logs/com.foo.app2/log.txt",
                 "Library/Containers/com.foo.app/Data/file", "Library/Containers/com.foo.app2/Data/file",
                 "Library/Application Scripts/com.foo.app/script.scpt",
                 "Library/Group Containers/ABCDE12345.com.foo.app/file", "Library/Group Containers/ABCDE12345.com.foo.app2/file",
                 "Library/Group Containers/group.com.foo.app/file"] {
        try box.file(path, bytes: 5_000)
    }
    for file in ["Library/Preferences/com.foo.app.plist", "Library/Preferences/com.foo.app2.plist",
                 "Library/Preferences/com.foo.app.helper.plist",
                 "Library/Preferences/ByHost/com.foo.app.0A1B2C3D-1111-2222-3333-444455556666.plist",
                 "Library/Preferences/ByHost/com.foo.app2.0A1B2C3D-1111-2222-3333-444455556666.plist",
                 "Library/LaunchAgents/com.foo.app.plist", "Library/LaunchAgents/com.foo.app.updater.plist",
                 "Library/LaunchAgents/com.foo.app2.plist", "Library/LaunchAgents/com.foo.appupdater.plist",
                 "Library/HTTPStorages/com.foo.app.binarycookies"] {
        try box.file(file, bytes: 100)
    }
}

@Suite("AppLeftovers")
struct AppLeftoversTests {
    @Test func matchersAreExactNeverAPrefix() {
        let id = "com.foo.app"
        #expect(AppLeftovers.isLaunchAgent("com.foo.app.plist", of: id))
        #expect(AppLeftovers.isLaunchAgent("com.foo.app.updater.plist", of: id))
        #expect(!AppLeftovers.isLaunchAgent("com.foo.app2.plist", of: id))
        #expect(!AppLeftovers.isLaunchAgent("com.foo.appupdater.plist", of: id))
        #expect(!AppLeftovers.isLaunchAgent("com.foo.app..plist", of: id))

        #expect(AppLeftovers.isHostPreferences("com.foo.app.0A1B2C3D-1111-2222-3333-444455556666.plist", of: id))
        #expect(!AppLeftovers.isHostPreferences("com.foo.app2.0A1B2C3D-1111-2222-3333-444455556666.plist", of: id))
        #expect(!AppLeftovers.isHostPreferences("com.foo.app.helper.0A1B2C3D.plist", of: id))
        #expect(!AppLeftovers.isHostPreferences("com.foo.app.plist", of: id))

        #expect(AppLeftovers.isGroupContainer("ABCDE12345.com.foo.app", of: id))
        #expect(AppLeftovers.isGroupContainer("group.com.foo.app", of: id))
        #expect(!AppLeftovers.isGroupContainer("ABCDE12345.com.foo.app2", of: id))
        #expect(!AppLeftovers.isGroupContainer("ABCDE12345.com.foo.app.extension", of: id))
        #expect(!AppLeftovers.isGroupContainer("abcde12345.com.foo.app", of: id))
        #expect(!AppLeftovers.isGroupContainer("XYZ.com.foo.app", of: id))
        #expect(!AppLeftovers.isGroupContainer("Xcom.foo.app", of: id))
    }

    @Test func findsTheAppsLeftoversAndNothingOfOtherApps() throws {
        let box = try Sandbox(); defer { box.remove() }
        try makeLibrary(box)
        let found = AppLeftovers.find(bundleID: "com.foo.app", names: ["Foo"], home: box.home)
        #expect(names(found) == [
            "com.foo.app", "Foo", "com.foo.app.binarycookies", "com.foo.app.savedState", "com.foo.app.plist",
            "com.foo.app.0A1B2C3D-1111-2222-3333-444455556666.plist", "com.foo.app.updater.plist",
            "ABCDE12345.com.foo.app", "group.com.foo.app",
        ])
        // "com.foo.app" is found in Application Support, Caches, HTTPStorages, WebKit, Containers and Application Scripts.
        #expect(found.filter { $0.name == "com.foo.app" }.count == 6)
        #expect(found.filter { $0.name == "Foo" }.count == 2) // Application Support and Logs
        #expect(found.allSatisfy { !$0.url.path.contains("app2") && !$0.url.path.contains("Foo Pro") })

        // Preferences, LaunchAgents and Group Containers are protected: listed, never moved by DiskBreakdown.
        for leftover in found {
            let protectedTree = ["/Preferences/", "/LaunchAgents/", "/Group Containers/"].contains { leftover.url.path.contains($0) }
            #expect(leftover.isProtected == protectedTree, "\(leftover.url.path)")
        }
        #expect(found.filter { $0.match == .name }.allSatisfy { !$0.preselect })
        #expect(found.first { $0.kind == .caches }?.preselect == true)
    }

    @Test func genericAndShortNamesAreNotMatched() throws {
        let box = try Sandbox(); defer { box.remove() }
        try box.file("Library/Application Support/Google/x", bytes: 10)
        try box.file("Library/Application Support/Go/x", bytes: 10)
        #expect(AppLeftovers.find(bundleID: nil, names: ["Google", "Go"], home: box.home).isEmpty)
        #expect(AppLeftovers.find(bundleID: "../..", names: [], home: box.home).isEmpty)
    }

    @Test func measuresAllButContainers() async throws {
        let box = try Sandbox(); defer { box.remove() }
        try makeLibrary(box)
        let app = InstalledApp(url: box.home.appending(path: "Applications/Foo.app"), name: "Foo", bundleID: "com.foo.app",
                               version: nil, otherNames: [])
        let found = await AppLeftovers.findAndMeasure(for: app, home: box.home)
        #expect(found.first { $0.kind == .caches }?.bytes ?? 0 > 0)
        #expect(found.filter { $0.kind == .container || $0.kind == .groupContainer }.allSatisfy { $0.bytes == nil })
    }

    @Test func refusesAppleAppsDiskBreakdownAndRunningApps() {
        func app(_ id: String) -> InstalledApp {
            InstalledApp(url: URL(filePath: "/Applications/X.app"), name: "X", bundleID: id, version: nil, otherNames: [])
        }
        #expect(AppUninstaller.refusal(for: app("com.apple.Safari"), ownBundleID: "com.example.diskbreakdown", isRunning: { _ in false }) == .apple("X"))
        #expect(AppUninstaller.refusal(for: app("com.example.diskbreakdown"), ownBundleID: "com.example.diskbreakdown", isRunning: { _ in false }) == .ownApp)
        #expect(AppUninstaller.refusal(for: app("com.foo.app"), ownBundleID: "com.example.diskbreakdown", isRunning: { _ in true }) == .running("X"))
        #expect(AppUninstaller.refusal(for: app("com.foo.app"), ownBundleID: "com.example.diskbreakdown", isRunning: { _ in false }) == nil)
    }

    @Test func readsAppsAndTheirInfo() async throws {
        let box = try Sandbox(); defer { box.remove() }
        let root = box.home.appending(path: "Applications", directoryHint: .isDirectory)
        try makeApp(box, "Applications/Foo.app", id: "com.foo.app", name: "Foo Studio")
        try makeApp(box, "Applications/Vendor/Bar.app", id: "com.bar.app")
        try box.file("Applications/Readme.txt", bytes: 10)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "Linked.app"),
                                                   withDestinationURL: root.appending(path: "Foo.app"))

        let urls = AppCatalog.appURLs(in: [root]).map(\.lastPathComponent).sorted()
        #expect(urls == ["Bar.app", "Foo.app"])
        let foo = try #require(AppCatalog.app(at: root.appending(path: "Foo.app")))
        #expect(foo.bundleID == "com.foo.app")
        #expect(foo.version == "1.2")
        #expect(foo.names == ["Foo", "Foo Studio"])
        #expect(!foo.needsFinderToMove)
        #expect(AppCatalog.app(at: root.appending(path: "Readme.txt")) == nil)

        let listed = await AppCatalog.list(roots: [root])
        #expect(listed.count == 2)
        #expect(listed.allSatisfy { $0.bytes >= 40_000 })
    }

    @Test func movesTheAppAndItsLeftoversButNeverProtectedOnes() throws {
        let box = try Sandbox(); defer { box.remove() }
        try makeLibrary(box)
        let url = try makeApp(box, "Applications/Foo.app", id: "com.foo.app")
        let app = try #require(AppCatalog.app(at: url))
        let leftovers = AppLeftovers.find(bundleID: app.bundleID, names: app.names, home: box.home)
        let recorder = RecordingTrasher()
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: recorder)

        let outcome = AppUninstaller.uninstall(app, includeApp: true, leftovers: leftovers, home: box.home,
                                               appRoots: [box.home.appending(path: "Applications")], service: service)
        #expect(!outcome.appNeedsFinder)
        #expect(recorder.trashed.first?.path == SafetyGuard.realPath(url))
        #expect(recorder.trashed.count == 1 + leftovers.filter { !$0.isProtected }.count)
        #expect(!recorder.trashed.contains { $0.path.contains("/Preferences/") || $0.path.contains("/LaunchAgents/") || $0.path.contains("/Group Containers/") })
    }

    @Test func aRootOwnedAppNeedsFinderAndItsDataStays() throws {
        let box = try Sandbox(); defer { box.remove() }
        try makeLibrary(box)
        let url = try makeApp(box, "Applications/Foo.app", id: "com.foo.app")
        let app = try #require(AppCatalog.app(at: url))
        let leftovers = AppLeftovers.find(bundleID: app.bundleID, names: app.names, home: box.home)
        let trasher = RootOwnedAppTrasher()
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: trasher)
        let outcome = AppUninstaller.uninstall(app, includeApp: true, leftovers: leftovers, home: box.home,
                                               appRoots: [box.home.appending(path: "Applications")], service: service)
        #expect(outcome.appNeedsFinder)
        #expect(trasher.trashed.isEmpty)

        // Once the app is gone (dragged to the Trash in Finder), the leftovers can go on their own.
        let rest = AppUninstaller.uninstall(app, includeApp: false, leftovers: leftovers, home: box.home,
                                            appRoots: [box.home.appending(path: "Applications")], service: service)
        #expect(trasher.trashed.count == leftovers.filter { !$0.isProtected }.count)
        #expect(!rest.appNeedsFinder)
    }

    @Test func anAppOutsideTheApplicationsFoldersIsRefused() throws {
        let box = try Sandbox(); defer { box.remove() }
        try makeLibrary(box)
        let url = try makeApp(box, "Downloads/Foo.app", id: "com.foo.app")
        let app = try #require(AppCatalog.app(at: url))
        let recorder = RecordingTrasher()
        let service = TrashService(safety: SafetyGuard(home: box.home), trasher: recorder)
        let outcome = AppUninstaller.uninstall(app, includeApp: true,
                                               leftovers: AppLeftovers.find(bundleID: app.bundleID, names: app.names, home: box.home),
                                               home: box.home, appRoots: [box.home.appending(path: "Applications")], service: service)
        #expect(outcome.trash.refused.count == 1)
        #expect(!outcome.appNeedsFinder)
        #expect(recorder.trashed.isEmpty)
    }
}
