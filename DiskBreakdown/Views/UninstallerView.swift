import AppKit
import SwiftUI

/// Installed apps on the left; the chosen app and what it left in ~/Library on the right.
struct UninstallerView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 0) {
            AppListPane()
                .frame(minWidth: 260, idealWidth: 300, maxWidth: 360)
            Divider()
            Group {
                if let app = model.uninstaller.chosen {
                    AppDetailPane(app: app)
                } else {
                    ContentUnavailableView {
                        Label("Choose an app", systemImage: "xmark.app")
                    } description: {
                        Text("Pick an app on the left, or drop any app onto the list. DiskBreakdown shows what the app keeps in your Library (settings, caches, app data) and moves the app and those files to the Trash together.")
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("App uninstaller")
        .task {
            if !model.uninstaller.hasLoaded { model.uninstaller.loadApps(home: model.home) }
        }
    }
}

private struct AppListPane: View {
    @Environment(AppModel.self) private var model
    @State private var dropTargeted = false

    var body: some View {
        let uninstaller = model.uninstaller
        @Bindable var bindable = uninstaller
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Picker("Sort by", selection: $bindable.sortOrder) {
                    ForEach(UninstallerModel.SortOrder.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityLabel("Sort apps by")
                Button {
                    uninstaller.loadApps(home: model.home)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(uninstaller.isLoading)
                .help("Look for apps again")
                .accessibilityLabel("Look for apps again")
            }
            .padding(12)
            Divider()
            List(selection: Binding(get: { uninstaller.chosen?.id },
                                    set: { id in uninstaller.select(uninstaller.apps.first { $0.id == id }, home: model.home) })) {
                ForEach(uninstaller.sortedApps) { app in
                    AppRow(app: app).tag(app.id)
                }
            }
            .overlay {
                if uninstaller.apps.isEmpty {
                    if uninstaller.isLoading {
                        ProgressView("Looking in Applications…")
                    } else if uninstaller.hasLoaded {
                        Text("No apps found in /Applications or ~/Applications.").foregroundStyle(.secondary).padding()
                    }
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                urls.reduce(false) { found, url in uninstaller.add(url, home: model.home) || found }
            } isTargeted: { dropTargeted = $0 }
            Divider()
            Label(dropTargeted ? "Drop to check this app" : "Drop any app here to check it", systemImage: "arrow.down.app")
                .font(.callout)
                .foregroundStyle(dropTargeted ? .primary : .secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(dropTargeted ? AnyShapeStyle(.tint.opacity(0.15)) : AnyShapeStyle(.clear))
        }
    }
}

private struct AppRow: View {
    @Environment(AppModel.self) private var model
    @ScaledMetric private var iconSize = 28
    let app: InstalledApp

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path))
                .resizable()
                .frame(width: iconSize, height: iconSize)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).lineLimit(2)
                Text("\(app.bytes > 0 ? ByteFormat.string(app.bytes) : "Measuring…") · \(LastUsed.text(app.lastUsed))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct AppDetailPane: View {
    @Environment(AppModel.self) private var model
    @ScaledMetric private var iconSize = 56
    let app: InstalledApp

    var body: some View {
        let uninstaller = model.uninstaller
        let refusal = uninstaller.refusal(for: app)
        let installed = uninstaller.appIsInstalled(app)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 14) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path))
                    .resizable()
                    .frame(width: iconSize, height: iconSize)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(app.name).font(.title2.weight(.semibold))
                    Text([app.version.map { "Version \($0)" }, app.bundleID].compactMap { $0 }.joined(separator: " · "))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("\(ByteFormat.string(app.bytes)) · \(LastUsed.text(app.lastUsed)) · \(DisplayPath.relative(app.url.path, home: model.home))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Spacer()
            }
            .padding(20)

            if let refusal {
                NoticeBanner(systemImage: refusal.isRunning ? "exclamationmark.triangle" : "hand.raised", text: refusal.description) {
                    if refusal.isRunning {
                        Button("Check again") { uninstaller.refreshRunning() }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            } else if let hint = uninstaller.hint {
                NoticeBanner(systemImage: "info.circle", text: hint) {
                    Button("Show in Finder") { model.reveal(app.url) }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            Divider()

            List {
                Section("The app") {
                    AppItemRow(app: app, installed: installed, disabled: refusal != nil)
                }
                Section {
                    if uninstaller.leftoversLoading {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Looking in your Library…").foregroundStyle(.secondary)
                        }
                    } else if uninstaller.leftovers.isEmpty {
                        Text("Nothing found in your Library under this app's identifier or name.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(uninstaller.leftovers) { leftover in
                            LeftoverRow(leftover: leftover, disabled: refusal != nil)
                        }
                    }
                } header: {
                    Text("Left in your Library")
                } footer: {
                    Text("Found by the app's exact identifier (\(app.bundleID ?? "none")) or exact name. Items matched only by name start unticked: check they belong to this app. Settings, launch agents and shared group folders sit in folders DiskBreakdown never changes; remove those in Finder if you want them gone.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()
            // Two rows at every width: the summary, then the button, last, so its title can grow with the numbers
            // without moving anything or being cut short.
            VStack(alignment: .leading, spacing: 8) {
                Text(summary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button {
                    model.pendingTrash = model.uninstaller.trashRequest(using: model)
                } label: {
                    Label(actionTitle, systemImage: "trash")
                        .monospacedDigit()
                }
                .buttonStyle(.borderedProminent)
                .disabled(refusal != nil || itemCount == 0 || model.uninstaller.leftoversLoading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private var movesApp: Bool {
        model.uninstaller.includeApp && model.uninstaller.canMoveApp(app, home: model.home)
    }

    private var itemCount: Int { model.uninstaller.tickedLeftovers.count + (movesApp ? 1 : 0) }

    private var actionTitle: String {
        let count = model.uninstaller.tickedLeftovers.count
        let leftovers = "\(count) leftover\(count == 1 ? "" : "s")"
        let bytes = ByteFormat.string(model.uninstaller.plannedBytes(home: model.home))
        return movesApp ? "Move app and \(leftovers) (\(bytes)) to Trash" : "Move \(leftovers) (\(bytes)) to Trash"
    }

    private var summary: String {
        let unmeasured = model.uninstaller.tickedLeftovers.filter { $0.bytes == nil }.count
        var parts = ["\(itemCount) item\(itemCount == 1 ? "" : "s") ticked"]
        if unmeasured > 0 { parts.append("\(unmeasured) not measured yet") }
        if !movesApp, model.uninstaller.appIsInstalled(app) { parts.append("the app stays installed") }
        return parts.joined(separator: " · ")
    }
}

/// The app bundle's own row: a checkbox when DiskBreakdown can move it, otherwise what to do instead.
private struct AppItemRow: View {
    @Environment(AppModel.self) private var model
    let app: InstalledApp
    let installed: Bool
    let disabled: Bool

    var body: some View {
        let uninstaller = model.uninstaller
        @Bindable var bindable = uninstaller
        let canMove = uninstaller.canMoveApp(app, home: model.home)
        HStack(spacing: 10) {
            Toggle(isOn: $bindable.includeApp) { EmptyView() }
                .toggleStyle(.checkbox)
                .labelsHidden()
                .disabled(!canMove || disabled)
                .accessibilityLabel("Move \(app.name) to the Trash")
            VStack(alignment: .leading, spacing: 2) {
                Text("\(app.name).app")
                Text(note(canMove: canMove))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Text(installed ? ByteFormat.string(app.bytes) : "In the Trash")
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if installed {
                Button {
                    model.reveal(app.url)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .accessibilityLabel("Show \(app.name) in Finder")
            }
        }
    }

    private func note(canMove: Bool) -> String {
        if !installed { return "Moved to the Trash. Its leftovers below can still go." }
        if canMove { return "The app itself." }
        if app.needsFinderToMove {
            return "Installed by the App Store or an installer, so macOS needs your password to move it. Click Show in Finder and drag it to the Trash; DiskBreakdown can still move its leftovers once it is gone."
        }
        return "DiskBreakdown only moves apps from /Applications and ~/Applications. Drag this one to the Trash in Finder; its leftovers can still go here."
    }
}

private struct LeftoverRow: View {
    @Environment(AppModel.self) private var model
    let leftover: Leftover
    let disabled: Bool

    var body: some View {
        let uninstaller = model.uninstaller
        HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { uninstaller.ticked.contains(leftover.id) }, set: { _ in uninstaller.toggle(leftover) })) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .disabled(leftover.isProtected || disabled)
            .accessibilityLabel("Move \(leftover.kind.title), \(leftover.name), to the Trash")
            VStack(alignment: .leading, spacing: 2) {
                Text(leftover.kind.title)
                Text(DisplayPath.relative(leftover.url.path, home: model.home))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
                if let note {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            if let bytes = leftover.bytes {
                Text(ByteFormat.string(bytes)).monospacedDigit().foregroundStyle(.secondary)
            } else {
                Button("Measure") { uninstaller.measure(leftover) }
                    .help("Reads inside the app's private folder; macOS may ask whether DiskBreakdown may access other apps' data.")
            }
            if leftover.isProtected {
                Button("Remove in Finder") { model.reveal(leftover.url) }
                    .help("DiskBreakdown never changes this folder. Finder shows the item so you can drag it to the Trash yourself.")
            } else {
                Button {
                    model.reveal(leftover.url)
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .accessibilityLabel("Show \(leftover.name) in Finder")
            }
        }
    }

    private var note: String? {
        var parts: [String] = []
        if leftover.match == .name { parts.append("Matched by name: check it belongs to this app") }
        if leftover.isProtected { parts.append("In a folder DiskBreakdown never changes") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A soft tinted notice: icon, plain words, and one optional action.
private struct NoticeBanner<Actions: View>: View {
    let systemImage: String
    let text: String
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            // No vertical fixedSize: it makes SwiftUI measure the page's minimum at zero width, which grows the
            // window past the screen (the sidebar jumps and the top of the page can't be reached).
            Text(text)
                .layoutPriority(1)
            Spacer(minLength: 8)
            actions
        }
        .padding(12)
        .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
    }
}

private extension AppUninstaller.Refusal {
    var isRunning: Bool { if case .running = self { true } else { false } }
}

enum LastUsed {
    /// "Opened 3 months ago", or what Spotlight doesn't know.
    static func text(_ date: Date?) -> String {
        guard let date else { return "never opened, as far as Spotlight knows" }
        return "opened \(date.formatted(.relative(presentation: .named)))"
    }
}
