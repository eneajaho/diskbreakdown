import SwiftUI

struct TargetDetailView: View {
    @Environment(AppModel.self) private var model
    let target: CleanupTarget
    @State private var confirming = false
    @State private var working = false

    var body: some View {
        let state = model.state(target.id)
        VStack(alignment: .leading, spacing: 0) {
            header(state)
            Divider()
            if state.isScanning && state.items.isEmpty {
                ProgressView("Measuring…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if target.measureOnRequest && !model.measureRequested.contains(target.id) {
                ContentUnavailableView {
                    Label("Not measured yet", systemImage: "lock.shield")
                } description: {
                    Text("This folder belongs to another app. Measuring it makes macOS ask for permission, so DiskBreakdown waits until you ask.")
                } actions: {
                    Button("Measure") { model.measureOnRequest(target) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !state.exists {
                ContentUnavailableView("Nothing here", systemImage: "checkmark.circle",
                                       description: Text("This folder does not exist on this Mac."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.unreadable && state.items.isEmpty {
                FullDiskAccessNote().padding()
                Spacer()
            } else if state.items.isEmpty {
                ContentUnavailableView("Empty", systemImage: "checkmark.circle",
                                       description: Text("Nothing to clean here."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ItemList(items: state.items,
                         selected: target.action == .trashChildren ? state.selected : nil,
                         toggle: { model.toggle($0, in: target.id) },
                         // While git checks the ticked worktrees, the ticks are what is being checked: locked.
                         locked: model.checkingWorktrees,
                         showParent: target.relativePaths.contains { $0.hasSuffix("/*") },
                         note: target.id == "agent-worktrees" ? { model.worktreeNote($0) } : nil)
            }
        }
        // The empty states above don't fill the height by themselves: keep the header at the top.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle(target.title)
        .confirmationDialog(confirmTitle(state), isPresented: $confirming, titleVisibility: .visible) {
            Button(confirmButton, role: .destructive) {
                working = true
                Task {
                    if case .command(let command) = target.action { await model.run(command, for: target) }
                    working = false
                }
            }
        } message: {
            Text(target.consequence + " What it removes is deleted for good, with any apps and data on those devices: it doesn't go to the Trash and can't be put back.")
        }
    }

    private func header(_ state: TargetState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(ByteFormat.string(state.total)).font(.largeTitle.bold().monospacedDigit())
                SafetyBadge(safety: target.safety)
                Spacer()
                actionButtons(state)
            }
            Text(target.explanation)
            Text(target.consequence).foregroundStyle(.secondary)
            if let command = target.command {
                HStack {
                    Text(command).font(.callout.monospaced()).textSelection(.enabled)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                    Button("Copy command") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                    .controlSize(.small)
                    Text("The tool's own way to clean up; paste it in Terminal.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if target.action == .trashChildren, !state.items.isEmpty {
                HStack {
                    Button("Select all") { model.setAll(true, in: target.id) }
                    Button("Select none") { model.setAll(false, in: target.id) }
                    Text("\(state.selected.count) selected · \(ByteFormat.string(state.selectedBytes))")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .controlSize(.small)
                .disabled(model.checkingWorktrees)
            }
        }
        .padding(20)
    }

    @ViewBuilder
    private func actionButtons(_ state: TargetState) -> some View {
        switch target.action {
        case .trashChildren:
            Button {
                model.confirmTrash(for: target)
            } label: {
                Label("Move to Trash…", systemImage: "trash")
            }
            .buttonStyle(.borderedProminent)
            .disabled(state.selected.isEmpty || working || state.isScanning || model.checkingWorktrees)
        case .command(let command):
            Button {
                confirming = true
            } label: {
                Label("Remove unavailable simulators", systemImage: "trash")
            }
            .buttonStyle(.borderedProminent)
            .disabled(working || state.isScanning)
            .help(command.displayString)
        case .none:
            if target.id == "trash" {
                Button("Open Trash in Finder") { model.openTrash() }
            }
        }
        if working || model.checkingWorktrees { ProgressView().controlSize(.small) }
    }

    private func confirmTitle(_ state: TargetState) -> String {
        if case .command(let command) = target.action { return "Run “\(command.displayString)”?" }
        return ""
    }

    private var confirmButton: String { "Run" }
}

/// A list of measured items with optional checkboxes.
struct ItemList: View {
    @Environment(AppModel.self) private var model
    let items: [SizedItem]
    /// nil hides the checkboxes.
    let selected: Set<URL>?
    var toggle: (URL) -> Void = { _ in }
    /// The checkboxes show the ticks but can't be changed.
    var locked = false
    var showParent = false
    /// An extra line under an item's name; `warning` tints it.
    var note: ((SizedItem) -> (text: String, warning: Bool)?)? = nil

    @State private var sort = ItemSort.default

    var body: some View {
        List {
            Section {
                ForEach(sort.sorted(items)) { row($0) }
            } header: {
                header
            }
        }
    }

    /// Column titles that sort the list, lined up with the rows by the same hidden controls.
    private var header: some View {
        HStack(spacing: 10) {
            if selected != nil {
                Toggle(isOn: .constant(false)) { EmptyView() }.toggleStyle(.checkbox).labelsHidden().hidden()
            }
            Color.clear.frame(width: 20, height: 1)
            sortButton(.name).frame(maxWidth: .infinity, alignment: .leading)
            sortButton(.modified).frame(width: Self.dateWidth, alignment: .trailing)
            sortButton(.size).frame(width: Self.sizeWidth, alignment: .trailing)
            Image(systemName: "magnifyingglass").hidden()
        }
    }

    private func sortButton(_ column: ItemSort.Column) -> some View {
        let active = sort.column == column
        return Button {
            sort = sort.clicking(column)
        } label: {
            HStack(spacing: 3) {
                Text(column.rawValue)
                if active {
                    Image(systemName: sort.ascending ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                }
            }
            .font(.caption.weight(active ? .semibold : .regular))
            .foregroundStyle(active ? .primary : .secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Sort by \(column.rawValue.lowercased())")
        .accessibilityLabel("Sort by \(column.rawValue.lowercased())")
        .accessibilityValue(active ? (sort.ascending ? "ascending" : "descending") : "")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private static let dateWidth: CGFloat = 90
    private static let sizeWidth: CGFloat = 110

    private func row(_ item: SizedItem) -> some View {
        HStack(spacing: 10) {
            if let selected {
                Toggle(isOn: Binding(get: { selected.contains(item.url) }, set: { _ in toggle(item.url) })) {
                    EmptyView()
                }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(locked)
                .accessibilityLabel("Select \(item.name)")
            }
            Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                .resizable().frame(width: 20, height: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                if showParent {
                    Text(item.url.deletingLastPathComponent().path(percentEncoded: false)
                        .replacingOccurrences(of: model.home.path(percentEncoded: false), with: "~/"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
                if let line = note?(item) {
                    Label(line.text, systemImage: line.warning ? "exclamationmark.triangle.fill" : "checkmark.circle")
                        .font(.caption)
                        .foregroundStyle(line.warning ? Palette.reviewText : Palette.safeText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Group {
                if let modified = item.modified {
                    Text(modified, format: .dateTime.year().month().day())
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            .frame(width: Self.dateWidth, alignment: .trailing)
            SizeWithFrees(bytes: item.bytes, frees: item.frees)
                .frame(width: Self.sizeWidth, alignment: .trailing)
            Button {
                model.reveal(item.url)
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show \(item.name) in Finder")
        }
    }
}
