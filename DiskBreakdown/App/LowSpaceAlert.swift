import Foundation
import ServiceManagement
import UserNotifications

/// Watches free space while DiskBreakdown runs (it stays in the menu bar when its window is closed) and posts one
/// notification when the disk passes the threshold. It asks for notification permission only the first time
/// it has something to say, and repeats at most once a day while the disk stays full.
@MainActor
final class LowSpaceAlert {
    nonisolated static let enabledKey = "lowSpaceAlertEnabled"
    nonisolated static let lastAlertKey = "lowSpaceLastAlert"
    /// Alert when less than this share of the disk is free.
    nonisolated static let freeThreshold = LowSpacePolicy.freeThreshold

    private let defaults: UserDefaults
    private var timer: Timer?
    private let check: @MainActor () -> VolumeStatus?

    init(defaults: UserDefaults = .standard, check: @escaping @MainActor () -> VolumeStatus?) {
        self.defaults = defaults
        self.check = check
        defaults.register(defaults: [Self.enabledKey: true])
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Self.enabledKey) }
        set { defaults.set(newValue, forKey: Self.enabledKey) }
    }

    func start() {
        timer?.invalidate()
        let timer = Timer(timeInterval: 15 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        evaluate()
    }

    /// Decides whether to notify now. Public for the "scan finished" path.
    func evaluate(now: Date = .now) {
        guard isEnabled, let volume = check() else { return }
        let freeShare = Double(volume.available) / Double(max(volume.total, 1))
        guard LowSpacePolicy.shouldAlert(freeShare: freeShare, lastAlert: defaults.object(forKey: Self.lastAlertKey) as? Date, now: now) else {
            if freeShare >= Self.freeThreshold { defaults.removeObject(forKey: Self.lastAlertKey) }
            return
        }
        defaults.set(now, forKey: Self.lastAlertKey)
        post(volume: volume, freeShare: freeShare)
    }


    private func post(volume: VolumeStatus, freeShare: Double) {
        let center = UNUserNotificationCenter.current()
        let free = ByteFormat.string(volume.available)
        let percent = Int((freeShare * 100).rounded())
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = "Your Mac is almost full"
            content.body = "Only \(free) free (\(percent)%). macOS slows down and updates can fail. Open DiskBreakdown to see what is safe to clean."
            let request = UNNotificationRequest(identifier: "diskbreakdown.low-space", content: content, trigger: nil)
            try? await center.add(request)
        }
    }
}

/// "Open at login", so the menu bar item and the alert keep working after a restart.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    /// Returns an error message, or nil on success.
    static func set(_ on: Bool) -> String? {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            return nil
        } catch {
            return "Could not change Open at login: \(error.localizedDescription)"
        }
    }
}
