import Foundation
import ImageIO
import PDFKit
import Quartz
import UniformTypeIdentifiers
import Vision

enum PDFCompressor {
    static func compress(_ src: URL, into dir: URL, o: Options, cancel: CancelFlag,
                         progress: @escaping (Double) -> Void) throws -> Produced {
        let doc = try openChecked(src)
        let sourceSize = Engine.fileSize(src)
        func once(_ o: Options, _ dir: URL) throws -> URL {
            switch o.pdfMode {
            case .smart: return try smart(doc, into: dir, o: o, sourceSize: sourceSize)
            case .raster: return try raster(doc, into: dir, o: o, cancel: cancel, progress: progress)
            }
        }
        guard o.pdfUseTarget else { return Produced(url: try once(o, dir)) }

        // Hedef boyut: dpi/kalite çiftleri sırayla denenir, ilk sığanda durulur.
        // Akıllı kipten görüntüye çevirmeye kendiliğinden geçilmez.
        let target = max(0.01, o.pdfTargetMB) * 1_000_000
        if Double(sourceSize) <= target { throw Skipped(reason: "Zaten hedefin altında") }
        var smallest: (url: URL, size: Int64)?
        for (i, rung) in rungs(o).enumerated() {
            if cancel.isSet { throw CancellationError() }
            var step = o
            step.pdfDPI = rung.dpi
            step.pdfQuality = rung.quality
            let sub = dir.appendingPathComponent("deneme-\(i)")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            guard let url = try? once(step, sub) else { continue }
            let size = Engine.fileSize(url)
            if Double(size) <= target { return Produced(url: url, bypassGainRule: true) }
            if smallest == nil || size < smallest!.size { smallest = (url, size) }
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

    /// Form alanları (`/Kids` dahil) gezilir; değeri (`/V`) dolu bir `/Sig` alanı varsa belge imzalıdır.
    /// Alan türü (`/FT`) üst alandan miras alınabilir.
    static func signatureState(_ doc: CGPDFDocument) -> SignatureState {
        guard let catalog = doc.catalog else { return .none }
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
                    if CGPDFDictionaryGetObject(f, "V", &v) { state = .signed; return }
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

    /// Metin ve çizimler korunur, yalnızca içerdeki görseller yeniden sıkıştırılır.
    /// Ayarlara uyan Quartz filtresi asıl yöntemdir; PDFKit'in kendi JPEG seçeneği yalnızca
    /// filtre hata verirse ya da %10 küçültemezse denenir.
    static func smart(_ doc: PDFDocument, into dir: URL, o: Options, sourceSize: Int64) throws -> URL {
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
        if filtered.map(enough) != true {
            let b = dir.appendingPathComponent("pdfkit.pdf")
            if doc.write(to: b, withOptions: [.saveImagesAsJPEGOption: true, .optimizeImagesForScreenOption: true]), valid(b),
               enough(b) || filtered == nil {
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
        if o.pdfOCR { progress(-1) }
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
                if o.pdfOCR { drawInvisibleText(recognize(img), in: ctx, size: size) }
                ctx.endPage()
            }
            progress(Double(i + 1) / Double(n))
        }
        ctx.closePDF()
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
