import SwiftUI

/// The review step of Quick Clean: every "Safe to remove" location with what DiskBreakdown would move, each one
/// switchable, and what happens afterwards. Nothing moves until the user presses the button.
struct QuickCleanSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var excluded: Set<String> = []
    /// The item-by-item list shown before anything moves.
    @State private var confirm: TrashRequest?

    var body: some View {
        let plan = model.quickCleanPlan
        let chosen = plan.filter { !excluded.contains($0.id) }
        let bytes = chosen.reduce(0) { $0 + $1.bytes }
        let items = chosen.reduce(0) { $0 + $1.items.count }
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Quick Clean").font(.title2.bold())
                Text("Moves caches and build data that rebuild themselves to the Trash. They stay there until you empty it, so you can put anything back. Apple's own caches and those of running apps are left alone.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if plan.isEmpty {
                ContentUnavailableView("Nothing safe to clean right now", systemImage: "checkmark.circle",
                                       description: Text(model.isScanningAll ? "DiskBreakdown is still measuring. Try again in a moment." : "Every safe location is empty or nothing is ticked."))
                    .frame(minHeight: 160)
            } else {
                List {
                    ForEach(plan) { entry in
                        row(entry)
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: false))
                .frame(minHeight: 240, maxHeight: 380)
            }
            HStack(spacing: 10) {
                Text("Next you see every item before anything moves.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    confirm = model.trashRequest(quickClean: chosen) { model.showQuickClean = false }
                } label: {
                    Text(items == 0 ? "Review items…" : "Review \(items) item\(items == 1 ? "" : "s") (\(ByteFormat.string(bytes)))…")
                        .monospacedDigit()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(items == 0)
            }
        }
        .padding(22)
        .frame(width: 560)
        .sheet(item: $confirm) { TrashConfirmSheet(request: $0) }
    }

    private func row(_ entry: AppModel.QuickCleanEntry) -> some View {
        let on = !excluded.contains(entry.id)
        return Toggle(isOn: Binding(get: { on }, set: { value in
            if value { excluded.remove(entry.id) } else { excluded.insert(entry.id) }
        })) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.target.title).fontWeight(.semibold)
                    Text(detail(entry)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Text(ByteFormat.string(entry.bytes)).fontWeight(.semibold).monospacedDigit()
            }
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 3)
    }

    private func detail(_ entry: AppModel.QuickCleanEntry) -> String {
        let count = entry.items.count == 1 ? "1 item" : "\(entry.items.count) items"
        let usage = Ago.usage(entry.items.compactMap(\.lastChanged).max()).map { " · \($0)" } ?? ""
        return "\(count)\(usage). \(entry.target.consequence)"
    }
}
