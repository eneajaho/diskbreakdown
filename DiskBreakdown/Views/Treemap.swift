import AppKit
import SwiftUI

/// The whole disk in one picture: every measured location inside its group, plus the space DiskBreakdown leaves alone
/// and the free space. Area is size; the tint is how safe it is to remove.
struct DiskTreemap: View {
    @Environment(AppModel.self) private var model
    let volume: VolumeStatus
    /// Also show the space DiskBreakdown leaves alone and the free space, so the picture is the whole disk.
    var includeEverything = true
    var select: (SidebarItem) -> Void
    @State private var hovered: String?

    private struct Block: Identifiable {
        let id: String
        let title: String
        let bytes: Int64
        let rect: CGRect
        let style: Style
        var target: CleanupTarget?
        var note: String
        /// For space DiskBreakdown does not clean: the folder a click opens in Finder.
        var reveal: URL?
    }

    private enum Style { case location(Safety), other, free, measuring }

    var body: some View {
        GeometryReader { proxy in
            let layout = blocks(in: CGRect(origin: .zero, size: proxy.size))
            ZStack(alignment: .topLeading) {
                ForEach(layout.labels, id: \.0) { label in
                    Text(label.1)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: max(0, label.2.width - 6), alignment: .leading)
                        .offset(x: label.2.minX + 4, y: label.2.minY + 1)
                        .accessibilityHidden(true)
                }
                ForEach(layout.blocks.filter { $0.rect.width >= 6 && $0.rect.height >= 6 }) { block in
                    blockView(block)
                        .frame(width: max(0, block.rect.width - 3), height: max(0, block.rect.height - 3))
                        .offset(x: block.rect.minX + 1.5, y: block.rect.minY + 1.5)
                }
            }
        }
        .frame(height: 320)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Disk map")
    }

    @ViewBuilder
    private func blockView(_ block: Block) -> some View {
        let showName = block.rect.width > 64 && block.rect.height > 30
        let big = block.rect.width > 150 && block.rect.height > 64
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button {
            if let target = block.target { select(.target(target.id)) } else if let reveal = block.reveal { NSWorkspace.shared.open(reveal) }
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                if showName {
                    Text(block.title)
                        .font((big ? Font.callout : .caption).weight(.semibold))
                        .foregroundStyle(nameColor(block.style))
                        .lineLimit(2)
                    Text(ByteFormat.string(block.bytes) + (big && !block.note.isEmpty ? " · " + block.note : ""))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(fill(block.style), in: shape)
            .overlay { shape.strokeBorder(stroke(block.style), lineWidth: 1) }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(block.target == nil && block.reveal == nil)
        .opacity(hovered == nil || hovered == block.id ? 1 : 0.72)
        .onHover { inside in
            withAnimation(.snappy(duration: 0.16)) { hovered = inside ? block.id : (hovered == block.id ? nil : hovered) }
        }
        .help("\(block.title): \(ByteFormat.string(block.bytes))" + (block.note.isEmpty ? "" : "\n\(block.note)")
              + (block.target == nil && block.reveal != nil ? "\nClick to open it in Finder." : ""))
        .accessibilityLabel("\(block.title), \(ByteFormat.string(block.bytes))" + (block.note.isEmpty ? "" : ", \(block.note)"))
    }

    // MARK: Layout

    private func blocks(in rect: CGRect) -> (blocks: [Block], labels: [(String, String, CGRect)]) {
        struct Top { let id: String; let title: String; let bytes: Int64; let members: [CleanupTarget] }
        var tops: [Top] = TargetGroup.allCases.compactMap { group in
            let members = model.targets.filter { $0.group == group && model.state($0.id).total > 0 }
            let bytes = members.reduce(0) { $0 + model.state($1.id).total }
            return bytes > 0 ? Top(id: group.rawValue, title: group.rawValue, bytes: bytes, members: members) : nil
        }
        let measured = tops.reduce(0) { $0 + $1.bytes }
        let other = max(0, volume.used - measured)
        if includeEverything, other > 0 { tops.append(Top(id: "other", title: Self.otherTitle, bytes: other, members: [])) }
        if includeEverything, volume.available > 0 { tops.append(Top(id: "free", title: "Free", bytes: volume.available, members: [])) }
        tops.sort { $0.bytes > $1.bytes }

        var blocks: [Block] = []
        var labels: [(String, String, CGRect)] = []
        let rects = Squarify.layout(tops.map { Double($0.bytes) }, in: rect)
        for (top, area) in zip(tops, rects) {
            switch top.id {
            case "other" where !model.pieceSizes.isEmpty:
                // The space DiskBreakdown does not clean, in pieces people recognise, plus what is left (macOS and the rest).
                var parts: [(id: String, title: String, bytes: Int64, note: String, reveal: URL?)] = model.pieces.compactMap { piece in
                    guard let size = model.pieceSizes[piece.id], size.bytes > 0 else { return nil }
                    let roots = piece.roots(home: model.home).filter { FileManager.default.fileExists(atPath: $0.path) }
                    return (piece.id, piece.title, size.bytes, piece.note + (size.partial ? " (some folders could not be read)" : ""),
                            piece.id == "hidden" ? model.home : roots.first)
                }
                let rest = top.bytes - parts.reduce(0) { $0 + $1.bytes }
                // APFS copies (clones), such as photos imported into Photos, share space but each reports its full size,
                // so the pieces can add up to more than the disk really uses for them.
                let overlap = -rest
                if rest > 0 {
                    parts.append(("system", "macOS and everything else", rest,
                                  model.isScanningAll ? "includes what is not measured yet" : "macOS itself, system data, the rest of your Library and other folders", nil))
                }
                parts.sort { $0.bytes > $1.bytes }
                let labelHeight: CGFloat = area.height > 60 && area.width > 70 ? 17 : 0
                if labelHeight > 0 {
                    var text = area.width > 170 ? "\(top.title) · \(ByteFormat.string(top.bytes))" : ByteFormat.string(top.bytes)
                    if overlap > 1_000_000_000, area.width > 420 {
                        text += " · \(ByteFormat.string(overlap))+ shared between copies"
                    }
                    labels.append((top.id, text, area))
                }
                let inner = CGRect(x: area.minX, y: area.minY + labelHeight, width: area.width, height: max(0, area.height - labelHeight))
                for (part, r) in zip(parts, Squarify.layout(parts.map { Double($0.bytes) }, in: inner)) {
                    blocks.append(Block(id: "piece-" + part.id, title: part.title, bytes: part.bytes, rect: r, style: .other,
                                        note: part.note, reveal: part.reveal))
                }
            case "other":
                blocks.append(Block(id: top.id, title: top.title, bytes: top.bytes, rect: area, style: .other,
                                    note: model.isScanningAll ? "includes what is not measured yet" : "DiskBreakdown leaves these alone"))
            case "free":
                let needed = Int64(Double(volume.total) * 0.15)
                blocks.append(Block(id: top.id, title: top.title, bytes: top.bytes, rect: area, style: .free,
                                    note: top.bytes < needed ? "macOS wants about \(ByteFormat.string(needed))" : ""))
            default:
                let labelHeight: CGFloat = area.height > 60 && area.width > 70 ? 17 : 0
                if labelHeight > 0 {
                    let text = area.width > 170 ? "\(top.title) · \(ByteFormat.string(top.bytes))" : ByteFormat.string(top.bytes)
                    labels.append((top.id, text, area))
                }
                let inner = CGRect(x: area.minX, y: area.minY + labelHeight, width: area.width,
                                   height: max(0, area.height - labelHeight))
                let members = top.members.sorted { model.state($0.id).total > model.state($1.id).total }
                let memberRects = Squarify.layout(members.map { Double(model.state($0.id).total) }, in: inner)
                for (target, r) in zip(members, memberRects) {
                    let s = model.state(target.id)
                    blocks.append(Block(id: target.id, title: target.title, bytes: s.total, rect: r,
                                        style: s.isScanning ? .measuring : .location(target.safety), target: target,
                                        note: [Ago.usage(model.lastChanged(target)),
                                               MagnitudeBars.differs(s.total, s.frees) ? "removing frees \(ByteFormat.string(s.frees))" : nil]
                                            .compactMap { $0 }.joined(separator: " · ")))
                }
            }
        }
        return (blocks, labels)
    }

    static let otherTitle = "Your files, apps and macOS"

    // MARK: Colours

    private func fill(_ style: Style) -> Color {
        switch style {
        case .location(let safety): Palette.tint(safety)
        case .other: Palette.otherTint
        case .free, .measuring: .clear
        }
    }

    private func stroke(_ style: Style) -> Color {
        switch style {
        case .location(let safety): Palette.bar(safety).opacity(0.45)
        case .other: Color.secondary.opacity(0.18)
        case .free, .measuring: Color.secondary.opacity(0.35)
        }
    }

    private func nameColor(_ style: Style) -> Color {
        switch style {
        case .location(let safety): Palette.text(safety)
        default: .primary
        }
    }
}
