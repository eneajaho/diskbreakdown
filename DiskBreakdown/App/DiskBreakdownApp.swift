import SwiftUI

@main
struct DiskBreakdownApp: App {
    @State private var model: AppModel
    private let alert: LowSpaceAlert

    init() {
        // A program DiskBreakdown runs (git, xcrun) may exit before reading all its input; writing to it then
        // must fail quietly instead of ending the app with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        let model = AppModel()
        _model = State(initialValue: model)
        alert = LowSpaceAlert {
            model.refreshVolume()
            return model.volume
        }
    }

    var body: some Scene {
        Window("DiskBreakdown", id: "main") {
            ContentView()
                .environment(model)
                .tint(Palette.accentFill)
                .frame(minWidth: 900, minHeight: 600)
                .task {
                    #if DEBUG
                    if let folder = SnapshotExporter.requestedFolder {
                        await SnapshotExporter.run(model: model, into: folder)
                        return
                    }
                    #endif
                    model.scanAll()
                    alert.start()
                }
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Scan Again") { model.scanAll() }
                    .keyboardShortcut("r")
                Button("Quick Clean…") { model.showQuickClean = true }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                    .disabled(model.quickCleanBytes == 0)
            }
            CommandGroup(before: .windowList) {
                RemovalLogCommand()
                Divider()
            }
        }

        Window("Removal Log", id: RemovalLogView.windowID) {
            RemovalLogView()
                .environment(model)
                .tint(Palette.accentFill)
        }
        .defaultSize(width: 820, height: 520)

        MenuBarExtra {
            MenuBarView(alert: alert)
                .environment(model)
                .tint(Palette.accentFill)
        } label: {
            MenuBarLabel().environment(model)
        }
        .menuBarExtraStyle(.window)
    }
}
