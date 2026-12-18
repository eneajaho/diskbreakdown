import SwiftUI

struct LargeFilesView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let selectedBytes = model.largeFiles.filter { model.largeSelected.contains($0.url) }.reduce(0) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Single files bigger than the size you choose, anywhere in your home folder (Library included). These are your files: check each one before removing it.")
                    .foregroundStyle(.secondary)
                HStack {
                    Picker("At least", selection: $model.largeFileMinimumGB) {
                        Text("250 MB").tag(0.25)
                        Text("500 MB").tag(0.5)
                        Text("1 GB").tag(1.0)
                        Text("5 GB").tag(5.0)
                    }
                    .fixedSize()
                    Button(model.largeFilesScanning ? "Searching…" : "Search") { model.scanLargeFiles() }
                        .disabled(model.largeFilesScanning)
                    if model.largeFilesScanning { ProgressView().controlSize(.small) }
                    Spacer()
                    Text("\(model.largeSelected.count) selected · \(ByteFormat.string(selectedBytes))")
                        .foregroundStyle(.secondary).monospacedDigit()
                    Button {
                        model.pendingTrash = model.largeFilesTrashRequest()
                    } label: {
                        Label("Move to Trash…", systemImage: "trash")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.largeSelected.isEmpty)
                }
            }
            .padding(20)
            Divider()
            if model.largeFiles.isEmpty {
                ContentUnavailableView(model.largeFilesScanning ? "Searching your home folder…" : "Choose a size and search",
                                       systemImage: "doc.badge.ellipsis")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LargeFilesCharts().padding(20)
                Divider()
                ItemList(items: model.largeFiles, selected: model.largeSelected,
                         toggle: { url in
                             if model.largeSelected.contains(url) { model.largeSelected.remove(url) } else { model.largeSelected.insert(url) }
                         },
                         showParent: true)
            }
        }
        // A content-unavailable view doesn't fill the height by itself: without this the page sat in the middle.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle("Large files")
    }
}

/// The summary above the project folder list: size by kind and by age, with what removing really frees.
struct ProjectCharts: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                MagnitudeBars(title: "By kind", rows: Dictionary(grouping: model.projectJunk) { "\($0.rule.name) (\($0.rule.ecosystem))" }
                    .map { kind, folders in .init(id: kind, label: kind, bytes: folders.reduce(0) { $0 + $1.item.bytes },
                                                  count: folders.count, frees: folders.reduce(0) { $0 + $1.item.frees }) }
                    .sorted { $0.bytes > $1.bytes }.prefix(8).map { $0 }, unit: "folder")
                Text("Faint bar: size on disk. Solid bar: what removing frees. pnpm, Bun and .NET share files with their package stores, so removing those gives back less.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            MagnitudeBars(title: "By last change", rows: AgeBucket.allCases.map { bucket in
                let folders = model.projectJunk.filter { AgeBucket.of($0.item.lastChanged) == bucket }
                return .init(id: bucket.rawValue, label: bucket.rawValue, bytes: folders.reduce(0) { $0 + $1.item.bytes },
                             count: folders.count, frees: folders.reduce(0) { $0 + $1.item.frees })
            }, unit: "folder")
        }
    }
}

struct ProjectJunkView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let selectedBytes = model.projectJunk.filter { model.projectSelected.contains($0.id) }.reduce(0) { $0 + $1.item.frees }
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Folders a project can rebuild (node_modules, .venv, Pods, bin/obj, target, build, dist and about 70 more), each found only next to its own project file and, where possible, with the tool's own signature inside. Anything git tracks is never listed; generic names like build or dist are only marked safe when git ignores them.")
                    .foregroundStyle(.secondary)
                Text("Looking in: " + (model.projectRoots.isEmpty ? "no development folders found"
                                       : model.projectRoots.map { $0.path(percentEncoded: false).replacingOccurrences(of: model.home.path(percentEncoded: false), with: "~/") }.joined(separator: ", ")))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(model.projectScanning ? "Searching…" : "Search") { model.scanProjects() }
                        .disabled(model.projectScanning || model.projectRoots.isEmpty)
                    Button("Add folder…") { addRoot() }
                    if model.projectScanning { ProgressView().controlSize(.small) }
                    Spacer()
                    Text("\(model.projectSelected.count) selected · frees \(ByteFormat.string(selectedBytes))")
                        .foregroundStyle(.secondary).monospacedDigit()
                    Button {
                        model.pendingTrash = model.projectTrashRequest()
                    } label: {
                        Label("Move to Trash…", systemImage: "trash")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.projectSelected.isEmpty)
                }
            }
            .padding(20)
            Divider()
            if model.projectJunk.isEmpty {
                ContentUnavailableView(model.projectScanning ? "Searching projects…" : "Search your development folders",
                                       systemImage: "folder.badge.gearshape")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProjectCharts()
                .padding(20)
                Divider()
                ProjectFolderList()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle("Project build folders")
    }

    private func addRoot() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.home
        if panel.runModal() == .OK, let url = panel.url, !model.projectRoots.contains(url) {
            model.projectRoots.append(url)
        }
    }
}

/// Folder sizes, drill-down style. Read-only apart from "Show in Finder".
struct ExplorerView: View {
    @Environment(AppModel.self) private var model
    let root: URL
    @State private var path: [URL] = []
    @State private var items: [SizedItem] = []
    @State private var loading = false

    private var current: URL { path.last ?? root }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    _ = path.popLast()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .disabled(path.isEmpty)
                Text(current.path(percentEncoded: false)).lineLimit(1).truncationMode(.head).foregroundStyle(.secondary)
                Spacer()
                if loading { ProgressView().controlSize(.small); Text("Measuring…").foregroundStyle(.secondary) }
            }
            .padding(12)
            Divider()
            if !items.isEmpty {
                MagnitudeBars(title: "Biggest in \(current.lastPathComponent)",
                              rows: items.prefix(8).map { .init(id: $0.url.path, label: $0.name, bytes: $0.bytes) })
                    .padding(16)
                Divider()
            }
            let largest = max(1, items.first?.bytes ?? 1)
            List(items) { item in
                Button {
                    if item.isDirectory { path.append(item.url) }
                } label: {
                    HStack(spacing: 10) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                            .resizable().frame(width: 20, height: 20).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.name).lineLimit(1)
                            GeometryReader { proxy in
                                Capsule().fill(.tint.opacity(0.6))
                                    .frame(width: max(2, proxy.size.width * Double(item.bytes) / Double(largest)))
                            }
                            .frame(height: 4)
                        }
                        Text(ByteFormat.string(item.bytes)).monospacedDigit().frame(width: 90, alignment: .trailing)
                        if item.isDirectory { Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { Button("Show in Finder") { model.reveal(item.url) } }
            }
        }
        .navigationTitle("Browse folders")
        .task(id: current) {
            loading = true
            items = []
            items = await SizeScanner.children(of: current)
            loading = false
        }
    }
}

/// Age and kind breakdown of the large files found.
struct LargeFilesCharts: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .top, spacing: 24) {
            MagnitudeBars(title: "By age (last changed)", rows: AgeBucket.allCases.map { bucket in
                let files = model.largeFiles.filter { AgeBucket.of($0.modified) == bucket }
                return .init(id: bucket.rawValue, label: bucket.rawValue,
                             bytes: files.reduce(0) { $0 + $1.bytes }, count: files.count)
            })
            MagnitudeBars(title: "By kind", rows: FileKind.allCases.map { kind in
                let files = model.largeFiles.filter { FileKind.of($0.url) == kind }
                return .init(id: kind.rawValue, label: kind.rawValue,
                             bytes: files.reduce(0) { $0 + $1.bytes }, count: files.count)
            })
        }
    }
}

struct ProjectFolderList: View {
    @Environment(AppModel.self) private var model

    private func gitNote(_ status: GitInspector.Status) -> String {
        switch status {
        case .ignoredAndUntracked: "ignored by git"
        case .notInRepository: "not in git"
        case .unanswered: "git could not check it"
        case .untrackedNotIgnored, .tracked: "not ignored by git"
        }
    }

    var body: some View {
        @Bindable var model = model
        List(model.projectJunk) { folder in
            HStack(spacing: 10) {
                Toggle(isOn: Binding(get: { model.projectSelected.contains(folder.id) },
                                     set: { on in model.setProject(folder.id, selected: on) })) {
                    EmptyView()
                }
                .toggleStyle(.checkbox).labelsHidden()
                .accessibilityLabel("Select \(folder.item.name)")
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(folder.item.url.deletingLastPathComponent().lastPathComponent + "/" + folder.rule.name)
                            .lineLimit(1).truncationMode(.middle)
                        SafetyBadge(safety: folder.safety)
                        if folder.recentlyChanged {
                            Text("Changed minutes ago").font(.caption).foregroundStyle(.orange)
                        }
                    }
                    Text("\(folder.rule.ecosystem) · rebuild with \(folder.rule.regenerate)"
                         + " · " + gitNote(folder.git)
                         + (folder.rule.note.map { " · \($0)" } ?? ""))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Text(folder.item.url.deletingLastPathComponent().path(percentEncoded: false)
                        .replacingOccurrences(of: model.home.path(percentEncoded: false), with: "~/"))
                        .font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                }
                Spacer()
                SizeWithFrees(bytes: folder.item.bytes, frees: folder.item.frees).frame(width: 110, alignment: .trailing)
                Button {
                    model.reveal(folder.item.url)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.borderless).help("Show in Finder")
                .accessibilityLabel("Show \(folder.item.name) in Finder")
            }
        }
    }
}
