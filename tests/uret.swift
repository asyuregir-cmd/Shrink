// Deneme dosyası üretici.
//   uret <klasör> [ad...]   adı verilen dosyaları (verilmezse hepsini) üretir
//   uret cok <n> <klasör>   n adet küçük PNG üretir
import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import PDFKit
import UniformTypeIdentifiers
import VideoToolbox

setvbuf(stdout, nil, _IONBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
let fm = FileManager.default

// MARK: Görsel

let ci = CIContext()

/// Renk geçişi + gürültü: sıkıştırılınca gerçek fotoğraf gibi davranır.
func photoImage(_ w: Int, _ h: Int, shift: CGFloat = 0) -> CIImage {
    let noise = CIFilter(name: "CIRandomGenerator")!.outputImage!
        .transformed(by: CGAffineTransform(translationX: shift * 7, y: shift * 3))
        .applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.22)])
    let grad = CIFilter(name: "CILinearGradient", parameters: [
        "inputPoint0": CIVector(x: shift * 10, y: 0), "inputPoint1": CIVector(x: CGFloat(w), y: CGFloat(h)),
        "inputColor0": CIColor(red: 1, green: 0.45, blue: 0.1), "inputColor1": CIColor(red: 0.1, green: 0.3, blue: 1),
    ])!.outputImage!
    return noise.composited(over: grad).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
}

func cgImage(_ img: CIImage, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) -> CGImage {
    ci.createCGImage(img, from: img.extent, format: .RGBA8, colorSpace: space)!
}

func writeImage(_ img: CGImage, _ url: URL, _ type: UTType, quality: Double = 0.95, dpi: Int? = nil) {
    let d = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
    var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
    if let dpi {
        props[kCGImagePropertyDPIWidth] = dpi
        props[kCGImagePropertyDPIHeight] = dpi
    }
    CGImageDestinationAddImage(d, img, props as CFDictionary)
    precondition(CGImageDestinationFinalize(d), "görsel yazılamadı: \(url.lastPathComponent)")
}

func jpegData(_ img: CGImage, quality: Double = 0.95) -> Data {
    let data = NSMutableData()
    let d = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
    CGImageDestinationFinalize(d)
    return data as Data
}

func drawn(_ w: Int, _ h: Int, alpha: Bool, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!,
           _ body: (CGContext) -> Void) -> CGImage {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    if !alpha { ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h)) }
    body(ctx)
    return ctx.makeImage()!
}

/// Ekran görüntüsü benzeri: renkli kutular ve kenarları yumuşatılmış yazı satırları; alfa kanalı var ama tamamen opak.
func screenshot(w: Int = 2400, h: Int = 1600, space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!, gradient: Bool = false) -> CGImage {
    drawn(w, h, alpha: false, space: space) { c in
        if gradient {
            // Masaüstü resmi gibi yumuşak geçiş: görüntünün ~1/9'u
            let g = CGGradient(colorsSpace: space, colors: [CGColor(red: 0.1, green: 0.3, blue: 0.7, alpha: 1),
                                                           CGColor(red: 0.9, green: 0.5, blue: 0.3, alpha: 1)] as CFArray, locations: nil)!
            c.saveGState(); c.clip(to: CGRect(x: 1600, y: 1066, width: 800, height: 534))
            c.drawLinearGradient(g, start: CGPoint(x: 1600, y: 1066), end: CGPoint(x: 2400, y: 1600), options: [])
            c.restoreGState()
        }
        for i in 0..<40 {
            c.setFillColor(CGColor(red: CGFloat(i % 5) / 5, green: CGFloat(i % 7) / 7, blue: 0.8, alpha: 1))
            c.fill(CGRect(x: 40 + (i % 8) * 290, y: 40 + (i / 8) * 300, width: 260, height: 120))
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 22), .foregroundColor: NSColor.darkGray]
        for row in 0..<60 {
            let line = "Satır \(row): Küçült uygulaması ekran görüntüsü denemesi — öğrenci listesi, ders programı, duyuru \(row * 37)"
            (line as NSString).draw(at: NSPoint(x: 40 + (row % 3) * 12, y: 20 + row * 26), withAttributes: attrs)
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

// MARK: Video

let rgbaKeys: (Int, Int, Int, Int) -> [CFString: Any] = {
    [kCMTextFormatDescriptionColor_Red: $0, kCMTextFormatDescriptionColor_Green: $1,
     kCMTextFormatDescriptionColor_Blue: $2, kCMTextFormatDescriptionColor_Alpha: $3]
}
/// tx3g biçim tanımı bu uzantılar olmadan yazılamıyor (-12712).
let tx3gExtensions: [CFString: Any] = [
    kCMTextFormatDescriptionExtension_DisplayFlags: 0,
    kCMTextFormatDescriptionExtension_BackgroundColor: rgbaKeys(0, 0, 0, 0),
    kCMTextFormatDescriptionExtension_DefaultTextBox: [kCMTextFormatDescriptionRect_Top: 0, kCMTextFormatDescriptionRect_Left: 0,
                                                       kCMTextFormatDescriptionRect_Bottom: 0, kCMTextFormatDescriptionRect_Right: 0],
    kCMTextFormatDescriptionExtension_DefaultStyle: [kCMTextFormatDescriptionStyle_StartChar: 0, kCMTextFormatDescriptionStyle_EndChar: 0,
                                                     kCMTextFormatDescriptionStyle_Font: 1, kCMTextFormatDescriptionStyle_FontFace: 0,
                                                     kCMTextFormatDescriptionStyle_ForegroundColor: rgbaKeys(255, 255, 255, 255),
                                                     kCMTextFormatDescriptionStyle_FontSize: 18],
    kCMTextFormatDescriptionExtension_HorizontalJustification: 1,
    kCMTextFormatDescriptionExtension_VerticalJustification: -1,
    kCMTextFormatDescriptionExtension_FontTable: ["1": "Sans-Serif"],
]

func textSample(_ s: String, _ fd: CMFormatDescription, _ t: Double, _ d: Double) -> CMSampleBuffer {
    var bytes = [UInt8(s.utf8.count >> 8), UInt8(s.utf8.count & 255)] + Array(s.utf8)
    var bb: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil,
                                       customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &bb)
    CMBlockBufferReplaceDataBytes(with: &bytes, blockBuffer: bb!, offsetIntoDestination: 0, dataLength: bytes.count)
    var timing = CMSampleTimingInfo(duration: CMTime(seconds: d, preferredTimescale: 600),
                                    presentationTimeStamp: CMTime(seconds: t, preferredTimescale: 600), decodeTimeStamp: .invalid)
    var size = bytes.count
    var sb: CMSampleBuffer?
    CMSampleBufferCreate(allocator: nil, dataBuffer: bb, dataReady: true, makeDataReadyCallback: nil, refcon: nil, formatDescription: fd,
                         sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                         sampleSizeArray: &size, sampleBufferOut: &sb)
    return sb!
}

struct VideoSpec {
    var w = 1920, h = 1080, fps: Int32 = 30, secs = 4.0, bitrate = 20_000_000
    var rotate = false, hdr = false
    var audio: [String] = ["tur"]          // her öğe bir ses izi, dil kodu
    var subtitle = false, chapters = false, mebx = false, meta = false
    /// Sinematik moddaki derinlik izi gibi kapalı ikinci görüntü izi
    var extraVideo = false
    /// Her karede aynı görüntü (slayt, ekran kaydı gibi)
    var still = false
}

func writeVideo(_ url: URL, _ v: VideoSpec) {
    try? fm.removeItem(at: url)
    let writer = try! AVAssetWriter(outputURL: url, fileType: .mov)
    let color: [String: Any] = v.hdr
        ? [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
           AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
        : [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2, AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
           AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
    let vin = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: v.hdr ? AVVideoCodecType.hevc : AVVideoCodecType.h264, AVVideoWidthKey: v.w, AVVideoHeightKey: v.h,
        AVVideoColorPropertiesKey: color,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: v.bitrate,
                                          AVVideoProfileLevelKey: v.hdr ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : AVVideoProfileLevelH264HighAutoLevel] as [String: Any],
    ])
    if v.rotate { vin.transform = CGAffineTransform(rotationAngle: .pi / 2) }
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vin, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: v.hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: v.w, kCVPixelBufferHeightKey as String: v.h, kCVPixelBufferIOSurfacePropertiesKey as String: [:]])
    writer.add(vin)

    var layout = AudioChannelLayout()
    layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
    let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
    var audioInputs: [AVAssetWriterInput] = []
    for (i, lang) in v.audio.enumerated() {
        let ain = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false, AVChannelLayoutKey: layoutData])
        ain.languageCode = lang
        ain.marksOutputTrackAsEnabled = i == 0
        writer.add(ain)
        audioInputs.append(ain)
    }
    if audioInputs.count > 1 { writer.add(AVAssetWriterInputGroup(inputs: audioInputs, defaultInput: audioInputs[0])) }

    var textJobs: [(AVAssetWriterInput, [CMSampleBuffer])] = []
    if v.subtitle {
        var fd: CMFormatDescription?
        CMFormatDescriptionCreate(allocator: nil, mediaType: kCMMediaType_Subtitle, mediaSubType: kCMSubtitleFormatType_3GText,
                                  extensions: tx3gExtensions as CFDictionary, formatDescriptionOut: &fd)
        let sin = AVAssetWriterInput(mediaType: .subtitle, outputSettings: nil, sourceFormatHint: fd)
        sin.languageCode = "tur"
        writer.add(sin)
        textJobs.append((sin, [textSample("Merhaba", fd!, 0, v.secs / 2), textSample("Hoşça kal", fd!, v.secs / 2, v.secs / 2)]))
    }
    if v.chapters {
        var fd: CMFormatDescription?
        CMFormatDescriptionCreate(allocator: nil, mediaType: kCMMediaType_Text, mediaSubType: kCMTextFormatType_3GText,
                                  extensions: tx3gExtensions as CFDictionary, formatDescriptionOut: &fd)
        let cin = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: fd)
        cin.marksOutputTrackAsEnabled = false
        writer.add(cin)
        vin.addTrackAssociation(withTrackOf: cin, type: AVAssetTrack.AssociationType.chapterList.rawValue)
        textJobs.append((cin, [textSample("Giriş", fd!, 0, v.secs / 2), textSample("Son", fd!, v.secs / 2, v.secs / 2)]))
    }
    var extra: (AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor)?
    if v.extraVideo {
        let xin = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240])
        xin.marksOutputTrackAsEnabled = false
        let xad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: xin, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240])
        writer.add(xin)
        extra = (xin, xad)
    }
    var metaJob: (AVAssetWriterInputMetadataAdaptor, AVTimedMetadataGroup)?
    if v.mebx {
        let id = AVMetadataItem.identifier(forKey: "com.apple.quicktime.scene-illuminance", keySpace: .quickTimeMetadata)!
        var fd: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: nil, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [[kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: id.rawValue,
                                      kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: kCMMetadataBaseDataType_SInt32]] as CFArray,
            formatDescriptionOut: &fd)
        let min = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: fd)
        let a = AVAssetWriterInputMetadataAdaptor(assetWriterInput: min)
        writer.add(min)
        min.addTrackAssociation(withTrackOf: vin, type: AVAssetTrack.AssociationType.metadataReferent.rawValue)
        let item = AVMutableMetadataItem()
        item.identifier = id; item.value = 42 as NSNumber; item.dataType = kCMMetadataBaseDataType_SInt32 as String
        metaJob = (a, AVTimedMetadataGroup(items: [item], timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: v.secs, preferredTimescale: 600))))
    }
    if v.meta {
        let date = AVMutableMetadataItem(); date.identifier = .quickTimeMetadataCreationDate; date.value = "2026-05-01T10:20:30+0300" as NSString
        let loc = AVMutableMetadataItem(); loc.identifier = .quickTimeMetadataLocationISO6709; loc.value = "+41.0438+029.0094+050.000/" as NSString
        writer.metadata = [date, loc]
    }

    precondition(writer.startWriting(), "yazılamadı: \(String(describing: writer.error))")
    writer.startSession(atSourceTime: .zero)

    // Yazıcı izleri iç içe yazdığı için her giriş kendi iş parçacığında beslenir
    let group = DispatchGroup()
    for (input, samples) in textJobs {
        group.enter()
        DispatchQueue.global().async {
            for s in samples { while !input.isReadyForMoreMediaData { usleep(500) }; input.append(s) }
            input.markAsFinished(); group.leave()
        }
    }
    if let (a, g) = metaJob {
        group.enter()
        DispatchQueue.global().async {
            while !a.assetWriterInput.isReadyForMoreMediaData { usleep(500) }
            a.append(g); a.assetWriterInput.markAsFinished(); group.leave()
        }
    }
    if let (xin, xad) = extra {
        group.enter()
        DispatchQueue.global().async {
            for i in 0..<Int(v.secs * Double(v.fps)) {
                while !xin.isReadyForMoreMediaData { usleep(500) }
                var pb: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, xad.pixelBufferPool!, &pb)
                xad.append(pb!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: v.fps))
            }
            xin.markAsFinished(); group.leave()
        }
    }
    for (k, ain) in audioInputs.enumerated() {
        group.enter()
        DispatchQueue.global().async {
            writeTone(ain, secs: v.secs, freq: 440 + Double(k) * 110)
            group.leave()
        }
    }
    let space = v.hdr ? CGColorSpace(name: CGColorSpace.itur_2100_HLG)! : CGColorSpace(name: CGColorSpace.sRGB)!
    let frames = Int(v.secs * Double(v.fps))
    for i in 0..<frames {
        while !vin.isReadyForMoreMediaData { usleep(500) }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
        let img = photoImage(v.w, v.h, shift: v.still ? 0 : CGFloat(i))
        ci.render(img, to: pb!, bounds: img.extent, colorSpace: space)
        adaptor.append(pb!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: v.fps))
    }
    vin.markAsFinished()
    group.wait()
    let sem = DispatchSemaphore(value: 0)
    writer.finishWriting { sem.signal() }
    sem.wait()
    precondition(writer.status == .completed, "video yazılamadı: \(String(describing: writer.error))")
}

func writeTone(_ input: AVAssetWriterInput, secs: Double, freq: Double) {
    let sr = 48000.0, total = Int(secs * sr), chunk = 4800
    var fmt = AudioStreamBasicDescription(mSampleRate: sr, mFormatID: kAudioFormatLinearPCM,
                                          mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                          mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
                                          mBitsPerChannel: 16, mReserved: 0)
    var fd: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &fmt, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                   extensions: nil, formatDescriptionOut: &fd)
    var pos = 0
    while pos < total {
        while !input.isReadyForMoreMediaData { usleep(500) }
        let n = min(chunk, total - pos)
        var samples = [Int16](repeating: 0, count: n * 2)
        for k in 0..<n {
            let x = Double(pos + k)
            let v = Int16(sin(x * 2 * .pi * freq / sr) * 7000 + sin(x * 0.37) * 2500 + Double.random(in: -900...900))
            samples[2 * k] = v; samples[2 * k + 1] = v
        }
        var bb: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: n * 4, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: n * 4, flags: 0, blockBufferOut: &bb)
        samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb!, offsetIntoDestination: 0, dataLength: n * 4) }
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: bb!, formatDescription: fd!, sampleCount: n,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue(pos), timescale: 48000),
                                                             packetDescriptions: nil, sampleBufferOut: &sb)
        input.append(sb!)
        pos += n
    }
    input.markAsFinished()
}

/// Sesli kitap benzeri m4a: AAC ses ve sese bağlı iki bölümlük gizli metin izi.
func writeChapteredAudio(_ url: URL, secs: Double) {
    try? fm.removeItem(at: url)
    let writer = try! AVAssetWriter(outputURL: url, fileType: .m4a)
    var layout = AudioChannelLayout()
    layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
    let ain = AVAssetWriterInput(mediaType: .audio, outputSettings: [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000,
        AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)])
    writer.add(ain)
    var fd: CMFormatDescription?
    CMFormatDescriptionCreate(allocator: nil, mediaType: kCMMediaType_Text, mediaSubType: kCMTextFormatType_3GText,
                              extensions: tx3gExtensions as CFDictionary, formatDescriptionOut: &fd)
    let cin = AVAssetWriterInput(mediaType: .text, outputSettings: nil, sourceFormatHint: fd)
    cin.marksOutputTrackAsEnabled = false
    writer.add(cin)
    ain.addTrackAssociation(withTrackOf: cin, type: AVAssetTrack.AssociationType.chapterList.rawValue)
    precondition(writer.startWriting())
    writer.startSession(atSourceTime: .zero)
    let group = DispatchGroup()
    group.enter()
    DispatchQueue.global().async {
        for s in [textSample("Birinci bölüm", fd!, 0, secs / 2), textSample("İkinci bölüm", fd!, secs / 2, secs / 2)] {
            while !cin.isReadyForMoreMediaData { usleep(500) }; cin.append(s)
        }
        cin.markAsFinished(); group.leave()
    }
    writeTone(ain, secs: secs, freq: 330)
    group.wait()
    let sem = DispatchSemaphore(value: 0)
    writer.finishWriting { sem.signal() }
    sem.wait()
    precondition(writer.status == .completed, "m4a yazılamadı: \(String(describing: writer.error))")
}

/// ISO gain map'li HDR fotoğraf: SDR taban + 1 EV parlak sürüm.
func writeHDR(_ url: URL, heic: Bool, w: Int = 2000, h: Int = 1500) {
    // Yoğun gürültü +EV'de düzensiz kırpılıp gain map'i gürültüye boğuyor; gerçek fotoğrafa yakın, hafif gürültülü taban
    let base = photoImage(w, h).applyingFilter("CIGaussianBlur", parameters: ["inputRadius": 1.5])
        .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    let hdr = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.0])
    let space = CGColorSpace(name: CGColorSpace.displayP3)!
    // Fotoğraf makinesi gibi EXIF piksel boyutu yazılır (küçültmede güncellenmesi denetlenir)
    let tagged = base.settingProperties([kCGImagePropertyExifDictionary as String: [
        kCGImagePropertyExifPixelXDimension as String: w, kCGImagePropertyExifPixelYDimension as String: h]])
    if heic {
        // iPhone HEIC'leri gibi büyük ve yüksek kaliteli
        try! ci.writeHEIFRepresentation(of: tagged, to: url, format: .RGBA8, colorSpace: space, options: [
            .hdrImage: hdr, CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95])
    } else {
        try! ci.writeJPEGRepresentation(of: tagged, to: url, colorSpace: space, options: [.hdrImage: hdr])
    }
}

// MARK: PDF

enum SigKind { case none, signed, signedNested, empty, nullValue }

/// Elle yazılmış tek sayfalık PDF: sayfada bir JPEG ve isteğe bağlı imza alanı.
/// zlib akışı (FlateDecode): ham DEFLATE + başlık + Adler-32.
func zlibData(_ raw: Data) -> Data {
    var out = Data([0x78, 0x9C])
    out.append(try! (raw as NSData).compressed(using: .zlib) as Data)
    var a: UInt32 = 1, b: UInt32 = 0
    for byte in raw { a = (a + UInt32(byte)) % 65521; b = (b + a) % 65521 }
    let adler = (b << 16) | a
    out.append(contentsOf: [UInt8(adler >> 24), UInt8(adler >> 16 & 255), UInt8(adler >> 8 & 255), UInt8(adler & 255)])
    return out
}

/// Ham RGB pikseller (JPEG olmayan görsel).
func rgbData(_ img: CGImage) -> Data {
    let w = img.width, h = img.height
    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    var rgb = Data(capacity: w * h * 3)
    for i in 0..<(w * h) { rgb.append(contentsOf: rgba[i * 4..<i * 4 + 3]) }
    return rgb
}

func writeHandPDF(_ url: URL, jpeg: Data, pw: Int, ph: Int, sig: SigKind, flate: Bool = false) {
    var objs: [Data] = []
    func s(_ str: String) -> Data { Data(str.utf8) }
    let hasForm = sig != .none
    objs.append(s("<< /Type /Catalog /Pages 2 0 R\(hasForm ? " /AcroForm 5 0 R" : "") >>"))
    objs.append(s("<< /Type /Pages /Kids [3 0 R] /Count 1 >>"))
    objs.append(s("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Resources << /XObject << /Im0 4 0 R >> >> /Contents 6 0 R\(hasForm ? " /Annots [7 0 R]" : "") >>"))
    var img = s("<< /Type /XObject /Subtype /Image /Width \(pw) /Height \(ph) /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /\(flate ? "FlateDecode" : "DCTDecode") /Length \(jpeg.count) >>\nstream\n")
    img.append(jpeg); img.append(s("\nendstream"))
    objs.append(img)
    objs.append(s("<< /Fields [\(sig == .signedNested ? 8 : 7) 0 R] /SigFlags 3 >>"))
    let content = "q 595 0 0 842 0 0 cm /Im0 Do Q"
    objs.append(s("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream"))
    let rect = "/Rect [50 50 250 100] /P 3 0 R /F 4"
    switch sig {
    case .none: objs.append(s("<< >>"))
    case .signed: objs.append(s("<< /Type /Annot /Subtype /Widget /FT /Sig /T (imza) \(rect) /V 9 0 R >>"))
    case .empty: objs.append(s("<< /Type /Annot /Subtype /Widget /FT /Sig /T (imza) \(rect) >>"))
    case .nullValue: objs.append(s("<< /Type /Annot /Subtype /Widget /FT /Sig /T (imza) \(rect) /V null >>"))
    case .signedNested: objs.append(s("<< /Type /Annot /Subtype /Widget /Parent 8 0 R \(rect) /V 9 0 R >>"))
    }
    objs.append(s("<< /FT /Sig /T (ust) /Kids [7 0 R] >>"))
    objs.append(s("<< /Type /Sig /Filter /Adobe.PPKLite /SubFilter /adbe.pkcs7.detached /Contents <00> /ByteRange [0 0 0 0] >>"))

    var out = s("%PDF-1.7\n%\u{E2}\u{E3}\u{CF}\u{D3}\n")
    var offsets: [Int] = []
    for (i, o) in objs.enumerated() {
        offsets.append(out.count)
        out.append(s("\(i + 1) 0 obj\n")); out.append(o); out.append(s("\nendobj\n"))
    }
    let xref = out.count
    out.append(s("xref\n0 \(objs.count + 1)\n0000000000 65535 f \n"))
    for o in offsets { out.append(s(String(format: "%010d 00000 n \n", o))) }
    out.append(s("trailer\n<< /Size \(objs.count + 1) /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n"))
    try! out.write(to: url)
}

/// Taranmış belge benzeri: sayfa başı tam boy fotoğraf, 2. sayfa 90° dönük.
func writeScanPDF(_ url: URL, pages: Int = 3, w: Int = 2480, h: Int = 3508) {
    let doc = PDFDocument()
    for i in 0..<pages {
        let rep = NSBitmapImageRep(cgImage: cgImage(photoImage(w, h, shift: CGFloat(i * 50))))
        rep.size = NSSize(width: 595, height: 842)
        let img = NSImage(size: rep.size); img.addRepresentation(rep)
        let p = PDFPage(image: img)!
        if i == 1 { p.rotation = 90 }
        doc.insert(p, at: i)
    }
    precondition(doc.write(to: url))
}

// MARK: Üretim

func run(_ tool: String, _ a: [String], cwd: URL) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool); p.arguments = a; p.currentDirectoryURL = cwd
    try! p.run(); p.waitUntilExit()
    precondition(p.terminationStatus == 0, "\(tool) başarısız")
}

if args.first == "cok" {
    let n = Int(args[1])!, dir = URL(fileURLWithPath: args[2])
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let small = drawn(64, 64, alpha: true) { c in c.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1)); c.fill(CGRect(x: 8, y: 8, width: 48, height: 48)) }
    for i in 0..<n { writeImage(small, dir.appendingPathComponent("k\(i).png"), .png) }
    exit(0)
}

let dir = URL(fileURLWithPath: args[0])
try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
func u(_ name: String) -> URL { dir.appendingPathComponent(name) }

let makers: [(String, () -> Void)] = [
    ("foto.jpg", { writeImage(cgImage(photoImage(4032, 3024)), u("foto.jpg"), .jpeg) }),
    ("saydam.png", {
        writeImage(drawn(1600, 1200, alpha: true) { c in
            c.setFillColor(CGColor(red: 0.9, green: 0.2, blue: 0.3, alpha: 0.7)); c.fillEllipse(in: CGRect(x: 200, y: 100, width: 1200, height: 1000))
        }, u("saydam.png"), .png)
    }),
    ("opak.png", { writeImage(screenshot(), u("opak.png"), .png) }),
    ("dikey60.mov", { writeVideo(u("dikey60.mov"), VideoSpec(fps: 60, secs: 8, bitrate: 40_000_000, rotate: true, meta: true)) }),
    ("uzun.mov", { writeVideo(u("uzun.mov"), VideoSpec(secs: 40, bitrate: 12_000_000)) }),
    ("sessiz.mov", { writeVideo(u("sessiz.mov"), VideoSpec(secs: 20, bitrate: 12_000_000, audio: [])) }),
    ("coklu.mov", { writeVideo(u("coklu.mov"), VideoSpec(fps: 30, secs: 4, rotate: true, audio: ["tur", "eng"], subtitle: true, chapters: true)) }),
    ("iphone.mov", { writeVideo(u("iphone.mov"), VideoSpec(secs: 4, mebx: true, meta: true)) }),
    ("durgun.mov", { writeVideo(u("durgun.mov"), VideoSpec(secs: 10, bitrate: 20_000_000, audio: [], still: true)) }),
    ("p3.png", { writeImage(screenshot(space: CGColorSpace(name: CGColorSpace.displayP3)!), u("p3.png"), .png) }),
    ("degrade.png", { writeImage(screenshot(gradient: true), u("degrade.png"), .png) }),
    ("buyuk.png", { writeImage(cgImage(photoImage(6000, 4000)), u("buyuk.png"), .png) }),
    ("fotograf.png", { writeImage(cgImage(photoImage(2000, 1500)), u("fotograf.png"), .png) }),
    ("hdr.heic", { writeHDR(u("hdr.heic"), heic: true, w: 4032, h: 3024) }),
    ("hdr.jpg", { writeHDR(u("hdr.jpg"), heic: false) }),
    ("sinematik.mov", { writeVideo(u("sinematik.mov"), VideoSpec(secs: 4, extraVideo: true)) }),
    ("kitap.m4a", { writeChapteredAudio(u("kitap.m4a"), secs: 20) }),
    ("tarama.pdf", { writeScanPDF(u("tarama.pdf")) }),
    ("imzali.pdf", { writeHandPDF(u("imzali.pdf"), jpeg: jpegData(cgImage(photoImage(2000, 1500))), pw: 2000, ph: 1500, sig: .signed) }),
    ("imzali-ic.pdf", { writeHandPDF(u("imzali-ic.pdf"), jpeg: jpegData(cgImage(photoImage(2000, 1500))), pw: 2000, ph: 1500, sig: .signedNested) }),
    ("bos-imza.pdf", { writeHandPDF(u("bos-imza.pdf"), jpeg: jpegData(cgImage(photoImage(2000, 1500))), pw: 2000, ph: 1500, sig: .empty) }),
    ("uzun.pdf", { writeScanPDF(u("uzun.pdf"), pages: 20, w: 1240, h: 1754) }),
    ("duz.pdf", {
        let img = cgImage(photoImage(1800, 1350))
        writeHandPDF(u("duz.pdf"), jpeg: zlibData(rgbData(img)), pw: 1800, ph: 1350, sig: .none, flate: true)
    }),
    ("kisitli.pdf", {
        if !fm.fileExists(atPath: u("tarama.pdf").path) { writeScanPDF(u("tarama.pdf")) }
        let d = PDFDocument(url: u("tarama.pdf"))!
        precondition(d.write(to: u("kisitli.pdf"), withOptions: [.ownerPasswordOption: "x",
            .accessPermissionsOption: PDFAccessPermissions.allowsLowQualityPrinting.rawValue]))
    }),
    ("sifreli.pdf", {
        if !fm.fileExists(atPath: u("tarama.pdf").path) { writeScanPDF(u("tarama.pdf")) }
        let d = PDFDocument(url: u("tarama.pdf"))!
        precondition(d.write(to: u("sifreli.pdf"), withOptions: [.userPasswordOption: "x", .ownerPasswordOption: "y"]))
    }),
    ("belge.docx", { makeDocx(u("belge.docx")) }),
    ("imzali.docx", { makeDocx(u("imzali.docx"), signed: true) }),
    ("sifreli.docx", {
        let bytes: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] + [UInt8](repeating: 0, count: 504)
        try! Data(bytes).write(to: u("sifreli.docx"))
    }),
    ("null-imza.pdf", { writeHandPDF(u("null-imza.pdf"), jpeg: jpegData(cgImage(photoImage(2000, 1500))), pw: 2000, ph: 1500, sig: .nullValue) }),
    ("dpi.png", { writeImage(screenshot(), u("dpi.png"), .png, dpi: 144) }),
    ("genis.png", { writeImage(screenshot(w: 2560, h: 1600), u("genis.png"), .png) }),
    ("ses.wav", {
        let f = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let file = try! AVAudioFile(forWriting: u("ses.wav"), settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100,
                                                                        AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16])
        let buf = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: 441000)!
        buf.frameLength = 441000
        for ch in 0..<2 { for i in 0..<441000 { buf.floatChannelData![ch][i] = Float(sin(Double(i) * 2 * .pi * 440 / 44100) * 0.3) } }
        try! file.write(from: buf)
    }),
]

func makeDocx(_ url: URL, signed: Bool = false) {
    let t = dir.appendingPathComponent(".docx-\(UUID().uuidString)")
    var dirs = ["_rels", "word/_rels", "word/media"]
    if signed { dirs.append("_xmlsignatures") }
    for sub in dirs { try! fm.createDirectory(at: t.appendingPathComponent(sub), withIntermediateDirectories: true) }
    writeImage(cgImage(photoImage(4032, 3024)), t.appendingPathComponent("word/media/image1.jpeg"), .jpeg)
    writeImage(screenshot(), t.appendingPathComponent("word/media/image2.png"), .png)
    var files: [String: String] = [
        "[Content_Types].xml": #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Default Extension="jpeg" ContentType="image/jpeg"/><Default Extension="png" ContentType="image/png"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>"#,
        "_rels/.rels": #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>"#,
        "word/_rels/document.xml.rels": #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image1.jpeg"/></Relationships>"#,
        "word/document.xml": #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body><w:p><w:r><w:t>Deneme belgesi</w:t></w:r></w:p></w:body></w:document>"#,
    ]
    if signed {
        files["_xmlsignatures/sig1.xml"] = #"<?xml version="1.0" encoding="UTF-8"?><Signature xmlns="http://www.w3.org/2000/09/xmldsig#"/>"#
    }
    for (name, body) in files { try! body.write(to: t.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    try? fm.removeItem(at: url)
    run("/usr/bin/zip", ["-q", "-r", "-X", url.path, "."], cwd: t)
    try! fm.removeItem(at: t)
}

let wanted = Set(args.dropFirst())
for (name, make) in makers where wanted.isEmpty || wanted.contains(name) {
    make()
    print("üretildi \(name)")
}
