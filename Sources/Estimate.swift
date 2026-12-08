import Foundation

/// Küçültmeden önce gösterilen tahmini çıktı boyutu. `note` video hedef kipinde inilecek çözünürlüktür ("720p").
struct Estimate: Equatable {
    let bytes: Int64
    let note: String?
}

extension Estimate {
    /// Satırda gösterilen metin: "≈ 1,4 MB (−%83)", "≈ küçülmez" ya da video hedef kipinde "≈ 25 MB, 720p".
    func label(sourceSize: Int64, kind: Kind, options: Options) -> String {
        if let note { return "≈ \(Format.bytes(bytes)), \(note)" }
        let gain = 1 - Double(bytes) / Double(max(sourceSize, 1))
        // Hedef kiplerinde %10 kuralı aranmaz; küçülen her sonuç yazılır
        let target = (kind == .image && options.imageMode == .targetSize) || (kind == .pdf && options.pdfUseTarget)
            || (kind == .video && options.videoMode == .targetSize)
        if gain < (target ? 0.0001 : 0.1) { return "≈ küçülmez" }
        let pct = Int((gain * 100).rounded())
        let pctText = pct <= 0 ? "<%1" : (pct >= 100 && bytes > 0 ? ">%99" : "%\(pct)")
        return "≈ \(Format.bytes(bytes)) (−\(pctText))"
    }
}

enum EstimateState: Equatable {
    case none, computing, value(Estimate), unavailable
}

extension Engine {
    /// Sıkıştırıcıları geçici klasörde çalıştırarak tahmin eder. Video ve seste yalnızca bir parça kodlanır,
    /// görüntüye çevrilen PDF'te ilk 3 sayfa OCR olmadan işlenir.
    static func estimate(_ src: URL, kind: Kind, options o: Options, cancel: CancelFlag) async throws -> Estimate {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("kucult-tahmin-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        switch kind {
        case .image:
            let produced = try ImageCompressor.compress(src, into: tmp, o: o)
            if cancel.isSet { throw CancellationError() }
            return Estimate(bytes: fileSize(produced.url), note: nil)
        case .office:
            return Estimate(bytes: try OfficeCompressor.estimate(src, into: tmp, o: o, cancel: cancel), note: nil)
        case .pdf:
            if o.pdfMode == .raster {
                let doc = try PDFCompressor.openChecked(src)
                let pages = min(3, doc.pageCount)
                func scaled(_ stepOpts: Options, _ i: Int) throws -> Int64 {
                    if cancel.isSet { throw CancellationError() }
                    var fast = stepOpts
                    fast.pdfOCR = false
                    let sub = tmp.appendingPathComponent("basamak-\(i)")
                    try fm.createDirectory(at: sub, withIntermediateDirectories: true)
                    let part = try PDFCompressor.raster(doc, into: sub, o: fast, cancel: cancel, pageLimit: pages) { _ in }
                    return fileSize(part) * Int64(doc.pageCount) / Int64(pages)
                }
                guard o.pdfUseTarget else { return Estimate(bytes: try scaled(o, 0), note: nil) }
                // Hedef merdiveni de yalnızca ilk sayfalarla denenir
                let target = max(0.01, o.pdfTargetMB) * 1_000_000
                if Double(fileSize(src)) <= target { throw Skipped(reason: "Zaten hedefin altında") }
                var smallest = Int64.max
                for (i, rung) in PDFCompressor.rungs(o).enumerated() {
                    if cancel.isSet { throw CancellationError() }
                    var step = o
                    step.pdfDPI = rung.dpi
                    step.pdfQuality = rung.quality
                    let bytes = try scaled(step, i)
                    if Double(bytes) <= target { return Estimate(bytes: bytes, note: nil) }
                    smallest = min(smallest, bytes)
                }
                return Estimate(bytes: smallest, note: nil)
            }
            let produced = try PDFCompressor.compress(src, into: tmp, o: o, cancel: cancel) { _ in }
            if cancel.isSet { throw CancellationError() }
            return Estimate(bytes: fileSize(produced.url), note: nil)
        case .video, .audio:
            return try await MediaCompressor.estimate(src, kind: kind, o: o, cancel: cancel)
        }
    }

    /// Fotoğraf ve Akıllı PDF'te üretilen geçici çıktıyı saklayarak "Küçült"te yeniden kodlamayı önler.
    static func estimateCaching(_ src: URL, kind: Kind, options o: Options, cancel: CancelFlag)
        async throws -> (estimate: Estimate, cached: (dir: URL, produced: Produced)?) {
        if kind == .image || (kind == .pdf && o.pdfMode == .smart) {
            let fm = FileManager.default
            let tmp = fm.temporaryDirectory.appendingPathComponent("kucult-onbellek-\(UUID().uuidString)")
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            do {
                let produced: Produced
                if kind == .image {
                    produced = try ImageCompressor.compress(src, into: tmp, o: o)
                } else {
                    produced = try PDFCompressor.compress(src, into: tmp, o: o, cancel: cancel) { _ in }
                }
                if cancel.isSet { throw CancellationError() }
                let est = Estimate(bytes: fileSize(produced.url), note: nil)
                return (est, (tmp, produced))
            } catch {
                try? fm.removeItem(at: tmp)
                throw error
            }
        }
        return (try await estimate(src, kind: kind, options: o, cancel: cancel), nil)
    }
}
