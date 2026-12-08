import AppKit
import Quartz
import SwiftUI

struct ContentView: View {
    @EnvironmentObject var store: Store
    @State private var dropTargeted = false

    var body: some View {
        HStack(spacing: 0) {
            SettingsPanel()
                .frame(width: 340)
                .disabled(store.running)
            Divider()
            VStack(spacing: 0) {
                Group {
                    if store.jobs.isEmpty { DropHint() } else { JobList() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if dropTargeted {
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(Color.accentColor, lineWidth: 3)
                            .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    store.add(urls)
                    return true
                } isTargeted: { dropTargeted = $0 }
                Divider()
                BottomBar()
            }
            .frame(minWidth: 520)
        }
        .frame(minWidth: 880, minHeight: 620)
    }
}

// MARK: - Ayarlar

struct SettingsPanel: View {
    @EnvironmentObject var store: Store

    /// 0…2 düzeyler; 3 "Özel" (yalnızca gösterilir, seçilemez)
    private var level: Binding<Int> {
        Binding(get: { store.options.isCustom ? 3 : store.options.level.rawValue },
                set: { v in
                    if let l = Level(rawValue: v) { store.options = Options.preset(l, keeping: store.options) }
                })
    }

    private var imageTargetKBBinding: Binding<Int> {
        Binding(get: { store.options.imageTargetKB },
                set: { store.options.imageTargetKB = min(999_999, max(1, $0)) })
    }

    private var videoTargetMBBinding: Binding<Double> {
        Binding(get: { store.options.videoTargetMB },
                set: { store.options.videoTargetMB = min(99_999, max(0.1, $0)) })
    }

    private var pdfTargetMBBinding: Binding<Double> {
        Binding(get: { store.options.pdfTargetMB },
                set: { store.options.pdfTargetMB = min(9_999, max(0.1, $0)) })
    }

    /// Yalnızca yeni eklenen dosya türlerinin ayar bölümleri kendiliğinden açılır
    private func openSections(for kinds: Set<Kind>) {
        for kind in kinds {
            let key: String
            switch kind {
            case .image: key = "foto"
            case .video: key = "video"
            case .pdf: key = "pdf"
            case .audio, .office: key = "sesoffice"
            }
            UserDefaults.standard.set(true, forKey: "bolum.\(key)")
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            form
                .task {
                    // macOS açılışta ilk metin kutusuna odaklanıp paneli en alta kaydırıyor
                    try? await Task.sleep(for: .milliseconds(80))
                    NSApp.windows.forEach { $0.makeFirstResponder(nil) }
                    proxy.scrollTo("ust", anchor: .top)
                }
                .onAppear { openSections(for: Set(store.jobs.map(\.kind))) }
                .onChange(of: store.addedKindsEvent.id) { _, _ in openSections(for: store.addedKindsEvent.kinds) }
        }
    }

    private var form: some View {
        Form {
            Section {
                Picker("Düzey", selection: level) {
                    ForEach(Level.allCases) { Text($0.title).tag($0.rawValue) }
                    if store.options.isCustom { Text("Özel").tag(3) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .id("ust")
                Text(store.options.isCustom
                     ? "Ayarları elle değiştirdin. Bir düzey seçersen hazır değerlerine döner."
                     : store.options.level.info)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Label("Sıkıştırma düzeyi", systemImage: "dial.medium")
            } footer: {
                Text("Düzey seçmek aşağıdaki ayarları hazır değerlere getirir; istersen tek tek değiştirebilirsin.")
                    .font(.caption).foregroundStyle(.tertiary)
            }

            FoldSection("Fotoğraf", systemImage: "photo", key: "foto") {
                Picker("En uzun kenar", selection: $store.options.imageMaxSide) {
                    Text("Değiştirme").tag(0)
                    Text("3840 px (4K)").tag(3840)
                    Text("2560 px").tag(2560)
                    Text("1920 px").tag(1920)
                    Text("1600 px").tag(1600)
                    Text("1280 px").tag(1280)
                }
                Picker("Yöntem", selection: $store.options.imageMode) {
                    Text("Kaliteye göre").tag(ImageMode.quality)
                    Text("Hedef boyuta göre").tag(ImageMode.targetSize)
                }
                .pickerStyle(.segmented)
                if store.options.imageMode == .quality {
                    PercentSlider(title: "Kalite", value: $store.options.imageQuality, range: 0.3...0.95)
                } else {
                    HStack {
                        Text("Hedef boyut")
                        Spacer()
                        TextField("KB", value: imageTargetKBBinding, format: .number)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                        Text("KB").foregroundStyle(.secondary)
                        Menu {
                            ForEach([200, 500, 1000, 2000], id: \.self) { kb in
                                Button("\(kb) KB") { store.options.imageTargetKB = kb }
                            }
                        } label: { Image(systemName: "list.bullet") }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                }
                Picker("Biçim", selection: $store.options.imageFormat) {
                    Text("Aynı kalsın").tag(ImageFormat.same)
                    Text("JPEG (en uyumlu)").tag(ImageFormat.jpeg)
                    Text("HEIC (en küçük)").tag(ImageFormat.heic)
                }
                Toggle("PNG renklerini azalt", isOn: $store.options.pngQuantize)
            } footer: {
                if store.options.imageFormat == .same {
                    Text("PNG ekran görüntülerinde JPEG seçmek çok daha fazla küçültür.")
                        .font(.caption).foregroundStyle(.tertiary)
                }
            }

            FoldSection("Video", systemImage: "film", key: "video") {
                Picker(store.options.videoMode == .targetSize ? "En yüksek çözünürlük" : "Çözünürlük",
                       selection: $store.options.videoMaxShort) {
                    Text("Değiştirme").tag(0)
                    Text("4K (2160p)").tag(2160)
                    Text("1080p").tag(1080)
                    Text("720p").tag(720)
                    Text("480p").tag(480)
                }
                Picker("Kodek", selection: $store.options.videoCodec) {
                    Text("HEVC (H.265) – daha küçük").tag(VideoCodecChoice.hevc)
                    Text("H.264 – her yerde açılır").tag(VideoCodecChoice.h264)
                }
                Picker("Yöntem", selection: $store.options.videoMode) {
                    Text("Kaliteye göre").tag(VideoMode.quality)
                    Text("Hedef boyuta göre").tag(VideoMode.targetSize)
                }
                .pickerStyle(.segmented)
                if store.options.videoMode == .quality {
                    Picker("Kalite", selection: Binding(
                        get: { VideoQualityStep.nearest(store.options.videoQuality) },
                        set: { store.options.videoQuality = $0.stored })) {
                        ForEach(VideoQualityStep.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Toggle("60 fps'yi 30 fps'ye indir", isOn: $store.options.videoCap30)
                } else {
                    HStack {
                        Text("Hedef boyut")
                        Spacer()
                        TextField("MB", value: videoTargetMBBinding, format: .number.precision(.fractionLength(0...1)))
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                        Text("MB").foregroundStyle(.secondary)
                        Menu {
                            ForEach([10.0, 25, 50, 100, 250], id: \.self) { mb in
                                Button("\(Int(mb)) MB") { store.options.videoTargetMB = mb }
                            }
                        } label: { Image(systemName: "list.bullet") }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                }
                Picker("Ses kalitesi", selection: $store.options.videoAudioKbps) {
                    Text("96 kbps").tag(96)
                    Text("128 kbps").tag(128)
                    Text("160 kbps").tag(160)
                    Text("192 kbps").tag(192)
                }
            } footer: {
                let locText = store.options.stripLocation ? "konum bilgisi silinir" : "konum bilgisi korunur"
                Text(store.options.videoMode == .targetSize
                     ? "Her video bu boyuta sığacak şekilde sıkıştırılır (60 fps otomatik 30 fps'ye iner). Tarih korunur, \(locText)."
                     : "Videolar MP4 olarak kaydedilir. Tarih korunur, \(locText).")
                    .font(.caption).foregroundStyle(.tertiary)
            }

            FoldSection("PDF", systemImage: "doc.richtext", key: "pdf") {
                Picker("Yöntem", selection: $store.options.pdfMode) {
                    Text("Akıllı").tag(PDFMode.smart)
                    Text("Sayfaları görüntüye çevir").tag(PDFMode.raster)
                }
                Picker(store.options.pdfUseTarget ? "En yüksek çözünürlük" : "Görsel çözünürlüğü",
                       selection: $store.options.pdfDPI) {
                    Text("200 dpi (baskı)").tag(200)
                    Text("150 dpi").tag(150)
                    Text("110 dpi").tag(110)
                    Text("72 dpi (ekran)").tag(72)
                }
                if !store.options.pdfUseTarget {
                    PercentSlider(title: "Kalite", value: $store.options.pdfQuality, range: 0.3...0.9)
                }
                Toggle("Hedef boyuta indir", isOn: $store.options.pdfUseTarget)
                if store.options.pdfUseTarget {
                    HStack {
                        Text("Hedef boyut")
                        Spacer()
                        TextField("MB", value: pdfTargetMBBinding, format: .number.precision(.fractionLength(0...1)))
                            .multilineTextAlignment(.trailing)
                            .frame(width: 70)
                        Text("MB").foregroundStyle(.secondary)
                        Menu {
                            ForEach([1.0, 2, 5, 10], id: \.self) { mb in
                                Button("\(Int(mb)) MB") { store.options.pdfTargetMB = mb }
                            }
                        } label: { Image(systemName: "list.bullet") }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                }
                if store.options.pdfMode == .raster {
                    Toggle("Metni aranabilir tut (OCR)", isOn: $store.options.pdfOCR)
                    Toggle("Gri tonlamalı", isOn: $store.options.pdfGray)
                }
            } footer: {
                Text(store.options.pdfMode == .smart
                     ? "Metin ve çizimler aynen kalır, yalnızca içindeki görseller küçülür."
                     : "Taranmış belgeler için en etkili yöntem. Bağlantılar ve form alanları kaybolur.")
                    .font(.caption).foregroundStyle(.tertiary)
            }

            FoldSection("Ses ve Office", systemImage: "waveform", key: "sesoffice") {
                Picker("Ses kalitesi", selection: $store.options.audioKbps) {
                    Text("64 kbps (konuşma)").tag(64)
                    Text("96 kbps").tag(96)
                    Text("128 kbps").tag(128)
                    Text("192 kbps").tag(192)
                }
                Toggle("Word/PowerPoint/Excel içindeki görselleri küçült", isOn: $store.options.officeImages)
            } footer: {
                Text("Ses dosyaları M4A (AAC) olur. Office belgelerinde fotoğraf ayarları kullanılır.")
                    .font(.caption).foregroundStyle(.tertiary)
            }

            Section {
                Picker("Kaydet", selection: $store.options.outputPlace) {
                    Text("Orijinalin yanına").tag(OutputPlace.beside)
                    Text("Seçilen klasöre").tag(OutputPlace.folder)
                    Text("Orijinalin yerine").tag(OutputPlace.replace)
                }
                switch store.options.outputPlace {
                case .beside:
                    HStack {
                        Text("Ad eki")
                        Spacer()
                        TextField("", text: $store.options.suffix)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 110)
                    }
                case .folder:
                    HStack {
                        Text(store.options.outputFolder.isEmpty ? "Klasör seçilmedi"
                             : (store.options.outputFolder as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(store.options.outputFolder.isEmpty ? .secondary : .primary)
                        Spacer()
                        Button("Seç…") { store.pickOutputFolder() }
                    }
                    Toggle("Klasör yapısını koru", isOn: $store.options.keepFolderStructure)
                case .replace:
                    Label("Orijinal dosyalar Çöp Sepeti'ne taşınır, gerekirse oradan geri alınabilir.",
                          systemImage: "trash")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
                Toggle("Konum bilgisini sil", isOn: $store.options.stripLocation)
            } header: {
                Label("Kayıt yeri", systemImage: "folder")
                    .font(.headline)
                    .foregroundStyle(.primary)
            } footer: {
                Text("Küçülmeyen dosyalara dokunulmaz. Konum silme fotoğraf ve videolara uygulanır.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
        .formStyle(.grouped)
    }
}

/// Başlığına tıklanınca açılıp kapanan ayar bölümü; durumu `bolum.<key>` altında saklanır.
struct FoldSection<Content: View, Footer: View>: View {
    let title: String
    let systemImage: String
    @AppStorage private var open: Bool
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    init(_ title: String, systemImage: String, key: String,
         @ViewBuilder content: @escaping () -> Content, @ViewBuilder footer: @escaping () -> Footer) {
        self.title = title
        self.systemImage = systemImage
        self._open = AppStorage(wrappedValue: false, "bolum.\(key)")
        self.content = content
        self.footer = footer
    }

    var body: some View {
        Section {
            if open { content() }
        } header: {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { open.toggle() }
            } label: {
                HStack {
                    Label(title, systemImage: systemImage)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(.secondary)
                }
                // İçeriği boş bölümün başlığını Form küçük ve soluk çiziyor; biçim sabitlenir
                .font(.headline)
                .foregroundStyle(.primary)
                .padding(.vertical, open ? 0 : 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } footer: {
            if open { footer() }
        }
    }
}

struct PercentSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        HStack {
            Text(title)
            Slider(value: $value, in: range, step: 0.05)
            Text("%\(Int((value * 100).rounded()))")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }
}

// MARK: - Liste

struct DropHint: View {
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "arrow.down.right.and.arrow.up.left.circle")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(.tint)
            Text("Dosyaları buraya sürükleyin")
                .font(.title2.weight(.semibold))
            Text("Video, fotoğraf, PDF, ses ve Office belgeleri.\nKlasör bırakırsanız içindeki tüm dosyalar eklenir.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Dosya Seç…") { store.pickFiles() }
                .controlSize(.large)
            if let notice = store.notice {
                Text(notice).font(.callout).foregroundStyle(.orange)
            }
        }
        .padding(40)
    }
}

private final class QuickLookPreview: NSObject, QLPreviewPanelDataSource {
    @MainActor static let shared = QuickLookPreview()
    nonisolated(unsafe) private var items: [NSURL] = []

    @MainActor func toggle(_ urls: [URL]) {
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }.map { $0 as NSURL }
        guard !existing.isEmpty else { return }
        if QLPreviewPanel.sharedPreviewPanelExists(),
           let panel = QLPreviewPanel.shared(),
           panel.isVisible,
           items == existing {
            panel.orderOut(nil)
            return
        }
        items = existing
        guard let panel = QLPreviewPanel.shared() else { return }
        panel.dataSource = self
        panel.currentPreviewItemIndex = 0
        panel.reloadData()
        panel.makeKeyAndOrderFront(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        items.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        items[index]
    }
}

enum JobFilter: String, CaseIterable, Identifiable {
    case all = "Tümü"
    case waiting = "Bekleyen"
    case done = "Tamam"
    case issues = "Uyarı/Hata"
    case skipped = "Atlandı"
    var id: String { rawValue }
}

struct JobList: View {
    @EnvironmentObject var store: Store
    @State private var selection: Set<UUID> = []
    @State private var filter: JobFilter = .all

    private var showFilterBar: Bool {
        store.jobs.count >= 10 || store.jobs.contains {
            switch $0.state {
            case .failed, .skipped: return true
            case .done(_, _, _, let warning): return warning
            default: return false
            }
        }
    }

    private var filteredJobs: [Job] {
        guard showFilterBar, filter != .all else { return store.jobs }
        return store.jobs.filter { job in
            switch filter {
            case .all: return true
            case .waiting:
                switch job.state {
                case .waiting, .working, .cancelled: return true
                default: return false
                }
            case .done:
                switch job.state {
                case .done(_, _, _, let warning): return !warning
                case .notSmaller: return true
                default: return false
                }
            case .issues:
                switch job.state {
                case .failed: return true
                case .done(_, _, _, let warning): return warning
                default: return false
                }
            case .skipped:
                if case .skipped = job.state { return true }
                return false
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if showFilterBar {
                HStack {
                    Picker("Filtre", selection: $filter) {
                        ForEach(JobFilter.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider()
            }
            List(selection: $selection) {
                ForEach(filteredJobs) { job in
                    JobRow(job: job)
                        .tag(job.id)
                }
            }
            .listStyle(.inset)
            .onDeleteCommand {
                let ids = selection
                store.remove(ids: ids)
                selection.subtract(ids.filter { id in !store.jobs.contains { $0.id == id } })
            }
            .onKeyPress(.space) {
                let urls = filteredJobs
                    .filter { selection.contains($0.id) }
                    .map { job -> URL in
                        if case .done(let out, _, _, _) = job.state { return out }
                        return job.source
                    }
                guard !urls.isEmpty else { return .ignored }
                QuickLookPreview.shared.toggle(urls)
                return .handled
            }
            .onChange(of: showFilterBar) { _, visible in
                if !visible { filter = .all }
            }
        }
    }
}

struct JobRow: View {
    @EnvironmentObject var store: Store
    @ObservedObject var job: Job

    var body: some View {
        HStack(spacing: 12) {
            Image(nsImage: job.icon)
                .resizable()
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.url.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            status
        }
        .padding(.vertical, 5)
        .contextMenu {
            if case .done(let out, _, _, _) = job.state {
                Button("Küçük dosyayı Finder'da göster") { NSWorkspace.shared.activateFileViewerSelecting([out]) }
                Button("Küçük dosyayı aç") { NSWorkspace.shared.open(out) }
                Button("Hızlı Bakış") { QuickLookPreview.shared.toggle([out]) }
            } else {
                Button("Hızlı Bakış") { QuickLookPreview.shared.toggle([job.source]) }
                    .disabled(!store.canRerun(job))
            }
            switch job.state {
            case .done, .notSmaller, .skipped:
                if store.canRerun(job) {
                    Button("Farklı ayarla yeniden küçült") { store.rerun(job) }
                        .disabled(store.running)
                } else {
                    Button(store.rerunUnavailableReason(job) ?? "") {}.disabled(true)
                }
            default:
                EmptyView()
            }
            Button("Orijinali Finder'da göster") { NSWorkspace.shared.activateFileViewerSelecting([job.source]) }
                .disabled(!store.canRerun(job))
            Divider()
            Button("Listeden kaldır") { store.remove(job) }
                .disabled(store.running && store.isWorking(job))
        }
    }

    private var subtitle: String {
        var parts = [job.kind.title, Format.bytes(job.size)]
        if case .done(_, _, let notes, _) = job.state, !notes.isEmpty {
            parts.append(notes.joined(separator: ", "))
        } else {
            parts.append((job.url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
        }
        return parts.joined(separator: " · ")
    }

    private func gainBadge(before: Int64, after: Int64) -> String {
        let pct = Int(((1 - Double(after) / Double(max(before, 1))) * 100).rounded())
        if pct <= 0 && after < before { return "−<%1" }
        if pct >= 100 && after > 0 { return "−>%99" }
        return "−%\(pct)"
    }

    @ViewBuilder private var status: some View {
        switch job.state {
        case .waiting:
            switch job.estimate {
            case .value(let e):
                Text(e.label(sourceSize: job.size, kind: job.kind, options: store.options)).monospacedDigit().foregroundStyle(.secondary)
                    .help("Tahmini boyut; küçültme bitince kesin boyut görünür.")
            case .computing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Bekliyor").foregroundStyle(.secondary)
                }
            default:
                Text("Bekliyor").foregroundStyle(.secondary)
            }
        case .working(let p, let detail):
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 8) {
                    if p < 0 {
                        ProgressView().controlSize(.small)
                        Text("İşleniyor").foregroundStyle(.secondary)
                    } else {
                        ProgressView(value: p).frame(width: 110)
                        Text("%\(Int(p * 100))").monospacedDigit().foregroundStyle(.secondary).frame(width: 38, alignment: .trailing)
                    }
                }
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        case .done(let out, let size, _, let warning):
            HStack(spacing: 8) {
                Text("\(Format.bytes(size))").monospacedDigit()
                Text(gainBadge(before: job.size, after: size))
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(warning ? Color.orange : Color.green, in: Capsule())
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([out])
                } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless)
                    .help("Finder'da göster")
            }
        case .skipped(let reason):
            VStack(alignment: .trailing, spacing: 2) {
                Label("Atlandı", systemImage: "minus.circle")
                    .foregroundStyle(.secondary)
                    .help(reason)
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 180, alignment: .trailing)
            }
        case .notSmaller:
            Label("Zaten küçük", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
                .help("Daha fazla küçültülemedi; dosyaya dokunulmadı.")
        case .failed(let message):
            VStack(alignment: .trailing, spacing: 2) {
                Label("Hata", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                    .help(message)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 180, alignment: .trailing)
            }
        case .cancelled:
            Text("Durduruldu").foregroundStyle(.secondary)
        }
    }
}

// MARK: - Alt çubuk

struct BottomBar: View {
    @EnvironmentObject var store: Store

    var body: some View {
        HStack(spacing: 10) {
            summary
            Spacer()
            Button { store.pickFiles() } label: { Label("Ekle", systemImage: "plus") }
            Button("Temizle") { store.clear() }
                .disabled(store.jobs.isEmpty)
            if !store.running && store.pendingCount == 0 && store.rerunnableCount > 0 {
                Button("Tekrarla") { store.rerunAll() }
            }
            if store.running {
                Button(role: .cancel) { store.stop() } label: { Label("Durdur", systemImage: "stop.fill") }
                    .keyboardShortcut(.cancelAction)
                    .controlSize(.large)
            } else {
                Button { store.start() } label: { Label("Küçült", systemImage: "arrow.down.right.and.arrow.up.left") }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut(.defaultAction)
                    .disabled(store.pendingCount == 0 || store.adding != nil)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var summary: some View {
        let t = store.totals
        VStack(alignment: .leading, spacing: 2) {
            if let n = store.adding {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Ekleniyor… \(n) dosya").font(.headline)
                }
            }
            if store.running {
                let rp = store.runProgress
                Text("\(rp.done)/\(rp.total) işleniyor").font(.headline)
                if t.count > 0 && t.before > t.after {
                    Text("\(Format.bytes(t.before - t.after)) kazanıldı")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if t.count > 0 && t.before > t.after {
                Text("\(Format.bytes(t.before - t.after)) kazanıldı")
                    .font(.headline)
                Text("\(Format.bytes(t.before)) → \(Format.bytes(t.after)) · \(t.count) dosya")
                    .font(.caption).foregroundStyle(.secondary)
            } else if store.pendingCount == 0 && t.count > 0 {
                Text("\(t.count) dosya işlendi · kazanç yok").font(.headline)
                Text(Format.bytes(t.before))
                    .font(.caption).foregroundStyle(.secondary)
            } else if !store.jobs.isEmpty {
                Text("\(store.jobs.count) dosya").font(.headline)
                Text(Format.bytes(store.jobs.reduce(0) { $0 + $1.size }))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let notice = store.notice, !store.jobs.isEmpty {
                Text(notice).font(.caption).foregroundStyle(.orange)
            }
        }
    }
}
