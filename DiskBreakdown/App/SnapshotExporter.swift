import AppKit
import SwiftUI

#if DEBUG
/// Debug-only: `DiskBreakdown --export-snapshots <folder>` renders the main screens to PNG
/// (light and dark) and quits. Used to check the UI from the command line; Release builds ignore it.
@MainActor
enum SnapshotExporter {
    static var requestedFolder: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "--export-snapshots"), i + 1 < args.count else { return nil }
        return URL(filePath: args[i + 1], directoryHint: .isDirectory)
    }

    /// `--window`: capture the real window (AppKit controls included) instead of rendering views.
    static var capturesWindow: Bool { ProcessInfo.processInfo.arguments.contains("--window") }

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
