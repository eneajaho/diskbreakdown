import AppKit
import SwiftUI

/// The menu bar item's label: the DiskBreakdown ring, plus free space when the user wants it.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @AppStorage("menuBarShowsFreeSpace") private var showsFreeSpace = true

    var body: some View {
        HStack(spacing: 4) {
            Image(nsImage: Self.glyph)
            if showsFreeSpace, let volume = model.volume {
                Text(ByteFormat.string(volume.available)).monospacedDigit()
            }
        }
        .accessibilityLabel(model.volume.map { "DiskBreakdown, \(ByteFormat.string($0.available)) free" } ?? "DiskBreakdown")
    }

    static let glyph: NSImage = {
        if let image = NSImage(named: "MenuBarGlyph") {
            image.isTemplate = true
            image.size = NSSize(width: 16, height: 16)
            return image
        }
        return NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "DiskBreakdown") ?? NSImage()
    }()
}

/// The menu bar popover: free space at a glance, Quick Clean without hunting for the window, and the alert switch.
struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let alert: LowSpaceAlert
    @AppStorage("menuBarShowsFreeSpace") private var showsFreeSpace = true
    @AppStorage(LowSpaceAlert.enabledKey) private var alertOn = true
    @State private var openAtLogin = LoginItem.isEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let volume = model.volume {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Macintosh HD").font(.caption).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline) {
                        Text("\(ByteFormat.string(volume.available)) free").font(.title3.bold()).monospacedDigit()
                        Spacer()
                        Text("\(Int((volume.usedFraction * 100).rounded()))% full")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(volume.usedFraction > 0.9 ? Palette.dangerText : .secondary)
                    }
                    UsageMeter(fraction: volume.usedFraction)
                }
            }
            VStack(spacing: 4) {
                row("Safe to clean", model.isScanningAll && model.safeTotal == 0 ? "Measuring…" : ByteFormat.string(model.safeTotal))
                row("Freed so far", ByteFormat.string(model.freedTotal))
                if let date = model.lastScanDate {
                    row("Measured", date.formatted(.relative(presentation: .named)))
                }
            }
            Button {
                openMain()
                model.showQuickClean = true
            } label: {
                Label("Quick Clean…", systemImage: "sparkles").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(model.quickCleanBytes == 0)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Alert me below 10% free", isOn: $alertOn)
                    .onChange(of: alertOn) { _, on in if on { alert.evaluate() } }
                Toggle("Show free space in the menu bar", isOn: $showsFreeSpace)
                Toggle("Open at login", isOn: $openAtLogin)
                    .onChange(of: openAtLogin) { _, on in
                        if let error = LoginItem.set(on) {
                            model.lastMessage = error
                            openAtLogin = LoginItem.isEnabled
                        }
                    }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            Divider()
            HStack {
                Button("Open DiskBreakdown") { openMain() }
                    .keyboardShortcut("o")
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 280)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).fontWeight(.semibold).monospacedDigit()
        }
        .font(.callout)
    }

    private func openMain() {
        openWindow(id: "main")
        NSApp.activate()
    }
}
