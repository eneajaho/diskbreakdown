import Foundation
import Observation

/// State of the Duplicates page: the search, the groups found and which copies are ticked for the Trash.
@MainActor
@Observable
final class DuplicatesModel {
    /// Smallest file to compare, in MB.
    var minimumMB = 1
    /// Which copy of each group is kept by default. Changing it ticks the other copies again.
    var keepRule: DuplicateGroup.KeepRule = .shortestPath {
        didSet {
            guard oldValue != keepRule else { return }
            regroup()
            selections = defaultSelections()
        }
    }
    /// Every group found, in the order of the search.
    private(set) var groups: [DuplicateGroup] = [] {
        didSet { regroup() }
    }
    /// The groups listed: their default ticks free real space (`DuplicateGroup.isWorthRemoving`), most first.
    private(set) var worthGroups: [DuplicateGroup] = []
    /// The groups whose copies free almost nothing (APFS clones) or are all kept (code repositories), listed in a
    /// section at the bottom that starts closed.
    private(set) var notWorthGroups: [DuplicateGroup] = []
    /// The "Not worth removing" section is open. Closed again by every new search.
    var showsNotWorth = false
    /// Paths ticked for the Trash, per group id. Never every copy of a group.
    private(set) var selections: [String: Set<String>] = [:]
    private(set) var progress: DuplicateFinder.Progress?
    private(set) var isSearching = false
    private(set) var lastSearch: Date?
    /// A one-line note shown under the controls (for example why a tick was refused).
    var hint: String?

    private var task: Task<Void, Never>?

    func search(home: URL) {
        task?.cancel()
        isSearching = true
        hint = nil
        progress = DuplicateFinder.Progress(phase: .listing)
        let minimum = Int64(minimumMB) * 1_000_000
        task = Task {
            let found = await DuplicateFinder.findAsync(in: home, minimumBytes: minimum) { p in
                // Every 8th file is plenty for a progress line.
                guard p.done == p.total || p.done % 8 == 0 else { return }
                Task { @MainActor in self.update(p) }
            }
            guard !Task.isCancelled else { return }
            showsNotWorth = false
            groups = found
            selections = defaultSelections()
            isSearching = false
            progress = nil
            lastSearch = .now
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        isSearching = false
        progress = nil
    }

    private func regroup() {
        (worthGroups, notWorthGroups) = DuplicateGroup.split(groups, keep: keepRule)
    }

    /// The keep rule's ticks in the groups worth removing, and none in the closed section: nothing the list hides is
    /// ever moved. The user can still tick a copy there by hand.
    private func defaultSelections() -> [String: Set<String>] {
        Dictionary(uniqueKeysWithValues: worthGroups.map { ($0.id, $0.defaultSelection(keepRule)) } + notWorthGroups.map { ($0.id, []) })
    }

    /// The group is in the "Not worth removing" section.
    func isNotWorth(_ group: DuplicateGroup) -> Bool { notWorthGroups.contains { $0.id == group.id } }

    private func update(_ p: DuplicateFinder.Progress) {
        guard isSearching else { return }
        if let current = progress, current.phase == p.phase, current.done > p.done { return }
        progress = p
    }

    // MARK: Selection

    func isSelected(_ file: DuplicateFile, in group: DuplicateGroup) -> Bool {
        selections[group.id]?.contains(file.path) == true
    }

    /// Ticks or unticks one copy. Ticking the last unticked copy is refused: one copy always stays.
    func toggle(_ file: DuplicateFile, in group: DuplicateGroup) {
        var selection = selections[group.id] ?? []
        if selection.contains(file.path) {
            selection.remove(file.path)
        } else {
            guard file.removable else { return }
            selection.insert(file.path)
            guard group.validated(selection) != nil else {
                hint = "One copy of \(file.name) has to stay. Tick “Keep this” on the copy you want, then the others."
                return
            }
        }
        hint = nil
        selections[group.id] = selection
    }

    /// Keeps `file` and ticks every other copy of its group that may be removed.
    func keepOnly(_ file: DuplicateFile, in group: DuplicateGroup) {
        hint = nil
        selections[group.id] = Set(group.files.filter { $0.removable && $0.path != file.path }.map(\.path))
    }

    func reclaimable(_ group: DuplicateGroup) -> Int64 { group.reclaimable(selections[group.id] ?? []) }

    var selectedCount: Int {
        groups.reduce(0) { $0 + (($1.validated(selections[$1.id] ?? []))?.count ?? 0) }
    }

    var selectedReclaimable: Int64 { groups.reduce(0) { $0 + reclaimable($1) } }

    // MARK: Trash

    /// Moves the ticked copies to the Trash through `TrashService` (home folder as the only allowed root).
    /// Moves exactly the copies the confirmation sheet listed (`groups` and `selections` as they were then).
    func trash(_ confirmed: [DuplicateGroup], selections chosen: [String: Set<String>], using app: AppModel) async {
        // Checked and moved off the main thread, so the window stays responsive.
        let home = app.home, service = app.trashService
        let outcome = await Task.detached(priority: .userInitiated) {
            DuplicateRemoval.trash(confirmed, selections: chosen, home: home, service: service)
        }.value
        app.report(outcome)
        let moved = Set(outcome.moved.map { $0.path(percentEncoded: false) })
        groups = groups.compactMap { group in
            let left = group.files.filter { !moved.contains($0.path) }
            return left.count > 1 ? DuplicateGroup(id: group.id, bytes: group.bytes, files: left) : nil
        }
        selections = Dictionary(uniqueKeysWithValues: groups.map { group in
            let kept = (selections[group.id] ?? []).subtracting(moved)
            return (group.id, group.validated(kept) ?? [])
        })
        app.refreshVolume()
    }
}

#if DEBUG
extension DuplicatesModel {
    /// Debug only, for `SnapshotExporter`: shows `groups` as a finished search, or, with `progress`, a search
    /// still running. Nothing is read from disk.
    func showSample(groups: [DuplicateGroup], progress: DuplicateFinder.Progress?, showsNotWorth: Bool = false) {
        task?.cancel()
        task = nil
        hint = nil
        self.showsNotWorth = showsNotWorth
        self.groups = groups
        selections = defaultSelections()
        isSearching = progress != nil
        self.progress = progress
        lastSearch = progress == nil ? .now : nil
    }
}
#endif
