# Küçült — düzeltme ve geliştirme tasarımı

Tarih: 2026-11-27 · Kaynak: `~/Desktop/Claude/kucult` · Kurulum: `/Applications/Küçült.app` (`./build.sh`)

## Amaç ve neden

2026-11-26 incelemesinde bulunan altı hatanın ve geliştirme listesinin tamamı yapılacak. Kullanıcının isteği: "tüm gördüklerini düzelt". Uygulamanın asıl kullanım amacını kullanıcı söylemedi. Bu belgedeki kararlar, "bir dosyayı bir sınırın (e-posta, WhatsApp, e-Okul) altına indirmek" ile "kaliteyi bozmadan yer kazanmak" arasındaki dengeyi gözeterek alındı.

## Hedefler

1. İncelemede bulunan altı hatanın düzeltilmesi.
2. Geliştirme listesindeki her maddenin yapılması (bölüm "İş kalemleri").
3. Her değişikliği sınayan kalıcı bir `test.sh` eklenmesi.

## Hedef olmayanlar

- **Dışarıdan araç kullanmak:** ffmpeg, pngquant, Ghostscript, Homebrew yok. Uygulama hiçbir şey kurmadan çalışmaya devam eder.
- **Önce/sonra karşılaştırma penceresi:** Kullanıcı tahmin sütununu (A) seçti, pencere (B) sonraya kaldı.
- **2026-11-12'de önerilen özellikler:** GIF→MP4, PowerPoint içi video, Finder sağ tık menüsü, video kırpma, PDF sayfa aralığı ve fotoğrafları PDF'te birleştirme bu işin parçası değil (benim kararım; kullanıcı yalnız son incelemeyi kastetti).

## Olmaması gerekenler (bunlar olursa iş başarısız sayılır)

- Kullanıcının fark etmediği veri kaybı: kaybolan izler, sayfalar, imzalar ya da dosyalar.
- Kullanıcıya söylenmeden kalitenin belirgin düşmesi. Çözünürlük ya da fps indirildiyse satırda yazmalı.
- Orijinal dosyanın silinmesi ya da üzerine yazılması. "Orijinalin yerine" modu bugünkü gibi orijinali Çöp'e taşır, başka hiçbir mod orijinale dokunmaz.
- Önceki davranışın sessizce bozulması. Mevcut `--cli` sonuçları `test.sh` ile korunur.

## Kısıtlar

- Yalnız macOS çerçeveleri: AVFoundation, VideoToolbox, ImageIO, PDFKit/Quartz, Vision, CoreGraphics.
- Derleme: `swiftc -swift-version 5`, macOS 14 hedefi, `build.sh` değişmeden kalır (yalnız yeni kaynak dosyaları eklenir).
- Sınamalar yalnız scratch klasöründe, kopya ya da üretilmiş dosyalarla yapılır; kullanıcının gerçek dosyalarına dokunulmaz.
- Arayüz düğmelerine gerçek tıklama yapılamıyor (Erişilebilirlik izni yok). Arayüz `KU_FILES`, `KU_AUTOSTART`, `KU_SNAPSHOT` ile sınanır.

## Yaklaşımlar

| Yaklaşım | Kazanç | Bedel | Karar |
|---|---|---|---|
| **1. Mevcut altyapıyı genişletmek** | Hiçbir şey kurulmadan çalışır, tek kod yolu | Videoda iki geçişli kodlama yok; PNG renk azaltmayı sıfırdan yazmak gerekir | **Seçildi** |
| 2. ffmpeg/pngquant'ı uygulamaya gömmek | Biraz daha iyi video ve PNG sonucu | Uygulama ~10 kat büyür; GPL lisans, imzalama ve güncelleme yükü | Elendi |
| 3. Kuruluysa ffmpeg'i kullanmak | Kurulu makinede daha iyi sonuç | İki kod yolu, ikisinin de ayrı sınanması | Elendi |

Kullanıcı nasıl yapılacağını bana bıraktı; 1. yol benim seçimim.

## Kullanıcının verdiği kararlar

### K1. Video hedef boyutu: sığana kadar küçült (A)

- Gereken bit hızı süre ve hedef MB'dan hesaplanır (ses payı düşülür, %5 kap payı bırakılır).
- Bu bit hızı mevcut çözünürlük için çok düşükse baştan alt basamağa inilir: kaynak → 1080p → 720p → 480p (kısa kenar). Eşik: piksel başına bit (bpp) HEVC'de 0,03'ün, H.264'te 0,045'in altına düşmesin. Değerler test ile ayarlanabilir; bu kısım kurucuya bırakılmıştır.
- 60 fps (31 fps üstü) kaynak, hedef modunda 30 fps'ye iner.
- Kodlamadan sonra gerçek boyut ölçülür. Hedefi aşıyorsa oran kadar düşük bit hızıyla (gerekirse bir basamak aşağı inerek) yeniden kodlanır. **En fazla 2 tekrar** yapılır.
- 480p ve 30 fps'de de sığmazsa en küçük sonuç kaydedilir ve satırda uyarı çıkar: "Hedefe sığmadı: 12,1 MB (480p'ye kadar indirildi)". Bu durum `failed` değil, uyarılı `done` sayılır.
- Sığdığında, indirme yapıldıysa satırda kısa bir not görünür: "720p'ye indirildi".
- **Hedef modunda %10 kuralı geçmez (benim kararım):** Sonuç hedefe sığıyorsa kazanç %10'dan az olsa bile kaydedilir (26 MB'lık dosya 25 MB hedefe 24 MB olarak iner). Kaynak zaten hedefin altındaysa yeniden kodlanmaz, "Zaten hedefin altında" diye atlanır. Aynı kural fotoğraf ve PDF hedef modları için de geçerlidir.
- İlerleme çubuğu tekrarları da kapsar (her deneme kalan payı paylaşır) ya da "2. deneme" gibi bir not gösterir. Hangisi olacağı kurucuya bırakılmıştır.

### K2. PNG renk azaltma (A)

- Saydamlığı (alfa) koruyarak paletli PNG (8 bit, en fazla 256 renk) yazılır.
- Yöntem kurucuya bırakılmıştır (median cut ya da octree, isteğe bağlı Floyd–Steinberg titreştirme). Paletli PNG yazımı ImageIO'nun indexed renk uzayıyla ya da elle PNG kodlayarak yapılır; çalışan hangisiyse.
- **Kalite koruması:** Azaltılmış görüntünün orijinale ortalama renk farkı bir eşiği aşarsa (yumuşak geçişli fotoğraf gibi) renk azaltma o görsel için atlanır ve normal PNG yazılır. Eşik test görselleriyle belirlenir.
- Ayar: Fotoğraf bölümünde "PNG renklerini azalt". Hafif'te kapalı, Dengeli ve Güçlü'de açık. Yalnız çıktı biçimi PNG olduğunda çalışır (Office içindeki PNG'ler dahil).

### K3. Önizleme: listede tahmini boyut (A)

- Dosya eklenince ve ayar değişince her satırda tahmin görünür: "≈ 12 MB (−%75)".
- **Fotoğraf:** Gerçekten küçültülüp ölçülür (geçici klasörde, sonra silinir).
- **PDF:** Akıllı modda tam yeniden yazılarak ölçülür. Görüntüye çevirme modunda ilk 3 sayfa işlenip sayfa sayısıyla oranlanır.
- **Video ve ses:** Dosyanın ortasından (ya da başından, kısa dosyalarda tamamından) birkaç saniyelik parça kodlanır ve oran tüm süreye uygulanır. Hedef boyut modunda tahmin, hedef ve inilecek çözünürlük olarak gösterilir: "≈ 25 MB, 720p".
- **Office:** Görsellerin kendi tahminlerinin toplamı.
- Tahminler düşük öncelikli arka planda, ayar değişince iptal edilip yeniden başlatılarak (yarım saniye bekleyip) hesaplanır. Gerçek küçültme başlayınca tahmin işleri durur.
- Kazanç %10'un altında tahmin edilen satır "≈ küçülmez" der.
- Tahmin dosya başına en fazla birkaç saniye sürmeli. Büyük video için parça süresi bu sınıra göre seçilir.

### K4. Yeniden küçültme

- Bitmiş ya da "zaten küçük" bir satırın sağ tık menüsünde **"Farklı ayarla yeniden küçült"** bulunur. Satırı bekleyen duruma döndürür; önceki çıktı silinmez, yeni çıktı benzersiz adla kaydedilir. Yeniden küçültme her zaman **orijinalden** yapılır, kayıp üstüne kayıp olmaz. "Orijinalin yerine" modunda Çöp'e giden orijinalin yeri (`trashItem`'ın döndürdüğü adres) saklanır ve oradan okunur. Orijinal Çöp'te artık yoksa seçenek devre dışı kalır ve "Orijinal Çöp'te bulunamadı" yazar. İkinci çalıştırma da "yerine" modundaysa önceki çıktı Çöp'e taşınır; orijinal Çöp'te kalır.

## Benim kararlarım (kullanıcı düzeltebilir)

### Hatalar (1. tur)

- **H1. Video hedef boyutu** → K1.
- **H2. Uyku:** Çalışma boyunca `ProcessInfo.beginActivity(.userInitiated, .idleSystemSleepDisabled)` açık tutulur, bitince kapatılır. Ekranın kararmasına izin verilir.
- **H3. Ek izler:** Not düşülmesi gereken izler yalnızca kullanıcının fark edeceği içeriktir: ikinci (ve sonraki) dil ses izleri, altyazılar, bölümler. Şunlar **notsuz** atılabilir: zamanlı meta veri izleri (`mebx`: yön, Live Photo, Sinematik veri), zaman kodu (`tmcd`), aynı dilde stereo AAC izi varken uzamsal ses (APAC) izi. Sonuç olarak sıradan bir iPhone videosu not almaz.
  - Tüm ses izleri yeniden kodlanır; ilki varsayılan kalır, dil etiketleri korunur.
  - Altyazı izleri (tx3g, wvtt) kodlanmadan aktarılır.
  - Bölümler (chapter) MP4'e yazılabiliyorsa taşınır. Yazılamıyorsa satırda "bölümler taşınamadı" notu görünür.
  - Aktarılamayan her iz için satırda not görünür; sessizce atılan iz kalmaz.
  - "Orijinalin yerine" modunda bir iz kaybolacaksa o dosya yerine yazılmaz, yanına kaydedilir ve not düşülür.
- **H4. PDF kalite ayarı:** Akıllı modda Quartz filtresi (ayarlara uyan yöntem) asıl yöntemdir. PDFKit'in kendi JPEG seçeneği yalnız iki durumda kullanılır: filtre hata verirse ya da filtrenin sonucu %10'luk kazanç eşiğini geçemezse. İkinci durumda PDFKit sonucu da eşiği geçemiyorsa "Zaten küçük" yazar. Hedef boyut merdiveni (2. tur) de önce filtreyi, en son basamakta PDFKit'i dener.
- **H5. İmzalı ve kısıtlı PDF:** Gerçekten imzalanmış (imza alanının değeri dolu, `/V` tanımlı) PDF'ler ("İmzalı belge, imza bozulacağı için atlandı") ile izin şifresi olan ya da kısıtlanmış PDF'ler ("Kısıtlı belge atlandı") işlenmez. Boş imza kutusu olan formlar normal işlenir. Bunlar `failed` değil, ayrı bir "atlandı" durumu olarak gösterilir.
- **H6. Office kapalı:** "Office görsel küçültme kapalı" notuyla atlandı durumu gösterilir; "Zaten küçük" yazmaz.

### İyileştirmeler (1. tur)

- **Ayar paneli:** Düzeyden sonra elle değiştirilen ayar varsa düzey seçicide "Özel" görünür. Fotoğraf, Video, PDF, Ses/Office bölümleri açılıp kapanabilir olur; listede o türden dosya varsa açık gelir.
- **Bildirim ve Dock:** İş bitince uygulama öndeyse ses çalınır, değilse sistem bildirimi gelir ("12 dosya, 340 MB kazanıldı"). Çalışırken Dock simgesinde yüzde rozeti görünür.
- **Klasör ekleme:** Tarama arka planda yapılır, listede "Ekleniyor… 1.240 dosya" görünür ve pencere donmaz.
- **test.sh:** Deneme dosyalarını kendisi üretir: dikey 60 fps video, HDR video, altyazılı ve iki ses dilli video, opak ve saydam PNG, büyük JPEG, taranmış ve imzalı PDF, docx, wav. Ardından `--cli` sonuçlarını denetler: boyut, yön, iz sayısı, hedef boyut sınırı ve atlama mesajları. Çıktısı "N/N geçti" biçimindedir. Ayrıca `KU_SNAPSHOT` ile arayüz görüntüsü alır.

### İyileştirmeler (2. tur)

- **Kalite tabanlı video:** "Kalite %" kaydırıcısı bit hızı yerine VideoToolbox'ın sabit kalite ayarını (`kVTCompressionPropertyKey_Quality`) sürer; 4 sabit basamak olur: Düşük / Orta / Yüksek / En yüksek. Düzey eşlemesi: Güçlü→Düşük, Dengeli→Orta, Hafif→Yüksek. Kayıtlı eski değerler (0,12 / 0,3 / 0,6) en yakın basamağa taşınır. Basamakların VideoToolbox değerleri, Öğretmenler Günü videosunda Dengeli sonucu bugünkünden büyük olmayacak şekilde ayarlanır. Donanım bu ayarı reddederse eski bit hızı yöntemine dönülür. Kaynak bit hızını aşmama kuralı korunur.
- **Fotoğraf hedef boyutu:** Fotoğraf bölümüne "Hedef boyuta göre (KB/MB)" seçeneği eklenir. Önce kalite ikili aramayla (0,4'e kadar), sonra boyut %15'lik adımlarla düşürülür; en fazla 8 deneme yapılır.
- **PDF hedef boyutu:** PDF bölümüne hedef MB eklenir. dpi/kalite çiftleri (200/0,75 → 150/0,6 → 110/0,45 → 72/0,35) sırayla denenir. Akıllı modda sığmazsa uyarı verilir; görüntüye çevirmeye kendiliğinden geçilmez.
- **PNG renk azaltma** → K2. **Tahmini boyut** → K3. **Yeniden küçültme** → K4.
- **HDR fotoğraf:** iPhone fotoğraflarındaki HDR parlaklık haritası (gain map), çıktı JPEG ya da HEIC iken korunur. macOS 15+ ImageIO seçeneğiyle ya da yardımcı veri kopyalanıp ölçeklenerek yapılır. Olmuyorsa SDR yazılır; bugünkü davranış budur.

## Kurucuya bırakılanlar

- Dosya ve tür bölünmesi, yeni kaynak dosyaları ve adları.
- bpp eşikleri, PNG kalite eşiği, tahmin parça süresi: test sonuçlarına göre.
- İlerleme çubuğunun tekrarları nasıl göstereceği.
- Renk azaltma algoritması.
- "Atlandı" durumunun simgesi ve rengi (gri; "Zaten küçük"ten ayırt edilebilir olmalı).

## Sıra ve bitiş ölçütü

1. **1. tur:** H1–H6, uyku, ayar paneli, bildirim ve Dock, klasör ekleme, `test.sh`. Bitince kurulur ve kullanıcıya bildirilir.
2. **2. tur:** Kalite tabanlı video, fotoğraf ve PDF hedef boyutu, PNG renk azaltma, tahmini boyut, yeniden küçültme, HDR fotoğraf. Bitince kurulur.

Her tur için bitiş ölçütü:
- `test.sh` tamamen geçer.
- Önceki gerçek dosya ölçümleri bozulmaz. Bunlar Dengeli düzeyde, varsayılan ayarlarla alındı; kopyalarla ölçülür, kaynaklar şunlar:
  - `~/Desktop/Claude/Kulüp Katılımcı Listeleri 2026-2027 (Tümü).pdf`: %71.
  - `~/Documents/2025-2026/BB Belgeler/Belgeler/Öğretmenler Günü_1.mp4`: %34.
  - "Bozulmaz": kazanç en fazla 3 puan düşebilir (örneğin %71 → %68). Kalite tabanlı videodan sonra video için ölçüt "çıktı bugünkünden büyük değil" olur.
- Arayüz görüntüsü kontrol edilir.
- Hafıza notu (`kucult.md`) güncellenir.
