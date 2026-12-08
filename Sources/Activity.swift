import AppKit
import UserNotifications

/// Küçültme sürerken Mac'in boşta uykuya geçmesini engeller; ekran kararabilir.
final class SleepGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var token: NSObjectProtocol?

    func begin() {
        lock.lock(); defer { lock.unlock() }
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                      reason: "Küçült dosya küçültüyor")
    }

    var isActive: Bool { lock.lock(); defer { lock.unlock() }; return token != nil }

    func end() {
        lock.lock(); defer { lock.unlock() }
        if let token { ProcessInfo.processInfo.endActivity(token) }
        token = nil
    }
}

enum Finish {
    /// İş bitince: uygulama öndeyse ses çalar, değilse sistem bildirimi gönderir.
    @MainActor
    static func announce(count: Int, saved: Int64) {
        NSApp.dockTile.badgeLabel = nil
        guard count > 0 else { return }
        guard !NSApp.isActive else { NSSound(named: "Glass")?.play(); return }
        NSApp.requestUserAttention(.informationalRequest)
        guard Bundle.main.bundleIdentifier != nil else {
            NSSound(named: "Glass")?.play()
            return
        }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else {
                DispatchQueue.main.async { NSSound(named: "Glass")?.play() }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "Küçültme bitti"
            content.body = saved > 0 ? "\(count) dosya, \(Format.bytes(saved)) kazanıldı" : "\(count) dosya işlendi"
            content.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    /// Dock simgesinde ortalama ilerleme; nil verilirse rozet kalkar.
    @MainActor
    static func badge(_ fraction: Double?) {
        NSApp.dockTile.badgeLabel = fraction.map { "%\(Int(($0 * 100).rounded()))" }
    }
}
