import CoreServices
import Darwin
import Foundation

/// An app bundle found in /Applications, ~/Applications or dropped onto DiskBreakdown.
struct InstalledApp: Sendable, Hashable, Identifiable {
    /// The bundle's path, without a trailing slash.
    var id: String { url.path }
    let url: URL
    /// The name Finder shows (the bundle's file name without ".app").
    let name: String
    let bundleID: String?
    let version: String?
    /// CFBundleName and CFBundleDisplayName, when they differ from `name`. Used to match folders by name.
    let otherNames: [String]
    var bytes: Int64 = 0
    var lastUsed: Date?
    /// Installed by the App Store or an installer package (owned by another user, usually root):
    /// moving it needs an administrator password, which only Finder can ask for.
    var needsFinderToMove = false

    /// Bundle identifiers are compared ignoring case, as the disk compares the folders named after them.
    var isApple: Bool { bundleID?.lowercased().hasPrefix("com.apple.") == true }
    /// Every name a folder may carry for this app.
    var names: [String] { [name] + otherNames }
}

/// Lists installed apps.
enum AppCatalog {
    /// Where DiskBreakdown looks for apps, and the only places it may move an app from.
    static func roots(home: URL) -> [URL] {
        [URL(filePath: "/Applications", directoryHint: .isDirectory),
         home.appending(path: "Applications", directoryHint: .isDirectory)]
    }

    /// Reads an app bundle's Info.plist. Nil when `url` is not an app.
    static func app(at url: URL) -> InstalledApp? {
        guard url.pathExtension == "app" else { return nil }
        let plist = url.appending(path: "Contents/Info.plist")
        let info = (try? Data(contentsOf: plist))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        let others = [info["CFBundleName"], info["CFBundleDisplayName"]].compactMap { $0 as? String }
            .filter { !$0.isEmpty && $0 != name }
        var unique: [String] = []
        for other in others where !unique.contains(other) { unique.append(other) }
        var owner = stat()
        let foreign = lstat(url.path, &owner) == 0 && owner.st_uid != getuid()
        return InstalledApp(url: url, name: name, bundleID: info["CFBundleIdentifier"] as? String,
                            version: (info["CFBundleShortVersionString"] ?? info["CFBundleVersion"]) as? String,
                            otherNames: unique, lastUsed: lastUsedDate(url), needsFinderToMove: foreign)
    }

    /// Apps directly in `roots`, and one folder down (vendors often group apps in a folder).
    static func appURLs(in roots: [URL]) -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []
        for root in roots {
            guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                            options: [.skipsHiddenFiles]) else { continue }
            for entry in entries {
                let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isSymbolicLink != true, values?.isDirectory == true else { continue }
                if entry.pathExtension == "app" {
                    found.append(entry)
                } else if let inner = try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                                                  options: [.skipsHiddenFiles]) {
                    found += inner.filter {
                        $0.pathExtension == "app" && (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true
                    }
                }
            }
        }
        return found
    }

    /// Every app in `roots` with its size, measured a few at a time off the main thread.
    static func list(roots: [URL]) async -> [InstalledApp] {
        // Reading Info.plists and asking Spotlight blocks, so it stays off Swift's shared threads.
        let apps = await withCheckedContinuation { (continuation: CheckedContinuation<[InstalledApp], Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: appURLs(in: roots).compactMap(app(at:)))
            }
        }
        return await withTaskGroup(of: InstalledApp.self) { group in
            for app in apps {
                group.addTask {
                    var sized = app
                    sized.bytes = await BulkWalker.walkAsync(app.url.path(percentEncoded: false)).bytes
                    return sized
                }
            }
            var result: [InstalledApp] = []
            for await app in group { result.append(app) }
            return result.sorted { $0.bytes > $1.bytes }
        }
    }

    /// When the app was last opened, from Spotlight (nil if Spotlight doesn't know).
    static func lastUsedDate(_ url: URL) -> Date? {
        guard let item = MDItemCreateWithURL(kCFAllocatorDefault, url as CFURL) else { return nil }
        return MDItemCopyAttribute(item, kMDItemLastUsedDate) as? Date
    }
}

/// Files an app leaves in ~/Library after its bundle is gone.
struct Leftover: Sendable, Hashable, Identifiable {
    enum Kind: String, Sendable, CaseIterable {
        case applicationSupport, caches, httpStorage, webKit, savedState, logs, preferences, hostPreferences, container,
             applicationScripts, launchAgent, groupContainer

        /// What it is and what happens when it goes.
        var title: String {
            switch self {
            case .applicationSupport: "App data (Application Support)"
            case .caches: "Cache"
            case .httpStorage: "Web cookies and storage"
            case .webKit: "Web content data"
            case .savedState: "Saved windows"
            case .logs: "Logs"
            case .preferences: "Settings"
            case .hostPreferences: "Settings for this Mac"
            case .container: "Sandbox container (all its data)"
            case .applicationScripts: "Scripts folder"
            case .launchAgent: "Background helper (launch agent)"
            case .groupContainer: "Shared data with the developer's other apps"
            }
        }

        /// Measuring these reads inside another app's private data, which macOS may ask permission for.
        var measureOnRequest: Bool { self == .container || self == .groupContainer }
    }

    /// How the item was matched to the app.
    enum Match: Sendable, Hashable {
        /// Named after the bundle identifier: certainly this app's.
        case bundleID
        /// Named after the app: very likely, but worth a look.
        case name
    }

    var id: String { url.path }
    let url: URL
    let kind: Kind
    let match: Match
    /// Nil until measured (containers are measured only on request).
    var bytes: Int64?
    /// `SafetyGuard` refuses it (Preferences, LaunchAgents and Group Containers are protected trees):
    /// the user removes it in Finder.
    let isProtected: Bool

    var name: String { url.lastPathComponent }
    /// Ticked by default: matched by bundle identifier and removable by DiskBreakdown.
    var preselect: Bool { !isProtected && match == .bundleID }
}

enum AppLeftovers {
    /// Names too generic to match a folder by name alone (vendor folders shared by several apps).
    static let genericNames: Set<String> = ["apple", "google", "microsoft", "adobe", "mozilla", "jetbrains", "app",
                                            "application", "applications", "helper", "data", "default", "shared"]

    /// Where leftovers may be moved from. Protected trees inside it are still refused by `SafetyGuard`.
    static func allowedRoots(home: URL) -> [URL] { [home.appending(path: "Library", directoryHint: .isDirectory)] }

    /// Finds the app's leftovers in `home`/Library. Matching is exact: the bundle identifier or the app's own name,
    /// never a prefix that could belong to another app (`com.foo.app` never matches `com.foo.app2`).
    static func find(bundleID: String?, names: [String], home: URL, safety: SafetyGuard? = nil) -> [Leftover] {
        let safety = safety ?? SafetyGuard(home: home)
        let library = home.appending(path: "Library", directoryHint: .isDirectory)
        var found: [(URL, Leftover.Kind, Leftover.Match)] = []
        func exact(_ folder: String, _ name: String, _ kind: Leftover.Kind, _ match: Leftover.Match) {
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return }
            let url = library.appending(path: folder).appending(path: name)
            var info = stat()
            if lstat(url.path, &info) == 0 { found.append((url, kind, match)) }
        }
        func listed(_ folder: String, _ kind: Leftover.Kind, where matches: (String) -> Bool) {
            let dir = library.appending(path: folder)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where matches(name) {
                found.append((dir.appending(path: name), kind, .bundleID))
            }
        }

        if let id = bundleID, isPlausibleBundleID(id) {
            exact("Application Support", id, .applicationSupport, .bundleID)
            exact("Caches", id, .caches, .bundleID)
            exact("HTTPStorages", id, .httpStorage, .bundleID)
            exact("HTTPStorages", id + ".binarycookies", .httpStorage, .bundleID)
            exact("WebKit", id, .webKit, .bundleID)
            exact("Saved Application State", id + ".savedState", .savedState, .bundleID)
            exact("Logs", id, .logs, .bundleID)
            exact("Preferences", id + ".plist", .preferences, .bundleID)
            exact("Containers", id, .container, .bundleID)
            exact("Application Scripts", id, .applicationScripts, .bundleID)
            listed("Preferences/ByHost", .hostPreferences) { isHostPreferences($0, of: id) }
            listed("LaunchAgents", .launchAgent) { isLaunchAgent($0, of: id) }
            listed("Group Containers", .groupContainer) { isGroupContainer($0, of: id) }
        }
        for name in names where name.count >= 3 && !genericNames.contains(name.lowercased()) {
            exact("Application Support", name, .applicationSupport, .name)
            exact("Logs", name, .logs, .name)
        }

        // One entry per item (an app named like its bundle id would match twice; APFS is case-insensitive).
        var seen = Set<String>()
        return found.compactMap { url, kind, match in
            let real = SafetyGuard.realPath(url).lowercased()
            guard seen.insert(real).inserted else { return nil }
            let refused = (try? safety.check(url, allowedRoots: allowedRoots(home: home))) == nil
            return Leftover(url: url, kind: kind, match: match, bytes: nil, isProtected: refused)
        }
    }

    /// `find`, then measures everything that doesn't need a permission prompt.
    static func findAndMeasure(for app: InstalledApp, home: URL) async -> [Leftover] {
        var items = find(bundleID: app.bundleID, names: app.names, home: home)
        for index in items.indices where !items[index].kind.measureOnRequest {
            items[index].bytes = await SizeScanner.measure(items[index].url).bytes
        }
        return items.sorted { ($0.bytes ?? 0) > ($1.bytes ?? 0) }
    }

    /// Other apps with the same bundle identifier as `app` (compared ignoring case), such as "Blender" and
    /// "Blender 3.6": they read and write the same leftovers, so removing them would break the app that stays.
    static func appsSharingData(with app: InstalledApp, among others: [InstalledApp]) -> [InstalledApp] {
        guard let id = app.bundleID?.lowercased() else { return [] }
        let own = SafetyGuard.fold(SafetyGuard.realPath(app.url))
        var seen: Set<String> = [own]
        return others.filter { other in
            guard other.bundleID?.lowercased() == id else { return false }
            return seen.insert(SafetyGuard.fold(SafetyGuard.realPath(other.url))).inserted
        }
    }

    /// The leftovers ticked when an app is chosen: those matched by bundle identifier that DiskBreakdown may remove,
    /// and only for an app installed in the Applications folders that DiskBreakdown can move too, with no other app
    /// sharing its identifier. Otherwise nothing: if the app stays, so does its data.
    static func preselected(_ found: [Leftover], installed: Bool, appCanMove: Bool, sharingWith: [InstalledApp]) -> Set<String> {
        guard installed, appCanMove, sharingWith.isEmpty else { return [] }
        return Set(found.filter { $0.preselect && !SafetyGuard.isLinked($0.url.deletingLastPathComponent()) }.map(\.id))
    }

    /// A reverse-DNS identifier with at least two parts and no path characters.
    static func isPlausibleBundleID(_ id: String) -> Bool {
        id.split(separator: ".").count >= 2 && !id.contains("/") && !id.hasPrefix(".") && !id.hasSuffix(".")
    }

    /// `<id>.<host UUID>.plist`, where the host part is hex digits and dashes only.
    static func isHostPreferences(_ name: String, of id: String) -> Bool {
        guard name.hasPrefix(id + "."), name.hasSuffix(".plist") else { return false }
        let host = name.dropFirst(id.count + 1).dropLast(".plist".count)
        return !host.isEmpty && host.allSatisfy { $0.isHexDigit || $0 == "-" }
    }

    /// `<id>.plist` or `<id>.<more>.plist` (a helper inside the app's own namespace), never `<id>2.plist`.
    static func isLaunchAgent(_ name: String, of id: String) -> Bool {
        name == id + ".plist" || (name.hasPrefix(id + ".") && name.hasSuffix(".plist") && name.count > id.count + 7)
    }

    /// `<TEAMID>.<id>` (ten capitals or digits) or `group.<id>`.
    static func isGroupContainer(_ name: String, of id: String) -> Bool {
        guard name.hasSuffix("." + id) else { return false }
        let prefix = name.dropLast(id.count + 1)
        if prefix == "group" { return true }
        return prefix.count == 10 && prefix.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
    }
}

/// Moves an app and its leftovers to the Trash.
enum AppUninstaller {
    enum Refusal: Error, Equatable, CustomStringConvertible {
        case apple(String)
        case ownApp
        case running(String)

        var description: String {
            switch self {
            case .apple(let name): "\(name) is one of Apple's apps. Many are part of macOS and come back with the next update, so DiskBreakdown leaves them alone."
            case .ownApp: "DiskBreakdown can't remove itself. Quit it and drag it to the Trash in Finder."
            case .running(let name): "\(name) is open. Quit it first, so it can't write its files back while they move."
            }
        }
    }

    /// Why this app may not be removed now, or nil when it may.
    static func refusal(for app: InstalledApp, ownBundleID: String?, isRunning: (InstalledApp) -> Bool) -> Refusal? {
        if app.isApple { return .apple(app.name) }
        if let own = ownBundleID, app.bundleID?.lowercased() == own.lowercased() { return .ownApp }
        if app.bundleID == nil, Bundle.main.bundleURL.standardizedFileURL == app.url.standardizedFileURL { return .ownApp }
        if isRunning(app) { return .running(app.name) }
        return nil
    }

    struct Outcome: Sendable, Equatable {
        var trash = TrashOutcome()
        /// The app could not be moved (owned by another user); the user drags it to the Trash in Finder.
        var appNeedsFinder = false
    }

    /// Moves the app (when `includeApp`) and the chosen leftovers to the Trash through `TrashService`:
    /// the app only from `appRoots`, leftovers only from ~/Library, protected ones never. When the app
    /// can't be moved, its leftovers stay too, whether or not it was asked to move.
    static func uninstall(_ app: InstalledApp, includeApp: Bool, leftovers: [Leftover], home: URL,
                          appRoots: [URL], service: TrashService) -> Outcome {
        var outcome = Outcome()
        if !includeApp, stillThereAndStuck(app, appRoots: appRoots, safety: service.safety) {
            let reason = "\(app.name) is still installed and DiskBreakdown can't move it, so its data stay: an app that stays would recreate or miss them. Drag it to the Trash in Finder first."
            if !leftovers.isEmpty {
                outcome.trash.refused.append(reason)
                service.log?.record(leftovers.map { .skipped($0.url, reason: reason) })
            }
            return outcome
        }
        if includeApp {
            let appTrash = service.moveToTrash([SizedItem(url: app.url, bytes: app.bytes, isDirectory: true, modified: nil)],
                                               allowedRoots: appRoots, action: "Uninstall \(app.name): the app")
            outcome.trash = appTrash
            // If the app stays, so does its data: a half-removed app would just recreate (or miss) it.
            guard appTrash.moved.isEmpty else { return outcome.adding(leftovers, of: app, home: home, service: service) }
            if appTrash.refused.isEmpty {
                service.log?.record(.skipped(app.url, reason: "the app belongs to the system, so only Finder can move it (it asks for your password); its leftovers stay until it is gone"))
                outcome.appNeedsFinder = true
                outcome.trash.failed = []
            }
            return outcome
        }
        return outcome.adding(leftovers, of: app, home: home, service: service)
    }
}

extension AppUninstaller {
    /// The app is still installed (in one of `appRoots`) and DiskBreakdown can't move it: installed by the App Store
    /// or an installer (owned by another user), or refused by the guard. An app elsewhere (a disk image, Downloads)
    /// isn't installed, so its leftovers may go, though none is ever ticked for it.
    static func stillThereAndStuck(_ app: InstalledApp, appRoots: [URL], safety: SafetyGuard) -> Bool {
        var info = stat()
        guard lstat(app.url.path(percentEncoded: false), &info) == 0 else { return false }
        let path = SafetyGuard.fold(SafetyGuard.realPath(app.url))
        guard appRoots.contains(where: { SafetyGuard.isInside(path, SafetyGuard.fold(SafetyGuard.realPath($0))) }) else { return false }
        return app.needsFinderToMove || info.st_uid != getuid() || (try? safety.check(app.url, allowedRoots: appRoots)) == nil
    }
}

private extension AppUninstaller.Outcome {
    func adding(_ leftovers: [Leftover], of app: InstalledApp, home: URL, service: TrashService) -> Self {
        var outcome = self
        let items = leftovers.filter { !$0.isProtected }
            .map { SizedItem(url: $0.url, bytes: $0.bytes ?? 0, isDirectory: true, modified: nil) }
        guard !items.isEmpty else { return outcome }
        let rest = service.moveToTrash(items, allowedRoots: AppLeftovers.allowedRoots(home: home),
                                       action: "Uninstall \(app.name): leftovers")
        outcome.trash.moved += rest.moved
        outcome.trash.trashed += rest.trashed
        outcome.trash.bytes += rest.bytes
        outcome.trash.refused += rest.refused
        outcome.trash.failed += rest.failed
        return outcome
    }
}
