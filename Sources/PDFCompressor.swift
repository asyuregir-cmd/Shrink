import Foundation
import ImageIO
import PDFKit
import Quartz
import UniformTypeIdentifiers
import Vision

enum PDFCompressor {
    static func compress(_ src: URL, into dir: URL, o: Options, cancel: CancelFlag,
                         status: @escaping (String?) -> Void = { _ in },
                         progress: @escaping (Double) -> Void) throws -> Produced {
        let doc = try openChecked(src)
        let sourceSize = Engine.fileSize(src)
        guard o.pdfUseTarget else {
            switch o.pdfMode {
            case .smart: return Produced(url: try smart(doc, into: dir, o: o, sourceSize: sourceSize))
            case .raster: return Produced(url: try raster(doc, into: dir, o: o, cancel: cancel, progress: progress))
            }
        }

        // Hedef boyut: dpi/kalite çiftleri sırayla denenir, ilk sığanda durulur.
        // Akıllı kipten görüntüye çevirmeye kendiliğinden geçilmez.
        let target = max(0.01, o.pdfTargetMB) * 1_000_000
        if Double(sourceSize) <= target { throw Skipped(reason: "Zaten hedefin altında") }
        var smallest: (url: URL, size: Int64)?
        var ocrCache: [Int: [VNRecognizedTextObservation]] = [:]
        for (i, rung) in rungs(o).enumerated() {
            if cancel.isSet { throw CancellationError() }
            if i > 0 { status("\(i + 1). deneme · \(rung.dpi) dpi") }
            var step = o
            step.pdfDPI = rung.dpi
            step.pdfQuality = rung.quality
            let sub = dir.appendingPathComponent("deneme-\(i)")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            let url: URL
            do {
                switch o.pdfMode {
                case .smart:
                    url = try smart(doc, into: sub, o: step, sourceSize: sourceSize, allowPDFKitFallback: false)
                case .raster:
                    url = try raster(doc, into: sub, o: step, cancel: cancel, ocrCache: &ocrCache, progress: progress)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            let size = Engine.fileSize(url)
            if Double(size) <= target { return Produced(url: url, bypassGainRule: true) }
            if smallest == nil || size < smallest!.size { smallest = (url, size) }
        }
        if o.pdfMode == .smart {
            if cancel.isSet { throw CancellationError() }
            if let fallback = pdfKitFallback(doc, into: dir) {
                let size = Engine.fileSize(fallback)
                if Double(size) <= target { return Produced(url: fallback, bypassGainRule: true) }
                if smallest == nil || size < smallest!.size { smallest = (fallback, size) }
            }
        }
        guard let small = smallest else { throw Failure("PDF yeniden yazılamadı") }
        return Produced(url: small.url, notes: ["Hedefe sığmadı: \(Format.bytes(small.size))"], warning: true, bypassGainRule: true)
    }

    /// Hedef boyut merdiveni: dpi/kalite çiftleri, dpi'si ayardakinden büyük olmayanlar.
    static func rungs(_ o: Options) -> [(dpi: Int, quality: Double)] {
        let ladder: [(dpi: Int, quality: Double)] = [(200, 0.75), (150, 0.6), (110, 0.45), (72, 0.35)]
        let fit = ladder.filter { $0.dpi <= o.pdfDPI }
        return fit.isEmpty ? [ladder.last!] : fit
    }

    /// Açar; şifreli, kısıtlı ve imzalı belgeleri atlar.
    static func openChecked(_ src: URL) throws -> PDFDocument {
        guard let doc = PDFDocument(url: src) else { throw Failure("PDF açılamadı") }
        // Yeniden yazmak şifreyi ve kısıtlamaları kaldırır, imzayı geçersiz kılar
        if doc.isLocked { throw Skipped(reason: "Şifreli belge atlandı") }
        if doc.isEncrypted { throw Skipped(reason: "Kısıtlı belge atlandı") }
        if let cg = doc.documentRef, signatureState(cg) == .signed {
            throw Skipped(reason: "İmzalı belge, imza bozulacağı için atlandı")
        }
        guard doc.pageCount > 0 else { throw Failure("PDF'te sayfa yok") }
        return doc
    }

    enum SignatureState { case none, emptyField, signed }

    /// Form alanları (`/Kids` dahil) ve `/Perms` gezilir; değeri (`/V`) sözlük olarak dolu bir `/Sig` alanı
    /// ya da sertifika izni varsa belge imzalıdır. Alan türü (`/FT`) üst alandan miras alınabilir.
    static func signatureState(_ doc: CGPDFDocument) -> SignatureState {
        guard let catalog = doc.catalog else { return .none }
        var perms: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(catalog, "Perms", &perms), let perms {
            var ref: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(perms, "DocMDP", &ref) || CGPDFDictionaryGetDictionary(perms, "UR3", &ref) {
                return .signed
            }
        }
        var form: CGPDFDictionaryRef?
        var fields: CGPDFArrayRef?
        guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form,
              CGPDFDictionaryGetArray(form, "Fields", &fields), let fields else { return .none }
        var state = SignatureState.none
        func walk(_ arr: CGPDFArrayRef, inheritedSig: Bool, depth: Int) {
            guard depth < 32 else { return }
            for i in 0..<CGPDFArrayGetCount(arr) {
                var f: CGPDFDictionaryRef?
                guard CGPDFArrayGetDictionary(arr, i, &f), let f else { continue }
                var ft: UnsafePointer<CChar>?
                let isSig = CGPDFDictionaryGetName(f, "FT", &ft) ? String(cString: ft!) == "Sig" : inheritedSig
                var v: CGPDFObjectRef?
                if isSig {
                    if CGPDFDictionaryGetObject(f, "V", &v), let v, CGPDFObjectGetType(v) == .dictionary {
                        state = .signed
                        return
                    }
                    state = .emptyField
                }
                var kids: CGPDFArrayRef?
                if CGPDFDictionaryGetArray(f, "Kids", &kids), let kids { walk(kids, inheritedSig: isSig, depth: depth + 1) }
                if state == .signed { return }
            }
        }
        walk(fields, inheritedSig: false, depth: 0)
        return state
    }

    private static func pdfKitFallback(_ doc: PDFDocument, into dir: URL) -> URL? {
        let pages = doc.pageCount
        let b = dir.appendingPathComponent("pdfkit.pdf")
        if doc.write(to: b, withOptions: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true]),
           PDFDocument(url: b)?.pageCount == pages {
            return b
        }
        try? FileManager.default.removeItem(at: b)
        return nil
    }

    /// Metin ve çizimler korunur, yalnızca içerdeki görseller yeniden sıkıştırılır.
    /// Ayarlara uyan Quartz filtresi asıl yöntemdir; PDFKit'in kendi JPEG seçeneği yalnızca
    /// izin verildiğinde ve filtre hata verirse ya da %10 küçültemezse denenir.
    static func smart(_ doc: PDFDocument, into dir: URL, o: Options, sourceSize: Int64,
                      allowPDFKitFallback: Bool = true) throws -> URL {
        let pages = doc.pageCount
        func valid(_ url: URL) -> Bool { PDFDocument(url: url)?.pageCount == pages }
        func enough(_ url: URL) -> Bool { Double(Engine.fileSize(url)) <= Double(sourceSize) * 0.9 }
        var filtered: URL?

        let filterURL = dir.appendingPathComponent("kucult.qfilter")
        let filter: NSDictionary = [
            "Domains": ["Applications": true],
            "FilterData": [
                "ColorSettings": [
                    "ImageSettings": [
                        "Compression Quality": o.pdfQuality,
                        "ImageCompression": "ImageJPEGCompress",
                        "ImageScaleSettings": [
                            "ImageResolution": o.pdfDPI,
                            "ImageScaleInterpolate": true,
                            "ImageSizeMax": o.pdfDPI * 17,
                            "ImageSizeMin": 0,
                        ],
                    ],
                ],
            ],
            "FilterType": 1,
            "Name": "Küçült",
        ]
        if filter.write(to: filterURL, atomically: true), let qf = QuartzFilter(url: filterURL) {
            let a = dir.appendingPathComponent("filtre.pdf")
            if doc.write(to: a, withOptions: [PDFDocumentWriteOption(rawValue: "QuartzFilter"): qf]), valid(a) {
                filtered = a
            }
        }

        var best = filtered
        if allowPDFKitFallback, filtered.map(enough) != true {
            if let b = pdfKitFallback(doc, into: dir), enough(b) || filtered == nil {
                best = b
            }
        }
        guard let best else { throw Failure("PDF yeniden yazılamadı") }
        let out = dir.appendingPathComponent("out.pdf")
        try FileManager.default.moveItem(at: best, to: out)
        return out
    }

    /// Her sayfa görüntüye çevrilir; taranmış belgelerde en büyük kazancı verir.
    /// `pageLimit` verilirse yalnızca ilk sayfalar işlenir (tahmin için).
    static func raster(_ doc: PDFDocument, into dir: URL, o: Options, cancel: CancelFlag, pageLimit: Int? = nil,
                       progress: @escaping (Double) -> Void) throws -> URL {
        var cache: [Int: [VNRecognizedTextObservation]] = [:]
        return try raster(doc, into: dir, o: o, cancel: cancel, pageLimit: pageLimit, ocrCache: &cache, progress: progress)
    }

    static func raster(_ doc: PDFDocument, into dir: URL, o: Options, cancel: CancelFlag, pageLimit: Int? = nil,
                       ocrCache: inout [Int: [VNRecognizedTextObservation]],
                       progress: @escaping (Double) -> Void) throws -> URL {
        let flat = dir.appendingPathComponent("sayfalar.pdf")
        var info: [CFString: Any] = [kCGPDFContextCreator: "Küçült"]
        let attrs = doc.documentAttributes ?? [:]
        if let t = attrs[PDFDocumentAttribute.titleAttribute] { info[kCGPDFContextTitle] = t }
        if let a = attrs[PDFDocumentAttribute.authorAttribute] { info[kCGPDFContextAuthor] = a }
        guard let ctx = CGContext(flat as CFURL, mediaBox: nil, info as CFDictionary) else {
            throw Failure("PDF oluşturulamadı")
        }
        let space = o.pdfGray ? CGColorSpaceCreateDeviceGray() : CGColorSpace(name: CGColorSpace.sRGB)!
        let n = min(doc.pageCount, pageLimit ?? doc.pageCount)

        // Metin tanıma modeli ilk sayfada yüklenir; o sırada süre belirsiz görünür
        if o.pdfOCR && ocrCache.isEmpty { progress(-1) }
        for i in 0..<n {
            if cancel.isSet { ctx.closePDF(); throw CancellationError() }
            try autoreleasepool {
                guard let page = doc.page(at: i) else { return }
                let box = page.bounds(for: .cropBox)
                var size = box.size
                if page.rotation % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
                // Fotoğraftan üretilmiş dev sayfalar (ör. 1 m genişlik) devasa görüntüye dönüşmesin
                let scale = min(Double(o.pdfDPI) / 72, Double(o.pdfDPI * 17) / Double(max(size.width, size.height)))
                let pw = max(1, Int(size.width * scale)), ph = max(1, Int(size.height * scale))
                guard let bmp = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                          bitmapInfo: (o.pdfGray ? CGImageAlphaInfo.none : .noneSkipLast).rawValue) else {
                    throw Failure("Sayfa \(i + 1) çizilemedi")
                }
                bmp.setFillColor(CGColor(gray: 1, alpha: 1))
                bmp.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
                bmp.interpolationQuality = .high
                bmp.scaleBy(x: scale, y: scale)
                page.draw(with: .cropBox, to: bmp)
                guard let img = bmp.makeImage() else { throw Failure("Sayfa \(i + 1) çizilemedi") }

                // JPEG verisinden açılan görüntü PDF'e yeniden kodlanmadan gömülür
                let data = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
                    throw Failure("JPEG oluşturulamadı")
                }
                CGImageDestinationAddImage(dest, img, [kCGImageDestinationLossyCompressionQuality: o.pdfQuality] as CFDictionary)
                CGImageDestinationFinalize(dest)
                guard let jsrc = CGImageSourceCreateWithData(data, nil),
                      let jimg = CGImageSourceCreateImageAtIndex(jsrc, 0, nil) else { throw Failure("JPEG okunamadı") }

                var media = CGRect(origin: .zero, size: size)
                ctx.beginPage(mediaBox: &media)
                ctx.draw(jimg, in: media)
                if o.pdfOCR {
                    let lines: [VNRecognizedTextObservation]
                    if let cached = ocrCache[i] {
                        lines = cached
                    } else {
                        lines = recognize(img)
                        ocrCache[i] = lines
                    }
                    drawInvisibleText(lines, in: ctx, size: size)
                }
                ctx.endPage()
            }
            progress(Double(i + 1) / Double(n))
        }
        ctx.closePDF()

        if pageLimit == nil, let srcRoot = doc.outlineRoot, srcRoot.numberOfChildren > 0,
           let outDoc = PDFDocument(url: flat) {
            func cloneOutline(_ srcNode: PDFOutline) -> PDFOutline {
                let node = PDFOutline()
                node.label = srcNode.label
                node.isOpen = srcNode.isOpen
                if let dest = srcNode.destination ?? (srcNode.action as? PDFActionGoTo)?.destination, let srcPage = dest.page {
                    let idx = doc.index(for: srcPage)
                    if idx != NSNotFound, idx >= 0, idx < outDoc.pageCount, let dstPage = outDoc.page(at: idx) {
                        node.destination = PDFDestination(page: dstPage, at: dest.point)
                    }
                }
                for j in 0..<srcNode.numberOfChildren {
                    if let child = srcNode.child(at: j) {
                        node.insertChild(cloneOutline(child), at: node.numberOfChildren)
                    }
                }
                return node
            }
            outDoc.outlineRoot = cloneOutline(srcRoot)
            let outlined = dir.appendingPathComponent("sayfalar-yerimi.pdf")
            if outDoc.write(to: outlined), PDFDocument(url: outlined)?.pageCount == n {
                try? FileManager.default.removeItem(at: flat)
                try FileManager.default.moveItem(at: outlined, to: flat)
            } else {
                try? FileManager.default.removeItem(at: outlined)
            }
        }
        return flat
    }

    // MARK: Metin tanıma

    private static let languages: [String] = {
        let supported = (try? VNRecognizeTextRequest().supportedRecognitionLanguages()) ?? []
        let wanted = ["tr-TR", "en-US"].filter { supported.contains($0) }
        return wanted.isEmpty ? ["en-US"] : wanted
    }()

    static func recognize(_ image: CGImage) -> [VNRecognizedTextObservation] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = true
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return request.results ?? []
    }

    /// Tanınan satırlar görünmez metin olarak görüntünün üstüne yazılır; sayfa aranabilir ve seçilebilir olur.
    static func drawInvisibleText(_ lines: [VNRecognizedTextObservation], in ctx: CGContext, size: CGSize) {
        ctx.saveGState()
        ctx.setTextDrawingMode(.invisible)
        for line in lines {
            guard let text = line.topCandidates(1).first?.string, !text.isEmpty else { continue }
            let r = VNImageRectForNormalizedRect(line.boundingBox, Int(size.width), Int(size.height))
            guard r.height > 1 else { continue }
            let font = CTFontCreateWithName("Helvetica" as CFString, r.height * 0.85, nil)
            let attr = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let ctLine = CTLineCreateWithAttributedString(attr)
            let width = CTLineGetTypographicBounds(ctLine, nil, nil, nil)
            ctx.saveGState()
            ctx.textMatrix = .identity
            ctx.translateBy(x: r.minX, y: r.minY + r.height * 0.15)
            if width > 0 { ctx.scaleBy(x: r.width / width, y: 1) }
            ctx.textPosition = .zero
            CTLineDraw(ctLine, ctx)
            ctx.restoreGState()
        }
        ctx.restoreGState()
    }
}
