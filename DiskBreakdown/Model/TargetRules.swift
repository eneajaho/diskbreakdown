import Foundation

/// Which items of a location may be offered, ticked and moved: rules that depend on the other locations
/// (a folder one location lists must not swallow another's) and on the apps that are open.
extension CleanupTarget {
    /// Folders this location is responsible for: its roots, plus the folder a `/*` path lists.
    func claimedPaths(home: URL) -> [URL] {
        roots(home: home) + relativePaths
            .filter { $0.hasSuffix("/*") && !$0.hasPrefix(Self.userCachePrefix) }
            .map { home.appending(path: String($0.dropLast(2)), directoryHint: .isDirectory) }
    }

    /// Real paths (case-folded) of this location's direct children that are never listed: those named in
    /// `keptChildren`, and those that are, or hold, a folder another location is responsible for. "Other app
    /// caches" must not offer all of ~/Library/Caches/pypoetry (Poetry's virtualenvs inside) just because Poetry's
    /// cache is listed elsewhere.
    func childrenLeftOut(among targets: [CleanupTarget], home: URL) -> Set<String> {
        let mine = roots(home: home).map { SafetyGuard.fold(SafetyGuard.realPath($0)) }
        var leftOut = Set(mine.flatMap { root in keptChildren.map { root + "/" + SafetyGuard.fold($0) } })
        for other in targets where other.id != id {
            for claimed in other.claimedPaths(home: home) {
                let path = SafetyGuard.fold(SafetyGuard.realPath(claimed))
                for root in mine where SafetyGuard.isInside(path, root) {
                    let depth = SafetyGuard.components(root).count
                    leftOut.insert(root + "/" + SafetyGuard.components(path)[depth])
                }
            }
        }
        return leftOut
    }

    /// Why `item`, listed by this location, must not move now, or nil. Checked right before each move, so an item
    /// from an older saved scan or ticked while an app was closed is still caught.
    /// `running` maps the bundle identifiers of open apps to their names.
    func moveRefusal(_ item: URL, among targets: [CleanupTarget], home: URL, running: [String: String]) -> String? {
        moveRefusal(item, claimed: Self.claimedFolders(of: targets, home: home), running: running)
    }

    /// Every location's folders (real paths, case-folded) with its id and title, worked out once for many items.
    static func claimedFolders(of targets: [CleanupTarget], home: URL) -> [(id: String, title: String, folders: [String])] {
        targets.map { target in
            (target.id, target.title, target.claimedPaths(home: home).map { SafetyGuard.fold(SafetyGuard.realPath($0)) })
        }
    }

    /// `moveRefusal` with the locations' folders already worked out (`claimedFolders`).
    func moveRefusal(_ item: URL, claimed: [(id: String, title: String, folders: [String])], running: [String: String]) -> String? {
        // The item as it would move: its folder resolved, the item itself not followed (a link moves as a link).
        let real = (SafetyGuard.realPath(item.deletingLastPathComponent()) as NSString).appendingPathComponent(item.lastPathComponent)
        let path = SafetyGuard.fold(real)
        if keptChildren.contains(where: { SafetyGuard.fold($0) == SafetyGuard.fold(item.lastPathComponent) }) {
            return "\(item.lastPathComponent) is never moved: it holds your own history, not a cache."
        }
        for other in claimed where other.id != id {
            for owned in other.folders where SafetyGuard.same(path, owned) || SafetyGuard.isInside(owned, path) {
                return "\(item.lastPathComponent) holds \(other.title), which DiskBreakdown lists on its own; clean it there."
            }
        }
        if let app = runningOwner(of: item, running: running) {
            return "\(item.lastPathComponent) is in use: \(app) is open. Quit it first, so it can't write its files back while they move."
        }
        return nil
    }

    /// The open app that writes to `item`, or nil: one of `owners`, or for "Other app caches" the app the folder is
    /// named after (its bundle identifier, or a vendor folder such as Google for Chrome).
    func runningOwner(of item: URL, running: [String: String]) -> String? {
        let name = SafetyGuard.fold(item.lastPathComponent)
        let vendor = excludesOtherTargets ? Self.vendorCacheOwners[name] ?? [] : []
        for (id, appName) in running.sorted(by: { $0.key < $1.key }) {
            let folded = SafetyGuard.fold(id)
            if (owners + vendor).contains(where: { Self.owns($0, folded) }) { return appName }
            if excludesOtherTargets, folded == name { return appName }
        }
        return nil
    }

    /// Safe locations start fully ticked, except: anything reached through a link (it could lead anywhere, so the
    /// user decides and the confirmation sheet shows where it is), anything an open app writes to, and in "Other
    /// app caches" Apple's own caches.
    func mayPreselect(_ item: SizedItem, running: [String: String]) -> Bool {
        if SafetyGuard.isLinked(item.url.deletingLastPathComponent()) { return false }
        if runningOwner(of: item.url, running: running) != nil { return false }
        if excludesOtherTargets, SafetyGuard.fold(item.name).hasPrefix("com.apple.") { return false }
        return true
    }

    /// `pattern` (a bundle identifier) owns `id` when they are equal or `id` is inside its namespace
    /// ("com.google.Chrome" owns "com.google.Chrome.canary"). Both compared ignoring case.
    static func owns(_ pattern: String, _ id: String) -> Bool {
        let owner = SafetyGuard.fold(pattern)
        let id = SafetyGuard.fold(id)
        return id == owner || id.hasPrefix(owner + ".")
    }

    /// Folders in ~/Library/Caches named after a vendor rather than an app, and the apps that write there.
    static let vendorCacheOwners: [String: [String]] = [
        "google": ["com.google.Chrome", "com.google.android.studio"],
        "mozilla": ["org.mozilla.firefox", "org.mozilla.thunderbird"],
        "firefox": ["org.mozilla.firefox"],
        "bravesoftware": ["com.brave.Browser"],
        "microsoft edge": ["com.microsoft.edgemac"],
    ]
}

/// What stays ticked when a location (or the project search) is measured again.
enum SelectionMemory {
    /// Until the user changes the ticks, every scan starts from the defaults. Once they have (even "Select none"),
    /// their choice stays: only items that are gone drop out, and nothing new is ticked for them.
    static func next<T: Hashable>(previous: Set<T>, userChose: Bool, available: Set<T>, defaults: () -> Set<T>) -> Set<T> {
        userChose ? previous.intersection(available) : defaults()
    }
}
