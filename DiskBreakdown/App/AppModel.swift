import AppKit
import Foundation
import Observation
import Synchronization

/// Scan state and results for one cleanup target.
struct TargetState: Sendable, Equatable {
    var isScanning = false
    var total: Int64 = 0
    var items: [SizedItem] = []
    var exists = false
    var unreadable = false
    /// Some folders inside could not be read, so the size may be low.
    var partial = false
    /// Items the user ticked for removal.
    var selected: Set<URL> = []
    /// The user changed the ticks (even to none): rescans keep their choice instead of the defaults.
    var userChose = false

    var selectedBytes: Int64 { items.filter { selected.contains($0.url) }.reduce(0) { $0 + $1.frees } }
    /// What removing everything here would give back (less than `total` when files share space with copies).
    var frees: Int64 { items.reduce(0) { $0 + $1.frees } }
}

enum SidebarItem: Hashable {
    case overview
    case target(String)
    case largeFiles
    case projects
    case explorer
    case duplicates
    case uninstaller
}

@MainActor
@Observable
final class AppModel {
    let home: URL
    let targets: [CleanupTarget]
    /// Space DiskBreakdown does not clean, measured after the locations so the disk picture explains everything.
    let pieces: [DiskPiece]
    var pieceSizes: [String: DiskPieceSize] = [:]
    /// Git state of each coding-agent worktree, so its row says whether deleting it loses work.
    var worktreeStates: [URL: GitInspector.WorktreeState] = [:]
    /// Worktrees git couldn't answer for (timeout, error): treated as holding work. A worktree in neither
    /// this nor `worktreeStates` hasn't been checked yet, and is treated the same way.
    var worktreeUnknown: Set<URL> = []
    /// Worktrees are being checked with git again before the confirmation list opens.
    var checkingWorktrees = false
    let trashService: TrashService

    var volume: VolumeStatus?
    var states: [String: TargetState] = [:]
    var largeFiles: [SizedItem] = []
    var largeFilesScanning = false
    var largeFileMinimumGB: Double = 1
    var largeSelected: Set<URL> = []
    var projectJunk: [ProjectFolder] = []
    var projectScanning = false
    var projectSelected: Set<URL> = []
    /// The user changed the project ticks: a new search keeps their choice instead of the defaults.
    var projectSelectionChosen = false
    /// Targets inside other apps' containers that the user asked to measure.
    var measureRequested: Set<String> = []
    var projectRoots: [URL]
    var lastMessage: String?
    var fullDiskAccessLikelyMissing = false
    var isScanningAll = false
    var history: [UsageSample] = []
    /// Locations measured so far in the current full scan, for the progress line.
    var scannedCount = 0
    var scanTotalCount = 0
    /// When the numbers on screen were measured (from the cache until the first scan finishes).
    var lastScanDate: Date?
    /// How long the last full scan took, and how many unchanged folders it could skip.
    var lastScanDuration: Duration?
    var lastScanReused = 0
    /// Everything DiskBreakdown moved to the Trash, across launches.
    var freedTotal: Int64 = 0
    var freedCleanups = 0
    var freedSince: Date?
    /// The last cleanup's items, for "Put back".
    var lastTrashed: [TrashedItem] = []
    /// Set by the menu bar item or the toolbar to open the Quick Clean sheet.
    var showQuickClean = false
    /// What a "Move to Trash" button would move, shown item by item until the user confirms.
    var pendingTrash: TrashRequest?
    /// Bumped after each write to the removal log, so an open log window reloads.
    var logRevision = 0
    /// The Duplicates page.
    let duplicates = DuplicatesModel()
    /// The App uninstaller page.
    let uninstaller = UninstallerModel()
    #if DEBUG
    /// Debug only: the sidebar page `SnapshotExporter` asks the main window to show.
    var snapshotPage: SidebarItem?
    #endif

    private var scanTask: Task<Void, Never>?
    /// Reads the worktrees' git state after a scan; a newer scan cancels it, so old answers never land.
    /// nil once it has answered.
    private var worktreeTask: Task<Void, Never>?
    /// Asks git about the ticked worktrees before the confirmation list opens; a rescan cancels it.
    private var confirmTask: Task<Void, Never>?
    private let historyStore: HistoryStore
    private let scanCache: ScanCache
    private let ledger: FreedLedger

    init(home: URL = URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory),
         targets: [CleanupTarget] = CleanupTarget.catalog,
         pieces: [DiskPiece] = DiskPiece.catalog,
         trashService: TrashService = TrashService(log: RemovalLog()),
         historyStore: HistoryStore = HistoryStore(),
         scanCache: ScanCache = ScanCache(),
         ledger: FreedLedger = FreedLedger()) {
        self.home = home
        self.targets = targets
        self.pieces = pieces
        self.trashService = trashService
        self.historyStore = historyStore
        self.scanCache = scanCache
        self.ledger = ledger
        self.projectRoots = LargeFileFinder.defaultProjectRoots(home: home)
        self.volume = VolumeStatus.current(for: home)
        self.history = historyStore.load()
        self.freedTotal = ledger.total
        self.freedCleanups = ledger.cleanups
        self.freedSince = ledger.since
        restoreFromCache()
    }

    /// Shows the last scan's numbers right away; a fresh scan replaces them.
    private func restoreFromCache() {
        guard let snapshot = scanCache.load() else { return }
        let known = Set(targets.map(\.id))
        for (id, cached) in snapshot.targets where known.contains(id) {
            var state = TargetState()
            state.total = cached.total
            state.items = cached.items
            state.exists = cached.exists
            state.unreadable = cached.unreadable
            if let target = targets.first(where: { $0.id == id }) { state.selected = defaultSelection(cached.items, in: target) }
            states[id] = state
        }
        pieceSizes = snapshot.pieces ?? [:]
        lastScanDate = snapshot.date
    }

    private func saveCache() {
        var entries: [String: ScanSnapshot.Target] = [:]
        for (id, state) in states where !state.isScanning {
            entries[id] = .init(total: state.total, items: state.items, exists: state.exists, unreadable: state.unreadable)
        }
        scanCache.save(ScanSnapshot(date: .now, targets: entries, pieces: pieceSizes))
    }

    func state(_ id: String) -> TargetState { states[id] ?? TargetState() }

    /// What cleaning all targets would give back. Only places whose items go to the Trash count: manual ones
    /// DiskBreakdown cannot clean, and a fixed command decides itself what it removes. Files that share space with
    /// copies elsewhere (pnpm's store, NuGet, the Photos library) count only their own blocks.
    var cleanableTotal: Int64 { safeTotal + reviewTotal }
    var safeTotal: Int64 { reclaimable(.safe) }
    var reviewTotal: Int64 { reclaimable(.review) }

    /// Disk space per safety level for the overview's bar, legend and review tile (see `CleanupTarget.space`).
    func space(_ safety: Safety) -> Int64 {
        CleanupTarget.space(safety, in: targets, frees: { state($0.id).frees }, total: { state($0.id).total })
    }

    private func reclaimable(_ safety: Safety) -> Int64 {
        CleanupTarget.reclaimable(safety, in: targets) { state($0.id).frees }
    }

    /// Bytes measured in one group (manual targets included: they are real usage).
    func total(of group: TargetGroup) -> Int64 {
        targets.filter { $0.group == group }.reduce(0) { $0 + state($1.id).total }
    }

    func refreshVolume() {
        volume = VolumeStatus.current(for: home)
        if let volume {
            history = historyStore.record(UsageSample(date: .now, used: volume.used, available: volume.available),
                                          existing: history)
        }
    }

    // MARK: Scanning

    func scanAll() {
        scanTask?.cancel()
        isScanningAll = true
        refreshVolume()
        // Biggest locations (as last measured) first, so the slowest one is not left for the end.
        let wanted = targets.filter { !$0.measureOnRequest || measureRequested.contains($0.id) }
            .sorted { state($0.id).total > state($1.id).total }
        scannedCount = 0
        scanTotalCount = wanted.count + pieces.count
        let homePath = home.path(percentEncoded: false)
        let home = home
        scanTask = Task {
            // Folders that did not change since the last scan (per the FSEvents journal) are not read again.
            let started = ContinuousClock.now
            let (cache, pieceCache) = await Task.detached(priority: .userInitiated) {
                (DirSizeCache.begin(root: homePath), DirSizeCache.begin(root: homePath, fileURL: DirSizeCache.piecesFile))
            }.value
            await withTaskGroup(of: Void.self) { group in
                for target in wanted {
                    group.addTask {
                        await self.scan(target, cache: cache)
                        await MainActor.run { self.scannedCount += 1 }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            // Then the space DiskBreakdown does not clean, minus the locations inside it.
            let measuredItems = targets.flatMap { state($0.id).items }
            await withTaskGroup(of: (String, DiskPieceSize).self) { group in
                for piece in pieces {
                    group.addTask {
                        (piece.id, await DiskPieceSize.measure(roots: piece.roots(home: home), excluding: measuredItems, cache: pieceCache))
                    }
                }
                for await (id, size) in group {
                    guard !Task.isCancelled else { continue }
                    pieceSizes[id] = size
                    scannedCount += 1
                }
            }
            guard !Task.isCancelled else { return }
            lastScanDuration = ContinuousClock.now - started
            lastScanReused = cache.reused
            Task.detached(priority: .utility) { cache.save(); pieceCache.save() }
            isScanningAll = false
            lastScanDate = .now
            fullDiskAccessLikelyMissing = states.values.contains { $0.unreadable }
            saveCache()
        }
    }

    /// Measures a target that is only measured on request (it may show a macOS permission prompt).
    func measureOnRequest(_ target: CleanupTarget) {
        measureRequested.insert(target.id)
        Task { await scan(target) }
    }

    func scan(_ target: CleanupTarget, cache: DirSizeCache? = nil) async {
        // A git check for the confirmation list started before this scan would answer for the old list.
        if target.id == Self.worktreesID { cancelWorktreeConfirmation() }
        var state = self.state(target.id)
        state.isScanning = true
        states[target.id] = state

        var items: [SizedItem] = []
        var exists = false
        var unreadable = false
        for root in target.roots(home: home) {
            guard FileManager.default.fileExists(atPath: root.path) else { continue }
            exists = true
            if (try? FileManager.default.contentsOfDirectory(atPath: root.path)) == nil { unreadable = true; continue }
            // Folders that are (or hold) another target's location are skipped before measuring, so nothing is read
            // twice and nothing another location owns is offered here as part of a bigger folder.
            items += await SizeScanner.children(of: root, skipping: target.childrenLeftOut(among: targets, home: home),
                                                cache: cache)
        }
        items.sort { $0.bytes > $1.bytes }
        // A scan replaced by a newer one must not overwrite the newer numbers with its incomplete ones.
        guard !Task.isCancelled else { return }

        state = self.state(target.id)
        state.items = items
        state.total = items.reduce(0) { $0 + $1.bytes }
        state.exists = exists
        state.unreadable = unreadable
        state.partial = items.contains { $0.unreadable > 0 }
        state.isScanning = false
        // Safe targets start fully selected; review targets start empty. Keep the user's picks on rescans.
        state.selected = SelectionMemory.next(previous: state.selected, userChose: state.userChose,
                                              available: Set(items.map(\.url))) { defaultSelection(items, in: target) }
        states[target.id] = state
        if target.id == Self.worktreesID { loadWorktreeStates(items.map(\.url)) }
    }

    static let worktreesID = "agent-worktrees"

    private func loadWorktreeStates(_ folders: [URL]) {
        worktreeTask?.cancel()
        // What git said about an earlier scan's folders no longer counts: until it answers again, each row says
        // it wasn't checked yet.
        worktreeStates = [:]
        worktreeUnknown = []
        worktreeTask = Task {
            let found = await Task.detached(priority: .utility) { Self.readWorktreeStates(folders) }.value
            guard !Task.isCancelled else { return }
            worktreeTask = nil
            worktreeStates = found
            worktreeUnknown = Set(folders).subtracting(found.keys)
            // Never leave a worktree with work in it ticked, nor one git couldn't check.
            var s = state(Self.worktreesID)
            s.selected = s.selected.filter { found[$0].map { !$0.losesWork } ?? !folders.contains($0) }
            states[Self.worktreesID] = s
        }
    }

    /// Each folder's git state, read in parallel. Blocks: call it off the main thread.
    nonisolated static func readWorktreeStates(_ folders: [URL]) -> [URL: GitInspector.WorktreeState] {
        let all = Mutex<[URL: GitInspector.WorktreeState]>([:])
        DispatchQueue.concurrentPerform(iterations: folders.count) { i in
            if let state = GitInspector.worktreeState(folders[i]) { all.withLock { $0[folders[i]] = state } }
        }
        return all.withLock { $0 }
    }

    /// The git line under a worktree row: what deleting it would lose. A worktree git hasn't answered for (yet)
    /// is a warning: it may hold work.
    func worktreeNote(_ item: SizedItem) -> (text: String, warning: Bool)? {
        WorktreeConfirmation.note(worktreeStates[item.url], checked: worktreeUnknown.contains(item.url))
    }

    /// Safe targets start fully ticked (minus Apple's and running apps' caches); review targets start empty.
    private func defaultSelection(_ items: [SizedItem], in target: CleanupTarget) -> Set<URL> {
        guard target.safety == .safe, target.action == .trashChildren else { return [] }
        let running = Self.runningApps()
        // DiskBreakdown's own removal log (in ~/Library/Logs) is listed but never ticked.
        let ownLog = trashService.log.map { SafetyGuard.realPath($0.file.deletingLastPathComponent()) }
        return Set(items.filter { target.mayPreselect($0, running: running)
            && SafetyGuard.realPath($0.url) != ownLog }.map(\.url))
    }

    /// Bundle identifiers of the apps open right now, with their names (for "Xcode is open").
    static func runningApps() -> [String: String] {
        var apps: [String: String] = [:]
        for app in NSWorkspace.shared.runningApplications {
            guard let id = app.bundleIdentifier else { continue }
            apps[id] = app.localizedName ?? id
        }
        return apps
    }

    /// The last check before an item of `target` moves: not another location's folder, not in use by an open app.
    /// Sendable, so the moves can run off the main thread.
    func moveRefusal(for target: CleanupTarget) -> @Sendable (URL) -> String? {
        let running = Self.runningApps(), claimed = CleanupTarget.claimedFolders(of: targets, home: home)
        return { target.moveRefusal($0, claimed: claimed, running: running) }
    }

    func scanLargeFiles() {
        largeFilesScanning = true
        let minimum = Int64(largeFileMinimumGB * 1_000_000_000)
        let home = home
        Task {
            largeFiles = await LargeFileFinder.largeFiles(under: home, minimumBytes: minimum)
            largeSelected = largeSelected.intersection(Set(largeFiles.map(\.url)))
            largeFilesScanning = false
        }
    }

    func scanProjects() {
        projectScanning = true
        let roots = projectRoots
        let homePath = home.path(percentEncoded: false)
        let home = home
        Task {
            // Unchanged folders (per the FSEvents journal) are not measured again.
            let cache = await Task.detached(priority: .utility) {
                DirSizeCache.begin(root: homePath, fileURL: DirSizeCache.projectsFile)
            }.value
            projectJunk = await ProjectFolderFinder.find(under: roots, cache: cache, home: home)
            Task.detached(priority: .utility) { cache.save() }
            let found = Set(projectJunk.map(\.id))
            projectSelected = SelectionMemory.next(previous: projectSelected, userChose: projectSelectionChosen,
                                                   available: found) { Set(projectJunk.filter(\.preselect).map(\.id)) }
            projectScanning = false
        }
    }

    // MARK: Selection

    func toggle(_ url: URL, in targetID: String) {
        var s = state(targetID)
        if s.selected.contains(url) { s.selected.remove(url) } else { s.selected.insert(url) }
        s.userChose = true
        states[targetID] = s
    }

    func setAll(_ on: Bool, in targetID: String) {
        var s = state(targetID)
        s.selected = on ? Set(s.items.map(\.url)) : []
        s.userChose = true
        states[targetID] = s
    }

    func setProject(_ id: URL, selected on: Bool) {
        if on { projectSelected.insert(id) } else { projectSelected.remove(id) }
        projectSelectionChosen = true
    }

    // MARK: Actions

    /// Opens the confirmation list for the ticked items of one location. Worktrees are checked with git again
    /// first (off the main thread), so the list says what removing each one would lose right now. The ticked
    /// worktrees are captured before git runs, and the list holds exactly those (the ticks are locked meanwhile).
    func confirmTrash(for target: CleanupTarget) {
        guard target.id == Self.worktreesID else {
            pendingTrash = trashRequest(for: target)
            return
        }
        cancelWorktreeConfirmation()
        // The answers read after the scan would land over these fresher ones; this check reads every row instead.
        let rowsUnanswered = worktreeTask != nil
        worktreeTask?.cancel()
        worktreeTask = nil
        let s = state(target.id)
        let confirmation = WorktreeConfirmation(items: s.items, selected: s.selected)
        let folders = rowsUnanswered ? s.items.map(\.url) : confirmation.folders
        checkingWorktrees = true
        confirmTask = Task {
            let fresh = await Task.detached(priority: .userInitiated) { Self.readWorktreeStates(folders) }.value
            guard !Task.isCancelled else { return }
            for folder in folders {
                worktreeStates[folder] = fresh[folder]
                if fresh[folder] == nil { worktreeUnknown.insert(folder) } else { worktreeUnknown.remove(folder) }
            }
            checkingWorktrees = false
            confirmTask = nil
            pendingTrash = worktreeTrashRequest(target, confirmation, fresh: fresh)
        }
    }

    /// Drops a git check started for the confirmation list; its answer would be about another list.
    private func cancelWorktreeConfirmation() {
        confirmTask?.cancel()
        confirmTask = nil
        checkingWorktrees = false
    }

    /// Moves exactly `items` (what the confirmation sheet listed) of one location. For worktrees, `shown` is
    /// what the sheet said about each (nil: git couldn't check it); each one is checked with git again right
    /// before it moves and stays when it now holds more work than the sheet said.
    /// The checks and moves run off the main thread, so the window stays responsive.
    func trash(_ items: [SizedItem], in target: CleanupTarget, shown: [URL: GitInspector.WorktreeState?]? = nil) async {
        let service = trashService, roots = target.roots(home: home), action = target.title
        let refuse = moveRefusal(for: target)
        let outcome = await Task.detached(priority: .userInitiated) { () -> TrashOutcome in
            var kept: [(item: SizedItem, reason: String)] = []
            if let shown {
                kept = items.compactMap { item in
                    GitInspector.recheck(item.url, shown: shown[item.url] ?? nil).map { (item, $0) }
                }
            }
            let keptURLs = Set(kept.map(\.item.url))
            service.log?.record(kept.map { .skipped($0.item.url, reason: $0.reason) })
            var outcome = service.moveToTrash(items.filter { !keptURLs.contains($0.url) }, allowedRoots: roots,
                                              action: action, refuse: refuse)
            outcome.refused += kept.map { "\($0.item.name) stays: \($0.reason)." }
            return outcome
        }.value
        report(outcome)
        await scan(target)
        refreshVolume()
    }

    // MARK: Quick Clean

    struct QuickCleanEntry: Identifiable {
        var id: String { target.id }
        let target: CleanupTarget
        let items: [SizedItem]
        /// What moving these and emptying the Trash gives back.
        var bytes: Int64 { items.reduce(0) { $0 + $1.frees } }
    }

    /// What Quick Clean would move: the ticked items of every "Safe to remove" location, biggest location first.
    var quickCleanPlan: [QuickCleanEntry] {
        targets.filter { $0.safety == .safe && $0.action == .trashChildren }
            .compactMap { target -> QuickCleanEntry? in
                let s = state(target.id)
                guard !s.isScanning else { return nil }
                let items = s.items.filter { s.selected.contains($0.url) && $0.bytes > 0 }
                return items.isEmpty ? nil : QuickCleanEntry(target: target, items: items)
            }
            .sorted { $0.bytes > $1.bytes }
    }

    var quickCleanBytes: Int64 { quickCleanPlan.reduce(0) { $0 + $1.bytes } }

    /// Moves every entry of `plan` to the Trash (each through the safety guard), then measures those locations again.
    func quickClean(_ plan: [QuickCleanEntry]) async {
        let service = trashService
        let work = plan.map { (items: $0.items, roots: $0.target.roots(home: home), action: "Quick Clean · \($0.target.title)",
                               refuse: moveRefusal(for: $0.target)) }
        // Checked and moved off the main thread, so the window stays responsive.
        let total = await Task.detached(priority: .userInitiated) { () -> TrashOutcome in
            var total = TrashOutcome()
            for entry in work {
                let outcome = service.moveToTrash(entry.items, allowedRoots: entry.roots, action: entry.action,
                                                  refuse: entry.refuse)
                total.moved += outcome.moved
                total.bytes += outcome.bytes
                total.refused += outcome.refused
                total.failed += outcome.failed
                total.trashed += outcome.trashed
            }
            return total
        }.value
        report(total)
        await withTaskGroup(of: Void.self) { group in
            for entry in plan { group.addTask { await self.scan(entry.target) } }
        }
        refreshVolume()
        saveCache()
    }

    /// Large files and project folders: the allowed root is the home folder, and the guard
    /// still refuses the home folder's protected top-level folders themselves. Checked and moved off the main
    /// thread, so the window stays responsive.
    func trashLargeFiles(_ items: [SizedItem]) async {
        let service = trashService, home = home
        let outcome = await Task.detached(priority: .userInitiated) {
            service.moveToTrash(items, allowedRoots: [home], action: "Large files")
        }.value
        report(outcome)
        let asked = Set(items.map(\.url))
        largeFiles.removeAll { asked.contains($0.url) && !FileManager.default.fileExists(atPath: $0.url.path) }
        largeSelected.subtract(asked)
        refreshVolume()
    }

    /// Each folder is checked again (name, marker, signature, git, inside an app, written to since the search, a
    /// repository inside) right before it moves. The checks walk whole folders and ask git, so they run off the
    /// main thread and the window stays responsive.
    func trashProjectJunk(_ chosen: [ProjectFolder]) async {
        let service = trashService, roots = projectRoots, home = home
        let outcome = await Task.detached(priority: .userInitiated) { () -> TrashOutcome in
            let nested = chosen.filter { ProjectFolderFinder.containsNestedRepository($0.item.url) }
            let still = chosen.filter { !nested.contains($0) && ProjectFolderFinder.revalidate($0, scanRoots: roots, home: home) }
            let changed = chosen.filter { !still.contains($0) && !nested.contains($0) }
            service.log?.record(nested.map { .skipped($0.item.url, reason: "a git, Mercurial, Subversion or Jujutsu repository is inside; it may hold work that exists nowhere else") }
                + changed.map { .skipped($0.item.url, reason: "changed since the search (project file, signature, git state, or written to); search again") })
            var outcome = service.moveToTrash(still.map(\.item), allowedRoots: roots, action: "Project build folders")
            for folder in nested {
                outcome.refused.append("\(folder.item.name) has a repository inside, which may hold work that exists nowhere else; remove it in Finder if you're sure.")
            }
            for gone in changed {
                outcome.refused.append("\(gone.item.name) changed since the search; search again.")
            }
            return outcome
        }.value
        report(outcome)
        projectJunk.removeAll { !FileManager.default.fileExists(atPath: $0.item.url.path) }
        projectSelected.subtract(chosen.map(\.id))
        refreshVolume()
    }

    /// Runs the command, measures the place again and says what it freed (a command may find nothing to remove).
    func run(_ command: SafeCommand, for target: CleanupTarget) async {
        let before = state(target.id).frees
        let result = await CommandRunner.run(command)
        trashService.log?.record(.command(command.displayString, status: result.status, output: result.output))
        logRevision += 1
        await scan(target)
        lastMessage = CommandRunner.summary(command, result: result, freed: before - state(target.id).frees)
        refreshVolume()
    }

    func report(_ outcome: TrashOutcome) {
        logRevision += 1
        if outcome.bytes > 0 {
            freedTotal = ledger.add(outcome.bytes)
            freedCleanups = ledger.cleanups
            freedSince = ledger.since
        }
        lastTrashed = outcome.trashed
        var parts: [String] = []
        if !outcome.moved.isEmpty {
            parts.append("Moved \(outcome.moved.count) item\(outcome.moved.count == 1 ? "" : "s") (\(ByteFormat.string(outcome.bytes))) to the Trash. Empty the Trash in Finder to get the space back; until then you can put anything back.")
        }
        if !outcome.refused.isEmpty { parts.append("Skipped for safety: " + outcome.refused.joined(separator: " ")) }
        if !outcome.failed.isEmpty { parts.append("Could not move: " + outcome.failed.joined(separator: "; ")) }
        lastMessage = parts.isEmpty ? "Nothing was selected." : parts.joined(separator: "\n")
    }

    /// Returns the last cleanup's items from the Trash to where they were, then measures again.
    func putBack() async {
        let items = lastTrashed
        lastTrashed = []
        let log = trashService.log
        let restored = await Task.detached(priority: .userInitiated) { TrashService.putBack(items, log: log) }.value
        logRevision += 1
        let bytes = restored.reduce(0) { $0 + $1.bytes }
        freedTotal = ledger.subtract(bytes)
        let missed = items.count - restored.count
        lastMessage = "Put back \(restored.count) item\(restored.count == 1 ? "" : "s") (\(ByteFormat.string(bytes)))."
            + (missed > 0 ? " \(missed) could not be put back (no longer in the Trash, or something new is in its place); use Finder's Put Back." : "")
        let paths = restored.map { SafetyGuard.realPath($0.original) }
        let touched = targets.filter { target in
            target.roots(home: home).map(SafetyGuard.realPath).contains { root in paths.contains { $0.hasPrefix(root + "/") } }
        }
        await withTaskGroup(of: Void.self) { group in
            for target in touched { group.addTask { await self.scan(target) } }
        }
        refreshVolume()
        saveCache()
    }

    // MARK: Insights

    /// When anything in a location last changed (newest of its items).
    func lastChanged(_ target: CleanupTarget) -> Date? {
        state(target.id).items.compactMap(\.lastChanged).max()
    }

    /// The single biggest safe win, for "Start here".
    var startHere: CleanupTarget? {
        quickCleanPlan.first?.target
    }

    /// The biggest "review first" location, suggested once the safe part is done.
    var nextToReview: CleanupTarget? {
        targets.filter { $0.safety == .review && $0.countsAsReclaimable && state($0.id).total > 0 }
            .max { state($0.id).total < state($1.id).total }
    }

    // MARK: Finder

    func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    func openTrash() {
        NSWorkspace.shared.open(home.appending(path: ".Trash", directoryHint: .isDirectory))
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
