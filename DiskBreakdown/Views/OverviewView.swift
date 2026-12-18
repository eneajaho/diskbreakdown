import SwiftUI

struct OverviewView: View {
    var select: (SidebarItem) -> Void

    var body: some View {
        ScrollView {
            OverviewContent(select: select)
                .frame(maxWidth: .infinity)
        }
        .navigationTitle("Overview")
    }
}

/// The overview's content without the scroll view, so it can also be rendered to an image.
enum TreemapScope: String { case whole, cleanable }

struct OverviewContent: View {
    @Environment(AppModel.self) private var model
    var select: (SidebarItem) -> Void
    @AppStorage("treemapScope") private var treemapScope = TreemapScope.whole

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let volume = model.volume {
                DiskHeroCard(volume: volume)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center) {
                        Text(treemapScope == .whole ? "The whole disk" : "What DiskBreakdown can help with").font(.headline)
                        Spacer()
                        Text("Area is size. Click a block to open it.").font(.caption).foregroundStyle(.secondary)
                        Picker("Show", selection: $treemapScope) {
                            Text("Whole disk").tag(TreemapScope.whole)
                            Text("Cleanable only").tag(TreemapScope.cleanable)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    DiskTreemap(volume: volume, includeEverything: treemapScope == .whole, select: select)
                }
                .padding(16)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                KPIRow(volume: volume)
            }
            StartHereCard(select: select)
            if model.fullDiskAccessLikelyMissing { FullDiskAccessNote() }
            WhereTheSpaceIs(select: select)
            FreeSpaceHistoryChart(samples: model.history)
                .padding(16)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(22)
        .frame(maxWidth: 940, alignment: .leading)
    }
}

// MARK: Disk card

struct DiskHeroCard: View {
    @Environment(AppModel.self) private var model
    let volume: VolumeStatus

    var body: some View {
        let percent = Int((volume.usedFraction * 100).rounded())
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(volume.name).font(.headline)
                Pill(text: "\(percent)% full", color: fullnessText, tint: fullnessTint)
                Spacer()
                Text("\(ByteFormat.string(volume.used)) of \(ByteFormat.string(volume.total)) used")
                    .monospacedDigit().foregroundStyle(.secondary)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(ByteFormat.string(volume.available)).font(.system(size: 30, weight: .bold)).monospacedDigit()
                Text("free").font(.title3.weight(.medium)).foregroundStyle(.secondary)
            }
            SafetyBar(segments: segments, total: volume.total)
                .frame(height: 14)
            Legend(segments: segments)
            Text(takeaway).fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var segments: [SafetyBar.Segment] {
        // The same measure as the treemap, so "Your files, apps and macOS" agrees between the two.
        let safe = model.space(.safe), review = model.space(.review), elsewhere = model.space(.manual)
        let other = max(0, volume.used - safe - review - elsewhere)
        return [
            .init(id: "other", title: model.isScanningAll ? "\(DiskTreemap.otherTitle), not measured yet" : DiskTreemap.otherTitle,
                  bytes: other, color: Palette.otherBar),
            .init(id: "elsewhere", title: "Clean up elsewhere", bytes: elsewhere, color: Palette.elsewhereBar),
            .init(id: "review", title: "Worth reviewing", bytes: review, color: Palette.reviewBar),
            .init(id: "safe", title: "Safe to clean", bytes: safe, color: Palette.safeBar),
            .init(id: "free", title: "Free", bytes: volume.available, color: Palette.track),
        ]
    }

    /// One sentence that says what the numbers mean.
    private var takeaway: AttributedString {
        let quick = model.quickCleanBytes
        let after = volume.available + quick
        let afterPercent = Int((Double(after) / Double(max(volume.total, 1)) * 100).rounded())
        let comfortable = Double(after) / Double(max(volume.total, 1)) >= 0.15
        var text: AttributedString
        if quick > 1_000_000_000 {
            text = AttributedString("Quick Clean gets you to ")
            var bold = AttributedString("\(ByteFormat.string(after)) free (\(afterPercent)%)")
            bold.font = .body.bold()
            text += bold
            text += AttributedString(comfortable ? ", above the 15% macOS needs for updates." : ". Review your own files next to reach the 15% macOS needs.")
        } else if volume.usedFraction > 0.85 {
            text = AttributedString("The safe part is done. The rest is your own files: start with the biggest \"Review first\" location below.")
        } else {
            text = AttributedString("Plenty of room. DiskBreakdown keeps a history so you can see when space starts to go.")
        }
        if volume.purgeable > 1_000_000_000 {
            text += AttributedString(" macOS can also free \(ByteFormat.string(volume.purgeable)) of purgeable space by itself.")
        }
        return text
    }

    private var fullnessText: Color {
        volume.usedFraction > 0.9 ? Palette.dangerText : volume.usedFraction > 0.8 ? Palette.reviewText : Palette.safeText
    }

    private var fullnessTint: Color {
        volume.usedFraction > 0.9 ? Palette.dangerTint : volume.usedFraction > 0.8 ? Palette.reviewTint : Palette.safeTint
    }
}

/// A stacked part-of-whole bar.
struct SafetyBar: View {
    struct Segment: Identifiable {
        let id: String
        let title: String
        let bytes: Int64
        let color: Color
    }

    let segments: [Segment]
    let total: Int64

    var body: some View {
        GeometryReader { proxy in
            let visible = segments.filter { $0.bytes > 0 }
            let gaps = CGFloat(max(0, visible.count - 1)) * 2
            HStack(spacing: 2) {
                ForEach(visible) { segment in
                    Rectangle().fill(segment.color)
                        .frame(width: max(2, (proxy.size.width - gaps) * Double(segment.bytes) / Double(max(total, 1))))
                }
            }
            .frame(width: proxy.size.width, alignment: .leading)
            .clipShape(Capsule())
        }
        .accessibilityElement()
        .accessibilityLabel("Disk use")
        .accessibilityValue(segments.map { "\($0.title) \(ByteFormat.string($0.bytes))" }.joined(separator: ", "))
    }
}

struct Legend: View {
    let segments: [SafetyBar.Segment]

    var body: some View {
        FlowRow(spacing: 18, lineSpacing: 4) {
            ForEach(segments.filter { $0.bytes > 0 }) { segment in
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 3).fill(segment.color)
                        .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(.quaternary) }
                        .frame(width: 10, height: 10)
                    Text(segment.title).foregroundStyle(.secondary)
                    Text(ByteFormat.string(segment.bytes)).fontWeight(.semibold).monospacedDigit()
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// Lays children out left to right and wraps to a new line when the row is full.
struct FlowRow: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width {
                y += line + lineSpacing
                x = 0
                line = 0
            }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            line = max(line, size.height)
        }
        return CGSize(width: min(widest, width), height: y + line)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, line: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += line + lineSpacing
                x = bounds.minX
                line = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + spacing
            line = max(line, size.height)
        }
    }
}

struct Pill: View {
    let text: String
    let color: Color
    let tint: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(tint, in: Capsule())
    }
}

// MARK: KPI tiles

struct KPIRow: View {
    @Environment(AppModel.self) private var model
    let volume: VolumeStatus

    var body: some View {
        let needed = Double(volume.total) * 0.15
        let freeFraction = Double(volume.available) / Double(max(volume.total, 1))
        let low = Double(volume.available) < needed
        HStack(alignment: .top, spacing: 12) {
            KPITile(title: "Free now", value: ByteFormat.string(volume.available), valueColor: low ? Palette.dangerText : .primary,
                    context: low
                        ? bold("\(Int((freeFraction * 100).rounded()))% of the disk, ", "below the 15% macOS needs")
                        : bold("\(Int((freeFraction * 100).rounded()))% of the disk, ", "enough for updates")) {
                TargetMeter(value: Double(volume.available), target: needed, color: low ? Palette.dangerBar : Palette.safeBar)
            }
            KPITile(title: "Safe to clean", value: ByteFormat.string(model.safeTotal),
                    suffix: model.isScanningAll ? "so far" : nil,
                    context: safeContext) {
                TargetMeter(value: Double(model.safeTotal), target: nil,
                            max: Double(max(model.safeTotal + model.reviewTotal, 1)), color: Palette.safeBar)
            }
            KPITile(title: "Worth reviewing", value: ByteFormat.string(model.space(.review)),
                    context: bold("Your files, archives and backups: ", "you decide")) {
                ReviewDots(sizes: reviewSizes)
            }
            KPITile(title: "Freed so far", value: model.freedTotal > 0 ? ByteFormat.string(model.freedTotal) : "None yet",
                    context: freedContext) {
                CleanupDots(count: model.freedCleanups)
            }
        }
    }

    private var reviewSizes: [Int64] {
        model.targets.filter { $0.safety == .review }.map { model.state($0.id).total }
            .filter { $0 > 0 }.sorted(by: >)
    }

    /// Quick Clean may move less than the safe total (running apps' and Apple's caches are not ticked).
    private var safeContext: AttributedString {
        let quick = model.quickCleanBytes
        if !model.isScanningAll, model.safeTotal - quick > 1_000_000_000 {
            return bold("Quick Clean takes ", "\(ByteFormat.string(quick)) in one go") + AttributedString("; the rest has its own page.")
        }
        return bold("Caches and build data that ", "rebuild themselves")
    }

    private var freedContext: AttributedString {
        guard model.freedCleanups > 0 else { return AttributedString("Nothing yet. Quick Clean is a good first step.") }
        var since = ""
        if let date = model.freedSince { since = date.formatted(.dateTime.day().month(.abbreviated)) }
        return bold("Moved to the Trash in \(model.freedCleanups) cleanup\(model.freedCleanups == 1 ? "" : "s") ",
                    since.isEmpty ? "" : "since \(since)")
    }

    private func bold(_ plain: String, _ strong: String) -> AttributedString {
        var tail = AttributedString(strong)
        tail.font = .caption.weight(.semibold)
        tail.foregroundColor = .primary
        return AttributedString(plain) + tail
    }
}

/// A stat tile: label, big number, a plain-words context line, one small visual.
struct KPITile<Visual: View>: View {
    let title: String
    let value: String
    var valueColor: Color = .primary
    var suffix: String?
    let context: AttributedString
    @ViewBuilder var visual: Visual

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(value).font(.system(size: 24, weight: .bold)).monospacedDigit().foregroundStyle(valueColor)
                if let suffix { Text(suffix).font(.caption).foregroundStyle(.secondary) }
            }
            Text(context).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: .infinity, alignment: .top)
            visual.frame(height: 10).padding(.top, 6)
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// A thin progress bar, with an optional tick at a target value.
struct TargetMeter: View {
    let value: Double
    var target: Double?
    var max: Double?
    let color: Color

    var body: some View {
        GeometryReader { proxy in
            let scale = Swift.max(1, self.max ?? (target.map { $0 * 1.6 } ?? value))
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.track)
                Capsule().fill(color).frame(width: Swift.max(3, proxy.size.width * Swift.min(1, value / scale)))
                if let target {
                    Rectangle().fill(.secondary).frame(width: 2, height: 12)
                        .offset(x: proxy.size.width * Swift.min(1, target / scale) - 1)
                }
            }
            .frame(height: 6)
            .frame(maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }
}

/// One chip per "review first" location, width by size.
struct ReviewDots: View {
    let sizes: [Int64]

    var body: some View {
        GeometryReader { proxy in
            let total = Double(Swift.max(sizes.reduce(0, +), 1))
            HStack(spacing: 3) {
                ForEach(Array(sizes.prefix(8).enumerated()), id: \.offset) { _, size in
                    RoundedRectangle(cornerRadius: 2).fill(Palette.reviewBar)
                        .frame(width: Swift.max(4, (proxy.size.width - 24) * Double(size) / total), height: 8)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .accessibilityHidden(true)
    }
}

/// One dot per cleanup (up to 12).
struct CleanupDots: View {
    let count: Int

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<12, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2).fill(i < count ? Palette.safeBar : Palette.track).frame(width: 8, height: 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityHidden(true)
    }
}

// MARK: Start here

struct StartHereCard: View {
    @Environment(AppModel.self) private var model
    var select: (SidebarItem) -> Void

    var body: some View {
        if let target = model.startHere {
            let s = model.state(target.id)
            card(kicker: "Start here: the biggest safe win", kickerColor: Palette.safeText, tint: Palette.safeTint,
                 iconColor: Palette.safeBar, target: target,
                 title: "\(target.title), \(ByteFormat.string(s.selectedBytes))",
                 detail: [Ago.usage(model.lastChanged(target)).map { $0.prefix(1).uppercased() + $0.dropFirst() + "." }, target.consequence]
                    .compactMap { $0 }.joined(separator: " ")) {
                if let command = target.command {
                    Button { copy(command) } label: { Label("Copy command", systemImage: "doc.on.doc") }
                        .buttonStyle(.borderless)
                        .help("\(command): the tool's own way to clean up; paste it in Terminal")
                }
                Button("Show") { select(.target(target.id)) }
                Button("Move to Trash…") { model.pendingTrash = model.trashRequest(for: target) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.state(target.id).isScanning)
            }
        } else if let target = model.nextToReview, !model.isScanningAll {
            card(kicker: "Next step", kickerColor: Palette.reviewText, tint: Palette.reviewTint, iconColor: Palette.reviewBar,
                 target: target, title: "\(target.title), \(ByteFormat.string(model.state(target.id).total))",
                 detail: target.explanation + " " + target.consequence) {
                Button("Review \(target.title)") { select(.target(target.id)) }
            }
        }
    }

    private func card<Actions: View>(kicker: String, kickerColor: Color, tint: Color, iconColor: Color, target: CleanupTarget,
                                     title: String, detail: String, @ViewBuilder actions: () -> Actions) -> some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: target.symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.black.opacity(0.78))
                .frame(width: 40, height: 40)
                .background(iconColor, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(kicker).font(.caption.weight(.semibold)).foregroundStyle(kickerColor)
                Text(title).font(.title3.bold()).monospacedDigit()
                Text(detail).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) { actions() }
        }
        .padding(14)
        .background(tint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        model.lastMessage = "Copied “\(text)”. Paste it in Terminal."
    }
}

// MARK: Where the space is

struct WhereTheSpaceIs: View {
    @Environment(AppModel.self) private var model
    var select: (SidebarItem) -> Void
    @AppStorage("overviewGrouping") private var grouping = Grouping.group

    enum Grouping: String, CaseIterable { case group = "By group", size = "By size" }

    var body: some View {
        let visible = model.targets.filter { model.state($0.id).exists && (model.state($0.id).total > 0 || model.state($0.id).isScanning) }
        let largest = max(1, visible.map { model.state($0.id).total }.max() ?? 1)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Where the space is").font(.title3.bold())
                    Text(summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Picker("Show", selection: $grouping) {
                    ForEach(Grouping.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            switch grouping {
            case .group:
                ForEach(TargetGroup.allCases, id: \.self) { group in
                    let members = visible.filter { $0.group == group }.sorted { model.state($0.id).total > model.state($1.id).total }
                    if !members.isEmpty {
                        GroupBlock(group: group, members: members, largest: largest, select: select)
                    }
                }
            case .size:
                VStack(spacing: 0) {
                    let ranked = visible.sorted { model.state($0.id).total > model.state($1.id).total }
                    ForEach(Array(ranked.enumerated()), id: \.element.id) { index, target in
                        if index > 0 { Divider() }
                        LocationRow(target: target, largest: largest, select: select)
                    }
                }
                .background(.background.secondary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.quaternary) }
            }
        }
    }

    private var summary: String {
        if model.isScanningAll {
            return "Sizes appear as each location is measured. Totals so far."
        }
        return "DiskBreakdown found \(ByteFormat.string(model.cleanableTotal)) it can help with: \(ByteFormat.string(model.safeTotal)) safe and \(ByteFormat.string(model.reviewTotal)) to review. Nothing is deleted; everything goes to the Trash."
    }
}

struct GroupBlock: View {
    @Environment(AppModel.self) private var model
    let group: TargetGroup
    let members: [CleanupTarget]
    let largest: Int64
    var select: (SidebarItem) -> Void

    var body: some View {
        let parts: [(Safety, Int64)] = Safety.allCases.map { safety in
            (safety, members.filter { $0.safety == safety }.reduce(0) { $0 + model.state($1.id).total })
        }.filter { $0.1 > 0 }
        let total = parts.reduce(0) { $0 + $1.1 }
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(group.rawValue).font(.headline)
                    Text(parts.map { "\(ByteFormat.string($0.1)) \(words($0.0))" }.joined(separator: " · ")
                         + (members.contains { model.state($0.id).isScanning } ? " · still measuring" : ""))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                SafetyBar(segments: parts.map { .init(id: $0.0.rawValue, title: $0.0.title, bytes: $0.1, color: Palette.bar($0.0)) },
                          total: total)
                    .frame(width: 200, height: 6)
                Text(ByteFormat.string(total)).font(.headline).monospacedDigit().frame(width: 78, alignment: .trailing)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.background.secondary)
            ForEach(members) { target in
                Divider()
                LocationRow(target: target, largest: largest, select: select)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.quaternary) }
    }

    private func words(_ safety: Safety) -> String {
        switch safety {
        case .safe: "safe"
        case .review: "to review"
        case .manual: "clean up elsewhere"
        }
    }
}

struct LocationRow: View {
    @Environment(AppModel.self) private var model
    let target: CleanupTarget
    let largest: Int64
    var select: (SidebarItem) -> Void

    var body: some View {
        let state = model.state(target.id)
        Button { select(.target(target.id)) } label: {
            HStack(spacing: 12) {
                Image(systemName: target.symbol)
                    .font(.callout)
                    .foregroundStyle(Palette.text(target.safety))
                    .frame(width: 28, height: 28)
                    .background(Palette.tint(target.safety), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(target.title).fontWeight(.semibold)
                        SafetyBadge(safety: target.safety)
                    }
                    meta(state).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 12)
                GeometryReader { proxy in
                    Capsule().fill(Palette.track)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Palette.bar(target.safety))
                                .frame(width: max(3, proxy.size.width * Double(state.total) / Double(largest)))
                        }
                }
                .frame(width: 200, height: 6)
                .accessibilityHidden(true)
                Group {
                    if state.isScanning && state.total == 0 {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(ByteFormat.string(state.total)).fontWeight(.semibold).monospacedDigit()
                    }
                }
                .frame(width: 78, alignment: .trailing)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(target.title), \(ByteFormat.string(state.total)), \(target.safety.title)")
    }

    private func meta(_ state: TargetState) -> Text {
        if state.isScanning && state.items.isEmpty { return Text("Measuring…") }
        let count = state.items.count
        let fact = count == 1 ? "1 item" : "\(count) items"
        let partial = state.partial ? Text(" · some folders could not be read, so it may be more") : Text("")
        let frees = MagnitudeBars.differs(state.total, state.frees)
            ? Text(" · ") + Text("removing frees \(ByteFormat.string(state.frees))").foregroundStyle(.primary).fontWeight(.medium)
            : Text("")
        guard let usage = Ago.usage(model.lastChanged(target)) else { return Text(fact) + frees + partial }
        return Text("\(fact) · ") + Text(usage).foregroundStyle(.primary).fontWeight(.medium) + frees + partial
    }
}

// MARK: Notes

struct FullDiskAccessNote: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.shield").font(.title2).foregroundStyle(Palette.reviewText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Some folders could not be read").font(.headline)
                Text("macOS protects Mail, Messages, backups and a few other folders. To measure them, add DiskBreakdown in System Settings → Privacy & Security → Full Disk Access, then scan again. DiskBreakdown only reads sizes; it never opens your files.")
                    .font(.callout).foregroundStyle(.secondary)
                    // No vertical fixedSize: on a category page this note sits outside a scroll view, and it made
                    // the page ask for ~3,100 pt (measured at zero width), growing the window past the screen.
                    .layoutPriority(1)
                Button("Open Full Disk Access settings") { model.openFullDiskAccessSettings() }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.reviewTint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// A drawn capacity meter (renders the same in the app and in exported images).
struct UsageMeter: View {
    let fraction: Double

    var body: some View {
        GeometryReader { proxy in
            Capsule().fill(Palette.track)
                .overlay(alignment: .leading) {
                    Capsule().fill(color).frame(width: proxy.size.width * min(max(fraction, 0), 1))
                }
        }
        .frame(height: 8)
        .accessibilityElement()
        .accessibilityLabel("Disk used")
        .accessibilityValue("\(Int((fraction * 100).rounded())) percent")
    }

    private var color: Color {
        fraction > 0.9 ? Palette.dangerBar : fraction > 0.8 ? Palette.reviewBar : Palette.safeBar
    }
}
