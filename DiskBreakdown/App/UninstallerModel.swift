import AppKit
import Foundation
import Observation

/// State of the App uninstaller page: installed apps, the chosen app and its leftovers.
@MainActor
@Observable
final class UninstallerModel {
    enum SortOrder: String, CaseIterable, Identifiable {
        case size = "Size"
        case lastUsed = "Last used"
        case name = "Name"
        var id: String { rawValue }
    }

    var sortOrder: SortOrder = .size
    private(set) var apps: [InstalledApp] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    /// The app on the right. It stays after its bundle moves, so its leftovers can still go.
    private(set) var chosen: InstalledApp?
    private(set) var leftovers: [Leftover] = []
    private(set) var leftoversLoading = false
    /// Leftovers ticked for the Trash (by path).
    var ticked: Set<String> = []
    /// Other apps on this Mac with the chosen app's bundle identifier: they use the same leftovers.
    private(set) var sharingData: [InstalledApp] = []
    /// Whether the app bundle itself moves too.
    var includeApp = true
    /// Bundle ids and paths of running apps, refreshed on demand.
    private(set) var running: Set<String> = []
    var hint: String?

    private var leftoverTask: Task<Void, Never>?

    var sortedApps: [InstalledApp] {
        switch sortOrder {
        case .size: apps.sorted { $0.bytes > $1.bytes }
        // Never-opened apps (as far as Spotlight knows) first: they are the likeliest to go.
        case .lastUsed: apps.sorted { ($0.lastUsed ?? .distantPast) < ($1.lastUsed ?? .distantPast) }
        case .name: apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    func loadApps(home: URL) {
        guard !isLoading else { return }
        isLoading = true
        Task {
            let found = await AppCatalog.list(roots: AppCatalog.roots(home: home))
            // Keep a dropped app from elsewhere in the list.
            let extra = apps.filter { app in !found.contains { $0.id == app.id } && FileManager.default.fileExists(atPath: app.url.path) }
            apps = found + extra
            isLoading = false
            hasLoaded = true
            refreshRunning()
        }
    }

    /// Adds a dropped app (from anywhere) and selects it. False when the item is not an app.
    @discardableResult
    func add(_ url: URL, home: URL) -> Bool {
        guard let app = AppCatalog.app(at: url) else {
            hint = "\(url.lastPathComponent) is not an app. Drop an .app bundle here."
            return false
        }
        if let known = apps.first(where: { $0.id == app.id }) {
            select(known, home: home)
            return true
        }
        apps.append(app)
        select(app, home: home)
        Task {
            let bytes = await SizeScanner.measure(url).bytes
            if let index = apps.firstIndex(where: { $0.id == app.id }) { apps[index].bytes = bytes }
            if chosen?.id == app.id { chosen?.bytes = bytes }
        }
        return true
    }

    func select(_ app: InstalledApp?, home: URL) {
        leftoverTask?.cancel()
        chosen = app
        leftovers = []
        ticked = []
        sharingData = []
        hint = nil
        includeApp = app.map { canMoveApp($0, home: home) } ?? false
        refreshRunning()
        guard let app else { return }
        leftoversLoading = true
        leftoverTask = Task {
            let found = await AppLeftovers.findAndMeasure(for: app, home: home)
            guard !Task.isCancelled else { return }
            leftovers = found
            // An app dropped from elsewhere (Downloads, a disk image) could carry another app's identifier,
            // so nothing of it is ticked: the user picks what goes.
            // A link dropped from elsewhere that points into /Applications doesn't count as installed.
            let installed = !SafetyGuard.isLinked(app.url) && AppCatalog.roots(home: home).map(SafetyGuard.realPath)
                .contains { SafetyGuard.realPath(app.url).hasPrefix($0 + "/") }
            let sharing = AppLeftovers.appsSharingData(with: app, among: apps + otherCopies(of: app))
            sharingData = sharing
            let canMove = canMoveApp(app, home: home)
            ticked = AppLeftovers.preselected(found, installed: installed, appCanMove: canMove, sharingWith: sharing)
            if !sharing.isEmpty {
                hint = "\(sharing.map(\.name).joined(separator: ", ")) has the same identifier as \(app.name), so it uses the same settings and data. Nothing is ticked; remove only what you're sure belongs to \(app.name)."
            } else if installed, !canMove {
                hint = "\(app.name) stays installed (DiskBreakdown can't move it), so its data stay too: an app that stays would recreate or miss them. Drag it to the Trash in Finder first."
            }
            leftoversLoading = false
        }
    }

    /// Measures a container (macOS may ask whether DiskBreakdown may read another app's data).
    func measure(_ leftover: Leftover) {
        Task {
            let bytes = await SizeScanner.measure(leftover.url).bytes
            if let index = leftovers.firstIndex(where: { $0.id == leftover.id }) { leftovers[index].bytes = bytes }
        }
    }

    func toggle(_ leftover: Leftover) {
        guard !leftover.isProtected else { return }
        if ticked.contains(leftover.id) { ticked.remove(leftover.id) } else { ticked.insert(leftover.id) }
    }

    // MARK: Checks

    /// Other copies of the app macOS knows about (anywhere, not only the Applications folders), never in the Trash.
    private func otherCopies(of app: InstalledApp) -> [InstalledApp] {
        guard let id = app.bundleID, AppLeftovers.isPlausibleBundleID(id) else { return [] }
        return NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
            .filter { !$0.path(percentEncoded: false).contains("/.Trash/") }
            .compactMap(AppCatalog.app(at:))
    }

    func refreshRunning() {
        let apps = NSWorkspace.shared.runningApplications
        running = Set((apps.compactMap(\.bundleIdentifier) + apps.compactMap { $0.bundleURL?.standardizedFileURL.path }).map { $0.lowercased() })
    }

    func isRunning(_ app: InstalledApp) -> Bool {
        if let id = app.bundleID, running.contains(id.lowercased()) { return true }
        return running.contains(app.url.standardizedFileURL.path.lowercased())
    }

    func refusal(for app: InstalledApp) -> AppUninstaller.Refusal? {
        AppUninstaller.refusal(for: app, ownBundleID: Bundle.main.bundleIdentifier, isRunning: isRunning)
    }

    /// True when the bundle is still there, inside /Applications or ~/Applications, and owned by this user.
    func canMoveApp(_ app: InstalledApp, home: URL) -> Bool {
        appIsInstalled(app) && !app.needsFinderToMove
            && (try? SafetyGuard(home: home).check(app.url, allowedRoots: AppCatalog.roots(home: home))) != nil
    }

    func appIsInstalled(_ app: InstalledApp) -> Bool { FileManager.default.fileExists(atPath: app.url.path) }

    var tickedLeftovers: [Leftover] { leftovers.filter { ticked.contains($0.id) && !$0.isProtected } }

    /// What the Trash gives back: the app (when it moves) and the ticked leftovers that were measured.
    func plannedBytes(home: URL) -> Int64 {
        let app = (chosen.map { includeApp && canMoveApp($0, home: home) ? $0.bytes : 0 }) ?? 0
        return app + tickedLeftovers.reduce(0) { $0 + ($1.bytes ?? 0) }
    }

    // MARK: Trash

    /// Moves exactly what the confirmation sheet listed: the app (when `includeApp`) and `leftovers`.
    /// The checks and moves run off the main thread, so the window stays responsive.
    func uninstall(_ app: InstalledApp, includeApp moveApp: Bool, leftovers chosenLeftovers: [Leftover], using model: AppModel) async {
        refreshRunning()
        if let refusal = refusal(for: app) {
            hint = refusal.description
            return
        }
        // Exactly what the sheet showed: if the app can no longer be moved, AppUninstaller keeps its data too.
        let home = model.home, service = model.trashService, appRoots = AppCatalog.roots(home: model.home)
        let outcome = await Task.detached(priority: .userInitiated) {
            AppUninstaller.uninstall(app, includeApp: moveApp, leftovers: chosenLeftovers, home: home,
                                     appRoots: appRoots, service: service)
        }.value
        model.report(outcome.trash)
        if outcome.appNeedsFinder {
            hint = "\(app.name) belongs to the system (installed by the App Store or an installer), so macOS needs your password to move it. Click Show in Finder and drag it to the Trash; then move its leftovers here."
            model.lastMessage = hint
        }
        let moved = Set(outcome.trash.moved.map(\.path))
        leftovers.removeAll { moved.contains($0.id) }
        ticked.subtract(moved)
        if moved.contains(app.id) {
            apps.removeAll { $0.id == app.id }
            includeApp = false
        }
        model.refreshVolume()
    }
}

#if DEBUG
extension UninstallerModel {
    /// Debug only, for `SnapshotExporter`: one sample app, chosen, with sample leftovers, so the page renders
    /// without listing /Applications or reading the Library.
    func showSample(app: InstalledApp, leftovers: [Leftover], otherApps: [InstalledApp] = []) {
        leftoverTask?.cancel()
        apps = [app] + otherApps
        hasLoaded = true
        isLoading = false
        chosen = app
        self.leftovers = leftovers
        leftoversLoading = false
        ticked = Set(leftovers.filter(\.preselect).map(\.id))
    }
}
#endif
