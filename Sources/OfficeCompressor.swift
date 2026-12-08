import Foundation
import UniformTypeIdentifiers

/// Word, PowerPoint ve Excel dosyaları zip arşividir; içlerindeki görseller küçültülüp yeniden paketlenir.
/// Görsellerin sayfadaki boyutu XML'de tanımlı olduğu için yerleşim değişmez.
enum OfficeCompressor {
    private static let ole2Magic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
    private static let mediaExts: Set<String> = ["jpg", "jpeg", "png"]
    private static let mediaPrefixes = ["word/media/", "ppt/media/", "xl/media/"]

    static func compress(_ src: URL, into dir: URL, o: Options, cancel: CancelFlag,
                         progress: @escaping (Double) -> Void) throws -> URL {
        guard o.officeImages else { throw Skipped(reason: "Office görsel küçültme kapalı") }
        try checkNotOLE2Encrypted(src)
        let entries = try listArchive(src, cancel: cancel)
        if entries.contains(where: { $0.hasPrefix("_xmlsignatures/") }) {
            throw Skipped(reason: "İmzalı Office belgesi, imza bozulacağı için atlandı")
        }
        let mediaEntries = filterMedia(entries)
        guard !mediaEntries.isEmpty else { throw NotSmaller() }

        let fm = FileManager.default
        let unpacked = dir.appendingPathComponent("acik")
        try run("/usr/bin/unzip", ["-q", "-o", src.path, "-d", unpacked.path], cancel: cancel)

        var images: [URL] = []
        for rel in mediaEntries {
            let url = unpacked.appendingPathComponent(rel)
            if fm.fileExists(atPath: url.path) { images.append(url) }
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
        try run("/usr/bin/zip", ["-q", "-r", "-X", "-9", out.path, "."], cwd: unpacked, cancel: cancel)
        return out
    }

    /// Yalnızca belge içindeki görselleri açıp küçülterek tahmini çıktı boyutunu hesaplar; tam zip yeniden paketleme yapmaz.
    static func estimate(_ src: URL, into dir: URL, o: Options, cancel: CancelFlag) throws -> Int64 {
        guard o.officeImages else { throw Skipped(reason: "Office görsel küçültme kapalı") }
        try checkNotOLE2Encrypted(src)
        let entries = try listArchive(src, cancel: cancel)
        if entries.contains(where: { $0.hasPrefix("_xmlsignatures/") }) {
            throw Skipped(reason: "İmzalı Office belgesi, imza bozulacağı için atlandı")
        }
        let mediaEntries = filterMedia(entries)
        guard !mediaEntries.isEmpty else { return Engine.fileSize(src) }

        let fm = FileManager.default
        let unpacked = dir.appendingPathComponent("acik")
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        var idx = 0
        while idx < mediaEntries.count {
            if cancel.isSet { throw CancellationError() }
            let end = min(idx + 100, mediaEntries.count)
            let chunk = mediaEntries[idx..<end].map(escapeGlob)
            try run("/usr/bin/unzip", ["-q", "-o", src.path] + chunk + ["-d", unpacked.path], cancel: cancel)
            idx = end
        }

        let work = dir.appendingPathComponent("gorsel")
        var saved: Int64 = 0
        for rel in mediaEntries {
            if cancel.isSet { throw CancellationError() }
            let url = unpacked.appendingPathComponent(rel)
            guard fm.fileExists(atPath: url.path) else { continue }
            try? fm.createDirectory(at: work, withIntermediateDirectories: true)
            let origSize = Engine.fileSize(url)
            if let small = try? ImageCompressor.compress(url, into: work, o: o, keepFormat: true).url {
                let newSize = Engine.fileSize(small)
                if newSize < origSize { saved += origSize - newSize }
            }
            try? fm.removeItem(at: work)
        }
        return max(1, Engine.fileSize(src) - saved)
    }

    private static func checkNotOLE2Encrypted(_ src: URL) throws {
        guard let fh = try? FileHandle(forReadingFrom: src.resolvingSymlinksInPath()) else { return }
        defer { try? fh.close() }
        if let header = try? fh.read(upToCount: 8), Array(header) == ole2Magic {
            throw Skipped(reason: "Şifreli Office belgesi atlandı")
        }
    }

    private static func listArchive(_ src: URL, cancel: CancelFlag) throws -> [String] {
        let data = try run("/usr/bin/unzip", ["-Z1", src.path], cancel: cancel, captureStdout: true)
        return String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map(String.init)
    }

    private static func filterMedia(_ entries: [String]) -> [String] {
        entries.filter { entry in
            guard !entry.hasSuffix("/"), mediaPrefixes.contains(where: { entry.hasPrefix($0) }) else { return false }
            let ext = (entry as NSString).pathExtension.lowercased()
            return mediaExts.contains(ext)
        }
    }

    private static func escapeGlob(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            if ch == "[" || ch == "*" || ch == "?" {
                out.append("[\(ch)]")
            } else {
                out.append(ch)
            }
        }
        return out
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String], cwd: URL? = nil,
                            cancel: CancelFlag, captureStdout: Bool = false) throws -> Data {
        if cancel.isSet { throw CancellationError() }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        p.standardInput = FileHandle.nullDevice
        let outPipe = captureStdout ? Pipe() : nil
        let errPipe = Pipe()
        if let outPipe {
            p.standardOutput = outPipe
        } else {
            p.standardOutput = FileHandle.nullDevice
        }
        p.standardError = errPipe

        var errData = Data()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            errGroup.leave()
        }

        let token = cancel.onCancel {
            if p.isRunning { p.terminate() }
        }
        defer { cancel.removeHandler(token) }

        try p.run()
        if cancel.isSet, p.isRunning { p.terminate() }
        let outData = outPipe?.fileHandleForReading.readDataToEndOfFile() ?? Data()
        p.waitUntilExit()
        errGroup.wait()

        if cancel.isSet { throw CancellationError() }
        if p.terminationStatus != 0 {
            let errText = String(decoding: errData, as: UTF8.self).lowercased()
            if p.terminationStatus == 81 || p.terminationStatus == 82
                || errText.contains("password") || errText.contains("encrypt") {
                throw Skipped(reason: "Şifreli Office belgesi atlandı")
            }
            throw Failure("Belge açılamadı (\(URL(fileURLWithPath: tool).lastPathComponent) hatası)")
        }
        return outData
    }
}
