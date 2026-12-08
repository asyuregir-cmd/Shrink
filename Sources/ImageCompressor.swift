import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ImageCompressor {
    /// `keepFormat` verilirse biçim değişmez (Office içindeki görseller için); yalnızca JPEG ve PNG işlenir
    /// ve hedef boyut kipi uygulanmaz.
    static func compress(_ src: URL, into dir: URL, o: Options, keepFormat: Bool = false) throws -> Produced {
        guard let source = CGImageSourceCreateWithURL(src as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw Failure("Görüntü açılamadı")
        }
        let srcType = UTType((CGImageSourceGetType(source) as String?) ?? "") ?? .image
        // Yalnızca ilk kare kaydedilebildiği için çok kareli dosyalar bozulurdu
        if CGImageSourceGetCount(source) > 1, !srcType.conforms(to: .heic), !srcType.conforms(to: .heif) {
            throw Failure(srcType.conforms(to: .tiff) ? "Çok sayfalı TIFF desteklenmiyor" : "Hareketli görsel desteklenmiyor")
        }
        if keepFormat, !srcType.conforms(to: .jpeg), !srcType.conforms(to: .png) {
            throw Failure("Biçim korunamıyor")
        }
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            throw Failure("Görüntü bilgisi okunamadı")
        }
        let pw = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let ph = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let longSide = max(pw, ph)
        guard longSide > 0 else { throw Failure("Görüntü boyutu okunamadı") }
        let startSide = o.imageMaxSide > 0 ? min(o.imageMaxSide, longSide) : longSide

        func render(_ side: Int) throws -> CGImage {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
                throw Failure("Görüntü çözülemedi")
            }
            return image
        }
        let image = try render(startSide)

        let type = keepFormat ? (srcType.conforms(to: .jpeg) ? UTType.jpeg : .png) : outputType(for: srcType, image: image, o: o)
        // Biçim değişmediyse kaynak uzantısı (JPG, jpeg…) korunur
        let srcExt = src.pathExtension
        let ext = (keepFormat || UTType(filenameExtension: srcExt) == type) ? srcExt : (type == .jpeg ? "jpg" : type.preferredFilenameExtension ?? "img")

        // HDR fotoğraf (Apple ya da ISO gain map): Core Image SDR tabanla birlikte küçültülmüş gain map yazar
        var hasGainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
        if #available(macOS 15, *), !hasGainMap {
            hasGainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
        }
        let keepHDR = hasGainMap && !keepFormat && (type == .jpeg || type == .heic)

        func write(_ image: CGImage, quality: Double, name: String) throws -> URL {
            if keepHDR, let url = try writeHDR(src, side: max(image.width, image.height), type: type, ext: ext,
                                               quality: quality, stripLocation: o.stripLocation,
                                               to: dir.appendingPathComponent(name)) {
                return url
            }
            var meta: [CFString: Any] = [:]
            var keys = [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyIPTCDictionary]
            if !o.stripLocation { keys.append(kCGImagePropertyGPSDictionary) }
            for key in keys { if let d = props[key] { meta[key] = d } }
            // Döndürme piksellere uygulandı; yön etiketi sıfırlanır
            meta[kCGImagePropertyOrientation] = 1
            if var tiff = meta[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff[kCGImagePropertyTIFFOrientation] = 1
                meta[kCGImagePropertyTIFFDictionary] = tiff
            }
            if var exif = meta[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                exif[kCGImagePropertyExifPixelXDimension] = image.width
                exif[kCGImagePropertyExifPixelYDimension] = image.height
                meta[kCGImagePropertyExifDictionary] = exif
            }
            meta[kCGImageDestinationLossyCompressionQuality] = quality

            let out = dir.appendingPathComponent(name).appendingPathExtension(ext)
            // Paletli PNG: ekran görüntüsü ve logolarda büyük kazanç; fotoğraf gibi görsellerde quantize nil döner
            if type == .png, o.pngQuantize, let q = PNGQuantizer.quantize(image),
               let data = PNGQuantizer.pngData(width: image.width, height: image.height, q) {
                try data.write(to: out)
                return out
            }
            guard let dest = CGImageDestinationCreateWithURL(out as CFURL, type.identifier as CFString, 1, nil) else {
                throw Failure("\(ext.uppercased()) olarak kaydedilemiyor")
            }
            CGImageDestinationAddImage(dest, image, meta as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw Failure("Görüntü kaydedilemedi") }
            return out
        }

        guard !keepFormat, o.imageMode == .targetSize else {
            return Produced(url: try write(image, quality: o.imageQuality, name: "out"))
        }
        return try fitToTarget(src, startSide: startSide, image: image, lossy: type != .png, o: o, render: render, write: write)
    }

    private static let ciContext = CIContext()

    /// SDR taban + HDR sürüm birlikte ölçeklenip yazılır; gain map yeniden üretilir. Olmazsa nil (SDR yoluna dönülür).
    private static func writeHDR(_ src: URL, side: Int, type: UTType, ext: String, quality: Double, stripLocation: Bool,
                                 to stem: URL) throws -> URL? {
        // HDR ile birlikte yazma (hdrImage seçeneği) macOS 15'te geldi; öncesinde SDR yazılır
        guard #available(macOS 15, *) else { return nil }
        guard let sdr = CIImage(contentsOf: src, options: [.applyOrientationProperty: true]),
              let hdr = CIImage(contentsOf: src, options: [.applyOrientationProperty: true, .expandToHDR: true]) else { return nil }
        let k = Double(side) / Double(max(sdr.extent.width, sdr.extent.height))
        func scaled(_ i: CIImage) -> CIImage {
            k >= 1 ? i : i.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": k, "inputAspectRatio": 1])
        }
        // Döndürme piksellere uygulandı; yön etiketi sıfırlanır
        var props = sdr.properties as [String: Any]
        props[kCGImagePropertyOrientation as String] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            props[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if stripLocation { props.removeValue(forKey: kCGImagePropertyGPSDictionary as String) }
        let resized = scaled(sdr)
        if var exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            exif[kCGImagePropertyExifPixelXDimension as String] = Int(resized.extent.width.rounded())
            exif[kCGImagePropertyExifPixelYDimension as String] = Int(resized.extent.height.rounded())
            props[kCGImagePropertyExifDictionary as String] = exif
        }
        let base = resized.settingProperties(props)
        let space = sdr.colorSpace ?? CGColorSpace(name: CGColorSpace.displayP3)!
        let options: [CIImageRepresentationOption: Any] = [
            .hdrImage: scaled(hdr),
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality,
        ]
        let out = stem.appendingPathExtension(ext)
        do {
            if type == .heic {
                try ciContext.writeHEIFRepresentation(of: base, to: out, format: .RGBA8, colorSpace: space, options: options)
            } else {
                try ciContext.writeJPEGRepresentation(of: base, to: out, colorSpace: space, options: options)
            }
        } catch { return nil }
        return out
    }

    /// Hedef boyut: önce kalite ikili aramayla 0,4'e kadar düşürülür (en fazla 4 kodlama), sığmazsa
    /// kalite 0,4'te kalır ve uzun kenar %15'lik adımlarla küçültülür; toplam en fazla 8 kodlama.
    private static func fitToTarget(_ src: URL, startSide: Int, image: CGImage, lossy: Bool, o: Options,
                                    render: (Int) throws -> CGImage,
                                    write: (CGImage, Double, String) throws -> URL) throws -> Produced {
        let target = Double(max(1, o.imageTargetKB)) * 1000
        if Double(Engine.fileSize(src)) <= target { throw Skipped(reason: "Zaten hedefin altında") }

        let floor = 0.4
        var attempts = 0
        var fitting: (url: URL, size: Int64, side: Int)?
        var smallest: (url: URL, size: Int64, side: Int)?
        func attempt(_ img: CGImage, _ quality: Double, _ side: Int) throws -> Bool {
            attempts += 1
            let url = try write(img, quality, "deneme-\(attempts)")
            let size = Engine.fileSize(url)
            if smallest == nil || size < smallest!.size { smallest = (url, size, side) }
            guard Double(size) <= target else { return false }
            // Aynı boyutta en yüksek kalite, küçültmede ise ilk sığan (en büyük) boyut kalır
            if fitting == nil || side > fitting!.side || (side == fitting!.side && size > fitting!.size) {
                fitting = (url, size, side)
            }
            return true
        }

        var side = startSide
        let top = max(floor, o.imageQuality)
        if lossy, try !attempt(image, top, side) {
            if top > floor, try attempt(image, floor, side) {
                var lo = floor, hi = top
                while attempts < 4 {
                    let mid = (lo + hi) / 2
                    if try attempt(image, mid, side) { lo = mid } else { hi = mid }
                }
            }
        } else if !lossy {
            _ = try attempt(image, floor, side)
        }
        while fitting == nil, attempts < 8, side > 32 {
            side = Int(Double(side) * 0.85)
            _ = try attempt(try render(side), floor, side)
        }

        if let fit = fitting {
            return Produced(url: fit.url, notes: fit.side < startSide ? ["\(fit.side) piksele indirildi"] : [], bypassGainRule: true)
        }
        guard let small = smallest else { throw Failure("Görüntü kaydedilemedi") }
        return Produced(url: small.url, notes: ["Hedefe sığmadı: \(Format.bytes(small.size))"], warning: true, bypassGainRule: true)
    }

    static func outputType(for src: UTType, image: CGImage, o: Options) -> UTType {
        switch o.imageFormat {
        case .heic: return .heic
        case .jpeg: return hasRealAlpha(image) ? .png : .jpeg
        case .same:
            if src.conforms(to: .jpeg) { return .jpeg }
            if src.conforms(to: .heic) || src.conforms(to: .heif) { return .heic }
            if src.conforms(to: .png) { return .png }
            // TIFF, BMP, WebP, RAW gibi biçimler yazılamaz ya da çok büyük olur
            return hasRealAlpha(image) ? .png : .jpeg
        }
    }

    /// Ekran görüntüleri gibi saydamlık kanalı olup tamamen opak olan görselleri ayırt eder.
    static func hasRealAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue),
              let data = ctx.data else { return true }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let bytes = data.bindMemory(to: UInt8.self, capacity: w * h)
        for i in 0..<(w * h) where bytes[i] < 255 { return true }
        return false
    }
}
