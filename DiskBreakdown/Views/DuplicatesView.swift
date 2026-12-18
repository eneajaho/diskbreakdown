import AppKit
import SwiftUI

/// Files with identical contents in the home folder, one copy kept per group.
struct DuplicatesView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let duplicates = model.duplicates
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                // No `fixedSize` here: asked for its smallest size, a fixed-height text answers with its height at
                // zero width (thousands of points), and the split view then stretched the whole window to that.
                Text("Files with exactly the same contents, anywhere in your home folder. DiskBreakdown compares sizes first, then every byte (SHA-256), so files that only look alike are never listed. Left out: Library, the Trash, cloud folders, apps, Photos and other libraries, hidden folders (.git, ~/.npm…), and tool folders like node_modules, Pods, venv and Xcode build data, where removing one file can break something.")
                    .foregroundStyle(.secondary)
                    .layoutPriority(1)
                DuplicateFilters()
                HStack(spacing: 12) {
                    Button {
                        if duplicates.isSearching { duplicates.cancel() } else { duplicates.search(home: model.home) }
                    } label: {
                        // As wide as its longest title, so "Search" turning into "Stop" moves nothing.
                        ZStack {
                            Text("Search again").hidden().accessibilityHidden(true)
                            Text(duplicates.isSearching ? "Stop" : (duplicates.lastSearch == nil ? "Search" : "Search again"))
                        }
                    }
                    // Last in the row, so its title can grow with the numbers without moving anything else.
                    Button {
                        model.pendingTrash = duplicates.trashRequest(using: model)
                    } label: {
                        Label(moveTitle, systemImage: "trash")
                            .monospacedDigit()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(duplicates.selectedCount == 0 || duplicates.isSearching)
                    Spacer(minLength: 0)
                }
                StatusLine()
            }
            .padding(20)
            Divider()
            if duplicates.groups.isEmpty {
                emptyState
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(duplicates.groups) { group in
                        Section {
                            ForEach(group.files) { file in
                                DuplicateRow(file: file, group: group)
                            }
                        } header: {
                            GroupHeader(group: group)
                        }
                    }
                }
                .opacity(duplicates.isSearching ? 0.5 : 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .navigationTitle("Duplicates")
    }

    private var moveTitle: String {
        let count = model.duplicates.selectedCount
        return "Move \(count) cop\(count == 1 ? "y" : "ies") (\(ByteFormat.string(model.duplicates.selectedReclaimable))) to Trash"
    }

    @ViewBuilder private var emptyState: some View {
        let duplicates = model.duplicates
        if duplicates.isSearching {
            ContentUnavailableView {
                Label("Searching your home folder…", systemImage: "doc.on.doc")
            } description: {
                Text("Big folders take a minute. You can keep using DiskBreakdown meanwhile.")
            }
        } else if duplicates.lastSearch != nil {
            ContentUnavailableView("No duplicates of \(duplicates.minimumMB) MB or more", systemImage: "checkmark.circle",
                                   description: Text("Try a smaller size to look at more files."))
        } else {
            ContentUnavailableView("Choose a size and search", systemImage: "doc.on.doc",
                                   description: Text("Nothing is read until you search, and nothing moves until you confirm."))
        }
    }
}

/// The two choices of the search: one row when the column is wide enough, otherwise one per row with the labels in a
/// column. The choice depends only on the column's width (the pickers never change size), never on a click.
private struct DuplicateFilters: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text("At least")
                minimumPicker
                Text("Keep").padding(.leading, 12)
                keepPicker
            }
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("At least").gridColumnAlignment(.trailing)
                    minimumPicker
                }
                GridRow {
                    Text("Keep")
                    keepPicker
                }
            }
        }
    }

    private var minimumPicker: some View {
        @Bindable var duplicates = model.duplicates
        return Picker("At least", selection: $duplicates.minimumMB) {
            Text("1 MB").tag(1)
            Text("10 MB").tag(10)
            Text("100 MB").tag(100)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .disabled(duplicates.isSearching)
    }

    private var keepPicker: some View {
        @Bindable var duplicates = model.duplicates
        return Picker("Keep", selection: $duplicates.keepRule) {
            ForEach(DuplicateGroup.KeepRule.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .help("Which copy of each file stays where it is. You can change it per file below.")
    }
}

/// One line under the controls, always there so nothing below it moves: progress, a refusal, or the result.
private struct StatusLine: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let duplicates = model.duplicates
        HStack(spacing: 8) {
            if duplicates.isSearching {
                ProgressView().controlSize(.small)
            }
            Text(text)
                .foregroundStyle(duplicates.hint == nil ? .secondary : .primary)
                .monospacedDigit()
        }
        .font(.callout)
        .frame(minHeight: 20, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var text: String {
        let duplicates = model.duplicates
        if let hint = duplicates.hint { return hint }
        if let p = duplicates.progress {
            switch p.phase {
            case .listing: return "Listing files of \(duplicates.minimumMB) MB or more…"
            case .comparing: return "Comparing the start and end of \(p.done) of \(p.total) files with the same size…"
            case .confirming: return "Checking every byte of \(p.done) of \(p.total) likely duplicates…"
            }
        }
        guard duplicates.lastSearch != nil else { return " " }
        let groups = duplicates.groups.count
        let copies = duplicates.groups.reduce(0) { $0 + $1.files.count }
        return groups == 0 ? "No duplicates found."
            : "\(groups) file\(groups == 1 ? "" : "s") with duplicates, \(copies) copies in all · \(duplicates.selectedCount) ticked · \(ByteFormat.string(duplicates.selectedReclaimable)) to get back"
    }
}

private struct GroupHeader: View {
    @Environment(AppModel.self) private var model
    let group: DuplicateGroup

    var body: some View {
        let frees = model.duplicates.reclaimable(group)
        HStack(alignment: .firstTextBaseline) {
            Text(group.files[0].name)
                .font(.headline)
                .lineLimit(2)
            Text("\(group.files.count) copies · \(ByteFormat.string(group.bytes)) each")
                .foregroundStyle(.secondary)
            Spacer()
            Text(frees > 0 ? "Frees \(ByteFormat.string(frees))" : "Frees almost nothing")
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct DuplicateRow: View {
    @Environment(AppModel.self) private var model
    @ScaledMetric private var iconSize = 24
    let file: DuplicateFile
    let group: DuplicateGroup

    var body: some View {
        let duplicates = model.duplicates
        let selected = duplicates.isSelected(file, in: group)
        let folder = DisplayPath.folder(of: file.path, home: model.home)
        HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { selected }, set: { _ in duplicates.toggle(file, in: group) })) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!file.removable)
                .accessibilityLabel("Move the copy in \(folder) to the Trash")
            Image(nsImage: NSWorkspace.shared.icon(forFile: file.path))
                .resizable()
                .frame(width: iconSize, height: iconSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .lineLimit(2)
                Text(folder)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Text(details)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if selected {
                Button("Keep this") { duplicates.keepOnly(file, in: group) }
                    .help("Keep this copy and tick every other one")
                    .accessibilityLabel("Keep the copy in \(folder)")
            } else {
                Text("Keep")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.tint.opacity(0.15), in: Capsule())
                    .accessibilityLabel(file.removable ? "Kept" : "Kept, in a protected folder")
            }
            Button {
                model.reveal(file.url)
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show the copy in \(folder) in Finder")
        }
        .padding(.vertical, 2)
    }

    private var details: String {
        var parts = ["Modified \(file.modified.formatted(date: .abbreviated, time: .omitted)), \(file.modified.formatted(.relative(presentation: .named)))"]
        if !file.removable {
            parts.append("in a protected folder, so DiskBreakdown leaves it alone")
        } else if file.isClone {
            parts.append("APFS clone: it shares its space with another copy, so removing it frees almost nothing")
        }
        if file.removable, file.inRepository {
            parts.append("inside a code repository, so it isn't ticked: the project may need it where it is")
        }
        return parts.joined(separator: " · ")
    }
}

/// Paths as people read them: the home folder shown as "~".
enum DisplayPath {
    static func relative(_ path: String, home: URL) -> String {
        let homePath = home.path(percentEncoded: false)
        let prefix = homePath.hasSuffix("/") ? homePath : homePath + "/"
        if path + "/" == prefix { return "~" }
        return path.hasPrefix(prefix) ? "~/" + path.dropFirst(prefix.count) : path
    }

    /// The folder a file is in, relative to the home folder.
    static func folder(of path: String, home: URL) -> String {
        relative((path as NSString).deletingLastPathComponent, home: home)
    }
}
