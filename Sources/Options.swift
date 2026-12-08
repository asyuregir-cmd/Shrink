import Foundation

enum Level: Int, Codable, CaseIterable, Identifiable {
    case light, balanced, strong
    var id: Int { rawValue }
    var title: String { ["Hafif", "Dengeli", "Güçlü"][rawValue] }
    var info: String {
        switch self {
        case .light: return "Kalite neredeyse hiç değişmez, kazanç orta düzeydedir."
        case .balanced: return "Gözle fark edilmeyen kayıpla belirgin küçülme. Çoğu iş için önerilir."
        case .strong: return "En küçük dosya. Videolar 720p'ye, fotoğraflar 1600 piksele iner."
        }
    }
}

/// Video kalite basamakları. `stored` Options.videoQuality'de saklanan değerdir (düzey ön ayarlarıyla aynı),
/// `vtQuality` VideoToolbox'ın sabit kalite ayarıdır (AVVideoQualityKey).
enum VideoQualityStep: Int, CaseIterable, Identifiable {
    case low, medium, high, highest
    var id: Int { rawValue }
    var stored: Double { [0.12, 0.3, 0.6, 0.85][rawValue] }
    var vtQuality: Double { [0.40, 0.55, 0.70, 0.85][rawValue] }
    var title: String { ["Düşük", "Orta", "Yüksek", "En yüksek"][rawValue] }
    /// Eski sürümlerden kalan ara değerler en yakın basamağa yuvarlanır
    static func nearest(_ v: Double) -> VideoQualityStep {
        allCases.min { abs($0.stored - v) < abs($1.stored - v) }!
    }
}

enum ImageMode: String, Codable, CaseIterable { case quality, targetSize }
enum ImageFormat: String, Codable, CaseIterable { case same, jpeg, heic }
enum VideoCodecChoice: String, Codable, CaseIterable { case hevc, h264 }
enum VideoMode: String, Codable, CaseIterable { case quality, targetSize }
enum PDFMode: String, Codable, CaseIterable { case smart, raster }
enum OutputPlace: String, Codable, CaseIterable { case beside, folder, replace }

struct Options: Codable, Equatable {
    var level: Level = .balanced

    // Fotoğraf
    var imageMaxSide = 2560          // 0: boyut değişmez
    var imageQuality = 0.7
    var imageFormat: ImageFormat = .same
    var stripLocation = false
    var pngQuantize = true
    var imageMode: ImageMode = .quality
    var imageTargetKB = 500

    // Video
    var videoMaxShort = 1080         // kısa kenar sınırı, 0: değişmez
    var videoCodec: VideoCodecChoice = .hevc
    var videoMode: VideoMode = .quality
    var videoQuality = 0.3
    var videoTargetMB = 25.0
    var videoCap30 = false
    var videoAudioKbps = 128

    // PDF
    var pdfMode: PDFMode = .smart
    var pdfDPI = 150
    var pdfQuality = 0.6
    var pdfOCR = true
    var pdfGray = false
    var pdfUseTarget = false
    var pdfTargetMB = 5.0

    // Ses
    var audioKbps = 128

    // Office
    var officeImages = true

    // Kayıt
    var outputPlace: OutputPlace = .beside
    var outputFolder = ""
    var suffix = "-kucuk"
    var keepFolderStructure = false

    /// Kayıtlı ayarları varsayılanların üstüne uygular; eksik ya da yeni alanlar varsayılanda kalır.
    static func merged(_ overrides: [String: Any], onto base: Options = Options()) -> Options? {
        guard var dict = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(base))) as? [String: Any] else { return nil }
        dict.merge(overrides) { _, new in new }
        guard let data = try? JSONSerialization.data(withJSONObject: dict) else { return nil }
        return try? JSONDecoder().decode(Options.self, from: data)
    }

    /// Bir düzey seçildikten sonra ayarlardan biri elle değiştirildi mi
    var isCustom: Bool {
        let p = Options.preset(level, keeping: self)
        return imageMaxSide != p.imageMaxSide
            || abs(imageQuality - p.imageQuality) > 1e-6
            || pngQuantize != p.pngQuantize
            || videoMaxShort != p.videoMaxShort
            || abs(videoQuality - p.videoQuality) > 1e-6
            || videoCap30 != p.videoCap30
            || videoAudioKbps != p.videoAudioKbps
            || pdfDPI != p.pdfDPI
            || abs(pdfQuality - p.pdfQuality) > 1e-6
            || audioKbps != p.audioKbps
    }

    /// Düzey seçicide ve CLI'de görünen ad
    var levelTitle: String { isCustom ? "Özel" : level.title }

    /// Verilen dosya türünün tahminini etkileyen ayarlar değişti mi
    func affectsEstimate(of kind: Kind, comparedTo other: Options) -> Bool {
        switch kind {
        case .image:
            return imageMaxSide != other.imageMaxSide
                || abs(imageQuality - other.imageQuality) > 1e-6
                || imageFormat != other.imageFormat
                || stripLocation != other.stripLocation
                || pngQuantize != other.pngQuantize
                || imageMode != other.imageMode
                || imageTargetKB != other.imageTargetKB
        case .video:
            return videoMaxShort != other.videoMaxShort
                || videoCodec != other.videoCodec
                || videoMode != other.videoMode
                || abs(videoQuality - other.videoQuality) > 1e-6
                || abs(videoTargetMB - other.videoTargetMB) > 1e-6
                || videoCap30 != other.videoCap30
                || videoAudioKbps != other.videoAudioKbps
                || stripLocation != other.stripLocation
        case .audio:
            return audioKbps != other.audioKbps
                || stripLocation != other.stripLocation
        case .pdf:
            return pdfMode != other.pdfMode
                || pdfDPI != other.pdfDPI
                || abs(pdfQuality - other.pdfQuality) > 1e-6
                || pdfGray != other.pdfGray
                || pdfUseTarget != other.pdfUseTarget
                || abs(pdfTargetMB - other.pdfTargetMB) > 1e-6
        case .office:
            return officeImages != other.officeImages
                || imageMaxSide != other.imageMaxSide
                || abs(imageQuality - other.imageQuality) > 1e-6
                || pngQuantize != other.pngQuantize
                || stripLocation != other.stripLocation
        }
    }

    /// Verilen dosya türünün gerçek küçültme çıktısını etkileyen ayarlar değişti mi
    func affectsCompression(of kind: Kind, comparedTo other: Options) -> Bool {
        if affectsEstimate(of: kind, comparedTo: other) { return true }
        if kind == .pdf { return pdfOCR != other.pdfOCR }
        return false
    }

    /// Uygulama açılışında kayıtlı ayarları yükler. Sonradan eklenen düzeye bağlı ayarlar
    /// (PNG renk azaltma) kayıtta yoksa kayıtlı düzeyin değerini alır; yoksa düzey "Özel" görünürdü.
    static func loadSaved(_ dict: [String: Any]) -> Options? {
        guard var o = merged(dict) else { return nil }
        if dict["pngQuantize"] == nil { o.pngQuantize = preset(o.level).pngQuantize }
        return o
    }

    /// Bu uygulamanın ürettiği bir çıktının adı mı ("x-kucuk", "x-kucuk 2")
    func isOutputName(_ base: String) -> Bool {
        let suffix = cleanSuffix
        guard !suffix.isEmpty else { return false }
        if base.hasSuffix(suffix) { return true }
        guard let space = base.lastIndex(of: " "), !base[base.index(after: space)...].isEmpty,
              base[base.index(after: space)...].allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return base[..<space].hasSuffix(suffix)
    }

    /// Dosya adında sorun çıkaran karakterlerden arındırılmış ek.
    var cleanSuffix: String {
        suffix.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\0", with: "")
    }

    /// Düzeye bağlı değerleri değiştirir; biçim, kodek, kayıt yeri gibi tercihler korunur.
    static func preset(_ level: Level, keeping o: Options = Options()) -> Options {
        var n = o
        n.level = level
        switch level {
        case .light:
            n.imageMaxSide = 3840; n.imageQuality = 0.8; n.pngQuantize = false
            n.videoMaxShort = 0; n.videoQuality = 0.6; n.videoCap30 = false; n.videoAudioKbps = 160
            n.pdfDPI = 200; n.pdfQuality = 0.75
            n.audioKbps = 192
        case .balanced:
            n.imageMaxSide = 2560; n.imageQuality = 0.7; n.pngQuantize = true
            n.videoMaxShort = 1080; n.videoQuality = 0.3; n.videoCap30 = false; n.videoAudioKbps = 128
            n.pdfDPI = 150; n.pdfQuality = 0.6
            n.audioKbps = 128
        case .strong:
            n.imageMaxSide = 1600; n.imageQuality = 0.55; n.pngQuantize = true
            n.videoMaxShort = 720; n.videoQuality = 0.12; n.videoCap30 = true; n.videoAudioKbps = 96
            n.pdfDPI = 110; n.pdfQuality = 0.45
            n.audioKbps = 96
        }
        return n
    }
}
