// Dosya inceleyici: `incele <dosya>` tek satır `anahtar=değer` yazar.
//   video/ses: w h fps vcodec rot audio sub etext video chap meta dur
//   PDF:       pages signed restricted
//   görsel:    pw ph type gainmap (Apple ya da ISO) palette trns (PNG parçaları)
import AVFoundation
import ImageIO
import PDFKit

setvbuf(stdout, nil, _IONBF, 0)
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let ext = url.pathExtension.lowercased()

func fourcc(_ v: FourCharCode) -> String {
    String(bytes: [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)], encoding: .ascii) ?? "?"
}

// Görev 2'deki PDFCompressor.signatureState ile aynı mantık; incele bağımsız derlendiği için kopyadır.
func isSigned(_ doc: CGPDFDocument) -> Bool {
    guard let catalog = doc.catalog else { return false }
    var perms: CGPDFDictionaryRef?
    if CGPDFDictionaryGetDictionary(catalog, "Perms", &perms), let perms {
        var ref: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(perms, "DocMDP", &ref) || CGPDFDictionaryGetDictionary(perms, "UR3", &ref) {
            return true
        }
    }
    var form: CGPDFDictionaryRef?
    guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &form), let form else { return false }
    var fields: CGPDFArrayRef?
    guard CGPDFDictionaryGetArray(form, "Fields", &fields), let fields else { return false }
    func walk(_ arr: CGPDFArrayRef, inheritedSig: Bool) -> Bool {
        for i in 0..<CGPDFArrayGetCount(arr) {
            var f: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(arr, i, &f), let f else { continue }
            var ft: UnsafePointer<CChar>?
            let sig = CGPDFDictionaryGetName(f, "FT", &ft) ? String(cString: ft!) == "Sig" : inheritedSig
            var v: CGPDFObjectRef?
            if sig, CGPDFDictionaryGetObject(f, "V", &v), let v, CGPDFObjectGetType(v) == .dictionary { return true }
            var kids: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(f, "Kids", &kids), let kids, walk(kids, inheritedSig: sig) { return true }
        }
        return false
    }
    return walk(fields, inheritedSig: false)
}

if ext == "pdf" {
    let d = PDFDocument(url: url)
    let cg = CGPDFDocument(url as CFURL)
    print("pages=\(d?.pageCount ?? 0) signed=\(cg.map { isSigned($0) ? 1 : 0 } ?? 0) restricted=\((d?.isEncrypted ?? false) ? 1 : 0)")
    exit(0)
}

if let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0,
   let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any], p[kCGImagePropertyPixelWidth] != nil,
   !["mov", "mp4", "m4a", "wav", "m4v"].contains(ext) {
    let gain = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeHDRGainMap) != nil
        || CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, kCGImageAuxiliaryDataTypeISOGainMap) != nil
    var chunks = Set<String>()
    if ext == "png", let d = try? Data(contentsOf: url) {
        var i = 8
        while i + 8 <= d.count {
            let n = d[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
            chunks.insert(String(bytes: d[i + 4..<i + 8], encoding: .ascii) ?? "")
            i += 12 + n
        }
    }
    let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
    print("pw=\(p[kCGImagePropertyPixelWidth]!) ph=\(p[kCGImagePropertyPixelHeight]!) type=\(CGImageSourceGetType(src)! as String)"
          + " gainmap=\(gain ? 1 : 0) palette=\(chunks.contains("PLTE") ? 1 : 0) trns=\(chunks.contains("tRNS") ? 1 : 0)"
          + " iccp=\(chunks.contains("iCCP") ? 1 : 0) phys=\(chunks.contains("pHYs") ? 1 : 0)"
          + " exifw=\(exif?[kCGImagePropertyExifPixelXDimension] as? Int ?? 0)")
    exit(0)
}

let asset = AVURLAsset(url: url)
Task {
  do {
    var kv: [String] = []
    let tracks = try await asset.load(.tracks)
    let dur = try await asset.load(.duration).seconds
    if let v = tracks.first(where: { $0.mediaType == .video }) {
        let (sz, tr, fps, fds) = try await v.load(.naturalSize, .preferredTransform, .nominalFrameRate, .formatDescriptions)
        kv += ["w=\(Int(abs(sz.width)))", "h=\(Int(abs(sz.height)))", "fps=\(Int(fps.rounded()))",
               "vcodec=\(fds.first.map { fourcc(CMFormatDescriptionGetMediaSubType($0)) } ?? "?")",
               "rot=\(Int((atan2(tr.b, tr.a) * 180 / .pi).rounded()))"]
    }
    kv.append("audio=\(tracks.filter { $0.mediaType == .audio }.count)")
    kv.append("sub=\(tracks.filter { $0.mediaType == .subtitle }.count)")
    var etext = 0, video = 0
    for t in tracks {
        if t.mediaType == .text, try await t.load(.isEnabled) { etext += 1 }
        if t.mediaType == .video { video += 1 }
    }
    kv.append("etext=\(etext)")      // açık metin izi: oynatıcı altyazı gibi gösterebilir
    kv.append("video=\(video)")
    var chap = 0
    if let loc = try await asset.load(.availableChapterLocales).first {
        chap = try await asset.loadChapterMetadataGroups(withTitleLocale: loc, containingItemsWithCommonKeys: []).count
    }
    kv.append("chap=\(chap)")
    kv.append("meta=\(tracks.filter { $0.mediaType == .metadata }.count)")
    kv.append(String(format: "dur=%.1f", dur))
    print(kv.joined(separator: " "))
  } catch {
    print("hata=\(error.localizedDescription.replacingOccurrences(of: " ", with: "_"))")
  }
  exit(0)
}
dispatchMain()
