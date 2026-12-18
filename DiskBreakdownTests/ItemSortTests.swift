import Foundation
import Testing

struct ItemSortTests {
    private func item(_ name: String, _ bytes: Int64, daysAgo: Double?) -> SizedItem {
        SizedItem(url: URL(filePath: "/tmp/\(name)"), bytes: bytes, isDirectory: false,
                  modified: daysAgo.map { Date(timeIntervalSince1970: 1_800_000_000 - $0 * 86_400) })
    }

    private var items: [SizedItem] {
        [item("b.img", 5, daysAgo: 30), item("A.mp4", 9, daysAgo: 1), item("c.gguf", 5, daysAgo: nil), item("a10.log", 1, daysAgo: 400)]
    }

    private func names(_ sort: ItemSort) -> [String] { sort.sorted(items).map(\.name) }

    @Test func startsBiggestFirstWithTiesByName() {
        #expect(names(.default) == ["A.mp4", "b.img", "c.gguf", "a10.log"])
    }

    @Test func clickingTheSameColumnReverses() {
        let smallest = ItemSort.default.clicking(.size)
        #expect(smallest == ItemSort(column: .size, ascending: true))
        #expect(names(smallest) == ["a10.log", "b.img", "c.gguf", "A.mp4"])
    }

    @Test func datesStartNewestAndUndatedItemsStayLast() {
        let newest = ItemSort.default.clicking(.modified)
        #expect(names(newest) == ["A.mp4", "b.img", "a10.log", "c.gguf"])
        #expect(names(newest.clicking(.modified)) == ["a10.log", "b.img", "A.mp4", "c.gguf"])
    }

    @Test func namesSortLikeFinder() {
        let az = ItemSort.default.clicking(.name)
        #expect(az.ascending)
        #expect(names(az) == ["A.mp4", "a10.log", "b.img", "c.gguf"])
        #expect(names(az.clicking(.name)) == ["c.gguf", "b.img", "a10.log", "A.mp4"])
    }
}
