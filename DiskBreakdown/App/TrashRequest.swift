import Foundation

/// Everything one "Move to Trash" would move, shown item by item in `TrashConfirmSheet` before
/// anything moves. Every page builds one of these instead of moving straight away.
struct TrashRequest: Identifiable {
    struct Line: Identifiable {
        var id: URL { url }
        let url: URL
        let isDirectory: Bool
        /// nil when not measured yet (an app leftover the user never opened).
        let bytes: Int64?
        let frees: Int64?
        /// An extra line under the path, e.g. "Cache" or "main · merged".
        var note: String? = nil
        /// Something the user should read before moving it, e.g. uncommitted work.
        var warning: String? = nil
    }

    struct Section: Identifiable {
        let id: String
        /// nil for a request with a single group.
        let title: String?
        var detail: String? = nil
        let lines: [Line]
    }

    let id = UUID()
    /// What the user asked for, e.g. "npm cache" or "Quick Clean".
    let action: String
    /// What happens to these items and how to get them back.
    let consequence: String
    let sections: [Section]
    /// Runs after the user confirms; does the move, reports and measures again. It moves exactly the items
    /// listed here, captured when the request was made, never whatever is ticked by the time the user confirms
    /// (a scan or a leftover search finishing meanwhile must not add anything unseen).
    let perform: @MainActor () async -> Void

    var lines: [Line] { sections.flatMap(\.lines) }
    var count: Int { lines.count }
    var frees: Int64 { lines.reduce(0) { $0 + ($1.frees ?? 0) } }
    var warnings: Int { lines.filter { $0.warning != nil }.count }
}

extension TrashRequest.Line {
    init(_ item: SizedItem, note: String? = nil, warning: String? = nil) {
        self.init(url: item.url, isDirectory: item.isDirectory, bytes: item.bytes, frees: item.frees,
                  note: note, warning: warning ?? Self.linkWarning(item.url))
    }

    /// Said when the folder holding the item is reached through a link, so the user sees where it really is.
    static func linkWarning(_ url: URL) -> String? {
        let parent = url.deletingLastPathComponent()
        guard SafetyGuard.isLinked(parent) else { return nil }
        return "Reached through a link: it is really in " + SafetyGuard.realPath(parent)
    }
}

// MARK: Requests per page

extension AppModel {
    /// The ticked items of one location. For worktrees, what git says about each (use `confirmTrash(for:)`, which
    /// asks git again first); what the list shows is what each one is checked against right before it moves.
    func trashRequest(for target: CleanupTarget) -> TrashRequest {
        let s = state(target.id)
        let items = s.items.filter { s.selected.contains($0.url) }
        let isWorktrees = target.id == Self.worktreesID
        let shown: [URL: GitInspector.WorktreeState?]? = isWorktrees
            ? Dictionary(uniqueKeysWithValues: items.map { ($0.url, worktreeStates[$0.url]) }) : nil
        let lines = items.map { item -> TrashRequest.Line in
            let note = isWorktrees ? worktreeNote(item) : nil
            return TrashRequest.Line(item, note: note?.warning == false ? note?.text : nil,
                                     warning: note?.warning == true ? note?.text : nil)
        }
        return TrashRequest(action: target.title, consequence: target.consequence,
                            sections: [.init(id: target.id, title: nil, lines: flaggingRefusals(lines, of: target))]) { [weak self] in
            await self?.trash(items, in: target, shown: shown)
        }
    }

    /// Quick Clean: one section per location.
    func trashRequest(quickClean plan: [QuickCleanEntry], then finish: @escaping @MainActor () -> Void) -> TrashRequest {
        let sections = plan.map { entry in
            TrashRequest.Section(id: entry.id, title: entry.target.title, detail: entry.target.consequence,
                                 lines: flaggingRefusals(entry.items.map { TrashRequest.Line($0) }, of: entry.target))
        }
        return TrashRequest(action: "Quick Clean",
                            consequence: "Caches and build data that rebuild themselves. Each item is checked again right before it moves.",
                            sections: sections) { [weak self] in
            await self?.quickClean(plan)
            finish()
        }
    }

    /// Says on each line that the last check would skip (an open app writes there, another location owns it).
    /// The move checks again; this is so the sheet doesn't promise what won't happen.
    private func flaggingRefusals(_ lines: [TrashRequest.Line], of target: CleanupTarget) -> [TrashRequest.Line] {
        let refusal = moveRefusal(for: target)
        return lines.map { line in
            guard line.warning == nil, let reason = refusal(line.url) else { return line }
            var flagged = line
            flagged.warning = reason + " Unless that changes, it is skipped."
            return flagged
        }
    }

    func largeFilesTrashRequest() -> TrashRequest {
        let items = largeFiles.filter { largeSelected.contains($0.url) }
        return TrashRequest(action: "Large files",
                            consequence: "Your own files. Make sure you have a copy of anything you still need.",
                            sections: [.init(id: "large", title: nil, lines: items.map { TrashRequest.Line($0) })]) { [weak self] in
            self?.trashLargeFiles(items)
        }
    }

    /// Project build folders, grouped by kind (node_modules, .build, DerivedData…).
    func projectTrashRequest() -> TrashRequest {
        let chosen = projectJunk.filter { projectSelected.contains($0.id) }
        let kinds = Dictionary(grouping: chosen) { "\($0.rule.name) (\($0.rule.ecosystem))" }
        let sections = kinds.sorted { a, b in
            a.value.reduce(0) { $0 + $1.item.frees } > b.value.reduce(0) { $0 + $1.item.frees }
        }.map { kind, folders in
            TrashRequest.Section(id: kind, title: kind, detail: "Get it back with " + folders[0].rule.regenerate + ".",
                                 lines: folders.map { TrashRequest.Line($0.item) })
        }
        return TrashRequest(action: "Project build folders",
                            consequence: "Each folder is checked again (project file, signature, git) right before it moves.",
                            sections: sections) { [weak self] in
            await self?.trashProjectJunk(chosen)
        }
    }
}

extension DuplicatesModel {
    /// The ticked copies, one section per group, saying which copy stays.
    func trashRequest(using app: AppModel) -> TrashRequest {
        let groups = groups, selections = selections
        let sections = groups.compactMap { group -> TrashRequest.Section? in
            guard let chosen = group.validated(selections[group.id] ?? []), !chosen.isEmpty else { return nil }
            let kept = group.files.filter { !chosen.contains($0.path) }.map { app.trashService.log?.display($0.url) ?? $0.path }
            return TrashRequest.Section(id: group.id, title: group.files[0].url.lastPathComponent,
                                        detail: "Keeps " + kept.joined(separator: ", "),
                                        lines: group.files.filter { chosen.contains($0.path) }.map {
                                            TrashRequest.Line(url: $0.url, isDirectory: false, bytes: $0.bytes, frees: $0.privateBytes,
                                                              warning: TrashRequest.Line.linkWarning($0.url)
                                                                ?? ($0.inRepository ? "Inside a code repository: the project may need this copy where it is." : nil))
                                        })
        }
        return TrashRequest(action: "Duplicates",
                            consequence: "One copy of each file stays where it is. APFS clones share their space with the copy you keep, so they free almost nothing.",
                            sections: sections) { [weak self] in
            await self?.trash(groups, selections: selections, using: app)
        }
    }
}

extension UninstallerModel {
    /// The app bundle (when it moves) and the ticked leftovers, each with what it is.
    func trashRequest(using model: AppModel) -> TrashRequest? {
        guard let app = chosen, !leftoversLoading else { return nil }
        var sections: [TrashRequest.Section] = []
        let moveApp = includeApp && canMoveApp(app, home: model.home)
        if moveApp {
            sections.append(.init(id: "app", title: "The app", lines: [
                TrashRequest.Line(url: app.url, isDirectory: true, bytes: app.bytes, frees: app.bytes,
                                  warning: TrashRequest.Line.linkWarning(app.url)),
            ]))
        }
        let leftovers = tickedLeftovers
        let shared = sharingData.map(\.name)
        if !leftovers.isEmpty {
            sections.append(.init(id: "leftovers", title: "What it left in your Library", lines: leftovers.map {
                TrashRequest.Line(url: $0.url, isDirectory: true, bytes: $0.bytes, frees: $0.bytes, note: $0.kind.title,
                                  warning: TrashRequest.Line.linkWarning($0.url)
                                    ?? (shared.isEmpty ? nil : "Also used by " + shared.joined(separator: ", ") + ", which has the same identifier."))
            }))
        }
        return TrashRequest(action: moveApp ? "Uninstall \(app.name)" : "Remove \(app.name)'s data",
                            consequence: moveApp ? "\(app.name)'s settings and data go too, so if you install it again it starts fresh."
                                : "\(app.name) stays installed; the data below go, so it starts fresh the next time it opens.",
                            sections: sections) { [weak self] in
            self?.uninstall(app, includeApp: moveApp, leftovers: leftovers, using: model)
        }
    }
}
