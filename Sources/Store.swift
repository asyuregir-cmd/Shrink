import AppKit
import SwiftUI

@MainActor
final class Job: ObservableObject, Identifiable {
    enum State: Equatable {
        case waiting
        case working(Double, String? = nil)       // -1: süresi belirsiz
        case done(URL, Int64, notes: [String], warning: Bool)
        case notSmaller
        case skipped(String)
        case failed(String)
        case cancelled
    }

    struct CachedOutput {
        let dir: URL
        let produced: Produced
        let options: Options
        let sourceSize: Int64
        let sourceMtime: Date?
    }

    let id = UUID()
    let url: URL
    let kind: Kind
    let size: Int64
    let icon: NSImage
    let relativeSubdir: String?
    @Published var state: State = .waiting
    @Published var estimate: EstimateState = .none
    private(set) var cachedEstimate: CachedOutput?
    nonisolated(unsafe) private var cacheDirToDelete: URL?
    /// Son başarılı çıktı
    var lastOutput: URL?
    /// "Orijinalin yerine" ile orijinalin yerine yazılmış son çıktı; sonraki "yerine" çalıştırması bunu değiştirir
    var inPlaceOutput: URL?
    /// "Orijinalin yerine" modunda orijinalin Çöp'teki adresi; yeniden küçültme buradan okur
    var trashedOriginal: URL?
    /// Küçültmenin okuyacağı dosya
    var source: URL { trashedOriginal ?? url }

    init(url: URL, kind: Kind, size: Int64? = nil, relativeSubdir: String? = nil) {
        self.url = url
        self.kind = kind
        self.size = size ?? Engine.fileSize(url)
        self.icon = NSWorkspace.shared.icon(forFile: url.path)
        self.relativeSubdir = relativeSubdir
    }

    deinit {
        if let dir = cacheDirToDelete {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    func setCache(_ cache: CachedOutput?) {
        if let oldDir = cacheDirToDelete, oldDir != cache?.dir {
            try? FileManager.default.removeItem(at: oldDir)
        }
        cachedEstimate = cache
        cacheDirToDelete = cache?.dir
    }

    func clearCache() {
        setCache(nil)
    }

    var isPending: Bool {
        switch state {
        case .waiting, .failed, .cancelled: return true
        default: return false
        }
    }
}

@MainActor
final class Store: ObservableObject {
    struct AddedKindsEvent: Equatable {
        var id = 0
        var kinds: Set<Kind> = []
    }

    static let shared = Store()

    @Published var jobs: [Job] = []
    @Published var running = false
    @Published var notice: String?
    /// Yeni eklenen dosya türleri; ayar paneli yalnızca yeni eklenen türlerin bölümünü açar
    @Published private(set) var addedKindsEvent = AddedKindsEvent()
    /// Klasör taranırken bulunan dosya sayısı; tarama yokken nil
    @Published var adding: Int?
    private var activeScans = 0
    /// Çalıştırma bittiğinde tarama sürüyorsa, tarama bitince bekleyenler işlenir
    private var resumeAfterScan = false
    private var knownPaths: Set<String> = []
    @Published var options: Options {
        didSet {
            if saveOptions, let data = try? JSONEncoder().encode(options) { UserDefaults.standard.set(data, forKey: "ayarlar") }
            guard options != oldValue else { return }
            var clearedComputing = false
            var needsEstimate = false
            for job in jobs {
                if options.affectsCompression(of: job.kind, comparedTo: oldValue) {
                    job.clearCache()
                }
                if job.state == .waiting && options.affectsEstimate(of: job.kind, comparedTo: oldValue) {
                    if job.estimate == .computing { clearedComputing = true }
                    job.estimate = .none
                    needsEstimate = true
                }
            }
            if clearedComputing { cancelEstimates() }
            if needsEstimate || jobs.contains(where: { $0.state == .waiting && $0.estimate == .none }) {
                scheduleEstimates()
            }
        }
    }
    /// Tahminler hesaplanırken true
    @Published var estimating = false
    /// Sınama için: hesaplanan tahmin sayısı
    private(set) var estimateRuns = 0
    /// Sınama kipinde ayarlar kalıcı kaydedilmez
    var saveOptions = true
    /// Bu oturumda Çöp'e taşınan dosyalar (sınama temizliği için)
    private(set) var trashLog: [URL] = []
    private var estimateTask: Task<Void, Never>?
    private var estimateFlag = CancelFlag()
    private var estimateGeneration = 0

    private var cancel = CancelFlag()
    private let sleepGuard = SleepGuard()
    /// Sınama için: uyku engeli açık mı
    var sleepBlocked: Bool { sleepGuard.isActive }
    /// Bu çalıştırmadaki işler; Dock rozetindeki ortalama ilerleme ve bitiş özeti bunlardan hesaplanır
    private var runJobs: [Job] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: "ayarlar"),
           let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let saved = Options.loadSaved(dict) {
            options = saved
        } else {
            options = Options()
        }
    }

    // MARK: Liste

    private func pathKey(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private nonisolated static func modificationDate(of url: URL) -> Date? {
        let resolved = url.resolvingSymlinksInPath()
        return (try? FileManager.default.attributesOfItem(atPath: resolved.path)[.modificationDate]) as? Date
    }

    /// Dosya ve klasörleri arka planda tarar; bulunanlar 200'lük gruplar hâlinde listeye eklenir.
    func add(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let current = options
        activeScans += 1
        adding = adding ?? 0

        Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var batch: [(URL, Kind, Int64, String?)] = []
            var unsupported = 0, added = 0

            func flush() async {
                let items = batch
                batch.removeAll()
                let n = await MainActor.run { self.append(items) }
                added += n
            }
            func consider(_ url: URL, fromFolder: Bool, relativeSubdir: String?) async {
                guard let kind = Kind.of(url) else { if !fromFolder { unsupported += 1 }; return }
                // Klasör eklenirken daha önce üretilmiş çıktılar atlanır
                if fromFolder, current.isOutputName(url.deletingPathExtension().lastPathComponent) { return }
                batch.append((url, kind, Engine.fileSize(url), relativeSubdir))
                if batch.count >= 200 { await flush() }
            }

            for url in urls {
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    let rootComponents = url.standardizedFileURL.pathComponents
                    let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                               options: [.skipsHiddenFiles, .skipsPackageDescendants])
                    while let item = walker?.nextObject() as? URL {
                        if (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                            let parentComponents = item.deletingLastPathComponent().standardizedFileURL.pathComponents
                            let rel: String?
                            if parentComponents.starts(with: rootComponents) {
                                let parts = parentComponents.dropFirst(rootComponents.count)
                                rel = parts.isEmpty ? nil : parts.joined(separator: "/")
                            } else {
                                rel = nil
                            }
                            await consider(item, fromFolder: true, relativeSubdir: rel)
                        }
                    }
                } else {
                    await consider(url, fromFolder: false, relativeSubdir: nil)
                }
            }
            await flush()
            let (u, a) = (unsupported, added)
            await MainActor.run {
                self.activeScans -= 1
                if self.activeScans == 0 {
                    self.adding = nil
                    if self.resumeAfterScan {
                        self.resumeAfterScan = false
                        if self.jobs.contains(where: { $0.state == .waiting }) {
                            self.start(retryFailed: false)
                        }
                    }
                }
                self.notice = u > 0 ? "\(u) dosya desteklenmediği için eklenmedi."
                    : (a == 0 ? "Eklenecek yeni dosya bulunamadı." : nil)
            }
        }
    }

    /// Listede olmayanları ekler, eklenen sayısını döndürür.
    private func append(_ items: [(URL, Kind, Int64, String?)]) -> Int {
        var fresh: [Job] = []
        for (url, kind, size, rel) in items {
            let key = pathKey(url)
            guard knownPaths.insert(key).inserted else { continue }
            fresh.append(Job(url: url, kind: kind, size: size, relativeSubdir: rel))
        }
        jobs.append(contentsOf: fresh)
        if adding != nil { adding = (adding ?? 0) + fresh.count }
        if !fresh.isEmpty {
            addedKindsEvent = AddedKindsEvent(id: addedKindsEvent.id + 1, kinds: Set(fresh.map(\.kind)))
            scheduleEstimates()
        }
        return fresh.count
    }

    func pickFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.prompt = "Ekle"
        panel.message = "Video, fotoğraf, PDF, ses veya Office dosyalarını ya da klasörleri seçin"
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func pickOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Seç"
        if panel.runModal() == .OK, let url = panel.url {
            options.outputFolder = url.path
            options.outputPlace = .folder
        }
    }

    func remove(_ job: Job) {
        remove(ids: [job.id])
    }

    func remove(ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let removed = jobs.filter { ids.contains($0.id) && !(running && isWorking($0)) }
        guard !removed.isEmpty else { return }
        let removedIDs = Set(removed.map(\.id))
        var interruptedComputing = false
        for job in removed {
            if job.estimate == .computing { interruptedComputing = true }
            job.clearCache()
            knownPaths.remove(pathKey(job.url))
        }
        jobs.removeAll { removedIDs.contains($0.id) }
        runJobs.removeAll { removedIDs.contains($0.id) }
        if interruptedComputing {
            cancelEstimates()
            if jobs.contains(where: { $0.state == .waiting && $0.estimate == .none }) {
                scheduleEstimates()
            }
        }
    }

    func clear() {
        if running {
            let removable = jobs.filter { !$0.isPending && !isWorking($0) }
            let removableIDs = Set(removable.map(\.id))
            for job in removable {
                job.clearCache()
                knownPaths.remove(pathKey(job.url))
            }
            jobs.removeAll { removableIDs.contains($0.id) }
            runJobs.removeAll { removableIDs.contains($0.id) }
        } else {
            cancelEstimates()
            for job in jobs { job.clearCache() }
            jobs.removeAll()
            runJobs.removeAll()
            knownPaths.removeAll()
        }
        notice = nil
    }

    func clearAllCaches() {
        cancelEstimates()
        for job in jobs { job.clearCache() }
    }

    func isWorking(_ job: Job) -> Bool {
        if case .working = job.state { return true }
        return false
    }

    // MARK: Çalıştırma

    var pendingCount: Int { jobs.filter(\.isPending).count }

    var totals: (before: Int64, after: Int64, count: Int) { totals(for: jobs) }

    private func totals(for list: [Job]) -> (before: Int64, after: Int64, count: Int) {
        var before: Int64 = 0, after: Int64 = 0, count = 0
        for job in list {
            switch job.state {
            case .done(_, let size, _, _): before += job.size; after += size; count += 1
            case .notSmaller: before += job.size; after += job.size; count += 1
            default: break
            }
        }
        return (before, after, count)
    }

    var runProgress: (done: Int, total: Int) {
        var done = 0
        for job in runJobs {
            switch job.state {
            case .waiting, .working: break
            default: done += 1
            }
        }
        return (done, runJobs.count)
    }

    /// `retryFailed` kapalıyken yalnızca bekleyenler işlenir (çalışırken eklenen dosyalar için).
    func start(retryFailed: Bool = true) {
        guard !running, adding == nil else { return }
        if options.outputPlace == .folder && options.outputFolder.isEmpty {
            pickOutputFolder()
            if options.outputFolder.isEmpty { return }
        }
        let pending = jobs.filter { retryFailed ? $0.isPending : $0.state == .waiting }
        guard !pending.isEmpty else { return }
        cancelEstimates()
        pending.forEach { $0.state = .waiting }
        running = true
        notice = nil
        runJobs = pending
        sleepGuard.begin()
        Finish.badge(0)
        cancel = CancelFlag()
        let flag = cancel
        let opts = options
        let heavy = pending.filter { $0.kind.isHeavy }
        let light = pending.filter { !$0.kind.isHeavy }

        Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { @MainActor in
                    for job in heavy where !flag.isSet { await self.process(job, opts, flag) }
                }
                group.addTask { @MainActor in
                    await withTaskGroup(of: Void.self) { inner in
                        var queue = light[...]
                        for _ in 0..<3 {
                            guard let job = queue.popFirst() else { break }
                            inner.addTask { @MainActor in await self.process(job, opts, flag) }
                        }
                        while await inner.next() != nil {
                            guard !flag.isSet, let job = queue.popFirst() else { continue }
                            inner.addTask { @MainActor in await self.process(job, opts, flag) }
                        }
                    }
                }
            }
            for job in self.jobs where job.state == .waiting && flag.isSet { job.state = .cancelled }
            self.running = false
            // Çalışırken eklenen dosyalar sırada kalmasın; tarama sürüyorsa bitince devam edilir
            if !flag.isSet, (self.jobs.contains(where: { $0.state == .waiting }) || self.adding != nil) {
                if self.adding == nil {
                    self.start(retryFailed: false)
                } else {
                    self.resumeAfterScan = true
                    self.sleepGuard.end()
                    Finish.badge(nil)
                }
                return
            }
            self.sleepGuard.end()
            if flag.isSet {
                Finish.badge(nil)
                return
            }
            let rt = self.totals(for: self.runJobs)
            Finish.announce(count: rt.count, saved: rt.before - rt.after)
        }
    }

    // MARK: Yeniden küçültme

    /// Yeniden küçültme yapılamıyorsa menüde gösterilecek neden
    func rerunUnavailableReason(_ job: Job) -> String? {
        canRerun(job) ? nil : (job.trashedOriginal != nil ? "Orijinal Çöp'te bulunamadı" : "Orijinal bulunamadı")
    }

    /// Orijinali hâlâ okunabiliyor mu (Çöp'ten boşaltılmış olabilir)
    func canRerun(_ job: Job) -> Bool {
        FileManager.default.fileExists(atPath: job.source.path)
    }

    var rerunnableCount: Int {
        jobs.filter {
            switch $0.state {
            case .waiting, .working: return false
            default: return canRerun($0)
            }
        }.count
    }

    /// Bitmiş, atlanmış ya da hatalı satırı şimdiki ayarlarla yeniden küçültülmek üzere sıraya alır.
    /// Her zaman orijinalden çalışılır; önceki çıktı silinmez.
    func rerun(_ job: Job) {
        switch job.state {
        case .waiting, .working: return
        default: break
        }
        guard canRerun(job) else { return }
        job.clearCache()
        job.state = .waiting
        job.estimate = .none
        objectWillChange.send()
        scheduleEstimates()
    }

    func rerunAll() {
        guard !running else { return }
        var changed = false
        for job in jobs {
            switch job.state {
            case .waiting, .working: continue
            default: break
            }
            guard canRerun(job) else { continue }
            job.clearCache()
            job.state = .waiting
            job.estimate = .none
            changed = true
        }
        if changed {
            objectWillChange.send()
            scheduleEstimates()
        }
    }

    // MARK: Tahmin

    private var totalCachedBytes: Int64 {
        jobs.reduce(0) { $0 + ($1.cachedEstimate.map { Engine.fileSize($0.produced.url) } ?? 0) }
    }

    /// Ayar değişince bekleyen bütün satırların, dosya eklenince ya da yeniden sıraya alınınca yalnızca
    /// tahmini olmayan satırların tahmini yarım saniye sonra hesaplanır.
    func scheduleEstimates(all: Bool = false) {
        cancelEstimates()
        guard !running else { return }
        if all { jobs.filter { $0.state == .waiting }.forEach { $0.estimate = .none } }
        guard jobs.contains(where: { $0.state == .waiting && $0.estimate == .none }) else { return }
        estimateGeneration += 1
        let generation = estimateGeneration
        let flag = CancelFlag()
        estimateFlag = flag
        let opts = options
        estimating = true
        estimateTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard generation == self.estimateGeneration else { return }
            for job in self.jobs where self.jobs.contains(where: { $0 === job }) && job.state == .waiting && job.estimate == .none {
                guard generation == self.estimateGeneration else { return }
                job.estimate = .computing
                self.estimateRuns += 1
                let (url, kind) = (job.source, job.kind)
                let srcSize = Engine.fileSize(url)
                let srcMtime = Self.modificationDate(of: url)
                let result = try? await Task.detached(priority: .utility) {
                    try await Engine.estimateCaching(url, kind: kind, options: opts, cancel: flag)
                }.value
                // Bu arada yeni bir hesaplama başladıysa sonucu o yazar
                guard generation == self.estimateGeneration, self.jobs.contains(where: { $0 === job }), job.state == .waiting else {
                    if let dir = result?.cached?.dir { try? FileManager.default.removeItem(at: dir) }
                    if generation != self.estimateGeneration { return }
                    continue
                }
                if let res = result {
                    job.estimate = .value(res.estimate)
                    if let c = res.cached {
                        if self.totalCachedBytes + Engine.fileSize(c.produced.url) <= 512_000_000 {
                            job.setCache(Job.CachedOutput(dir: c.dir, produced: c.produced, options: opts,
                                                          sourceSize: srcSize, sourceMtime: srcMtime))
                        } else {
                            try? FileManager.default.removeItem(at: c.dir)
                        }
                    }
                } else {
                    job.estimate = .unavailable
                }
            }
            self.estimating = false
        }
    }

    /// Süren tahmini durdurur (kodlayıcı da durur); yarıda kalan satırlar sonraki hesaplamaya bırakılır.
    private func cancelEstimates() {
        estimateGeneration += 1
        estimateFlag.set()
        estimateTask?.cancel()
        estimateTask = nil
        estimating = false
        for job in jobs where job.estimate == .computing { job.estimate = .none }
    }

    func stop() {
        cancel.set()
        resumeAfterScan = false
    }

    private func process(_ job: Job, _ opts: Options, _ flag: CancelFlag) async {
        // Sıradayken listeden kaldırılan dosya işlenmez
        guard jobs.contains(where: { $0 === job }) else { return }
        guard !flag.isSet else { job.state = .cancelled; return }
        job.state = .working(job.kind == .pdf && opts.pdfMode == .smart || job.kind == .image ? -1 : 0, nil)
        let url = job.source, kind = job.kind
        let placeAs = job.trashedOriginal != nil ? job.url : nil
        // Önceki çıktı yalnızca orijinal zaten Çöp'teyse (önceki çalıştırma da "yerine" idiyse) değiştirilir
        let replacing = opts.outputPlace == .replace && job.trashedOriginal != nil ? job.inPlaceOutput : nil
        var precomputed: Produced?
        if let c = job.cachedEstimate,
           !opts.affectsCompression(of: kind, comparedTo: c.options),
           Engine.fileSize(url) == c.sourceSize,
           Self.modificationDate(of: url) == c.sourceMtime {
            precomputed = c.produced
        }
        let relativeSubdir = job.relativeSubdir
        let throttle = Throttle()
        defer { job.clearCache() }
        do {
            let outcome = try await Task.detached(priority: .userInitiated) {
                try await Engine.process(url, kind: kind, options: opts, cancel: flag,
                                         placeAs: placeAs, replacing: replacing,
                                         relativeSubdir: relativeSubdir, precomputed: precomputed,
                                         status: { detail in
                                             Task { @MainActor in
                                                 if case .working(let p, _) = job.state { job.state = .working(p, detail) }
                                             }
                                         },
                                         progress: { p in
                                             guard p < 0 || throttle.allow() else { return }
                                             Task { @MainActor in
                                                 if case .working(_, let detail) = job.state { job.state = .working(p, detail) }
                                                 self.updateBadge()
                                             }
                                         })
            }.value
            job.state = .done(outcome.url, Engine.fileSize(outcome.url), notes: outcome.notes, warning: outcome.warning)
            job.lastOutput = outcome.url
            if let t = outcome.trashed {
                job.inPlaceOutput = outcome.url
                trashLog.append(t)
                if job.trashedOriginal == nil { job.trashedOriginal = t }
            }
        } catch is NotSmaller {
            job.state = .notSmaller
        } catch let skip as Skipped {
            job.state = .skipped(skip.reason)
        } catch is CancellationError {
            job.state = .cancelled
        } catch {
            job.state = flag.isSet ? .cancelled : .failed(error.localizedDescription)
        }
        objectWillChange.send()
        updateBadge()
    }

    private func updateBadge() {
        guard running, !runJobs.isEmpty else { return }
        let sum = runJobs.reduce(0.0) { acc, job in
            switch job.state {
            case .waiting: return acc
            case .working(let p, _): return acc + max(0, p)
            default: return acc + 1
            }
        }
        Finish.badge(sum / Double(runJobs.count))
    }
}

private final class Throttle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    func allow() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) > 0.1 else { return false }
        last = now
        return true
    }
}
