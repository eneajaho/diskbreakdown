import AppKit
import SwiftUI

#if DEBUG
/// Debug-only: `DiskBreakdown --export-snapshots <folder>` renders the main screens to PNG
/// (light and dark) and quits. Used to check the UI from the command line; Release builds ignore it.
/// `--window --pages` captures the Find pages at 1000×680 and 900×600 instead, with `layout.txt` beside them.
/// Duplicates is captured searching, with results (top and end), with its "Not worth removing" section open, and with
/// nothing worth removing (closed and open).
@MainActor
enum SnapshotExporter {
    static var requestedFolder: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--export-snapshots"), i + 1 < args.count else { return nil }
        return URL(filePath: args[i + 1], directoryHint: .isDirectory)
    }

    /// `--window`: capture the real window (AppKit controls included) instead of rendering views.
    static var capturesWindow: Bool { ProcessInfo.processInfo.arguments.contains("--window") }

    /// `--window --pages`: capture the Find pages (Duplicates searching and with results, Large files, Project
    /// build folders, App uninstaller, a location) at 1000×680 and at the 900×600 minimum, instead of the README set.
    static var capturesPages: Bool { ProcessInfo.processInfo.arguments.contains("--pages") }

    /// Renders from sample data (`AppModel.fillWithSampleData`) so no real folder is read and no
    /// macOS permission prompt can block an unattended run.
    static func run(model: AppModel, into folder: URL) async {
        if ProcessInfo.processInfo.arguments.contains("--real") {
            // Measure this Mac for real (read-only), then render.
            model.scanAll()
            try? await Task.sleep(for: .milliseconds(200))
            while model.isScanningAll { try? await Task.sleep(for: .milliseconds(250)) }
            model.scanProjects()
            try? await Task.sleep(for: .milliseconds(200))
            while model.projectScanning { try? await Task.sleep(for: .milliseconds(250)) }
        } else {
            model.fillWithSampleData()
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if capturesWindow {
            await captureWindows(model: model, into: folder)
            NSApp.terminate(nil)
            return
        }
        for scheme in [ColorScheme.light, .dark] {
            let suffix = scheme == .light ? "light" : "dark"
            render(OverviewContent(select: { _ in }), model: model, scheme: scheme,
                   to: folder.appending(path: "overview-\(suffix).png"))
            render(LargeFilesCharts(), model: model, scheme: scheme,
                   to: folder.appending(path: "large-files-charts-\(suffix).png"))
            if !model.projectJunk.isEmpty {
                render(ProjectCharts().padding(20), model: model, scheme: scheme,
                       to: folder.appending(path: "project-charts-\(suffix).png"))
            }
        }
        NSApp.terminate(nil)
    }

    /// Draws the app's own windows into images (no screen recording needed): the main window, then the
    /// Quick Clean confirmation sheet on top of it, in light and dark.
    private static func captureWindows(model: AppModel, into folder: URL) async {
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true })
                ?? NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 500 }) else { return }
        if capturesPages {
            await capturePages(model: model, window: window, into: folder)
            return
        }
        window.setContentSize(NSSize(width: 1240, height: 820))
        window.center()
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            try? await Task.sleep(for: .seconds(1.5))
            save(window, to: folder.appending(path: "window-\(name).png"))

            model.pendingTrash = model.trashRequest(quickClean: model.quickCleanPlan) {}
            try? await Task.sleep(for: .seconds(1.5))
            if let sheet = window.attachedSheet { save(sheet, to: folder.appending(path: "confirm-\(name).png")) }
            save(window, to: folder.appending(path: "window-confirm-\(name).png"))
            model.pendingTrash = nil
            try? await Task.sleep(for: .seconds(0.8))
        }
    }

    /// One capture per page and window size, dark (like Enea's Mac), plus a line of layout numbers per capture
    /// on stdout: the window, the smallest content size SwiftUI asks for, and the split view's column widths.
    private static func capturePages(model: AppModel, window: NSWindow, into folder: URL) async {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        let home = model.home
        let all = sampleDuplicateGroups(home: home) + sampleNotWorthGroups(home: home)
        let notWorth = sampleNotWorthGroups(home: home)
        // `toEnd`: the detail column's list is scrolled to its last row before the capture.
        let pages: [(name: String, page: SidebarItem, toEnd: Bool, prepare: @MainActor () -> Void)] = [
            ("duplicates-searching", .duplicates, false, {
                model.duplicates.showSample(groups: [], progress: .init(phase: .confirming, done: 1680, total: 2082))
            }),
            ("duplicates-results", .duplicates, false, {
                model.duplicates.showSample(groups: all, progress: nil)
            }),
            ("duplicates-results-end", .duplicates, true, {
                model.duplicates.showSample(groups: all, progress: nil)
            }),
            ("duplicates-expanded-end", .duplicates, true, {
                model.duplicates.showSample(groups: all, progress: nil, showsNotWorth: true)
            }),
            ("duplicates-none-worth", .duplicates, false, {
                model.duplicates.showSample(groups: notWorth, progress: nil)
            }),
            ("duplicates-none-worth-expanded", .duplicates, false, {
                model.duplicates.showSample(groups: notWorth, progress: nil, showsNotWorth: true)
            }),
            ("large-files", .largeFiles, false, {}),
            ("projects", .projects, false, {}),
            ("location", .target("downloads"), false, {}),
            ("uninstaller", .uninstaller, false, {
                let (app, leftovers) = sampleUninstall(home: home)
                model.uninstaller.showSample(app: app, leftovers: leftovers)
            }),
            // An app that can't be removed (here DiskBreakdown itself) shows a notice above the list.
            ("uninstaller-refused", .uninstaller, false, {
                let (sample, leftovers) = sampleUninstall(home: home)
                let app = InstalledApp(url: sample.url, name: sample.name, bundleID: Bundle.main.bundleIdentifier,
                                       version: sample.version, otherNames: [], bytes: sample.bytes, lastUsed: sample.lastUsed)
                let others = (1...40).map { i in
                    InstalledApp(url: URL(filePath: "/Applications/Sample App \(i).app"), name: "Sample App \(i)",
                                 bundleID: "com.example.sample-\(i)", version: "1.\(i)", otherNames: [],
                                 bytes: Int64(i) * 90_000_000, lastUsed: nil)
                }
                model.uninstaller.showSample(app: app, leftovers: leftovers, otherApps: others)
            }),
        ]
        var lines: [String] = []
        for size in [NSSize(width: 1000, height: 680), NSSize(width: 900, height: 600)] {
            for (name, page, toEnd, prepare) in pages {
                model.snapshotPage = nil
                prepare()
                model.snapshotPage = page
                window.setContentSize(size)
                try? await Task.sleep(for: .seconds(1.2))
                if toEnd {
                    // The list learns its rows' real heights as it scrolls, so the end moves: scroll a few times.
                    for _ in 0..<4 {
                        scrollDetailListToEnd(window)
                        try? await Task.sleep(for: .seconds(0.4))
                    }
                }
                let file = "\(name)-\(Int(size.width))x\(Int(size.height)).png"
                save(window, to: folder.appending(path: file))
                lines.append("\(file): " + layoutReport(window) + " · page min " + minimumSize(of: page, model: model))
            }
        }
        try? lines.joined(separator: "\n").appending("\n").write(to: folder.appending(path: "layout.txt"), atomically: true, encoding: .utf8)
        await auditLayouts(model: model, window: window, into: folder)
    }

    /// Every page in the smallest window, and every sheet and extra window measured on its own: the sizes SwiftUI
    /// asks for at a zero proposal. A page taller or wider than the smallest detail column, or a sheet taller than a
    /// laptop screen, is the bug where the window grows past the screen and the top can't be scrolled to.
    /// Lines that need a look start with "!!"; the report is audit.txt.
    private static func auditLayouts(model: AppModel, window: NSWindow, into folder: URL) async {
        let smallest = NSSize(width: 900, height: 600)
        // The detail column beside a 280 pt sidebar, under the toolbar.
        let detail = CGSize(width: smallest.width - 280, height: smallest.height - 52)
        var lines = ["detail column at the smallest window: \(Int(detail.width))×\(Int(detail.height))"]
        func measure(_ view: some View) -> (zero: CGSize, atWidth: (CGFloat) -> CGSize) {
            let host = NSHostingController(rootView: view.environment(model).tint(Palette.accentFill))
            return (host.sizeThatFits(in: .zero), { host.sizeThatFits(in: CGSize(width: $0, height: 0)) })
        }
        func text(_ s: CGSize) -> String { "\(Int(s.width))×\(Int(s.height))" }

        var pages: [(String, SidebarItem, AnyView)] = [
            ("overview", .overview, AnyView(OverviewView(select: { _ in }))),
            ("large-files", .largeFiles, AnyView(LargeFilesView())),
            ("projects", .projects, AnyView(ProjectJunkView())),
            ("explorer", .explorer, AnyView(ExplorerView(root: model.home))),
            ("duplicates", .duplicates, AnyView(DuplicatesView())),
            ("uninstaller", .uninstaller, AnyView(UninstallerView())),
        ]
        pages += model.targets.map { ("target \($0.id)", .target($0.id), AnyView(TargetDetailView(target: $0))) }
        for (name, page, view) in pages {
            let m = measure(view)
            // A page in a ScrollView or List reports a small minimum; one that doesn't fit the column is clipped now
            // (the detail column caps it), which hides its top or its controls.
            let bad = m.zero.width > detail.width || m.zero.height > detail.height
            model.snapshotPage = page
            window.setContentSize(smallest)
            try? await Task.sleep(for: .seconds(0.8))
            lines.append("\(bad ? "!! " : "")page \(name): min \(text(m.zero)), at \(Int(detail.width)) wide \(text(m.atWidth(detail.width))) · window: \(layoutReport(window))")
        }
        model.snapshotPage = nil

        // Every category page in each state it can be in, and the notices other pages show only sometimes.
        let saved = model.states
        let longText = String(repeating: "A long notice that keeps going so it wraps over several lines. ", count: 6)
        let targetStates: [(String, TargetState)] = [
            ("measuring", TargetState(isScanning: true, exists: true)),
            ("missing", TargetState(exists: false)),
            ("unreadable", TargetState(exists: true, unreadable: true)),
            ("empty", TargetState(exists: true)),
            ("partial", TargetState(total: 1, items: saved.values.first { !$0.items.isEmpty }?.items ?? [], exists: true,
                                    unreadable: true, partial: true)),
        ]
        for (stateName, state) in targetStates {
            for target in model.targets {
                model.states[target.id] = state
                let m = measure(TargetDetailView(target: target))
                let bad = m.zero.width > detail.width || m.zero.height > detail.height
                if bad || target.id == model.targets.first?.id {
                    lines.append("\(bad ? "!! " : "")page target \(target.id), \(stateName): min \(text(m.zero)), at \(Int(detail.width)) wide \(text(m.atWidth(detail.width)))")
                }
            }
            model.states = saved
        }
        // The same state in the real window, smallest size: what a Mac without Full Disk Access shows.
        if let target = model.targets.first(where: { $0.id == "ios-backups" }) ?? model.targets.first {
            model.states[target.id] = TargetState(exists: true, unreadable: true)
            model.snapshotPage = .target(target.id)
            window.setContentSize(smallest)
            try? await Task.sleep(for: .seconds(1.2))
            save(window, to: folder.appending(path: "unreadable-900x600.png"))
            lines.append("window, \(target.id) unreadable: \(layoutReport(window))")
            model.snapshotPage = nil
            model.states = saved
        }
        model.fullDiskAccessLikelyMissing = true
        model.snapshotPage = .overview
        window.setContentSize(smallest)
        try? await Task.sleep(for: .seconds(1.2))
        for _ in 0..<3 {
            scrollDetailListToEnd(window)
            try? await Task.sleep(for: .seconds(0.4))
        }
        save(window, to: folder.appending(path: "overview-note-900x600.png"))
        model.snapshotPage = nil
        model.fullDiskAccessLikelyMissing = false
        let notices: [(String, AnyView, () -> Void, () -> Void)] = [
            ("overview, Full Disk Access note", AnyView(OverviewView(select: { _ in })),
             { model.fullDiskAccessLikelyMissing = true }, { model.fullDiskAccessLikelyMissing = false }),
            ("uninstaller, hint", AnyView(UninstallerView()),
             { model.uninstaller.hint = longText }, { model.uninstaller.hint = nil }),
            ("duplicates, hint", AnyView(DuplicatesView()),
             { model.duplicates.hint = longText }, { model.duplicates.hint = nil }),
            ("whole window, status message", AnyView(ContentView()),
             { model.lastMessage = longText }, { model.lastMessage = nil }),
        ]
        for (name, view, show, hide) in notices {
            show()
            let m = measure(view)
            let bad = name.hasPrefix("whole") ? m.zero.height > smallest.height : (m.zero.width > detail.width || m.zero.height > detail.height)
            lines.append("\(bad ? "!! " : "")\(name): min \(text(m.zero)), at \(Int(detail.width)) wide \(text(m.atWidth(detail.width)))")
            hide()
        }

        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 870)
        let extras: [(String, AnyView, CGFloat)] = [
            ("sheet Quick Clean", AnyView(QuickCleanSheet()), 560),
            ("sheet confirm (Quick Clean plan)", AnyView(TrashConfirmSheet(request: model.trashRequest(quickClean: model.quickCleanPlan) {})), 640),
            ("window Removal Log", AnyView(RemovalLogView()), 620),
            ("menu bar panel", AnyView(MenuBarView(alert: LowSpaceAlert(check: { nil }))), 280),
        ] + model.targets.prefix(40).map { target in
            ("sheet confirm (\(target.id))", AnyView(TrashConfirmSheet(request: model.trashRequest(for: target))), 640)
        }
        // A 13-inch MacBook Air's usable height, so a sheet that fits here fits on any Mac.
        let limit = min(screen.height, 800)
        for (name, view, width) in extras {
            let m = measure(view)
            let bad = m.zero.height > limit || m.zero.width > width + 1
            lines.append("\(bad ? "!! " : "")\(name): min \(text(m.zero)), at \(Int(width)) wide \(text(m.atWidth(width)))")
        }
        try? lines.joined(separator: "\n").appending("\n").write(to: folder.appending(path: "audit.txt"), atomically: true, encoding: .utf8)
    }

    /// The smallest size the page's view accepts (SwiftUI's answer to a zero proposal), and its height at the
    /// width the detail column has beside a 280 pt sidebar.
    private static func minimumSize(of page: SidebarItem, model: AppModel) -> String {
        let view: AnyView = switch page {
        case .duplicates: AnyView(DuplicatesView())
        case .largeFiles: AnyView(LargeFilesView())
        case .projects: AnyView(ProjectJunkView())
        case .uninstaller: AnyView(UninstallerView())
        case .target(let id): AnyView(TargetDetailView(target: model.targets.first { $0.id == id }!))
        default: AnyView(EmptyView())
        }
        let host = NSHostingController(rootView: view.environment(model))
        let zero = host.sizeThatFits(in: .zero)
        let at720 = host.sizeThatFits(in: CGSize(width: 720, height: 0))
        return "\(Int(zero.width))×\(Int(zero.height)), at 720 wide \(Int(at720.width))×\(Int(at720.height))"
    }

    /// "window 1000×628 · content min 900×652 · columns 0,0 280×680 | 0,0 1000×680 · lists 280,152 720×528".
    private static func layoutReport(_ window: NSWindow) -> String {
        func size(_ s: NSSize) -> String { "\(Int(s.width))×\(Int(s.height))" }
        var parts = ["window \(size(window.contentLayoutRect.size))", "content min \(size(window.contentMinSize))"]
        func rect(_ r: NSRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))" }
        func scrollViews(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        func splitViews(in view: NSView) -> [NSSplitView] {
            (view as? NSSplitView).map { [$0] } ?? view.subviews.flatMap(splitViews)
        }
        if let root = window.contentView?.superview ?? window.contentView, let split = splitViews(in: root).first {
            let columns = split.arrangedSubviews.map { view in
                rect(view.frame) + (split.isSubviewCollapsed(view) || view.isHidden ? " (collapsed)" : "")
            }
            parts.append("columns " + columns.joined(separator: " | "))
            // The sidebar's list, in window coordinates: rows above the window's top read as an empty sidebar.
            if let sidebar = split.arrangedSubviews.first, let list = scrollViews(in: sidebar).first {
                var frame = list.convert(list.bounds, to: nil)
                frame.origin.y = window.frame.height - frame.maxY
                parts.append("sidebar list " + rect(frame))
            }
            // Scrolling lists in the detail column, in window coordinates (y from the top): a list taller than the
            // window, or starting above it, is a list whose top can't be scrolled to.
            if let detail = split.arrangedSubviews.last {
                let lists = scrollViews(in: detail).filter { $0.frame.height > 60 }.map { view in
                    var frame = view.convert(view.bounds, to: nil)
                    frame.origin.y = window.frame.height - frame.maxY
                    return rect(frame)
                }
                if !lists.isEmpty { parts.append("lists " + lists.joined(separator: ", ")) }
            }
        }
        return parts.joined(separator: " · ")
    }

    /// Scrolls the biggest scrolling list of the detail column to its last row.
    private static func scrollDetailListToEnd(_ window: NSWindow) {
        func scrollViews(in view: NSView) -> [NSScrollView] {
            (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrollViews)
        }
        guard let root = window.contentView?.superview ?? window.contentView,
              let list = scrollViews(in: root).max(by: { $0.frame.height * $0.frame.width < $1.frame.height * $1.frame.width }),
              let document = list.documentView else { return }
        let clip = list.contentView
        // Only down: the list starts under the sidebar, so its horizontal offset is not 0 and stays as it is.
        let y = document.isFlipped ? max(0, document.bounds.height - clip.bounds.height + list.contentInsets.bottom) : 0
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
        list.reflectScrolledClipView(clip)
    }

    /// Two groups that free almost nothing: a recording duplicated in Finder (an APFS clone, the copies share their
    /// blocks) and a video kept in two checkouts of one repository (never ticked). Nothing on disk is read.
    private static func sampleNotWorthGroups(home: URL) -> [DuplicateGroup] {
        let mb: Int64 = 1_000_000, day: TimeInterval = 86_400
        let samples: [(String, Int64, [String])] = [
            ("Keynote rehearsal recording 2026-11-30.mov", 2_300 * mb, [
                "Movies/Recordings",
                "Desktop/Recordings for the conference talk",
            ]),
            ("hero-background-loop-4k.mp4", 640 * mb, [
                "Developer/projects/website-redesign-2026/public/videos",
                "Developer/projects/website-redesign-2026-hero-worktree/public/videos",
                "Developer/projects/marketing-site/static/media",
            ]),
        ]
        return samples.enumerated().map { index, sample in
            let (name, bytes, folders) = sample
            let files = folders.enumerated().map { i, folder in
                DuplicateFile(path: home.appending(path: folder).appending(path: name).path(percentEncoded: false), bytes: bytes,
                              modified: .now.addingTimeInterval(-day * Double(10 * (i + 1) + index)), device: 1,
                              inode: UInt64(100 + index * 10 + i), privateBytes: index == 0 ? 48_000 : bytes, removable: true,
                              inRepository: folder.hasPrefix("Developer/projects"))
            }
            return DuplicateGroup(id: String(repeating: "\(index + 6)", count: 64), bytes: bytes, files: files)
        }
    }

    /// Six groups of three or four copies with long paths; nothing on disk is read.
    private static func sampleDuplicateGroups(home: URL) -> [DuplicateGroup] {
        let mb: Int64 = 1_000_000, day: TimeInterval = 86_400
        let samples: [(String, Int64, [String])] = [
            ("Family trip to the Dolomites, summer 2024 (4K master).mov", 4_200 * mb, [
                "Movies/Exports/2024/Family trip to the Dolomites",
                "Desktop/Old desktop items from the MacBook migration/Videos to sort later",
                "Documents/Backups/External drive copy 2025-03-14/Movies/Exports/2024",
                "Downloads/AirDrop from iPhone 15 Pro",
            ]),
            ("Xcode_26.1_Release_Candidate_with_extra_simulators.xip", 3_100 * mb, [
                "Downloads",
                "Documents/Installers/Developer tools/Apple/Xcode archives kept just in case",
                "Desktop/Temporary downloads moved off the desktop",
            ]),
            ("Quarterly board presentation - final final v7 (with speaker notes).key", 820 * mb, [
                "Documents/Work/Company/Board meetings/2026 Q3",
                "Documents/Work/Company/Board meetings/2026 Q3/Sent to the board",
                "Library-free copies/Work laptop handover/Documents/Board meetings",
            ]),
            ("ubuntu-24.04.2-desktop-amd64.iso", 6_100 * mb, [
                "Downloads",
                "VirtualMachines/Installers/Linux distributions/Ubuntu LTS releases",
                "Documents/Archive/2025/Old downloads folder before the clean-up",
                "Desktop/ISO images",
            ]),
            ("Wedding photos - full resolution export from Lightroom Classic.zip", 2_700 * mb, [
                "Pictures/Exports/Weddings/2025 Anna and Marco",
                "Downloads/WeTransfer downloads/Anna and Marco wedding photographer delivery",
                "Documents/Shared with family/Photos to print",
            ]),
            ("node-backup-before-upgrading-to-node-24-lts.tar.gz", 1_400 * mb, [
                "Developer/Backups/Tooling snapshots/Before Node 24",
                "Developer/projects/website-redesign-2026/backups",
                "Desktop/Backups",
                "Documents/Archive/Developer/Tooling",
            ]),
        ]
        return samples.enumerated().map { index, sample in
            let (name, bytes, folders) = sample
            let files = folders.enumerated().map { i, folder in
                DuplicateFile(path: home.appending(path: folder).appending(path: name).path(percentEncoded: false), bytes: bytes,
                              modified: .now.addingTimeInterval(-day * Double(30 * (i + 1) + index)), device: 1,
                              inode: UInt64(index * 10 + i + 1), privateBytes: i == 2 && index == 0 ? 0 : bytes, removable: true,
                              inRepository: folder.hasPrefix("Developer/projects"))
            }
            return DuplicateGroup(id: String(repeating: "\(index)", count: 64), bytes: bytes, files: files)
        }
    }

    /// An app that is not installed (its bundle path does not exist) with a few leftovers; nothing is read.
    private static func sampleUninstall(home: URL) -> (InstalledApp, [Leftover]) {
        let app = InstalledApp(url: URL(filePath: "/Applications/Sample Video Editor Pro.app"), name: "Sample Video Editor Pro",
                               bundleID: "com.example.sample-video-editor-pro", version: "12.4.1 (2026.11)", otherNames: [],
                               bytes: 2_400_000_000, lastUsed: .now.addingTimeInterval(-86_400 * 200))
        let library = home.appending(path: "Library")
        let leftovers: [Leftover] = [
            ("Application Support/com.example.sample-video-editor-pro", .applicationSupport, 1_800_000_000),
            ("Caches/com.example.sample-video-editor-pro", .caches, 640_000_000),
            ("Logs/Sample Video Editor Pro", .logs, 12_000_000),
            ("Saved Application State/com.example.sample-video-editor-pro.savedState", .savedState, 400_000),
        ].map { path, kind, bytes in
            Leftover(url: library.appending(path: path), kind: kind, match: .bundleID, bytes: bytes, isProtected: false)
        }
        return (app, leftovers)
    }

    private static func save(_ window: NSWindow, to url: URL) {
        guard let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    private static func render<V: View>(_ view: V, model: AppModel, scheme: ColorScheme, to url: URL) {
        let content = view
            .environment(model)
            .environment(\.colorScheme, scheme)
            .tint(Palette.accentFill)
            .frame(width: 880)
            .background(scheme == .dark ? Color(white: 0.12) : Color(white: 0.98))
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }
}
#endif

#if DEBUG
extension AppModel {
    /// Plausible numbers for previews and snapshots (sizes of a busy developer Mac).
    func fillWithSampleData() {
        let gb: Int64 = 1_000_000_000
        volume = VolumeStatus(total: 494 * gb, available: 29 * gb, availableForImportantUsage: 41 * gb)
        let sizes: [String: Int64] = [
            "xcode-derived-data": 3 * gb, "simulator-unavailable": 27 * gb, "device-support": 20 * gb,
            "npm-cache": 37 * gb, "yarn-cache": 26 * gb, "pnpm-store": 17 * gb, "pnpm-cache": 5 * gb,
            "jetbrains-cache": 26 * gb, "browser-test-cache": 8 * gb, "user-caches": 9 * gb, "logs": 1 * gb,
            "downloads": 26 * gb, "ios-backups": 12 * gb, "trash": 2 * gb, "homebrew-cache": 150_000_000,
        ]
        let names: [String: String] = [
            "xcode-derived-data": "MyApp-bxqzfhkdgtowyp", "simulator-unavailable": "5D2E8C41-0A7B-4F7E-9C11-3E2B6A9F0D44",
            "device-support": "iPhone17,1 26.1 (23B85)", "npm-cache": "content-v2", "yarn-cache": "v6", "pnpm-store": "v10",
            "pnpm-cache": "metadata-v1.3", "jetbrains-cache": "WebStorm2026.3", "browser-test-cache": "chromium-1200",
            "user-caches": "com.example.editor", "logs": "DiagnosticReports", "downloads": "Windows 11.utm",
            "ios-backups": "00008120-001A2B3C4D5E6F7A", "trash": "old-project", "homebrew-cache": "downloads",
        ]
        for target in targets {
            let bytes = sizes[target.id] ?? 0
            let root = target.roots(home: home).first ?? home
            let item = SizedItem(url: root.appending(path: names[target.id] ?? "sample"), bytes: bytes, isDirectory: true,
                                 modified: .now.addingTimeInterval(-86_400 * 90))
            states[target.id] = TargetState(total: bytes, items: [item], exists: true,
                                            selected: target.safety == .safe ? [item.url] : [])
        }
        pieceSizes = ["media": .init(bytes: 70 * gb), "documents": .init(bytes: 38 * gb), "hidden": .init(bytes: 34 * gb),
                      "app-data": .init(bytes: 41 * gb), "apps": .init(bytes: 33 * gb)]
        projectJunk = []
        worktreeStates = [:]
        freedTotal = 64 * gb
        freedCleanups = 3
        lastScanDate = .now.addingTimeInterval(-120)
        let day: TimeInterval = 86_400
        freedSince = .now.addingTimeInterval(-day * 21)
        history = (0..<30).map { i in
            let free = (64 - Double(i) * 1.2) * Double(gb)
            return UsageSample(date: .now.addingTimeInterval(-day * Double(29 - i)),
                               used: 494 * gb - Int64(free), available: Int64(free))
        }
        let files: [(String, Double, Double)] = [
            ("Screen Recording 2025-11-02.mov", 7.4, 330), ("Xcode_26.1.xip", 4.9, 300), ("ubuntu-24.04.iso", 3.2, 640),
            ("Product demo final.mp4", 2.6, 25), ("node-backup.tar.gz", 1.9, 120), ("Windows 11.utm", 23.0, 800),
            ("design-assets.zip", 1.4, 15), ("macOS Tahoe installer.dmg", 15.1, 200),
        ]
        largeFiles = files.map { name, size, ageDays in
            SizedItem(url: home.appending(path: "Downloads/\(name)"), bytes: Int64(size * Double(gb)), isDirectory: false,
                      modified: .now.addingTimeInterval(-day * ageDays))
        }.sorted { $0.bytes > $1.bytes }
    }
}
#endif
