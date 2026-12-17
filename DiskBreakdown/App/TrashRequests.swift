import Foundation

// MARK: Requests per page

extension AppModel {
    /// The ticked items of one location. For worktrees, use `confirmTrash(for:)`: it captures the ticked worktrees
    /// and asks git about them again first (`worktreeTrashRequest`). Called here directly, a worktree line says
    /// what git said last.
    func trashRequest(for target: CleanupTarget) -> TrashRequest {
        let s = state(target.id)
        if target.id == Self.worktreesID {
            return worktreeTrashRequest(target, WorktreeConfirmation(items: s.items, selected: s.selected), fresh: worktreeStates)
        }
        let items = s.items.filter { s.selected.contains($0.url) }
        return TrashRequest(action: target.title, consequence: target.consequence,
                            sections: [.init(id: target.id, title: nil,
                                             lines: flaggingRefusals(items.map { TrashRequest.Line($0) }, of: target))]) { [weak self] in
            await self?.trash(items, in: target, shown: nil)
        }
    }

    /// The worktrees captured in `confirmation`, each with what git said in `fresh` (this check). Moves exactly
    /// those, each checked with git again right before it moves.
    func worktreeTrashRequest(_ target: CleanupTarget, _ confirmation: WorktreeConfirmation,
                              fresh: [URL: GitInspector.WorktreeState]) -> TrashRequest {
        let items = confirmation.items
        let shown = confirmation.shown(fresh: fresh)
        let lines = confirmation.lines(fresh: fresh).map { line in
            TrashRequest.Line(line.item, note: line.warning ? nil : line.text, warning: line.warning ? line.text : nil)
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
            guard let reason = refusal(line.url) else { return line }
            return line.adding(warning: reason + " Unless that changes, it is skipped.")
        }
    }

    func largeFilesTrashRequest() -> TrashRequest {
        let items = largeFiles.filter { largeSelected.contains($0.url) }
        return TrashRequest(action: "Large files",
                            consequence: "Your own files. Make sure you have a copy of anything you still need.",
                            sections: [.init(id: "large", title: nil, lines: items.map { TrashRequest.Line($0) })]) { [weak self] in
            await self?.trashLargeFiles(items)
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
                                                              warning: TrashRequest.Line.combined(
                                                                TrashRequest.Line.linkWarning($0.url),
                                                                $0.inRepository ? "Inside a code repository: the project may need this copy where it is." : nil))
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
                                  warning: TrashRequest.Line.combined(
                                    TrashRequest.Line.linkWarning($0.url),
                                    shared.isEmpty ? nil : "Also used by " + shared.joined(separator: ", ") + ", which has the same identifier."))
            }))
        }
        return TrashRequest(action: moveApp ? "Uninstall \(app.name)" : "Remove \(app.name)'s data",
                            consequence: moveApp ? "\(app.name)'s settings and data go too, so if you install it again it starts fresh."
                                : "\(app.name) stays installed; the data below go, so it starts fresh the next time it opens.",
                            sections: sections) { [weak self] in
            await self?.uninstall(app, includeApp: moveApp, leftovers: leftovers, using: model)
        }
    }
}
