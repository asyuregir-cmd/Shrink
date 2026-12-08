import CoreGraphics
import Foundation

/// PNG renk azaltma: görüntüyü en fazla 256 renkli bir palete indirir ve paletli PNG yazar.
/// ImageIO paletli PNG'ye saydamlık (tRNS) yazamadığı için PNG elle kodlanır.
enum PNGQuantizer {
    struct Quantized {
        let indices: [UInt8]
        let palette: [UInt32]    // RGBA, 0xRRGGBBAA
        let icc: Data?           // sRGB dışı renk profili (Display P3 gibi)
    }

    /// En fazla 256 renkli palete indirir (median cut, RGBA). Ortalama kanal hatası `maxError`'ı (0–255) aşarsa
    /// (yumuşak geçişli, fotoğraf gibi görseller) nil döner; böyle görsellerde azaltma şeritlenme yapar.
    /// Eşikler ölçümle seçildi: ortalama hata ekran görüntülerinde 0,0–1,2, fotoğraf gibi PNG'de 2,6;
    /// şeritli kare düz ekran görüntülerinde 0, ~1/9'u renk geçişi olan ekran görüntüsünde 33.
    /// Palet öğeleri RGBA olarak 0xRRGGBBAA biçimindedir.
    static func quantize(_ image: CGImage, maxError: Double = 2.0, maxBandedTiles: Int = 4) -> Quantized? {
        let w = image.width, h = image.height, n = w * h
        guard n > 0 else { return nil }
        // Görselin kendi RGB renk uzayında kalınır (P3 renkler sRGB'ye kırpılmasın), profili PNG'ye yazılır
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        var space = srgb
        var icc: Data?
        if let own = image.colorSpace, own.model == .rgb, own.name != CGColorSpace.sRGB, let data = own.copyICCData() {
            space = own
            icc = data as Data
        }
        // Tek tampon: bağlam doğrudan piksel dizisine çizer (bellek), dönüşüm yerinde yapılır
        var pixels = [UInt32](repeating: 0, count: n)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }

        // Fotoğraf gibi çok renkli görseller eşlemeye girmeden elenir (zaman ve bellek)
        let step = max(1, n / 200_000)
        guard Set(stride(from: 0, to: n, by: step).map { pixels[$0] }).count <= 60_000 else { return nil }

        // Bellekteki sıra R,G,B,A (önceden çarpılmış). Alfa geri açılıp 0xRRGGBBAA'ya çevrilir;
        // tamamen saydam pikseller tek renge (0,0,0,0) indirgenir
        for i in 0..<n {
            let v = pixels[i]
            let a = v >> 24
            guard a > 0 else { pixels[i] = 0; continue }
            func straight(_ c: UInt32) -> UInt32 { a == 255 ? c : min(255, (c * 255 + a / 2) / a) }
            pixels[i] = straight(v & 255) << 24 | straight(v >> 8 & 255) << 16 | straight(v >> 16 & 255) << 8 | a
        }
        let sample = stride(from: 0, to: n, by: step).map { pixels[$0] }
        let palette = medianCut(sample, maxColors: 256)

        // En yakın palet rengi; aynı renk bir kez aranır
        var cache: [UInt32: UInt8] = [:]
        var indices = [UInt8](repeating: 0, count: n)
        var errorSum = 0.0
        // Şeritlenme: kaynakta yumuşak (komşu pikseller birbirine çok yakın) ama azaltınca belirgin hata çıkan 32×32 kareler.
        // Ortalama hatada kaybolan küçük geçişler (ekran görüntüsündeki masaüstü resmi) böyle yakalanır.
        let tilesX = (w + 31) / 32
        var tileError = [Double](repeating: 0, count: tilesX * ((h + 31) / 32))
        var tileStep = tileError
        for i in 0..<n {
            let p = pixels[i]
            let idx: Int
            if let hit = cache[p] { idx = Int(hit) } else {
                idx = nearest(p, palette)
                cache[p] = UInt8(idx)
            }
            indices[i] = UInt8(idx)
            let q = palette[idx]
            var e = 0
            for shift in stride(from: 0, through: 24, by: 8) {
                e += abs(Int((p >> UInt32(shift)) & 255) - Int((q >> UInt32(shift)) & 255))
            }
            errorSum += Double(e)
            let tile = (i / w / 32) * tilesX + (i % w) / 32
            tileError[tile] += Double(e)
            if i % w > 0 {
                let l = pixels[i - 1]
                for shift in stride(from: 0, through: 24, by: 8) {
                    tileStep[tile] += Double(abs(Int((p >> UInt32(shift)) & 255) - Int((l >> UInt32(shift)) & 255)))
                }
            }
        }
        var banded = 0
        for t in tileError.indices where tileStep[t] / (32 * 32 * 4) < 1.0 && tileError[t] / (32 * 32 * 4) > 0.8 { banded += 1 }
        guard errorSum / Double(n * 4) <= maxError, banded < maxBandedTiles else { return nil }
        return Quantized(indices: indices, palette: palette, icc: icc)
    }

    /// 8 bit paletli PNG: IHDR (renk tipi 3), gerekirse iCCP, PLTE, gerekirse tRNS, IDAT, IEND.
    /// Sıkıştırma başarısız olursa nil (bozuk dosya yazılmaz).
    static func pngData(width: Int, height: Int, _ q: Quantized) -> Data? {
        let (indices, palette) = (q.indices, q.palette)
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        func chunk(_ type: String, _ body: Data) {
            png.append(be32(UInt32(body.count)))
            var typed = Data(type.utf8)
            typed.append(body)
            png.append(typed)
            png.append(be32(crc32(typed)))
        }
        var ihdr = be32(UInt32(width))
        ihdr.append(be32(UInt32(height)))
        ihdr.append(contentsOf: [8, 3, 0, 0, 0])
        chunk("IHDR", ihdr)
        if let icc = q.icc, let packed = zlib(icc) {
            var body = Data("ICC Profile".utf8)
            body.append(contentsOf: [0, 0])    // ad sonu, sıkıştırma yöntemi
            body.append(packed)
            chunk("iCCP", body)
        }
        chunk("PLTE", Data(palette.flatMap { [UInt8($0 >> 24), UInt8($0 >> 16 & 255), UInt8($0 >> 8 & 255)] }))
        // Palet saydamlar önde olacak şekilde sıralandığından tRNS son saydam öğede biter
        if let last = palette.lastIndex(where: { $0 & 255 < 255 }) {
            chunk("tRNS", Data(palette[...last].map { UInt8($0 & 255) }))
        }
        var raw = Data(capacity: (width + 1) * height)
        for y in 0..<height {
            raw.append(0)    // filtre yok
            raw.append(contentsOf: indices[y * width..<(y + 1) * width])
        }
        guard let packed = zlib(raw) else { return nil }
        chunk("IDAT", packed)
        chunk("IEND", Data())
        return png
    }

    // MARK: Yardımcılar

    private static func medianCut(_ colors: [UInt32], maxColors: Int) -> [UInt32] {
        func channel(_ c: UInt32, _ k: Int) -> Int { Int((c >> UInt32(24 - k * 8)) & 255) }
        func widest(_ box: ArraySlice<UInt32>) -> (channel: Int, range: Int) {
            var lo = [255, 255, 255, 255], hi = [0, 0, 0, 0]
            for c in box { for k in 0..<4 { let v = channel(c, k); lo[k] = min(lo[k], v); hi[k] = max(hi[k], v) } }
            let k = (0..<4).max { hi[$0] - lo[$0] < hi[$1] - lo[$1] }!
            return (k, hi[k] - lo[k])
        }
        var boxes: [ArraySlice<UInt32>] = [colors[...]]
        while boxes.count < maxColors {
            // Renk aralığı × piksel sayısı en büyük kutu ikiye bölünür
            var best = -1, bestScore = 0, bestChannel = 0
            for (i, b) in boxes.enumerated() where b.count > 1 {
                let (k, r) = widest(b)
                if r * b.count > bestScore { best = i; bestScore = r * b.count; bestChannel = k }
            }
            guard best >= 0 else { break }
            let sorted = boxes[best].sorted { channel($0, bestChannel) < channel($1, bestChannel) }
            let mid = sorted.count / 2
            boxes[best] = sorted[..<mid]
            boxes.append(sorted[mid...])
        }
        let palette = boxes.map { box -> UInt32 in
            var sum = [0, 0, 0, 0]
            for c in box { for k in 0..<4 { sum[k] += channel(c, k) } }
            let m = sum.map { UInt32(($0 + box.count / 2) / box.count) }
            return m[0] << 24 | m[1] << 16 | m[2] << 8 | m[3]
        }
        return palette.sorted { ($0 & 255) < ($1 & 255) }
    }

    private static func nearest(_ p: UInt32, _ palette: [UInt32]) -> Int {
        var best = 0, bestD = Int.max
        for (i, q) in palette.enumerated() {
            var d = 0
            for shift in stride(from: 0, through: 24, by: 8) {
                let x = Int((p >> UInt32(shift)) & 255) - Int((q >> UInt32(shift)) & 255)
                d += x * x
            }
            if d < bestD { bestD = d; best = i; if d == 0 { break } }
        }
        return best
    }

    private static func be32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)]) }

    private static let crcTable: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }

    private static func crc32(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        for b in d { c = crcTable[Int((c ^ UInt32(b)) & 255)] ^ (c >> 8) }
        return c ^ 0xFFFFFFFF
    }

    /// zlib akışı: ham DEFLATE + başlık + Adler-32.
    private static func zlib(_ raw: Data) -> Data? {
        // KU_PNG_ZLIB_HATA: sıkıştırma hatasını taklit eder (test.sh için)
        guard ProcessInfo.processInfo.environment["KU_PNG_ZLIB_HATA"] == nil,
              let deflated = try? (raw as NSData).compressed(using: .zlib) as Data else { return nil }
        var out = Data([0x78, 0x9C])
        out.append(deflated)
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in raw { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        out.append(be32(b << 16 | a))
        return out
    }
}
