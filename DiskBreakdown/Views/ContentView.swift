import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var selection: SidebarItem? = .overview

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("Overview", systemImage: "internaldrive").tag(SidebarItem.overview)
                ForEach(TargetGroup.allCases, id: \.self) { group in
                    let members = model.targets.filter { $0.group == group }
                    if !members.isEmpty {
                        Section(group.rawValue) {
                            ForEach(members) { target in
                                SidebarRow(target: target, state: model.state(target.id))
                                    .tag(SidebarItem.target(target.id))
                            }
                        }
                    }
                }
                Section("Find") {
                    Label("Large files", systemImage: "doc.badge.ellipsis").tag(SidebarItem.largeFiles)
                    Label("Project build folders", systemImage: "folder.badge.gearshape").tag(SidebarItem.projects)
                    Label("Browse folders", systemImage: "folder").tag(SidebarItem.explorer)
                    Label("Duplicates", systemImage: "doc.on.doc").tag(SidebarItem.duplicates)
                    Label("App uninstaller", systemImage: "xmark.app").tag(SidebarItem.uninstaller)
                }
            }
            .navigationSplitViewColumnWidth(min: 250, ideal: 280)
        } detail: {
            Group {
                switch selection {
                case .overview, .none: OverviewView(select: { selection = $0 })
                case .target(let id):
                    if let target = model.targets.first(where: { $0.id == id }) {
                        TargetDetailView(target: target)
                    }
                case .largeFiles: LargeFilesView()
                case .projects: ProjectJunkView()
                case .explorer: ExplorerView(root: model.home)
                case .duplicates: DuplicatesView()
                case .uninstaller: UninstallerView()
                }
            }
            // A page may never ask for more than the window has: a too-tall minimum grows the split view past the
            // window, so the sidebar jumps and the top of the page can't be scrolled to.
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
            .toolbar {
                ToolbarItem(placement: .navigation) { ScanStatus() }
                ToolbarItem {
                    Button {
                        model.scanAll()
                    } label: {
                        Label("Scan again", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isScanningAll)
                    .help("Measure every location again (⌘R)")
                }
                ToolbarItem {
                    Button {
                        model.showQuickClean = true
                    } label: {
                        Label("Quick Clean · \(ByteFormat.string(model.quickCleanBytes))", systemImage: "sparkles")
                            .labelStyle(.titleAndIcon)
                            .monospacedDigit()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.quickCleanBytes == 0)
                    .help("Review and move every “Safe to remove” item to the Trash (⇧⌘K)")
                }
            }
        }
        .sheet(isPresented: Bindable(model).showQuickClean) { QuickCleanSheet() }
        .sheet(item: Bindable(model).pendingTrash) { TrashConfirmSheet(request: $0) }
        .overlay(alignment: .bottom) { MessageBanner() }
        #if DEBUG
        .onChange(of: model.snapshotPage) { _, page in
            if let page { selection = page }
        }
        #endif
    }
}

/// "Measuring 31 of 45 locations" while a scan runs, then when the numbers were measured.
struct ScanStatus: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.isScanningAll {
                HStack(spacing: 8) {
                    ProgressView(value: Double(model.scannedCount), total: Double(max(model.scanTotalCount, 1)))
                        .frame(width: 90)
                    Text("Measuring \(model.scannedCount) of \(model.scanTotalCount) locations")
                }
            } else if let date = model.lastScanDate {
                TimelineView(.periodic(from: .now, by: 30)) { _ in
                    Text("Measured \(date.formatted(.relative(presentation: .named)))" + took)
                }
                .help(model.lastScanReused > 0
                      ? "\(model.lastScanReused) unchanged folders were not read again: macOS's file-change journal showed nothing changed inside them."
                      : "Every folder was read.")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .padding(.leading, 4)
    }

    private var took: String {
        guard let duration = model.lastScanDuration else { return "" }
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return " · took " + (seconds < 10 ? seconds.formatted(.number.precision(.fractionLength(1))) : "\(Int(seconds.rounded()))") + " s"
    }
}

struct SidebarRow: View {
    let target: CleanupTarget
    let state: TargetState

    var body: some View {
        HStack {
            Label(target.title, systemImage: target.symbol)
                .lineLimit(1)
            Spacer()
            if state.isScanning {
                ProgressView().controlSize(.small)
            } else if state.exists {
                Text(ByteFormat.string(state.total))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

struct SafetyBadge: View {
    let safety: Safety

    var body: some View {
        Text(safety.title)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Palette.tint(safety), in: Capsule())
            .foregroundStyle(color)
    }

    private var color: Color { Palette.text(safety) }
}

struct MessageBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let message = model.lastMessage {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "info.circle.fill").foregroundStyle(.tint)
                Text(message).font(.callout).textSelection(.enabled)
                Spacer()
                if !model.lastTrashed.isEmpty {
                    Button("Put back") { Task { await model.putBack() } }
                }
                Button("Open Trash") { model.openTrash() }
                Button("Removal log") { openWindow(id: RemovalLogView.windowID) }
                    .help("Everything DiskBreakdown moved, skipped or put back, with the reasons")
                Button {
                    model.lastMessage = nil
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .padding()
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
