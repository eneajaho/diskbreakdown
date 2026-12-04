import SwiftUI

/// The last step before anything moves: every item a "Move to Trash" button would move, with its full
/// path, size and what removing it frees, grouped the way the page groups them. Nothing moves until
/// the user presses the button; Cancel and Escape leave everything where it is.
struct TrashConfirmSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let request: TrashRequest
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.bold())
                Text(request.consequence + " Everything goes to the Trash, so you can put it back until you empty it.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if request.warnings > 0 {
                Label("\(request.warnings) of them \(request.warnings == 1 ? "needs" : "need") a second look (uncommitted work, or reached through a link). Read the notes below before you move them.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Palette.reviewText)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Palette.reviewTint, in: RoundedRectangle(cornerRadius: 8))
            }
            List {
                ForEach(request.sections) { section in
                    if let title = section.title {
                        Section {
                            rows(section)
                        } header: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(title).font(.headline)
                                if let detail = section.detail {
                                    Text(detail).font(.caption).foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    } else {
                        rows(section)
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .frame(minHeight: 220, maxHeight: 440)
            HStack(spacing: 10) {
                Text("Each item is checked again right before it moves, and everything is written to the removal log.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(working)
                Button {
                    working = true
                    Task {
                        await request.perform()
                        working = false
                        dismiss()
                    }
                } label: {
                    Text("Move to Trash")
                        .opacity(working ? 0 : 1)
                        .overlay { if working { ProgressView().controlSize(.small) } }
                }
                .buttonStyle(.borderedProminent)
                .disabled(request.count == 0 || working)
            }
        }
        .padding(22)
        .frame(width: 640)
        .interactiveDismissDisabled(working)
    }

    private var title: String {
        let count = request.count == 1 ? "1 item" : "\(request.count) items"
        return "Move \(count) to the Trash? It frees \(ByteFormat.string(request.frees))."
    }

    @ViewBuilder private func rows(_ section: TrashRequest.Section) -> some View {
        ForEach(section.lines) { line in
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: line.isDirectory ? "folder" : "doc")
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(line.url.lastPathComponent).fontWeight(.semibold)
                    Text(shortPath(line.url.deletingLastPathComponent()))
                        .font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if let note = line.note {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                    if let warning = line.warning {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(Palette.reviewText)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(line.bytes.map { ByteFormat.string($0) } ?? "not measured")
                        .monospacedDigit()
                    if let bytes = line.bytes, let frees = line.frees, frees < bytes {
                        Text("frees \(ByteFormat.string(frees))")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
        }
    }

    private func shortPath(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        let home = model.home.path(percentEncoded: false)
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let homeTrimmed = home.hasSuffix("/") ? String(home.dropLast()) : home
        if trimmed == homeTrimmed { return "in ~" }
        if trimmed.hasPrefix(homeTrimmed + "/") { return "in ~" + trimmed.dropFirst(homeTrimmed.count) }
        return "in " + trimmed
    }
}
