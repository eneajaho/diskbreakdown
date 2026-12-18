import Foundation

/// How a list of measured items is ordered: by the column picked in its header, either way round.
struct ItemSort: Equatable, Sendable {
    enum Column: String, CaseIterable, Sendable {
        case name = "Name"
        case modified = "Modified"
        case size = "Size"

        /// The way a first click sorts: names A to Z, the newest and the biggest first.
        var startsAscending: Bool { self == .name }
    }

    var column: Column
    var ascending: Bool

    /// Biggest first: the order the finders produce.
    static let `default` = ItemSort(column: .size, ascending: false)

    /// Clicking the current column reverses it; another column starts its own natural way.
    func clicking(_ other: Column) -> ItemSort {
        other == column ? ItemSort(column: column, ascending: !ascending) : ItemSort(column: other, ascending: other.startsAscending)
    }

    /// Items without a date go last either way round; ties fall back to the name, so the order never shuffles.
    func sorted(_ items: [SizedItem]) -> [SizedItem] {
        items.sorted { a, b in
            switch column {
            case .name:
                break
            case .modified:
                switch (a.modified, b.modified) {
                case let (x?, y?) where x != y: return ascending ? x < y : x > y
                case (.some, nil): return true
                case (nil, .some): return false
                default: break
                }
            case .size:
                if a.bytes != b.bytes { return ascending ? a.bytes < b.bytes : a.bytes > b.bytes }
            }
            let byName = a.name.localizedStandardCompare(b.name)
            if byName != .orderedSame {
                return column == .name && !ascending ? byName == .orderedDescending : byName == .orderedAscending
            }
            return a.url.path < b.url.path
        }
    }
}
