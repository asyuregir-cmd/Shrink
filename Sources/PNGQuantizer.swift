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
        var step = max(1, n / 200_000)
        if step > 1 {
            let maxStep = max(2, n / 50_000)
            while step < maxStep && gcd(step, w) > 1 { step += 1 }
        }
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
        guard !palette.isEmpty else { return nil }

        // En yakın palet rengi; aynı renk bir kez aranır
        var cache: [UInt32: UInt8] = [:]
        var indices = [UInt8](repeating: 0, count: n)
        var errorSum = 0.0
        // Şeritlenme: kaynakta yumuşak (yatay ve dikey komşular birbirine çok yakın) ama azaltınca belirgin hata çıkan 32×32 kareler.
        // Ortalama hatada kaybolan küçük geçişler (ekran görüntüsündeki masaüstü resmi) böyle yakalanır.
        let tilesX = (w + 31) / 32
        let tileCount = tilesX * ((h + 31) / 32)
        var tileError = [Double](repeating: 0, count: tileCount)
        var tileStep = [Double](repeating: 0, count: tileCount)
        var tilePixels = [Int](repeating: 0, count: tileCount)
        var tileStepCount = [Int](repeating: 0, count: tileCount)
        for y in 0..<h {
            let rowOffset = y * w
            let tileRow = (y / 32) * tilesX
            for x in 0..<w {
                let i = rowOffset + x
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
                let tile = tileRow + x / 32
                tileError[tile] += Double(e)
                tilePixels[tile] += 1
                if x > 0 {
                    let l = pixels[i - 1]
                    for shift in stride(from: 0, through: 24, by: 8) {
                        tileStep[tile] += Double(abs(Int((p >> UInt32(shift)) & 255) - Int((l >> UInt32(shift)) & 255)))
                    }
                    tileStepCount[tile] += 1
                }
                if y > 0 {
                    let u = pixels[i - w]
                    for shift in stride(from: 0, through: 24, by: 8) {
                        tileStep[tile] += Double(abs(Int((p >> UInt32(shift)) & 255) - Int((u >> UInt32(shift)) & 255)))
                    }
                    tileStepCount[tile] += 1
                }
            }
        }
        var banded = 0
        for t in tileError.indices where tilePixels[t] > 0 && tileStepCount[t] > 0 {
            if tileStep[t] / Double(tileStepCount[t] * 4) < 1.0 && tileError[t] / Double(tilePixels[t] * 4) > 0.8 {
                banded += 1
            }
        }
        guard errorSum / Double(n * 4) <= maxError, banded < maxBandedTiles else { return nil }
        return Quantized(indices: indices, palette: palette, icc: icc)
    }

    /// 8 bit paletli PNG: IHDR (renk tipi 3), gerekirse iCCP ve pHYs, PLTE, gerekirse tRNS, IDAT, IEND.
    /// Sıkıştırma başarısız olursa nil (bozuk dosya yazılmaz).
    static func pngData(width: Int, height: Int, _ q: Quantized, phys: (xPPM: UInt32, yPPM: UInt32)? = nil) -> Data? {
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
        if let phys, phys.xPPM > 0, phys.yPPM > 0 {
            var body = be32(phys.xPPM)
            body.append(be32(phys.yPPM))
            body.append(1)    // metre başına piksel
            chunk("pHYs", body)
        }
        chunk("PLTE", Data(palette.flatMap { [UInt8($0 >> 24), UInt8($0 >> 16 & 255), UInt8($0 >> 8 & 255)] }))
        // Palet saydamlar önde olacak şekilde sıralandığından tRNS son saydam öğede biter
        if let last = palette.lastIndex(where: { $0 & 255 < 255 }) {
            chunk("tRNS", Data(palette[...last].map { UInt8($0 & 255) }))
        }
        var raw = Data(capacity: (width + 1) * height)
        var f0 = [UInt8](repeating: 0, count: width)
        var f1 = [UInt8](repeating: 0, count: width)
        var f2 = [UInt8](repeating: 0, count: width)
        var f4 = [UInt8](repeating: 0, count: width)
        for y in 0..<height {
            let rowStart = y * width
            var s0 = 0, s1 = 0, s2 = 0, s4 = 0
            for x in 0..<width {
                let p = indices[rowStart + x]
                let a: UInt8 = x > 0 ? indices[rowStart + x - 1] : 0
                let b: UInt8 = y > 0 ? indices[rowStart - width + x] : 0
                let c: UInt8 = (x > 0 && y > 0) ? indices[rowStart - width + x - 1] : 0

                let v0 = p
                let v1 = p &- a
                let v2 = p &- b
                let v4 = p &- paeth(a, b, c)

                f0[x] = v0; s0 += abs(Int(Int8(bitPattern: v0)))
                f1[x] = v1; s1 += abs(Int(Int8(bitPattern: v1)))
                f2[x] = v2; s2 += abs(Int(Int8(bitPattern: v2)))
                f4[x] = v4; s4 += abs(Int(Int8(bitPattern: v4)))
            }
            if s0 <= s1 && s0 <= s2 && s0 <= s4 {
                raw.append(0); raw.append(contentsOf: f0)
            } else if s1 <= s2 && s1 <= s4 {
                raw.append(1); raw.append(contentsOf: f1)
            } else if s2 <= s4 {
                raw.append(2); raw.append(contentsOf: f2)
            } else {
                raw.append(4); raw.append(contentsOf: f4)
            }
        }
        guard let packed = zlib(raw) else { return nil }
        chunk("IDAT", packed)
        chunk("IEND", Data())
        return png
    }

    // MARK: Yardımcılar

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var x = a, y = b
        while y != 0 { (x, y) = (y, x % y) }
        return x
    }

    private static func paeth(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> UInt8 {
        let p = Int(a) + Int(b) - Int(c)
        let pa = abs(p - Int(a)), pb = abs(p - Int(b)), pc = abs(p - Int(c))
        if pa <= pb && pa <= pc { return a }
        if pb <= pc { return b }
        return c
    }

    private static func medianCut(_ colors: [UInt32], maxColors: Int) -> [UInt32] {
        func channel(_ c: UInt32, _ k: Int) -> Int { Int((c >> UInt32(24 - k * 8)) & 255) }
        var counts: [UInt32: Int] = [:]
        counts.reserveCapacity(min(colors.count, 60_000))
        for c in colors { counts[c, default: 0] += 1 }
        let hasTransparent = counts.removeValue(forKey: 0) != nil
        let entries = counts.map { (color: $0.key, count: $0.value) }
        guard !entries.isEmpty else { return hasTransparent ? [0] : [] }
        let budget = max(1, maxColors - (hasTransparent ? 1 : 0))
        if entries.count <= budget {
            var exact = entries.map(\.color)
            if hasTransparent { exact.append(0) }
            return exact.sorted { ($0 & 255) < ($1 & 255) }
        }

        func widest(_ box: ArraySlice<(color: UInt32, count: Int)>) -> (channel: Int, range: Int, total: Int) {
            var lo = [255, 255, 255, 255], hi = [0, 0, 0, 0]
            var total = 0
            for e in box {
                total += e.count
                for k in 0..<4 {
                    let v = channel(e.color, k)
                    lo[k] = min(lo[k], v)
                    hi[k] = max(hi[k], v)
                }
            }
            let k = (0..<4).max { hi[$0] - lo[$0] < hi[$1] - lo[$1] }!
            return (k, hi[k] - lo[k], total)
        }

        var boxes: [ArraySlice<(color: UInt32, count: Int)>] = [entries[...]]
        while boxes.count < budget {
            // Renk aralığı × piksel sayısı en büyük kutu ikiye bölünür
            var best = -1, bestScore = 0, bestChannel = 0, bestTotal = 0
            for (i, b) in boxes.enumerated() where b.count > 1 {
                let (k, r, total) = widest(b)
                let score = r * total
                if score > bestScore {
                    best = i; bestScore = score; bestChannel = k; bestTotal = total
                }
            }
            guard best >= 0 else { break }
            let sorted = boxes[best].sorted { channel($0.color, bestChannel) < channel($1.color, bestChannel) }
            let half = bestTotal / 2
            var acc = 0
            var split = 1
            for idx in 0..<(sorted.count - 1) {
                acc += sorted[idx].count
                split = idx + 1
                if acc >= half { break }
            }
            boxes[best] = sorted[..<split]
            boxes.append(sorted[split...])
        }

        var palette = boxes.map { box -> UInt32 in
            var rgbSum = [0, 0, 0]
            var weightA = 0
            var aSum = 0
            var countSum = 0
            var rawRGB = [0, 0, 0]
            for e in box {
                let c = e.color, cnt = e.count
                let a = channel(c, 3)
                let w = cnt * a
                for k in 0..<3 {
                    let ch = channel(c, k)
                    rgbSum[k] += ch * w
                    rawRGB[k] += ch * cnt
                }
                weightA += w
                aSum += a * cnt
                countSum += cnt
            }
            let rgb = (0..<3).map { k -> UInt32 in
                if weightA > 0 { return UInt32(min(255, (rgbSum[k] + weightA / 2) / weightA)) }
                return UInt32(min(255, (rawRGB[k] + countSum / 2) / max(1, countSum)))
            }
            let a = UInt32(min(255, (aSum + countSum / 2) / max(1, countSum)))
            return rgb[0] << 24 | rgb[1] << 16 | rgb[2] << 8 | a
        }
        if hasTransparent { palette.append(0) }
        return palette.sorted { ($0 & 255) < ($1 & 255) }
    }

    private static func premul(_ c: Int, _ a: Int) -> Int {
        let x = c * a + 128
        return (x + (x >> 8)) >> 8
    }

    private static func nearest(_ p: UInt32, _ palette: [UInt32]) -> Int {
        if p == 0, let first = palette.first, first == 0 { return 0 }
        let pr = Int((p >> 24) & 255), pg = Int((p >> 16) & 255), pb = Int((p >> 8) & 255), pa = Int(p & 255)
        let ppr = premul(pr, pa), ppg = premul(pg, pa), ppb = premul(pb, pa)
        var best = 0, bestD = Int.max
        for (i, q) in palette.enumerated() {
            if q == p { return i }
            let qr = Int((q >> 24) & 255), qg = Int((q >> 16) & 255), qb = Int((q >> 8) & 255), qa = Int(q & 255)
            let dr = ppr - premul(qr, qa)
            let dg = ppg - premul(qg, qa)
            let db = ppb - premul(qb, qa)
            let da = pa - qa
            let d = dr * dr + dg * dg + db * db + da * da * 2
            if d < bestD { bestD = d; best = i }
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
        #if TEST_HOOKS
        // KU_PNG_ZLIB_HATA: sıkıştırma hatasını taklit eder (test.sh için)
        if ProcessInfo.processInfo.environment["KU_PNG_ZLIB_HATA"] != nil { return nil }
        #endif
        guard let deflated = try? (raw as NSData).compressed(using: .zlib) as Data else { return nil }
        var out = Data([0x78, 0x9C])
        out.append(deflated)
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in raw { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
        out.append(be32(b << 16 | a))
        return out
    }
}
