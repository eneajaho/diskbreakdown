import SwiftUI

/// The removal log in its own window: every move, skip, failure and put-back, newest at the bottom,
/// with buttons to copy it (for a bug report) or show the file in Finder.
struct RemovalLogView: View {
    static let windowID = "removal-log"

    @Environment(AppModel.self) private var model
    @State private var lines: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Removal log").font(.title3.bold())
                    Text("Everything DiskBreakdown moved to the Trash, skipped, could not move or put back, with the reason. Paths in your home folder show as ~. File, project and app names stay, so read it through before you paste it anywhere public.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Copy") { copy() }
                    .disabled(lines.isEmpty)
                Button("Show in Finder") { reveal() }
                    .disabled(lines.isEmpty)
            }
            .padding(16)
            Divider()
            if lines.isEmpty {
                ContentUnavailableView("Nothing moved yet", systemImage: "list.bullet.rectangle",
                                       description: Text("Each time DiskBreakdown moves something to the Trash, it writes here what it moved, what it skipped and why."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                                Text(line)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(color(line))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .id(index)
                            }
                        }
                        .textSelection(.enabled)
                        .padding(16)
                    }
                    .onAppear { proxy.scrollTo(lines.count - 1, anchor: .bottom) }
                    .onChange(of: lines.count) { proxy.scrollTo(lines.count - 1, anchor: .bottom) }
                }
            }
        }
        .frame(minWidth: 620, minHeight: 360)
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: model.logRevision) { reload() }
    }

    private func reload() {
        lines = model.trashService.log?.tail() ?? []
    }

    /// Words, not just colour, carry the meaning (MOVED, SKIPPED, FAILED); colour only helps scanning.
    private func color(_ line: String) -> Color {
        if line.contains("  FAILED ") || line.contains("  NOT PUT BACK ") { return Palette.dangerText }
        if line.contains("  SKIPPED ") { return Palette.reviewText }
        if line.contains("  ---- ") || line.contains("  START ") || line.contains("  DONE ") { return .secondary }
        return .primary
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
    }

    private func reveal() {
        guard let file = model.trashService.log?.file else { return }
        NSWorkspace.shared.activateFileViewerSelecting([file])
    }
}

/// "Removal Log" in the Window menu (⌥⌘L).
struct RemovalLogCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Removal Log") { openWindow(id: RemovalLogView.windowID) }
            .keyboardShortcut("l", modifiers: [.command, .option])
    }
}
