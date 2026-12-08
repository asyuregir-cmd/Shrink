import AVFoundation
import CoreMedia
import VideoToolbox

/// Video ve ses dosyalarını AVAssetReader → AVAssetWriter ile yeniden kodlar.
enum MediaCompressor {
    /// Açılmış kaynak: süre, ana görüntü izi ve izlerin dağılımı
    struct Source {
        let asset: AVURLAsset
        let duration: Double
        let videoTrack: AVAssetTrack?
        let layout: TrackLayout
    }

    static func prepare(_ src: URL, kind: Kind) async throws -> Source {
        let asset = AVURLAsset(url: src)
        let unreadable = Failure("macOS bu dosya biçimini açamıyor (MKV, AVI, WebM gibi)")
        guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0,
              let tracks = try? await asset.load(.tracks) else { throw unreadable }
        // Ana görüntü açık (enabled) olan izdir; Sinematik moddaki derinlik izi gibi ek izler kapalıdır
        var videoTrack: AVAssetTrack?
        if kind == .video {
            let videos = tracks.filter { $0.mediaType == .video }
            for v in videos where (try? await v.load(.isEnabled)) == true { videoTrack = v; break }
            videoTrack = videoTrack ?? videos.first
        }
        let layout = try await TrackLayout.make(asset, tracks: tracks, videoTrack: videoTrack)
        if videoTrack == nil, layout.audio.isEmpty { throw unreadable }
        if let vt = videoTrack, (try? await vt.load(.isDecodable)) == false {
            throw Failure("Bu videonun kodeği macOS'ta çözülemiyor")
        }
        return Source(asset: asset, duration: duration, videoTrack: videoTrack, layout: layout)
    }

    /// Kalite kipinin planı ve ölçülen görüntü bit hızı. Kalite kipi bit hızı sınırını yok sayar;
    /// bir parça kodlanır, kaynak sınırı aşılıyorsa sınırlı bit hızına geçilir.
    static func qualityPlan(_ s: Source, o: Options, cancel: CancelFlag) async throws -> (plan: EncodePlan, videoRate: Double) {
        var plan = EncodePlan(maxShort: o.videoMaxShort, fps30: o.videoCap30, bitrate: nil,
                              quality: VideoQualityStep.nearest(o.videoQuality).vtQuality)
        guard let vt = s.videoTrack else { return (plan, 0) }
        // Kodlayıcı sabit kalite ayarını desteklemiyorsa (bazı Intel Mac'ler) eski bit hızı yöntemine dönülür
        if !qualitySupported(o.videoCodec) {
            let (natural, fps) = try await vt.load(.naturalSize, .nominalFrameRate)
            let short = Double(min(abs(natural.width), abs(natural.height)))
            let k = plan.maxShort > 0 && short > Double(plan.maxShort) ? Double(plan.maxShort) / short : 1
            let outFps = (plan.fps30 && fps > 31) ? 30 : Double(fps > 0 ? fps : 30)
            let bpp = (0.02 + o.videoQuality * 0.10) * (o.videoCodec == .h264 ? 1.6 : 1)
            var bitrate = Double(abs(natural.width)) * k * Double(abs(natural.height)) * k * outFps * bpp
            if let ceiling = try await ceilingRate(vt, maxShort: plan.maxShort, o: o) { bitrate = min(bitrate, ceiling) }
            plan.quality = nil
            plan.bitrate = bitrate
            return (plan, bitrate)
        }
        var rate = try await sampleRate(s.asset, videoTrack: vt, duration: s.duration, plan: plan, o: o, cancel: cancel)
        if let ceiling = try await ceilingRate(vt, maxShort: plan.maxShort, o: o), rate > ceiling {
            plan.quality = nil
            plan.bitrate = ceiling
            rate = ceiling
        }
        return (plan, rate)
    }

    /// Hedef boyut merdiveninin başlangıcı: basamaklar, ilk basamak ve görüntü bit hızı.
    struct Ladder {
        let steps: [Int]
        var step: Int
        var bps: Double
        let fps30: Bool
        let threshold: Double
        let srcW: Double, srcH: Double, outFps: Double
        var srcShort: Int { Int(min(srcW, srcH)) }
        func bpp(_ i: Int, _ bps: Double) -> Double {
            let k = Double(steps[i]) / Double(srcShort)
            return bps / (srcW * k * srcH * k * outFps)
        }
    }

    static func ladder(_ vt: AVAssetTrack, duration: Double, audioCount: Int, o: Options) async throws -> Ladder {
        let target = max(0.01, o.videoTargetMB) * 1_000_000
        let (natural, fps) = try await vt.load(.naturalSize, .nominalFrameRate)
        let srcW = Double(abs(natural.width)), srcH = Double(abs(natural.height))
        guard srcW > 0, srcH > 0 else { throw Failure("Video boyutu okunamadı") }
        let srcShort = Int(min(srcW, srcH))
        let maxStart = o.videoMaxShort > 0 ? min(srcShort, o.videoMaxShort) : srcShort
        let fps30 = fps > 31
        var stepCandidates = [maxStart, 1080, 720, 480].filter { $0 <= maxStart }
        if stepCandidates.isEmpty { stepCandidates = [maxStart] }
        let steps = Array(Set(stepCandidates)).sorted(by: >)
        let audioBits = Double(audioCount * o.videoAudioKbps * 1000)
        var l = Ladder(steps: steps, step: 0, bps: max(150_000, target * 8 * 0.95 / duration - audioBits), fps30: fps30,
                       threshold: o.videoCodec == .hevc ? 0.03 : 0.045, srcW: srcW, srcH: srcH,
                       outFps: fps30 ? 30 : Double(fps > 0 ? fps : 30))
        l.step = steps.indices.first { l.bpp($0, l.bps) >= l.threshold } ?? steps.count - 1
        return l
    }

    private static func effectiveAudioKbps(for at: AVAssetTrack, targetKbps: Int) async -> Int {
        let (formats, srcBits) = (try? await at.load(.formatDescriptions, .estimatedDataRate)) ?? ([], 0)
        var srcCh = 2
        if let fd = formats.first, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
            srcCh = Int(asbd.mChannelsPerFrame)
        }
        let ch = srcCh == 1 ? 1 : 2
        let wanted = ch == 1 ? max(48, targetKbps * 2 / 3) : targetKbps
        let srcKbps = Int(srcBits / 1000)
        return srcKbps > 0 ? min(wanted, max(24, srcKbps)) : wanted
    }

    /// Tahmini çıktı boyutu: kalite kipinde örnek parçanın bit hızından, hedef kipinde hedefin kendisi.
    static func estimate(_ src: URL, kind: Kind, o: Options, cancel: CancelFlag) async throws -> Estimate {
        let s = try await prepare(src, kind: kind)
        let baseKbps = s.videoTrack != nil ? o.videoAudioKbps : o.audioKbps
        var totalAudioKbps = 0
        for at in s.layout.audio {
            totalAudioKbps += await effectiveAudioKbps(for: at, targetKbps: baseKbps)
        }
        let audioBytes = Double(totalAudioKbps * 1000) * s.duration / 8
        guard let vt = s.videoTrack else { return Estimate(bytes: Int64(audioBytes), note: nil) }
        if o.videoMode == .targetSize {
            let target = max(0.01, o.videoTargetMB) * 1_000_000
            if Double(Engine.fileSize(src)) <= target { throw Skipped(reason: "Zaten hedefin altında") }
            let l = try await ladder(vt, duration: s.duration, audioCount: s.layout.audio.count, o: o)
            return Estimate(bytes: Int64(target), note: "\(l.steps[l.step])p")
        }
        let (_, rate) = try await qualityPlan(s, o: o, cancel: cancel)
        return Estimate(bytes: Int64(rate * s.duration / 8 + audioBytes), note: nil)
    }

    static func compress(_ src: URL, into dir: URL, kind: Kind, o: Options, cancel: CancelFlag,
                         status: @escaping (String?) -> Void = { _ in },
                         progress: @escaping (Double) -> Void) async throws -> Produced {
        let s = try await prepare(src, kind: kind)
        let (asset, duration, videoTrack, layout) = (s.asset, s.duration, s.videoTrack, s.layout)
        // Yalnızca ses içeren .mp4 gibi dosyalar ses olarak işlenir
        let isVideo = videoTrack != nil

        guard let vt = videoTrack, o.videoMode == .targetSize else {
            let out = dir.appendingPathComponent(isVideo ? "out.mp4" : "out.m4a")
            var lost: [String]
            if let vt = videoTrack, duration <= 12, qualitySupported(o.videoCodec) {
                // Kısa videoda örnek parça videonun tamamı olurdu: doğrudan kalite kipinde kodlanır,
                // kaynak sınırını aştıysa yalnızca o zaman bir kez daha sınırlı bit hızıyla kodlanır
                var plan = EncodePlan(maxShort: o.videoMaxShort, fps30: o.videoCap30, bitrate: nil,
                                      quality: VideoQualityStep.nearest(o.videoQuality).vtQuality)
                lost = try await encodeOnce(asset, videoTrack: vt, layout: layout, duration: duration, plan: plan,
                                            out: out, o: o, cancel: cancel, progress: progress)
                let written = try await AVURLAsset(url: out).loadTracks(withMediaType: .video).first?.load(.estimatedDataRate) ?? 0
                if let ceiling = try await ceilingRate(vt, maxShort: plan.maxShort, o: o), Double(written) > ceiling {
                    plan.quality = nil
                    plan.bitrate = ceiling
                    try? FileManager.default.removeItem(at: out)
                    lost = try await encodeOnce(asset, videoTrack: vt, layout: layout, duration: duration, plan: plan,
                                                out: out, o: o, cancel: cancel, progress: progress)
                }
            } else {
                let plan = isVideo ? try await qualityPlan(s, o: o, cancel: cancel).plan : EncodePlan(maxShort: 0, fps30: false, bitrate: nil)
                lost = try await encodeOnce(asset, videoTrack: videoTrack, layout: layout, duration: duration, plan: plan,
                                            out: out, o: o, cancel: cancel, progress: progress)
            }
            return Produced(url: out, notes: layout.dropped + lost, lostContent: !(layout.dropped + lost).isEmpty)
        }
        var result = try await fitToTarget(src, asset, videoTrack: vt, layout: layout, duration: duration, into: dir,
                                           o: o, cancel: cancel, status: status, progress: progress)
        if !layout.dropped.isEmpty { result.notes += layout.dropped; result.lostContent = true }
        return result
    }

    /// Kaynağın izleri: hangileri kodlanır, hangileri olduğu gibi aktarılır, hangileri atılır.
    struct TrackLayout {
        var audio: [AVAssetTrack] = []
        var defaultAudioIndex = 0
        var subtitles: [AVAssetTrack] = []
        var chapters: [AVTimedMetadataGroup] = []
        /// Taşınamayan, kullanıcının fark edeceği izler için notlar
        var dropped: [String] = []

        static func make(_ asset: AVURLAsset, tracks: [AVAssetTrack], videoTrack: AVAssetTrack?) async throws -> TrackLayout {
            var l = TrackLayout()
            // Bölüm izi görüntüye ya da (sesli kitaplarda) sese bağlı olabilir
            var chapterTrackIDs = Set<CMPersistentTrackID>()
            for owner in tracks {
                for t in (try? await owner.loadAssociatedTracks(ofType: .chapterList)) ?? [] { chapterTrackIDs.insert(t.trackID) }
            }
            func subtype(_ t: AVAssetTrack) async -> FourCharCode {
                ((try? await t.load(.formatDescriptions))?.first).map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
            }
            let audio = tracks.filter { $0.mediaType == .audio }
            var regular: [(AVAssetTrack, String?)] = []
            var spatial: [(AVAssetTrack, String?)] = []
            for t in audio {
                let lang = try? await t.load(.languageCode)
                if await subtype(t) == kAudioFormatAPAC { spatial.append((t, lang)) } else { regular.append((t, lang)) }
            }
            l.audio = regular.map(\.0)
            // Uzamsal ses, aynı dilde (dil yoksa herhangi) sıradan bir ses izi varsa notsuz atılır
            for (t, lang) in spatial {
                if regular.contains(where: { lang == nil || $0.1 == nil || $0.1 == lang }) { continue }
                l.audio.append(t)
            }
            for (idx, t) in l.audio.enumerated() {
                if (try? await t.load(.isEnabled)) == true {
                    l.defaultAudioIndex = idx
                    break
                }
            }
            for t in tracks where t !== videoTrack && t.mediaType != .audio && !chapterTrackIDs.contains(t.trackID) {
                switch t.mediaType {
                case .subtitle, .text:
                    let st = await subtype(t)
                    if st == kCMTextFormatType_3GText || st == kCMSubtitleFormatType_WebVTT { l.subtitles.append(t) }
                    else { l.dropped.append("altyazı taşınamadı") }
                case .metadata, .timecode:
                    continue    // yön, Live Photo, Sinematik veri ve zaman kodu: kullanıcıya görünmez
                case .video:
                    // Kapalı ek izler (Sinematik derinlik verisi) kullanıcıya görünmez
                    if (try? await t.load(.isEnabled)) == false { continue }
                    l.dropped.append("ek görüntü izi taşınamadı")
                default:
                    l.dropped.append("\(t.mediaType.rawValue) izi taşınamadı")
                }
            }
            if let locale = try await asset.load(.availableChapterLocales).first {
                l.chapters = ((try? await asset.loadChapterMetadataGroups(withTitleLocale: locale, containingItemsWithCommonKeys: [])) ?? [])
                    .sorted { CMTimeCompare($0.timeRange.start, $1.timeRange.start) < 0 }
            }
            return l
        }
    }

    struct EncodePlan {
        var maxShort: Int        // kısa kenar sınırı, 0: değişmez
        var fps30: Bool
        var bitrate: Double?     // doluysa bit hızı kipi
        var quality: Double? = nil    // bit hızı yoksa VideoToolbox sabit kalite (AVVideoQualityKey)
        var range: CMTimeRange? = nil // yalnız bu aralık kodlanır (örnek ve tahmin için)
    }

    /// Kodlayıcının sabit kalite ayarını (AVVideoQualityKey) kabul edip etmediği; kodek başına bir kez denenir.
    /// KU_KALITE_YOK desteklemeyen donanımı taklit eder (test.sh için).
    static func qualitySupported(_ codec: VideoCodecChoice) -> Bool {
        #if TEST_HOOKS
        if ProcessInfo.processInfo.environment["KU_KALITE_YOK"] != nil { return false }
        #endif
        qualityLock.lock(); defer { qualityLock.unlock() }
        if let known = qualityCache[codec] { return known }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kucult-kalite-\(UUID().uuidString).mp4")
        var ok = false
        if let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) {
            ok = writer.canApply(outputSettings: [
                AVVideoCodecKey: codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
                AVVideoWidthKey: 1920, AVVideoHeightKey: 1080,
                AVVideoCompressionPropertiesKey: [AVVideoQualityKey: 0.5],
            ], forMediaType: .video)
        }
        try? FileManager.default.removeItem(at: url)
        qualityCache[codec] = ok
        return ok
    }
    private static let qualityLock = NSLock()
    nonisolated(unsafe) private static var qualityCache: [VideoCodecChoice: Bool] = [:]

    /// Kaynaktan yüksek bit hızı dosyayı büyütür. HEVC aynı kaliteyi H.264'ün ~%60'ıyla verir.
    /// Kaynak bit hızı okunamazsa nil.
    static func ceilingRate(_ vt: AVAssetTrack, maxShort: Int, o: Options) async throws -> Double? {
        let (natural, dataRate, formats) = try await vt.load(.naturalSize, .estimatedDataRate, .formatDescriptions)
        guard dataRate > 0 else { return nil }
        let short = Double(min(abs(natural.width), abs(natural.height)))
        let scale = maxShort > 0 && short > Double(maxShort) ? Double(maxShort) / short : 1
        let srcCodec = formats.first.map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
        let factor = (srcCodec == kCMVideoCodecType_H264 && o.videoCodec == .hevc) ? 0.6 : 0.85
        return Double(dataRate) * factor * scale * scale
    }

    /// Kalite kipinde videonun ortasından 6 saniyelik (kısa videoda tamamı) bir parçayı yalnız görüntüyle kodlar,
    /// görüntü bit hızını (bit/sn) döndürür.
    static func sampleRate(_ asset: AVURLAsset, videoTrack vt: AVAssetTrack, duration: Double, plan: EncodePlan,
                           o: Options, cancel: CancelFlag) async throws -> Double {
        let span = duration <= 12 ? duration : 6
        let start = duration <= 12 ? 0 : duration / 2 - 3
        var sample = plan
        sample.range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                   duration: CMTime(seconds: span, preferredTimescale: 600))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kucult-ornek-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("ornek.mp4")
        try await encodeOnce(asset, videoTrack: vt, layout: TrackLayout(), duration: span, plan: sample, out: out, o: o,
                             cancel: cancel) { _ in }
        return Double(Engine.fileSize(out)) * 8 / span
    }

    /// Hedef boyut: gereken bit hızı çözünürlüğe göre çok düşükse alt basamağa inilir,
    /// sonuç hedefi aşarsa daha düşük ayarla en fazla iki kez yeniden kodlanır.
    private static func fitToTarget(_ src: URL, _ asset: AVURLAsset, videoTrack vt: AVAssetTrack, layout: TrackLayout,
                                    duration: Double, into dir: URL, o: Options, cancel: CancelFlag,
                                    status: @escaping (String?) -> Void = { _ in },
                                    progress: @escaping (Double) -> Void) async throws -> Produced {
        let target = max(0.01, o.videoTargetMB) * 1_000_000
        if Double(Engine.fileSize(src)) <= target { throw Skipped(reason: "Zaten hedefin altında") }

        let l = try await ladder(vt, duration: duration, audioCount: layout.audio.count, o: o)
        let (steps, fps30, threshold, srcShort) = (l.steps, l.fps30, l.threshold, l.srcShort)
        func bpp(_ i: Int, _ bps: Double) -> Double { l.bpp(i, bps) }
        var bps = l.bps
        var step = l.step
        var best: (url: URL, size: Int64, step: Int, lost: [String])?
        for attempt in 1...3 {
            if cancel.isSet { throw CancellationError() }
            if attempt > 1 { status("\(attempt). deneme · \(steps[step])p") }
            let out = dir.appendingPathComponent("deneme-\(attempt).mp4")
            progress(0)
            let lost = try await encodeOnce(asset, videoTrack: vt, layout: layout, duration: duration,
                                            plan: EncodePlan(maxShort: steps[step], fps30: fps30, bitrate: bps),
                                            out: out, o: o, cancel: cancel, progress: progress)
            let size = Engine.fileSize(out)
            if let b = best, b.size <= size {
                try? FileManager.default.removeItem(at: out)
            } else {
                if let b = best { try? FileManager.default.removeItem(at: b.url) }
                best = (out, size, step, lost)
            }
            if Double(size) <= target { break }
            guard size > 0 else {
                bps = max(150_000, bps * 0.5)
                while bpp(step, bps) < threshold, step < steps.count - 1 { step += 1 }
                continue
            }
            let audioBytes = Double(layout.audio.count * o.videoAudioKbps * 1000) * duration / 8
            let actualVideo = max(Double(size) - audioBytes, Double(size) * 0.25)
            let targetVideo = max(target - audioBytes, target * 0.15)
            let ratio = min(0.95, (targetVideo / actualVideo) * 0.96)
            bps = max(150_000, bps * ratio)
            while bpp(step, bps) < threshold, step < steps.count - 1 { step += 1 }
        }
        guard let best else { throw Failure("Çıktı oluşturulamadı") }

        let reached = steps[best.step]
        let downscaled = reached < srcShort
        var result = Produced(url: best.url, notes: best.lost, bypassGainRule: true, lostContent: !best.lost.isEmpty)
        if Double(best.size) <= target {
            if downscaled || fps30 {
                result.notes.append(downscaled && fps30 ? "\(reached)p, 30 fps'ye indirildi"
                                    : downscaled ? "\(reached)p'ye indirildi" : "30 fps'ye indirildi")
            }
        } else {
            result.warning = true
            result.notes.append("Hedefe sığmadı: \(Format.bytes(best.size)) (\(downscaled ? "\(reached)p'ye kadar indirildi" : "\(reached)p'de kaldı"))")
        }
        return result
    }

    /// Tek bir kodlama denemesi: kaynağı `plan` ayarlarıyla `out` dosyasına yazar.
    /// Yazarken taşınamayan içerik için notlar döndürür.
    @discardableResult
    private static func encodeOnce(_ asset: AVURLAsset, videoTrack: AVAssetTrack?, layout: TrackLayout, duration: Double,
                                   plan: EncodePlan, out: URL, o: Options, cancel: CancelFlag,
                                   progress: @escaping (Double) -> Void) async throws -> [String] {
        #if TEST_HOOKS
        // KU_SAYAC: örnek dahil her kodlamayı yazar (test.sh kodlama sayısını denetler)
        if ProcessInfo.processInfo.environment["KU_SAYAC"] != nil { FileHandle.standardError.write(Data("KU_KODLAMA\n".utf8)) }
        #endif
        var lost: [String] = []
        var videoInput: AVAssetWriterInput?
        let isVideo = videoTrack != nil
        let reader = try AVAssetReader(asset: asset)
        if let range = plan.range { reader.timeRange = range }
        let writer = try AVAssetWriter(outputURL: out, fileType: isVideo ? .mp4 : .m4a)
        writer.shouldOptimizeForNetworkUse = true

        let audioKbps = isVideo ? o.videoAudioKbps : o.audioKbps
        var pumps: [Pump] = []

        if let vt = videoTrack {
            let (natural, transform, fps, _, formats, traits) = try await vt.load(
                .naturalSize, .preferredTransform, .nominalFrameRate, .estimatedDataRate, .formatDescriptions, .mediaCharacteristics)
            let hdr = traits.contains(.containsHDRVideo)
            let keepHDR = hdr && o.videoCodec == .hevc

            let srcW = abs(natural.width), srcH = abs(natural.height)
            guard srcW > 0, srcH > 0 else { throw Failure("Video boyutu okunamadı") }
            var scale = 1.0
            if plan.maxShort > 0, min(srcW, srcH) > CGFloat(plan.maxShort) {
                scale = Double(plan.maxShort) / Double(min(srcW, srcH))
            }
            let w = even(Double(srcW) * scale), h = even(Double(srcH) * scale)
            let srcFps = fps > 0 ? Double(fps) : 30
            let outFps = (plan.fps30 && srcFps > 31) ? 30.0 : srcFps

            // Bit hızı kipi (hedef boyut ya da kaynak sınırı) ya da VideoToolbox sabit kalite kipi
            var rateKeys: [String: Any]
            if let bitrate = plan.bitrate {
                rateKeys = [AVVideoAverageBitRateKey: Int(max(bitrate, 150_000))]
            } else {
                rateKeys = [AVVideoQualityKey: plan.quality ?? VideoQualityStep.nearest(o.videoQuality).vtQuality]
            }

            func colorValue(_ key: CFString) -> String? {
                formats.first.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? String }
            }
            let sdr: [String: Any] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
            var readerSettings: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: keepHDR
                    ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ]
            var color = sdr
            if let p = colorValue(kCMFormatDescriptionExtension_ColorPrimaries),
               let t = colorValue(kCMFormatDescriptionExtension_TransferFunction),
               let m = colorValue(kCMFormatDescriptionExtension_YCbCrMatrix), !hdr || keepHDR {
                color = [AVVideoColorPrimariesKey: p, AVVideoTransferFunctionKey: t, AVVideoYCbCrMatrixKey: m]
            }
            // HDR video H.264'e çevrilirken SDR'ye dönüştürülür
            if hdr && !keepHDR { readerSettings[AVVideoColorPropertiesKey] = sdr }

            let fpsInt = max(1, Int(outFps.rounded()))
            let profile: String = o.videoCodec == .h264 ? AVVideoProfileLevelH264HighAutoLevel
                : (keepHDR ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String
            var settings: [String: Any] = [
                AVVideoCodecKey: o.videoCodec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
                AVVideoWidthKey: w,
                AVVideoHeightKey: h,
                AVVideoScalingModeKey: AVVideoScalingModeResize,
                AVVideoColorPropertiesKey: color,
                AVVideoCompressionPropertiesKey: rateKeys.merging([
                    AVVideoExpectedSourceFrameRateKey: fpsInt,
                    AVVideoMaxKeyFrameIntervalKey: fpsInt * 2,
                    AVVideoAllowFrameReorderingKey: true,
                    AVVideoProfileLevelKey: profile,
                ] as [String: Any]) { a, _ in a },
            ]
            if !writer.canApply(outputSettings: settings, forMediaType: .video) {
                settings.removeValue(forKey: AVVideoScalingModeKey)
            }
            guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
                throw Failure("Bu video ayarları desteklenmiyor")
            }
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            let linear = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d, tx: 0, ty: 0)
            let bounds = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)).applying(linear)
            input.transform = CGAffineTransform(a: transform.a, b: transform.b, c: transform.c, d: transform.d,
                                                tx: -bounds.minX, ty: -bounds.minY)
            input.expectsMediaDataInRealTime = false
            let output = AVAssetReaderTrackOutput(track: vt, outputSettings: readerSettings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output), writer.canAdd(input) else { throw Failure("Video izi hazırlanamadı") }
            reader.add(output); writer.add(input)
            videoInput = input
            pumps.append(Pump(output: output, input: input, isVideo: true,
                              targetFrameInterval: outFps < srcFps ? 1.0 / outFps : 0))
        }

        var audioInputs: [AVAssetWriterInput] = []
        var defaultAudioInput: AVAssetWriterInput?
        for (idx, at) in layout.audio.enumerated() {
            let (formats, srcBits) = try await at.load(.formatDescriptions, .estimatedDataRate)
            var srcRate = 44100.0, srcCh = 2
            if let fd = formats.first, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
                srcRate = asbd.mSampleRate
                srcCh = Int(asbd.mChannelsPerFrame)
            }
            let ch = srcCh == 1 ? 1 : 2
            // Kaynağın örnekleme hızı ve bit hızı aşılmaz; yoksa dosya küçülmek yerine büyür
            let aacRates: [Double] = [8000, 11025, 12000, 16000, 22050, 24000, 32000, 44100, 48000]
            let fallbackRate = srcRate >= 47000 ? 48000.0 : 44100.0
            let nativeRate = aacRates.last { $0 <= srcRate } ?? fallbackRate
            let wanted = ch == 1 ? max(48, audioKbps * 2 / 3) : audioKbps
            let srcKbps = Int(srcBits / 1000)
            let capped = srcKbps > 0 ? min(wanted, max(24, srcKbps)) : wanted
            var channelLayout = AudioChannelLayout()
            channelLayout.mChannelLayoutTag = ch == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
            let layoutData = Data(bytes: &channelLayout, count: MemoryLayout<AudioChannelLayout>.size)

            func aac(_ rate: Double, _ bps: Int) -> [String: Any] {
                [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: ch,
                 AVChannelLayoutKey: layoutData, AVEncoderBitRateKey: bps]
            }
            // Düşük örnekleme hızında her bit hızı geçerli olmayabilir; en yakın geçerli AAC bit hızına oturtulur
            var rate = nativeRate
            var targetBps = capped * 1000
            if let snapped = nearestValidAACBitrate(rate: nativeRate, channels: ch, target: targetBps) {
                targetBps = snapped
            } else {
                rate = fallbackRate
                targetBps = nearestValidAACBitrate(rate: fallbackRate, channels: ch, target: targetBps) ?? targetBps
            }
            let settings = aac(rate, targetBps)
            if writer.canApply(outputSettings: settings, forMediaType: .audio) {
                let output = AVAssetReaderTrackOutput(track: at, outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM,
                    AVSampleRateKey: rate,
                    AVNumberOfChannelsKey: ch,
                    AVChannelLayoutKey: layoutData,
                ])
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
                input.expectsMediaDataInRealTime = false
                input.languageCode = try? await at.load(.languageCode)
                input.extendedLanguageTag = try? await at.load(.extendedLanguageTag)
                let isDefault = idx == layout.defaultAudioIndex
                input.marksOutputTrackAsEnabled = isDefault
                if reader.canAdd(output), writer.canAdd(input) {
                    reader.add(output); writer.add(input)
                    audioInputs.append(input)
                    if isDefault { defaultAudioInput = input }
                    pumps.append(Pump(output: output, input: input, isVideo: false, targetFrameInterval: 0))
                    continue
                }
            }
            lost.append("ses izi taşınamadı")
        }
        if !isVideo, pumps.isEmpty { throw Failure("Ses ayarları desteklenmiyor") }
        // Diller arasında oynatıcıda seçim yapılabilsin
        if audioInputs.count > 1 {
            let group = AVAssetWriterInputGroup(inputs: audioInputs, defaultInput: defaultAudioInput ?? audioInputs[0])
            if writer.canAdd(group) { writer.add(group) }
        }

        // Altyazılar kodlanmadan aktarılır
        var subtitleInputs: [AVAssetWriterInput] = []
        for st in layout.subtitles {
            let hint = try await st.load(.formatDescriptions).first
            let output = AVAssetReaderTrackOutput(track: st, outputSettings: nil)
            let input = AVAssetWriterInput(mediaType: st.mediaType, outputSettings: nil, sourceFormatHint: hint)
            input.languageCode = try? await st.load(.languageCode)
            input.extendedLanguageTag = try? await st.load(.extendedLanguageTag)
            input.marksOutputTrackAsEnabled = (try? await st.load(.isEnabled)) ?? false
            input.expectsMediaDataInRealTime = false
            if reader.canAdd(output), writer.canAdd(input) {
                reader.add(output); writer.add(input)
                subtitleInputs.append(input)
                pumps.append(Pump(output: output, input: input, isVideo: false, targetFrameInterval: 0))
            } else {
                lost.append("altyazı taşınamadı")
            }
        }
        if subtitleInputs.count > 1 {
            let defSub = subtitleInputs.first { $0.marksOutputTrackAsEnabled }
            let subGroup = AVAssetWriterInputGroup(inputs: subtitleInputs, defaultInput: defSub)
            if writer.canAdd(subGroup) { writer.add(subGroup) }
        }

        // Bölümler: görüntü (yoksa ilk ses) izine bağlı, gizli bir metin izi
        var chapterFeed: (AVAssetWriterInput, [CMSampleBuffer])?
        if !layout.chapters.isEmpty {
            var fd: CMFormatDescription?
            CMFormatDescriptionCreate(allocator: nil, mediaType: kCMMediaType_Text, mediaSubType: kCMTextFormatType_3GText,
                                      extensions: tx3gExtensions as CFDictionary, formatDescriptionOut: &fd)
            if let fd, let owner = videoInput ?? audioInputs.first {
                let input = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: fd)
                input.marksOutputTrackAsEnabled = false
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input), owner.canAddTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.chapterList.rawValue) {
                    writer.add(input)
                    owner.addTrackAssociation(withTrackOf: input, type: AVAssetTrack.AssociationType.chapterList.rawValue)
                    let samples = layout.chapters.compactMap { g -> CMSampleBuffer? in
                        let title = g.items.first { $0.commonKey == .commonKeyTitle }?.stringValue ?? g.items.first?.stringValue ?? ""
                        return textSample(title, fd, g.timeRange)
                    }
                    chapterFeed = (input, samples)
                } else {
                    lost.append("bölümler taşınamadı")
                }
            } else {
                lost.append("bölümler taşınamadı")
            }
        }

        var meta = try await asset.load(.metadata)
        if o.stripLocation {
            meta = meta.filter { item in
                item.commonKey != .commonKeyLocation && !(item.identifier?.rawValue.lowercased().contains("location") ?? false)
            }
        }
        writer.metadata = meta

        guard reader.startReading() else { throw Failure("Okunamadı: \(reader.error?.localizedDescription ?? "")") }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw Failure("Yazılamadı: \(writer.error?.localizedDescription ?? "")")
        }
        writer.startSession(atSourceTime: plan.range?.start ?? .zero)

        // Ses dosyalarında ilerleme ses izinden, videolarda görüntü izinden okunur
        let progressPump = pumps.firstIndex(where: \.isVideo) ?? 0
        await withTaskGroup(of: Void.self) { group in
            if let (input, samples) = chapterFeed {
                group.addTask { await feed(input, samples, writer: writer, cancel: cancel) }
            }
            for (i, pump) in pumps.enumerated() {
                group.addTask {
                    await pump.run(reader: reader, writer: writer, cancel: cancel) { t in
                        if i == progressPump { progress(min(1, max(0, t / duration))) }
                    }
                }
            }
        }

        if cancel.isSet {
            reader.cancelReading()
            writer.cancelWriting()
            throw CancellationError()
        }
        if reader.status == .failed {
            writer.cancelWriting()
            throw Failure("Okuma hatası: \(reader.error?.localizedDescription ?? "")")
        }
        if pumps.contains(where: \.appendFailed) {
            writer.cancelWriting()
            throw Failure("Yazma hatası: \(writer.error?.localizedDescription ?? "örnek eklenemedi")")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw Failure("Yazma hatası: \(writer.error?.localizedDescription ?? "")")
        }
        return lost
    }

    /// Önceden hazırlanmış örnekleri (bölüm başlıkları) girişe yazar.
    private static func feed(_ input: AVAssetWriterInput, _ samples: [CMSampleBuffer], writer: AVAssetWriter, cancel: CancelFlag) async {
        let queue = DispatchQueue(label: "kucult.bolum")
        var token = -1
        defer { cancel.removeHandler(token) }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var next = 0, finished = false
            func finish() {
                guard !finished else { return }
                finished = true
                if writer.status == .writing { input.markAsFinished() }
                c.resume()
            }
            token = cancel.onCancel {
                queue.async { finish() }
            }
            input.requestMediaDataWhenReady(on: queue) {
                while !finished && input.isReadyForMoreMediaData {
                    if next == samples.count || cancel.isSet || writer.status == .failed || writer.status == .cancelled || !input.append(samples[next]) {
                        finish(); return
                    }
                    next += 1
                }
            }
        }
    }

    /// tx3g biçim tanımı bu uzantılar olmadan yazılamıyor (-12712).
    private static let tx3gExtensions: [CFString: Any] = {
        func rgba(_ r: Int, _ g: Int, _ b: Int, _ a: Int) -> [CFString: Any] {
            [kCMTextFormatDescriptionColor_Red: r, kCMTextFormatDescriptionColor_Green: g,
             kCMTextFormatDescriptionColor_Blue: b, kCMTextFormatDescriptionColor_Alpha: a]
        }
        return [
            kCMTextFormatDescriptionExtension_DisplayFlags: 0,
            kCMTextFormatDescriptionExtension_BackgroundColor: rgba(0, 0, 0, 0),
            kCMTextFormatDescriptionExtension_DefaultTextBox: [kCMTextFormatDescriptionRect_Top: 0, kCMTextFormatDescriptionRect_Left: 0,
                                                               kCMTextFormatDescriptionRect_Bottom: 0, kCMTextFormatDescriptionRect_Right: 0],
            kCMTextFormatDescriptionExtension_DefaultStyle: [kCMTextFormatDescriptionStyle_StartChar: 0, kCMTextFormatDescriptionStyle_EndChar: 0,
                                                             kCMTextFormatDescriptionStyle_Font: 1, kCMTextFormatDescriptionStyle_FontFace: 0,
                                                             kCMTextFormatDescriptionStyle_ForegroundColor: rgba(255, 255, 255, 255),
                                                             kCMTextFormatDescriptionStyle_FontSize: 18],
            kCMTextFormatDescriptionExtension_HorizontalJustification: 1,
            kCMTextFormatDescriptionExtension_VerticalJustification: -1,
            kCMTextFormatDescriptionExtension_FontTable: ["1": "Sans-Serif"],
        ]
    }()

    /// tx3g örneği: 16 bitlik uzunluk + UTF-8 metin.
    private static func textSample(_ text: String, _ fd: CMFormatDescription, _ range: CMTimeRange) -> CMSampleBuffer? {
        let utf8 = Array(text.utf8.prefix(65535))
        var bytes = [UInt8(utf8.count >> 8), UInt8(utf8.count & 255)] + utf8
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0,
                                                 blockBufferOut: &block) == noErr, let block,
              CMBlockBufferReplaceDataBytes(with: &bytes, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(duration: range.duration, presentationTimeStamp: range.start, decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: fd, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                             sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        return sample
    }

    private static func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }

    /// AAC kodlayıcısının bu örnekleme hızı ve kanal sayısında kabul ettiği hedefe en yakın bit hızı.
    private static func nearestValidAACBitrate(rate: Double, channels: Int, target: Int) -> Int? {
        guard let inFmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)) else { return nil }
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
                                               mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
                                               mBitsPerChannel: 0, mReserved: 0)
        guard let outFmt = AVAudioFormat(streamDescription: &asbd),
              let converter = AVAudioConverter(from: inFmt, to: outFmt),
              let ranges = converter.applicableEncodeBitRates else { return nil }
        let valid = ranges.map(\.intValue).filter { $0 > 0 }.sorted()
        guard !valid.isEmpty else { return nil }
        return valid.last { $0 <= target } ?? valid.first
    }
}

private final class Pump: @unchecked Sendable {
    let output: AVAssetReaderOutput
    let input: AVAssetWriterInput
    let isVideo: Bool
    let targetFrameInterval: Double
    private(set) var appendFailed = false

    init(output: AVAssetReaderOutput, input: AVAssetWriterInput, isVideo: Bool, targetFrameInterval: Double) {
        self.output = output; self.input = input; self.isVideo = isVideo; self.targetFrameInterval = targetFrameInterval
    }

    func run(reader: AVAssetReader, writer: AVAssetWriter, cancel: CancelFlag, time: @escaping (Double) -> Void) async {
        let queue = DispatchQueue(label: "kucult.pump.\(isVideo ? "v" : "a")")
        var token = -1
        defer { cancel.removeHandler(token) }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            var finished = false
            var nextKeepTime = -Double.infinity
            var lastReport = 0.0
            func finish() {
                guard !finished else { return }
                finished = true
                if writer.status == .writing { input.markAsFinished() }
                c.resume()
            }
            token = cancel.onCancel {
                queue.async { finish() }
            }
            input.requestMediaDataWhenReady(on: queue) { [self] in
                while !finished && input.isReadyForMoreMediaData {
                    if cancel.isSet || reader.status != .reading || writer.status == .failed || writer.status == .cancelled {
                        finish(); return
                    }
                    guard let sample = output.copyNextSampleBuffer() else { finish(); return }
                    let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    if targetFrameInterval > 0, t.isFinite {
                        if nextKeepTime == -Double.infinity {
                            nextKeepTime = t + targetFrameInterval
                        } else if t + 0.002 < nextKeepTime {
                            continue
                        } else {
                            let next = nextKeepTime + targetFrameInterval
                            nextKeepTime = next <= t ? t + targetFrameInterval : next
                        }
                    }
                    if t.isFinite, t - lastReport > 0.25 { lastReport = t; time(t) }
                    if !input.append(sample) {
                        appendFailed = true
                        reader.cancelReading()
                        finish()
                        return
                    }
                }
            }
        }
    }
}
