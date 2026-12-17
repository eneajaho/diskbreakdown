import Foundation

/// Everything one "Move to Trash" would move, shown item by item in `TrashConfirmSheet` before
/// anything moves. Every page builds one of these instead of moving straight away (see `TrashRequests.swift`).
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
        /// Something the user should read before moving it, e.g. uncommitted work. Several warnings are joined
        /// (`combined`), so one never hides another.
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
    /// A line for `item`. A folder reached through a link always says so, next to any other `warning`.
    init(_ item: SizedItem, note: String? = nil, warning: String? = nil) {
        self.init(url: item.url, isDirectory: item.isDirectory, bytes: item.bytes, frees: item.frees,
                  note: note, warning: Self.combined(warning, Self.linkWarning(item.url)))
    }

    /// Said when the folder holding the item is reached through a link, so the user sees where it really is.
    static func linkWarning(_ url: URL) -> String? {
        let parent = url.deletingLastPathComponent()
        guard SafetyGuard.isLinked(parent) else { return nil }
        return "Reached through a link: it is really in " + SafetyGuard.realPath(parent)
    }

    /// Every warning given, one per line; nil when there is none.
    static func combined(_ warnings: String?...) -> String? {
        let all = warnings.compactMap { $0 }.filter { !$0.isEmpty }
        return all.isEmpty ? nil : all.joined(separator: "\n")
    }

    /// This line with one more warning added after the ones it has.
    func adding(warning: String?) -> Self {
        var line = self
        line.warning = Self.combined(self.warning, warning)
        return line
    }
}
