import Foundation
import UniformTypeIdentifiers

/// Word, PowerPoint ve Excel dosyaları zip arşividir; içlerindeki görseller küçültülüp yeniden paketlenir.
/// Görsellerin sayfadaki boyutu XML'de tanımlı olduğu için yerleşim değişmez.
enum OfficeCompressor {
    static func compress(_ src: URL, into dir: URL, o: Options, cancel: CancelFlag,
                         progress: @escaping (Double) -> Void) throws -> URL {
        guard o.officeImages else { throw Skipped(reason: "Office görsel küçültme kapalı") }
        let fm = FileManager.default
        let unpacked = dir.appendingPathComponent("acik")
        try run("/usr/bin/unzip", ["-q", "-o", src.path, "-d", unpacked.path])

        let mediaDirs = ["word/media", "ppt/media", "xl/media"].map { unpacked.appendingPathComponent($0) }
        var images: [URL] = []
        for mdir in mediaDirs {
            guard let items = try? fm.contentsOfDirectory(at: mdir, includingPropertiesForKeys: nil) else { continue }
            for url in items {
                if ["jpg", "jpeg", "png"].contains(url.pathExtension.lowercased()) { images.append(url) }
            }
        }
        guard !images.isEmpty else { throw NotSmaller() }

        let work = dir.appendingPathComponent("gorsel")
        for (i, url) in images.enumerated() {
            if cancel.isSet { throw CancellationError() }
            try? fm.createDirectory(at: work, withIntermediateDirectories: true)
            if let small = try? ImageCompressor.compress(url, into: work, o: o, keepFormat: true).url,
               Engine.fileSize(small) < Engine.fileSize(url) {
                try fm.removeItem(at: url)
                try fm.moveItem(at: small, to: url)
            }
            try? fm.removeItem(at: work)
            progress(Double(i + 1) / Double(images.count) * 0.9)
        }

        let out = dir.appendingPathComponent("out").appendingPathExtension(src.pathExtension.lowercased())
        try run("/usr/bin/zip", ["-q", "-r", "-X", "-9", out.path, "."], cwd: unpacked)
        return out
    }

    private static func run(_ tool: String, _ args: [String], cwd: URL? = nil) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Failure("Belge açılamadı (\(URL(fileURLWithPath: tool).lastPathComponent) hatası)") }
    }
}
