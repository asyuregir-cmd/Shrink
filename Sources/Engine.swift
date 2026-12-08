import AppKit
import UniformTypeIdentifiers

enum Kind {
    case image, video, audio, pdf, office

    static func of(_ url: URL) -> Kind? {
        let ext = url.pathExtension.lowercased()
        if ["docx", "pptx", "xlsx", "docm", "pptm", "xlsm"].contains(ext) { return .office }
        guard let t = UTType(filenameExtension: ext) else { return nil }
        if t.conforms(to: .pdf) { return .pdf }
        if t.conforms(to: .svg) { return nil }
        // PSD, RAW gibi biçimler JPEG'e çevrilince katman/ham veri kaybolur; yalnızca bilinen biçimler alınır
        if t.conforms(to: .image) {
            let ok: [UTType] = [.jpeg, .png, .heic, .heif, .tiff, .bmp, .webP, .gif]
            return ok.contains { t.conforms(to: $0) } ? .image : nil
        }
        if t.conforms(to: .movie) || t.conforms(to: .video) { return .video }
        if t.conforms(to: .audio) { return .audio }
        return nil
    }

    var title: String {
        switch self {
        case .image: return "Fotoğraf"
        case .video: return "Video"
        case .audio: return "Ses"
        case .pdf: return "PDF"
        case .office: return "Office"
        }
    }

    /// Video ve ses donanım kodlayıcısını kullandığı için sırayla işlenir.
    var isHeavy: Bool { self == .video || self == .audio }
}

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Çıktı orijinalden anlamlı ölçüde küçük değil; dosyaya dokunulmaz.
struct NotSmaller: Error {}

/// Dosya bilerek işlenmedi (imzalı PDF, kapalı seçenek…); satırda gri "Atlandı" görünür.
struct Skipped: Error { let reason: String }

/// Sıkıştırıcının geçici klasörde ürettiği dosya ve satıra yazılacak notlar.
struct Produced {
    var url: URL
    var notes: [String] = []
    /// Sonuç istenene ulaşmadı (ör. hedef boyuta sığmadı); satır turuncu görünür
    var warning = false
    /// Hedef boyut modunda %10 kazanç eşiği aranmaz, küçülmesi yeter
    var bypassGainRule = false
    /// Kaynaktaki bir içerik (altyazı, ses dili…) çıktıya taşınamadı
    var lostContent = false
}

struct Outcome {
    let url: URL
    let notes: [String]
    let warning: Bool
    /// "Orijinalin yerine" modunda Çöp'e taşınan dosyanın Çöp'teki adresi
    let trashed: URL?
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var nextID = 0
    private var handlers: [Int: () -> Void] = [:]

    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }

    func set() {
        let pending: [() -> Void]
        lock.lock()
        if value {
            lock.unlock()
            return
        }
        value = true
        pending = Array(handlers.values)
        handlers.removeAll()
        lock.unlock()
        for h in pending { h() }
    }

    @discardableResult
    func onCancel(_ handler: @escaping () -> Void) -> Int {
        lock.lock()
        if value {
            lock.unlock()
            handler()
            return -1
        }
        let id = nextID
        nextID += 1
        handlers[id] = handler
        lock.unlock()
        return id
    }

    func removeHandler(_ id: Int) {
        guard id >= 0 else { return }
        lock.lock()
        handlers.removeValue(forKey: id)
        lock.unlock()
    }
}

enum Engine {
    /// Aynı ada düşen iki dosya eşzamanlı işlenirken birbirinin yerini almasın
    private static let placement = NSLock()

    static func fileSize(_ url: URL) -> Int64 {
        let resolved = url.resolvingSymlinksInPath()
        return (try? FileManager.default.attributesOfItem(atPath: resolved.path)[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func outputDir(for src: URL, _ o: Options, relativeSubdir: String? = nil) -> URL {
        if o.outputPlace == .folder, !o.outputFolder.isEmpty {
            var dir = URL(fileURLWithPath: o.outputFolder, isDirectory: true)
            if o.keepFolderStructure, let rel = relativeSubdir, !rel.isEmpty {
                dir = dir.appendingPathComponent(rel, isDirectory: true)
            }
            return dir
        }
        return src.deletingLastPathComponent()
    }

    static func uniqueURL(_ dir: URL, _ base: String, _ ext: String) -> URL {
        let fm = FileManager.default
        var url = dir.appendingPathComponent(base).appendingPathExtension(ext)
        var n = 2
        while fm.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return url
    }

    /// Bir dosyayı küçültür ve kaydedilen yeni dosyayı döndürür. Kazanç yoksa NotSmaller fırlatır.
    /// Yeniden küçültmede `src` Çöp'teki orijinal olabilir: o zaman ad ve klasör `placeAs`'ten alınır,
    /// "yerine" modunda Çöp'e taşınan da orijinal değil önceki çıktı (`replacing`) olur.
    static func process(_ src: URL, kind: Kind, options o: Options, cancel: CancelFlag,
                        placeAs: URL? = nil, replacing: URL? = nil,
                        relativeSubdir: String? = nil, precomputed: Produced? = nil,
                        status: @escaping (String?) -> Void = { _ in },
                        progress: @escaping (Double) -> Void) async throws -> Outcome {
        let fm = FileManager.default
        let dir = outputDir(for: placeAs ?? src, o, relativeSubdir: relativeSubdir)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = (try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: dir, create: true))
            ?? fm.temporaryDirectory.appendingPathComponent("kucult-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        var produced: Produced
        if let pre = precomputed, fm.fileExists(atPath: pre.url.path) {
            let copy = tmp.appendingPathComponent("onizleme").appendingPathExtension(pre.url.pathExtension)
            try fm.copyItem(at: pre.url, to: copy)
            produced = Produced(url: copy, notes: pre.notes, warning: pre.warning,
                                bypassGainRule: pre.bypassGainRule, lostContent: pre.lostContent)
        } else {
            switch kind {
            case .image: produced = try ImageCompressor.compress(src, into: tmp, o: o)
            case .video, .audio:
                produced = try await MediaCompressor.compress(src, into: tmp, kind: kind, o: o, cancel: cancel, status: status, progress: progress)
            case .pdf: produced = try PDFCompressor.compress(src, into: tmp, o: o, cancel: cancel, status: status, progress: progress)
            case .office: produced = Produced(url: try OfficeCompressor.compress(src, into: tmp, o: o, cancel: cancel, progress: progress))
            }
        }
        if cancel.isSet { throw CancellationError() }

        let before = fileSize(src), after = fileSize(produced.url)
        guard after > 0 else { throw Failure("Çıktı oluşturulamadı") }
        // Kayıplı yeniden kodlama %10'dan az kazandırıyorsa değmez; hedef modunda küçülmesi yeter
        let limit = produced.bypassGainRule ? Double(before) : Double(before) * 0.9
        if Double(after) >= limit { throw NotSmaller() }

        var options = o
        if produced.lostContent && o.outputPlace == .replace {
            options.outputPlace = .beside
            produced.notes.append("İz kaybı olduğu için orijinalin yanına kaydedildi")
        }
        let (dst, trashed) = try place(produced.url, for: src, placeAs: placeAs, replacing: replacing, in: dir, options)
        return Outcome(url: dst, notes: produced.notes, warning: produced.warning, trashed: trashed)
    }

    /// Çıktıyı son yerine taşır. Eşzamanlı işlerde ad çakışmasın diye kilit altında çalışır;
    /// farklı diskler arası kopyalama kilit dışında yapılarak diğer işler bekletilmez.
    private static func place(_ produced: URL, for src: URL, placeAs: URL?, replacing: URL?, in dir: URL,
                              _ o: Options) throws -> (URL, URL?) {
        let fm = FileManager.default
        let prodVol = (try? produced.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        let dirVol = (try? dir.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        var ready = produced
        var transfer: URL?
        if prodVol == nil || dirVol == nil || prodVol != dirVol {
            let ext = produced.pathExtension
            let baseTemp = dir.appendingPathComponent(".\(UUID().uuidString).kucult-aktar")
            let temp = ext.isEmpty ? baseTemp : baseTemp.appendingPathExtension(ext)
            try fm.moveItem(at: produced, to: temp)
            ready = temp
            transfer = temp
        }
        defer {
            if let transfer, fm.fileExists(atPath: transfer.path) {
                try? fm.removeItem(at: transfer)
            }
        }

        placement.lock()
        defer { placement.unlock() }
        let logical = placeAs ?? src
        let srcAttrs = try? fm.attributesOfItem(atPath: src.resolvingSymlinksInPath().path)
        let base = logical.deletingPathExtension().lastPathComponent
        let ext = ready.pathExtension
        let dst: URL
        var trashed: URL?
        switch o.outputPlace {
        case .replace:
            // Önce yanına taşı, sonra eskisini Çöp'e at; çöpe atma olmazsa yeni dosyayı geri al.
            // Yeniden küçültmede eskisi önceki çıktıdır; orijinal zaten Çöp'tedir ve orada kalır.
            let staged = uniqueURL(dir, "." + base + ".kucult-gecici", ext)
            try fm.moveItem(at: ready, to: staged)
            let old = replacing ?? (placeAs == nil ? src : nil)
            if let old, fm.fileExists(atPath: old.path) {
                var result: NSURL?
                do { try fm.trashItem(at: old, resultingItemURL: &result) } catch {
                    try? fm.removeItem(at: staged)
                    throw Failure("\(old == src ? "Orijinal" : "Önceki çıktı") Çöp'e taşınamadı: \(error.localizedDescription)")
                }
                trashed = result as URL?
            }
            dst = uniqueURL(dir, base, ext)
            do {
                try fm.moveItem(at: staged, to: dst)
            } catch {
                if let t = trashed, let old, !fm.fileExists(atPath: old.path) {
                    try? fm.moveItem(at: t, to: old)
                }
                try? fm.removeItem(at: staged)
                throw Failure("Yeni dosya yerine taşınamadı: \(error.localizedDescription)")
            }
        case .folder where dir.resolvingSymlinksInPath().standardizedFileURL.path != logical.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path:
            dst = uniqueURL(dir, base, ext)
            try fm.moveItem(at: ready, to: dst)
        default:
            dst = uniqueURL(dir, base + o.cleanSuffix, ext)
            try fm.moveItem(at: ready, to: dst)
        }

        // Fotoğraflar tarihe göre sıralanınca yerleri değişmesin
        if let attrs = srcAttrs {
            var keep: [FileAttributeKey: Any] = [:]
            keep[.creationDate] = attrs[.creationDate]
            keep[.modificationDate] = attrs[.modificationDate]
            try? fm.setAttributes(keep, ofItemAtPath: dst.path)
        }
        return (dst, trashed)
    }
}
