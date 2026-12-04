import Charts
import SwiftUI

/// Part-to-whole of the whole disk: measured groups, the rest of the used space, and free space,
/// as one horizontal stacked bar with a labelled legend (identity never by colour alone).
struct DiskCompositionChart: View {
    struct Segment: Identifiable {
        let id: String
        let title: String
        let bytes: Int64
        let color: Color
    }

    let segments: [Segment]
    let total: Int64

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { proxy in
                HStack(spacing: 2) {
                    ForEach(segments) { segment in
                        let width = proxy.size.width * Double(segment.bytes) / Double(max(total, 1))
                        if width >= 1 {
                            UnevenRoundedRectangle(cornerRadii: radii(for: segment))
                                .fill(segment.color)
                                .frame(width: max(2, width - 2))
                                .help("\(segment.title): \(ByteFormat.string(segment.bytes))")
                        }
                    }
                }
            }
            .frame(height: 22)
            .accessibilityElement()
            .accessibilityLabel("Disk use")
            .accessibilityValue(segments.map { "\($0.title) \(ByteFormat.string($0.bytes))" }.joined(separator: ", "))

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(segments) { segment in
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 3).fill(segment.color).frame(width: 12, height: 12)
                        Text(segment.title).foregroundStyle(.secondary)
                        Text(ByteFormat.string(segment.bytes)).monospacedDigit()
                    }
                    .font(.callout)
                }
            }
        }
    }

    private func radii(for segment: Segment) -> RectangleCornerRadii {
        let first = segment.id == segments.first?.id
        let last = segment.id == segments.last?.id
        return RectangleCornerRadii(topLeading: first ? 4 : 0, bottomLeading: first ? 4 : 0,
                                    bottomTrailing: last ? 4 : 0, topTrailing: last ? 4 : 0)
    }
}

/// Hero numbers above the charts.
struct StatTile: View {
    let title: String
    let value: String
    var detail: String?
    var tint: Color = .primary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title.bold().monospacedDigit()).foregroundStyle(tint)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

/// Free space over time (single series, so no legend box; the title names it).
struct FreeSpaceHistoryChart: View {
    let samples: [UsageSample]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Free space over time").font(.headline)
            if samples.count < 2 {
                Text("DiskBreakdown records free space each time it scans. Come back after a few scans to see the trend.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Chart(samples) { sample in
                    AreaMark(x: .value("Date", sample.date), y: .value("Free", gigabytes(sample.available)))
                        .foregroundStyle(Palette.sequential.opacity(0.15))
                    LineMark(x: .value("Date", sample.date), y: .value("Free", gigabytes(sample.available)))
                        .foregroundStyle(Palette.sequential)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .interpolationMethod(.monotone)
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { value in
                        AxisGridLine().foregroundStyle(.quaternary)
                        AxisValueLabel { if let gb = value.as(Double.self) { Text("\(Int(gb)) GB") } }
                    }
                }
                .frame(height: 140)
                .accessibilityLabel("Free space over time")
            }
        }
    }

    private func gigabytes(_ bytes: Int64) -> Double { Double(bytes) / 1_000_000_000 }
}

/// Horizontal magnitude bars (single hue): label, bar, value. Rows with nothing in them are hidden.
struct MagnitudeBars: View {
    struct Row: Identifiable {
        let id: String
        let label: String
        let bytes: Int64
        var count: Int?
        /// What removing them frees, drawn as a darker bar inside the size bar when it is less.
        var frees: Int64? = nil
    }

    let title: String
    let rows: [Row]
    /// What `count` counts.
    var unit = "file"

    var body: some View {
        let visible = rows.filter { $0.bytes > 0 }
        let largest = max(1, visible.map(\.bytes).max() ?? 1)
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            if visible.isEmpty {
                Text("Nothing yet").font(.callout).foregroundStyle(.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
                ForEach(visible) { row in
                    GridRow {
                        Text(row.label).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: 90, maxWidth: 220, alignment: .leading)
                        GeometryReader { proxy in
                            let width = max(3, proxy.size.width * Double(row.bytes) / Double(largest))
                            ZStack(alignment: .leading) {
                                UnevenRoundedRectangle(cornerRadii: .init(bottomTrailing: 4, topTrailing: 4))
                                    .fill(Palette.sequential.opacity(row.frees == nil ? 1 : 0.35))
                                    .frame(width: width)
                                if let frees = row.frees {
                                    UnevenRoundedRectangle(cornerRadii: .init(bottomTrailing: 4, topTrailing: 4))
                                        .fill(Palette.sequential)
                                        .frame(width: max(frees > 0 ? 3 : 0, width * Double(frees) / Double(max(row.bytes, 1))))
                                }
                            }
                        }
                        .frame(height: 10)
                        let detail = [row.frees.flatMap { Self.differs(row.bytes, $0) ? "frees \(ByteFormat.string($0))" : nil },
                                      row.count.map { "\($0) \(unit)\($0 == 1 ? "" : "s")" }].compactMap { $0 }.joined(separator: " · ")
                        VStack(alignment: .trailing, spacing: 0) {
                            Text(ByteFormat.string(row.bytes)).font(.callout.monospacedDigit())
                            if !detail.isEmpty {
                                Text(detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        .fixedSize()
                        .gridColumnAlignment(.trailing)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}

extension MagnitudeBars {
    /// True when what removing frees is noticeably less than the size on disk.
    static func differs(_ bytes: Int64, _ frees: Int64) -> Bool {
        bytes - frees > 50_000_000 && Double(frees) < Double(bytes) * 0.9
    }
}

/// A size, with what removing it really frees underneath when that is noticeably less (shared APFS blocks).
struct SizeWithFrees: View {
    let bytes: Int64
    let frees: Int64

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Text(ByteFormat.string(bytes)).monospacedDigit()
            if MagnitudeBars.differs(bytes, frees) {
                Text("frees \(ByteFormat.string(frees))").font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
        }
        .help(MagnitudeBars.differs(bytes, frees)
              ? "\(ByteFormat.string(bytes)) on disk, but its files share space with copies elsewhere (a package store, the Photos library), so removing it gives back about \(ByteFormat.string(frees))."
              : "")
        .accessibilityElement(children: .combine)
    }
}
