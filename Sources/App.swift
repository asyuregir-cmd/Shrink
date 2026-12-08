import AppKit
import SwiftUI

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--cli") { CLI.run() }
        KucultApp.main()
    }
}

struct KucultApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = Store.shared

    var body: some Scene {
        Window("Küçült", id: "main") {
            ContentView().environmentObject(store)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Dosya Ekle…") { store.pickFiles() }.keyboardShortcut("o")
            }
        }
    }
}

private final class WindowCloseProxy: NSObject, NSWindowDelegate {
    nonisolated(unsafe) weak var upstream: NSWindowDelegate?
    @MainActor var shouldClose: @MainActor (NSWindow) -> Bool = { _ in true }

    @MainActor @objc func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard shouldClose(sender) else { return false }
        return upstream?.windowShouldClose?(sender) ?? true
    }

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == #selector(WindowCloseProxy.windowShouldClose(_:)) { return true }
        return super.responds(to: aSelector) || (upstream?.responds(to: aSelector) ?? false)
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if aSelector == #selector(WindowCloseProxy.windowShouldClose(_:)) { return self }
        if let upstream, upstream.responds(to: aSelector) { return upstream }
        return super.forwardingTarget(for: aSelector)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor private var confirmedTerminate = false
    @MainActor private var windowProxies: [ObjectIdentifier: WindowCloseProxy] = [:]
    @MainActor private var mainWindowObserver: NSObjectProtocol?

    func application(_ sender: NSApplication, open urls: [URL]) {
        Task { @MainActor in Store.shared.add(urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            if confirmedTerminate { return .terminateNow }
            let store = Store.shared
            guard store.running else { return .terminateNow }
            guard confirmStopWhileRunning() else { return .terminateCancel }
            confirmedTerminate = true
            store.stop()
            return .terminateNow
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            Store.shared.clearAllCaches()
        }
    }

    @MainActor
    private func confirmStopWhileRunning() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Küçültme sürüyor"
        alert.informativeText = "Çıkarsanız yarım kalan dosyalar kaydedilmez. Bitenler yerinde kalır."
        alert.addButton(withTitle: "Devam Et")
        alert.addButton(withTitle: "Çık")
        return alert.runModal() != .alertFirstButtonReturn
    }

    @MainActor
    private func attachCloseGuard(to window: NSWindow) {
        guard !(window is NSPanel), !(window.delegate is WindowCloseProxy) else { return }
        let proxy = WindowCloseProxy()
        proxy.upstream = window.delegate
        proxy.shouldClose = { [weak self] _ in
            guard let self else { return true }
            let store = Store.shared
            guard store.running else { return true }
            guard self.confirmStopWhileRunning() else { return false }
            self.confirmedTerminate = true
            store.stop()
            return true
        }
        window.delegate = proxy
        windowProxies[ObjectIdentifier(window)] = proxy
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            NSApp.windows.forEach { attachCloseGuard(to: $0) }
            mainWindowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main
            ) { [weak self] note in
                if let window = note.object as? NSWindow {
                    MainActor.assumeIsolated {
                        self?.attachCloseGuard(to: window)
                    }
                }
            }
        }

        #if TEST_HOOKS
        // Test için: KU_FILES (":" ile ayrılmış) eklenir, KU_AUTOSTART başlatır,
        // KU_ADD_LATER başlattıktan hemen sonra eklenir (çalışırken ekleme),
        // KU_SNAPSHOT verilirse iş bitince pencere PNG'ye kaydedilip çıkılır.
        let env = ProcessInfo.processInfo.environment
        Task { @MainActor in
            let store = Store.shared
            // Sınama kipi kullanıcının kayıtlı ayarlarından (örn. "yerine", seçilen klasör) etkilenmesin
            if env["KU_SNAPSHOT"] != nil {
                store.saveOptions = false
                store.options = Options()
            }
            if let json = env["KU_OPTS"],
               let dict = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
               let merged = Options.merged(dict, onto: store.options) {
                store.options = merged
            }
            if let files = env["KU_FILES"] {
                store.add(files.split(separator: ":").map { URL(fileURLWithPath: String($0)) })
            }
            try? await Task.sleep(for: .milliseconds(100))
            while store.adding != nil { try? await Task.sleep(for: .milliseconds(100)) }
            // Görüntüde tahminler görünsün diye, başlatılmayacaksa tahminlerin bitmesi beklenir
            if env["KU_AUTOSTART"] == nil, env["KU_SNAPSHOT"] != nil {
                try? await Task.sleep(for: .milliseconds(700))
                let limit = Date().addingTimeInterval(90)
                while store.estimating, Date() < limit { try? await Task.sleep(for: .milliseconds(200)) }
            }
            if env["KU_AUTOSTART"] != nil { store.start() }
            if let later = env["KU_ADD_LATER"] {
                store.add([URL(fileURLWithPath: later)])
                // Başlatılmadıysa sonradan eklenenin tahmini de beklenir
                if env["KU_AUTOSTART"] == nil {
                    try? await Task.sleep(for: .milliseconds(300))
                    while store.adding != nil { try? await Task.sleep(for: .milliseconds(100)) }
                    try? await Task.sleep(for: .milliseconds(700))
                    while store.estimating { try? await Task.sleep(for: .milliseconds(200)) }
                }
            }
            guard let snap = env["KU_SNAPSHOT"] else { return }
            try? await Task.sleep(for: .seconds(1))
            // Çalıştırma ile tarama arka arkaya başlayabildiği için ikisinin de bir süre durgun kalması beklenir
            var quiet = 0
            while quiet < 5 {
                try? await Task.sleep(for: .milliseconds(300))
                quiet = (store.running || store.adding != nil) ? 0 : quiet + 1
            }
            // Yeniden küçültme sırası sınaması: her öğe bir ayar değişikliği, ardından bütün işler yeniden küçültülür
            if let seq = env["KU_RERUN_SEQ"],
               let steps = (try? JSONSerialization.jsonObject(with: Data(seq.utf8))) as? [[String: Any]] {
                for step in steps {
                    if let merged = Options.merged(step, onto: store.options) { store.options = merged }
                    store.jobs.forEach { store.rerun($0) }
                    store.start()
                    try? await Task.sleep(for: .seconds(1))
                    quiet = 0
                    while quiet < 5 {
                        try? await Task.sleep(for: .milliseconds(300))
                        quiet = (store.running || store.adding != nil) ? 0 : quiet + 1
                    }
                }
            }
            if env["KU_DELETE_ORIGINAL"] != nil {
                for job in store.jobs { try? FileManager.default.removeItem(at: job.source) }
            }
            for job in store.jobs { print("KU_RERUN_NEDEN=\(store.rerunUnavailableReason(job) ?? "-")") }
            // Yeniden küçültme sınaması: bitenler verilen düzeyle orijinalden yeniden küçültülür
            if let name = env["KU_RERUN_LEVEL"],
               let level = ["hafif": Level.light, "dengeli": .balanced, "guclu": .strong][name] {
                store.options = Options.preset(level, keeping: store.options)
                store.jobs.forEach { store.rerun($0) }
                store.start()
                try? await Task.sleep(for: .seconds(1))
                quiet = 0
                while quiet < 5 {
                    try? await Task.sleep(for: .milliseconds(300))
                    quiet = (store.running || store.adding != nil) ? 0 : quiet + 1
                }
            }
            for job in store.jobs {
                print("KU_OUT=\(job.lastOutput?.lastPathComponent ?? "-")")
                print("KU_TRASHED=\(job.trashedOriginal?.path ?? "-")")
            }
            store.trashLog.forEach { print("KU_COP=\($0.path)") }
            print("KU_TAHMIN_SAYISI=\(store.estimateRuns)")
            print("KU_JOBS=\(store.jobs.count)")
            print("KU_WAITING=\(store.jobs.filter { $0.state == .waiting }.count)")
            print("KU_SLEEP=\(store.sleepBlocked ? 1 : 0)")
            fflush(stdout)
            if let view = NSApp.windows.first(where: { $0.isVisible })?.contentView,
               let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: snap))
            }
            NSApp.terminate(nil)
        }
        #endif
    }
}

/// `kucult --cli [--level hafif|dengeli|guclu] [--opts '{"videoCodec":"h264"}'] dosya...`
enum CLI {
    static func run() -> Never {
        var args = Array(CommandLine.arguments.dropFirst())
        args.removeAll { $0 == "--cli" }
        var level = Level.balanced
        var overrides: [String: Any] = [:]
        var files: [URL] = []
        var describe = false
        var printJSON = false
        var savedJSON: String?
        var estimateOnly = false
        var cancelAfter: Double?
        var i = 0
        func nextValue(for flag: String) -> String {
            guard i + 1 < args.count else {
                FileHandle.standardError.write(Data("Hata: \(flag) için değer bekleniyor\n".utf8))
                exit(2)
            }
            i += 1
            return args[i]
        }
        while i < args.count {
            switch args[i] {
            case "--level":
                let val = nextValue(for: "--level")
                level = ["hafif": .light, "dengeli": .balanced, "guclu": .strong][val] ?? .balanced
            case "--tanimla":
                describe = true
            case "--ayar-json":
                // Seçilen düzeyin ayarlarını JSON olarak yazar (test.sh için)
                printJSON = true
            case "--kayitli":
                // Uygulama açılışındaki gibi kayıtlı ayar JSON'unu yükler (test.sh için)
                savedJSON = nextValue(for: "--kayitli")
            case "--tahmin":
                estimateOnly = true
            case "--iptal":
                // Tahmini verilen saniye sonra iptal eder (test.sh için)
                cancelAfter = Double(nextValue(for: "--iptal"))
            case "--kalite":
                // Kayıtlı bir kalite değerinin hangi basamağa yuvarlandığını yazar (test.sh için)
                let val = nextValue(for: "--kalite")
                print("kalite=\(VideoQualityStep.nearest(Double(val) ?? 0).title)")
                exit(0)
            case "--opts":
                let val = nextValue(for: "--opts")
                overrides = (try? JSONSerialization.jsonObject(with: Data(val.utf8))) as? [String: Any] ?? [:]
            default:
                files.append(URL(fileURLWithPath: args[i]))
            }
            i += 1
        }
        var options = Options.preset(level)
        if !overrides.isEmpty {
            if let merged = Options.merged(overrides, onto: options) {
                options = merged
            } else {
                print("Uyarı: --opts okunamadı, varsayılanlar kullanılıyor")
            }
        }

        // Dosya işlemeden ayarların hangi düzeye karşılık geldiğini yazar (test.sh için)
        if let json = savedJSON, let dict = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
           let loaded = Options.loadSaved(dict) {
            options = loaded
        }
        if printJSON, let data = try? JSONEncoder().encode(options) { print(String(decoding: data, as: UTF8.self)); exit(0) }
        if describe { print("duzey=\(options.levelTitle)"); exit(0) }

        let done = DispatchSemaphore(value: 0)
        let finalOptions = options
        let sleepGuard = SleepGuard()
        sleepGuard.begin()
        Task.detached {
            for url in files {
                guard let kind = Kind.of(url) else { print("ATLANDI\t\(url.lastPathComponent)\tdesteklenmiyor"); continue }
                if estimateOnly {
                    do {
                        let flag = CancelFlag()
                        if let delay = cancelAfter {
                            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { flag.set() }
                        }
                        let e = try await Engine.estimate(url, kind: kind, options: finalOptions, cancel: flag)
                        let label = e.label(sourceSize: Engine.fileSize(url), kind: kind, options: finalOptions)
                        print("TAHMIN\t\(url.lastPathComponent)\t\(e.bytes)\t\(e.note ?? "-")\t\(label)")
                    } catch is CancellationError {
                        print("TAHMIN\t\(url.lastPathComponent)\t-\tiptal")
                    } catch {
                        print("TAHMIN\t\(url.lastPathComponent)\t-\t\((error as? Skipped)?.reason ?? error.localizedDescription)")
                    }
                    continue
                }
                // Satır biçimi test.sh tarafından okunur; değiştirirken onu da güncelle
                let start = Date()
                let before = Engine.fileSize(url)
                do {
                    let outcome = try await Engine.process(url, kind: kind, options: finalOptions, cancel: CancelFlag()) { _ in }
                    let after = Engine.fileSize(outcome.url)
                    var line = String(format: "%@\t%@\t%@ → %@\t%%%.0f\t%.1f sn\t%@", outcome.warning ? "UYARI" : "TAMAM",
                                      url.lastPathComponent, Format.bytes(before), Format.bytes(after),
                                      (1 - Double(after) / Double(max(before, 1))) * 100, Date().timeIntervalSince(start), outcome.url.path)
                    if !outcome.notes.isEmpty { line += "\tnot: " + outcome.notes.joined(separator: "; ") }
                    if let t = outcome.trashed { line += "\tçöp: " + t.path }
                    print(line)
                } catch is NotSmaller {
                    print("AYNI\t\(url.lastPathComponent)\tzaten küçük")
                } catch let skip as Skipped {
                    print("ATLANDI\t\(url.lastPathComponent)\t\(skip.reason)")
                } catch {
                    print("HATA\t\(url.lastPathComponent)\t\(error.localizedDescription)")
                }
            }
            done.signal()
        }
        done.wait()
        sleepGuard.end()
        exit(0)
    }
}

enum Format {
    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: n)
    }
}
