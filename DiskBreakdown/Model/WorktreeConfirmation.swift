import Foundation

/// One "Move to Trash…" on the coding-agent worktrees page. The ticked worktrees are captured when the user asks,
/// before git is asked about them again, so the confirmation lists exactly those: a tick changed while git runs,
/// or a scan unticking rows meanwhile, can't add or drop anything the user didn't see. Each line says what git
/// answered in this check, never an older answer.
struct WorktreeConfirmation: Sendable {
    /// The worktrees ticked when the user asked, in list order.
    let items: [SizedItem]

    init(items: [SizedItem], selected: Set<URL>) {
        self.items = items.filter { selected.contains($0.url) }
    }

    var folders: [URL] { items.map(\.url) }

    struct Line: Sendable, Equatable {
        let item: SizedItem
        let text: String
        /// The text is a warning: removing it may lose work, or git couldn't say.
        let warning: Bool
    }

    /// One line per captured worktree, from `fresh` (what git said in this check). A worktree git gave no answer
    /// for is a warning.
    func lines(fresh: [URL: GitInspector.WorktreeState]) -> [Line] {
        items.map { item in
            let note = Self.note(fresh[item.url], checked: true)
            return Line(item: item, text: note.text, warning: note.warning)
        }
    }

    /// What the sheet showed about each captured worktree (nil: git couldn't check it). Right before each one
    /// moves, git is asked again and it stays when it now holds more work than this.
    func shown(fresh: [URL: GitInspector.WorktreeState]) -> [URL: GitInspector.WorktreeState?] {
        Dictionary(items.map { ($0.url, fresh[$0.url]) }) { first, _ in first }
    }

    /// The git line under a worktree row: what deleting it would lose. `checked` is false while git hasn't been
    /// asked yet. Without an answer it is a warning: it may hold work.
    static func note(_ state: GitInspector.WorktreeState?, checked: Bool) -> (text: String, warning: Bool) {
        if let state { return (state.summary, state.losesWork) }
        if checked { return ("git couldn't check this worktree, so it may hold uncommitted or unpushed work", true) }
        return ("Not checked with git yet, so it may hold uncommitted or unpushed work", true)
    }
}
