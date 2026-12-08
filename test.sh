#!/bin/zsh
# Küçült sınamaları: uygulamayı geçici klasöre derler, deneme dosyalarını üretir,
# `kucult --cli` çıktısını ve üretilen dosyaları denetler.
#   ./test.sh            hızlı sınama
#   ./test.sh --gercek   gerçek dosya ölçümlerini de ekler
#   ./test.sh --sakla    geçici klasörü silmez
# Geçici klasör KU_TEST_DIR ile verilebilir.
set -u
zmodload zsh/datetime
HERE="${0:A:h}"
GERCEK=0; SAKLA=0
for a in "$@"; do
  case $a in --gercek) GERCEK=1 ;; --sakla) SAKLA=1 ;; esac
done
T="${KU_TEST_DIR:-$(mktemp -d -t kucult-test)}"
mkdir -p "$T"
KU="$T/Küçült.app/Contents/MacOS/kucult"
URET="$T/uret"; INCELE="$T/incele"
GECEN=0; TOPLAM=0; N=0; S=""

print "Derleniyor → $T"
"$HERE/build.sh" --test --no-install "$T/Küçült.app" > "$T/derleme.log" 2>&1 || { print "Derleme başarısız: $T/derleme.log"; exit 1; }
swiftc -O "$HERE/tests/uret.swift" -o "$URET" 2>> "$T/derleme.log" || { print "uret derlenemedi"; exit 1; }
swiftc -O "$HERE/tests/incele.swift" -o "$INCELE" 2>> "$T/derleme.log" || { print "incele derlenemedi"; exit 1; }
print "Deneme dosyaları üretiliyor"
"$URET" "$T/girdi" > "$T/uret.log" 2>&1 || { print "Üretim başarısız: $T/uret.log"; exit 1; }

# yeni <dosya...>: taze bir sınama klasörü açar, dosyaların kopyalarını koyar, oraya geçer
yeni() {
  N=$((N + 1)); S="$T/s$N"; rm -rf "$S"; mkdir -p "$S"
  for f in "$@"; do cp "$T/girdi/$f" "$S/"; done
  cd "$S"
}
# cli <argümanlar>: sınama klasöründe CLI'yi çalıştırır, çıktıyı son.txt'ye yazar
cli() {
  "$KU" --cli "$@" > "$S/son.txt" 2>&1; cat "$S/son.txt" >> "$T/cli.log"
  # "Orijinalin yerine" sınamalarının Çöp'e attıkları sonda tam adresinden silinir
  grep -o 'çöp: [^	]*' "$S/son.txt" | sed 's/^çöp: //' >> "$T/cop.txt"
}
# incele <dosya> <anahtar>: inceleyici çıktısından tek değer
incele() { "$INCELE" "$1" | tr ' ' '\n' | grep "^$2=" | cut -d= -f2-; }
boyut() { stat -f%z "$1"; }
# kazanc <dosya adı>: son.txt'deki TAMAM satırının yüzdesi
kazanc() { grep "	$1	" "$S/son.txt" | head -1 | awk -F'\t' '{print $4}' | tr -d '%'; }
# check <ad> <koşul>: koşul kabuk ifadesi olarak değerlendirilir
check() {
  local ad="$1"; shift
  TOPLAM=$((TOPLAM + 1))
  if eval "$*" > /dev/null 2>&1; then GECEN=$((GECEN + 1)); print "  ✓ $ad"; else print "  ✗ $ad   ($S)"; fi
}

print "Temel davranış"
yeni foto.jpg
cli foto.jpg
check "foto küçülür" "grep -q '^TAMAM	foto.jpg' son.txt"

yeni dikey60.mov
cli dikey60.mov
check "dikey yön korunur" '[[ $(incele dikey60-kucuk.mp4 rot) == 90 ]]'
cli --level guclu --opts '{"suffix":"-g"}' dikey60.mov
check "güçlü → 720p 30 fps" '[[ $(incele dikey60-g.mp4 h) == 720 && $(incele dikey60-g.mp4 fps) == 30 ]]'

yeni tarama.pdf
cli tarama.pdf
check "dönük PDF sayfası korunur" '[[ $(incele tarama-kucuk.pdf pages) == 3 ]]'

yeni ses.wav
cli ses.wav
check "wav → m4a" '[[ -f ses-kucuk.m4a ]]'

yeni belge.docx
cli belge.docx
check "docx bozulmaz" 'unzip -tq belge-kucuk.docx'

print "Atlama ve notlar"
yeni belge.docx
cli --opts '{"officeImages":false}' belge.docx
check "office kapalı → atlandı" "grep -q '^ATLANDI	belge.docx	Office görsel küçültme kapalı' son.txt"

print "PDF"
yeni imzali.pdf imzali-ic.pdf kisitli.pdf sifreli.pdf bos-imza.pdf
cli imzali.pdf imzali-ic.pdf kisitli.pdf sifreli.pdf bos-imza.pdf
check "imzalı atlandı" "grep -q '^ATLANDI	imzali.pdf	İmzalı belge, imza bozulacağı için atlandı' son.txt"
check "iç içe imzalı atlandı" "grep -q '^ATLANDI	imzali-ic.pdf	İmzalı belge' son.txt"
check "kısıtlı atlandı" "grep -q '^ATLANDI	kisitli.pdf	Kısıtlı belge atlandı' son.txt"
check "şifreli atlandı" "grep -q '^ATLANDI	sifreli.pdf	Şifreli belge atlandı' son.txt"
check "boş imza alanı işlenir" "grep -q '^TAMAM	bos-imza.pdf' son.txt"
cli --opts '{"outputPlace":"replace"}' kisitli.pdf
check "kısıtlı, yerine modunda orijinal yerinde" 'cmp -s kisitli.pdf "$T/girdi/kisitli.pdf"'

yeni duz.pdf
cli --level hafif --opts '{"suffix":"-h"}' duz.pdf
cli --level guclu --opts '{"suffix":"-g"}' duz.pdf
check "PDF düzeyi etkili (Hafif > Güçlü × 1,3)" '(( $(boyut duz-h.pdf) > $(boyut duz-g.pdf) * 13 / 10 ))'

print "Video hedef boyutu"
yeni uzun.mov sessiz.mov
cli --opts '{"videoMode":"targetSize","videoTargetMB":8}' uzun.mov
check "hedefe sığar (8 MB)" '(( $(boyut uzun-kucuk.mp4) <= 8000000 ))'
check "inildi notu" "grep -q \"^TAMAM	uzun.mov.*not: .*p'ye indirildi\" son.txt"
cli --opts '{"videoMode":"targetSize","videoTargetMB":0.05,"suffix":"-imkansiz"}' uzun.mov
check "ulaşılamaz hedef → uyarı" "grep -q \"^UYARI	uzun.mov.*Hedefe sığmadı: .*(480p'ye kadar indirildi)\" son.txt"
cli --opts '{"videoMode":"targetSize","videoTargetMB":500,"suffix":"-buyuk"}' uzun.mov
check "zaten hedefin altında" "grep -q '^ATLANDI	uzun.mov	Zaten hedefin altında' son.txt"
H=$(( $(boyut uzun.mov) * 96 / 100 / 1000000 ))
cli --opts "{\"videoMode\":\"targetSize\",\"videoTargetMB\":$H,\"suffix\":\"-yakin\"}" uzun.mov
check "hedef modunda %10 kuralı aranmaz" "grep -q '^TAMAM	uzun.mov' son.txt"
cli --opts '{"videoMode":"targetSize","videoTargetMB":3}' sessiz.mov
check "sessiz video hedefe sığar (3 MB)" '(( $(boyut sessiz-kucuk.mp4) <= 3000000 ))'

print "Ek izler"
yeni coklu.mov iphone.mov
cli coklu.mov iphone.mov
check "iki ses dili korunur" '[[ $(incele coklu-kucuk.mp4 audio) == 2 ]]'
check "altyazı korunur" '[[ $(incele coklu-kucuk.mp4 sub) == 1 ]]'
check "bölümler korunur" '[[ $(incele coklu-kucuk.mp4 chap) == 2 ]]'
check "iPhone meta veri izi: not yok" "grep -q '^TAMAM	iphone.mov' son.txt && ! grep -q '^TAMAM	iphone.mov.*not:' son.txt"
cli --opts '{"outputPlace":"replace"}' iphone.mov
check "iPhone: orijinalin yerine yazıldı" '[[ -f iphone.mp4 && ! -f iphone.mov ]]'

print "Uyku"
yeni uzun.mov
"$KU" --cli uzun.mov > son.txt 2>&1 &
KUPID=$!
sleep 3
# pmset Türkçe harfleri bozduğu için süreç adına bakılır
check "çalışırken uyku engelleniyor" "pmset -g assertions | grep -q '(kucult).*PreventUserIdleSystemSleep'"
wait $KUPID

print "Ayarlar"
check "düzey adı" '[[ $("$KU" --cli --tanimla --level guclu) == "duzey=Güçlü" ]]'
check "elle değişen ayar → Özel" '[[ $("$KU" --cli --tanimla --opts "{\"imageQuality\":0.9}") == "duzey=Özel" ]]'
yeni foto.jpg
# Görüntü elle kontrol edilir: Fotoğraf bölümü açık, Video kapalı olmalı
KU_FILES="$S/foto.jpg" KU_SNAPSHOT="$T/panel.png" timeout 60 "$KU" > /dev/null 2>&1
check "arayüz görüntüsü alındı" '[[ -s "$T/panel.png" ]]'

print "Klasör ekleme"
rm -rf "$T/cok"  # KU_TEST_DIR yeniden kullanılınca eski çıktılar birikmesin
"$URET" cok 3000 "$T/cok" > /dev/null
KU_FILES="$T/cok" KU_SNAPSHOT="$T/cok.png" timeout 120 "$KU" > "$T/cok.log" 2>&1
check "3000 dosyalık klasör eklendi" "grep -q '^KU_JOBS=3000$' '$T/cok.log'"

if (( GERCEK )); then
  print "Gerçek dosyalar (kopyalarıyla, Dengeli)"
  LISTE="$HOME/Desktop/Claude/Kulüp Katılımcı Listeleri 2026-2027 (Tümü).pdf"
  VIDEO="$HOME/Documents/2025-2026/BB Belgeler/Belgeler/Öğretmenler Günü_1.mp4"
  yeni
  cp "$LISTE" "$S/liste.pdf"; cp "$VIDEO" "$S/ogretmenler.mp4"
  cli liste.pdf ogretmenler.mp4
  check "liste PDF ≥ %68 (önce %71)" '(( $(kazanc liste.pdf) >= 68 ))'
  check "Öğretmenler Günü videosu ≥ %31 (önce %34)" '(( $(kazanc ogretmenler.mp4) >= 31 ))'
  # 1. tur sonucu 39.309.982 bayt; kodlayıcı aynı ayarda birkaç yüz bayt oynayabildiği için %0,1 pay
  check "Öğretmenler Günü çıktısı 1. turdan büyük değil (≤ 39,35 MB)" '(( $(boyut ogretmenler-kucuk.mp4) <= 39350000 ))'
  IPHONE="$HOME/Downloads/IMG_0739.JPG"
  if [[ -f "$IPHONE" ]]; then
    cp "$IPHONE" "$S/iphone.jpg"
    cli iphone.jpg
    check "iPhone fotoğrafında gain map korunur" '[[ $(incele iphone-kucuk.jpg gainmap) == 1 ]]'
  else
    print "  – iPhone fotoğrafı yok, gain map sınaması atlandı"
  fi
fi

print "İnceleme düzeltmeleri"
yeni kitap.m4a sinematik.mov
cli kitap.m4a sinematik.mov
check "m4a bölümleri korunur" '[[ $(incele kitap-kucuk.m4a chap) == 2 ]]'
check "m4a bölümleri açık metin izi olarak kopyalanmaz" '[[ $(incele kitap-kucuk.m4a etext) == 0 ]]'
check "sinematik ikinci görüntü izi: not yok" "grep -q '^TAMAM	sinematik.mov' son.txt && ! grep -q '^TAMAM	sinematik.mov.*not:' son.txt"
rm -rf "$T/sonra"  # KU_TEST_DIR yeniden kullanılınca eski çıktılar birikmesin
"$URET" cok 3000 "$T/sonra" > /dev/null
rm -rf "$T/ilk"  # KU_TEST_DIR yeniden kullanılınca eski çıktılar birikmesin
"$URET" cok 1 "$T/ilk" > /dev/null
KU_FILES="$T/ilk/k0.png" KU_ADD_LATER="$T/sonra" KU_AUTOSTART=1 KU_SNAPSHOT="$T/sonra.png" timeout 300 "$KU" > "$T/sonra.log" 2>&1
check "çalışırken eklenen klasör de işlenir" "grep -q '^KU_WAITING=0$' '$T/sonra.log'"
check "iş bitince uyku engeli kalkar" "grep -q '^KU_SLEEP=0$' '$T/sonra.log'"

print "Kalite tabanlı video"
yeni durgun.mov dikey60.mov
cli durgun.mov
check "durgun video kalite kipinde çok küçülür" '(( $(boyut durgun-kucuk.mp4) < 1500000 ))'
cli --level guclu --opts '{"suffix":"-d"}' dikey60.mov
cli --opts '{"suffix":"-o"}' dikey60.mov
cli --level hafif --opts '{"suffix":"-y"}' dikey60.mov
check "basamaklar sıralı (Düşük < Orta < Yüksek)" '(( $(boyut dikey60-d.mp4) < $(boyut dikey60-o.mp4) && $(boyut dikey60-o.mp4) < $(boyut dikey60-y.mp4) ))'
cli --opts '{"videoQuality":0.85,"suffix":"-ey"}' dikey60.mov
check "kaynak sınırı aşılmaz (En yüksek ≤ kaynak × 0,65)" '(( $(boyut dikey60-ey.mp4) <= $(boyut dikey60.mov) * 65 / 100 ))'
check "eski kayıtlı değer en yakın basamağa (0,5 → Yüksek)" '[[ $("$KU" --cli --kalite 0.5) == "kalite=Yüksek" ]]'

print "PNG renk azaltma"
yeni opak.png saydam.png fotograf.png
cli opak.png saydam.png fotograf.png
check "ekran görüntüsü paletli olur" '[[ $(incele opak-kucuk.png palette) == 1 ]]'
check "ekran görüntüsü ≥ %50 küçülür" '(( $(kazanc opak.png) >= 50 ))'
check "saydamlık korunur (tRNS)" '[[ $(incele saydam-kucuk.png trns) == 1 ]]'
cli --opts '{"imageMaxSide":1000,"suffix":"-k"}' fotograf.png
check "fotoğraf gibi PNG azaltılmaz" '[[ -f fotograf-k.png && $(incele fotograf-k.png palette) == 0 ]]'
cli --level hafif --opts '{"suffix":"-h"}' opak.png
check "Hafif düzeyde renk azaltma yok" '[[ ! -f opak-h.png || $(incele opak-h.png palette) == 0 ]]'

print "Fotoğraf hedef boyutu"
yeni foto.jpg
cli --opts '{"imageMode":"targetSize","imageTargetKB":500}' foto.jpg
check "fotoğraf hedefe sığar (500 KB)" '(( $(boyut foto-kucuk.jpg) <= 500000 ))'
cli --opts '{"imageMode":"targetSize","imageTargetKB":3,"suffix":"-imkansiz"}' foto.jpg
check "ulaşılamaz fotoğraf hedefi → uyarı" "grep -q '^UYARI	foto.jpg.*Hedefe sığmadı' son.txt"
cli --opts '{"imageMode":"targetSize","imageTargetKB":20000,"suffix":"-buyuk"}' foto.jpg
check "fotoğraf zaten hedefin altında" "grep -q '^ATLANDI	foto.jpg	Zaten hedefin altında' son.txt"

print "PDF hedef boyutu"
yeni duz.pdf
cli --opts '{"pdfUseTarget":true,"pdfTargetMB":0.5,"pdfDPI":200}' duz.pdf
check "PDF hedefe sığar (0,5 MB)" '(( $(boyut duz-kucuk.pdf) <= 500000 ))'
cli --opts '{"pdfUseTarget":true,"pdfTargetMB":0.01,"suffix":"-imkansiz"}' duz.pdf
check "ulaşılamaz PDF hedefi → uyarı" "grep -q '^UYARI	duz.pdf.*Hedefe sığmadı' son.txt"
cli --opts '{"pdfUseTarget":true,"pdfTargetMB":50,"suffix":"-buyuk"}' duz.pdf
check "PDF zaten hedefin altında" "grep -q '^ATLANDI	duz.pdf	Zaten hedefin altında' son.txt"

print "HDR fotoğraf"
yeni hdr.heic hdr.jpg
cli hdr.jpg
cli --level guclu --opts '{"suffix":"-g"}' hdr.heic
check "HEIC gain map korunur" '[[ $(incele hdr-g.heic gainmap) == 1 ]]'
check "JPEG gain map korunur" '[[ $(incele hdr-kucuk.jpg gainmap) == 1 ]]'
cli --opts '{"imageFormat":"heic","suffix":"-h"}' hdr.jpg
check "JPEG → HEIC gain map korunur" '[[ $(incele hdr-h.heic gainmap) == 1 ]]'

print "Tahmini boyut"
yeni foto.jpg uzun.mov duz.pdf
"$KU" --cli --tahmin foto.jpg uzun.mov duz.pdf > tahmin.txt 2>&1
cli foto.jpg uzun.mov duz.pdf
tah() { grep "^TAHMIN	$1	" tahmin.txt | cut -f3; }
check "fotoğraf tahmini tam" '(( $(tah foto.jpg) == $(boyut foto-kucuk.jpg) ))'
check "PDF tahmini tam" '(( $(tah duz.pdf) == $(boyut duz-kucuk.pdf) ))'
check "video tahmini ±%25" '(( $(tah uzun.mov) * 100 >= $(boyut uzun-kucuk.mp4) * 75 && $(tah uzun.mov) * 100 <= $(boyut uzun-kucuk.mp4) * 125 ))'
"$KU" --cli --tahmin --opts '{"videoMode":"targetSize","videoTargetMB":8}' uzun.mov > tahmin2.txt 2>&1
check "hedef kipinde tahmin: 8 MB, 720p" "grep -q '^TAHMIN	uzun.mov	8000000	720p' tahmin2.txt"
S0=$(date +%s); "$KU" --cli --tahmin uzun.mov > /dev/null 2>&1
check "video tahmini 10 sn'den kısa" '(( $(date +%s) - S0 < 10 ))'

print "Yeniden küçültme"
yeni foto.jpg
cli --level guclu --opts '{"suffix":"-g"}' foto.jpg; GUCLU=$(boyut foto-g.jpg); rm foto-g.jpg
KU_FILES="$S/foto.jpg" KU_AUTOSTART=1 KU_RERUN_LEVEL=guclu KU_SNAPSHOT="$T/yeniden.png" timeout 120 "$KU" > yeniden.log 2>&1
grep '^KU_COP=' yeniden.log | cut -d= -f2- >> "$T/cop.txt"
check "yeniden küçültme orijinalden (boyut = Güçlü)" '(( $(boyut "foto-kucuk 2.jpg") == GUCLU ))'
yeni foto.jpg
KU_FILES="$S/foto.jpg" KU_AUTOSTART=1 KU_OPTS='{"outputPlace":"replace"}' KU_RERUN_LEVEL=guclu KU_SNAPSHOT="$T/yeniden2.png" timeout 120 "$KU" > yeniden2.log 2>&1
grep '^KU_COP=' yeniden2.log | cut -d= -f2- >> "$T/cop.txt"
check "yerine modunda klasörde tek dosya" '[[ $(ls | grep -c "^foto") == 1 ]]'
check "yerine modunda sonuç = Güçlü" '(( $(boyut foto.jpg) == GUCLU ))'
check "orijinal Çöp'te duruyor" '[[ -f "$(grep "^KU_TRASHED=" yeniden2.log | head -1 | cut -d= -f2-)" ]]'

print "2. tur inceleme düzeltmeleri"
yeni foto.jpg
mkdir -p "$S/klasor"
AYAR=$(printf '%s' "{\"outputPlace\":\"folder\",\"outputFolder\":\"$S/klasor\"}" | xxd -p | tr -d '\n')
KU_FILES="$S/foto.jpg" KU_AUTOSTART=1 KU_SNAPSHOT="$T/ayar.png" timeout 120 "$KU" -ayarlar "<$AYAR>" > ayar.log 2>&1
grep '^KU_COP=' ayar.log | cut -d= -f2- >> "$T/cop.txt"
check "sınama kipi kayıtlı ayarları kullanmaz" '[[ -f foto-kucuk.jpg && -z "$(ls klasor)" ]]'
yeni durgun.mov
KU_KALITE_YOK=1 "$KU" --cli durgun.mov > son.txt 2>&1
check "kalite ayarı reddedilirse bit hızına dönülür" "grep -q '^TAMAM	durgun.mov' son.txt"
yeni uzun.mov
t0=$EPOCHREALTIME
"$KU" --cli --tahmin --iptal 0.2 uzun.mov > iptal.txt 2>&1
t1=$EPOCHREALTIME
check "iptal edilen tahmin hemen durur" '(( t1 - t0 < 0.8 )) && grep -q "^TAHMIN	uzun.mov	-	iptal" iptal.txt'
yeni foto.jpg opak.png
KU_FILES="$S/foto.jpg" KU_ADD_LATER="$S/opak.png" KU_SNAPSHOT="$T/sayi.png" timeout 120 "$KU" > sayi.log 2>&1
check "sonradan eklenen için yalnız o tahmin edilir" "grep -q '^KU_TAHMIN_SAYISI=2$' sayi.log"
yeni uzun.pdf
t0=$EPOCHREALTIME; "$KU" --cli --tahmin --opts '{"pdfMode":"raster"}' uzun.pdf > /dev/null 2>&1; DUZ=$((EPOCHREALTIME - t0))
t0=$EPOCHREALTIME
"$KU" --cli --tahmin --opts '{"pdfMode":"raster","pdfUseTarget":true,"pdfTargetMB":1}' uzun.pdf > t.txt 2>&1
HEDEF=$((EPOCHREALTIME - t0))
# İlk 3 sayfayla tahmin: hedef merdiveni (en fazla 4 basamak) düz tahminin birkaç katını geçmemeli
check "taranmış PDF hedef tahmini yalnız ilk sayfalarla" '(( HEDEF < DUZ * 5 + 0.2 )) && grep -q "^TAHMIN	uzun.pdf	[0-9]" t.txt'

print "Küçük düzeltmeler"
yeni opak.png
mkdir -p "$S/kl" && cp opak.png "$S/kl/a.png" && cp opak.png "$S/kl/a-kucuk 2.png"
KU_FILES="$S/kl" KU_SNAPSHOT="$T/kl.png" timeout 120 "$KU" > kl.log 2>&1
check "klasörde önceki çıktılar (x-kucuk 2) girdi sayılmaz" "grep -q '^KU_JOBS=1$' kl.log"
HAFIF=$("$KU" --cli --level hafif --ayar-json | sed 's/"pngQuantize":[a-z]*,\{0,1\}//')
check "eski kayıtlı Hafif ayarı Hafif kalır" '[[ $("$KU" --cli --tanimla --kayitli "$HAFIF") == "duzey=Hafif" ]]'
yeni p3.png degrade.png opak.png
cli p3.png
check "P3 PNG renk profili korunur" '[[ $(incele p3-kucuk.png palette) == 1 && $(incele p3-kucuk.png iccp) == 1 ]]'
cli --opts '{"imageMaxSide":1600}' degrade.png opak.png
check "yerel yumuşak geçişli ekran görüntüsü azaltılmaz" '[[ -f degrade-kucuk.png && $(incele degrade-kucuk.png palette) == 0 ]]'
check "düz ekran görüntüsü yine azaltılır" '[[ $(incele opak-kucuk.png palette) == 1 ]]'
yeni opak.png
KU_PNG_ZLIB_HATA=1 "$KU" --cli opak.png > son.txt 2>&1
check "sıkıştırma hatasında bozuk PNG yazılmaz" '[[ ! -f opak-kucuk.png || ( $(incele opak-kucuk.png pw) == 2400 && $(incele opak-kucuk.png palette) == 0 ) ]]'
yeni hdr.jpg
cli --opts '{"imageMaxSide":1000}' hdr.jpg
check "HDR JPEG'de EXIF boyutu güncellenir" '[[ $(incele hdr-kucuk.jpg exifw) == $(incele hdr-kucuk.jpg pw) ]]'
yeni durgun.mov
KU_SAYAC=1 "$KU" --cli durgun.mov > son.txt 2> sayac.txt
check "kısa video bir kez kodlanır" '[[ $(grep -c KU_KODLAMA sayac.txt) == 1 ]]'
yeni foto.jpg
# Zaten sıkıştırılmış fotoğraf: hedefe sığdırmak %10'dan az kazandırır ama hedef kipinde yine yazılır
cli foto.jpg; mv foto-kucuk.jpg sikisik.jpg
KB=$(( $(boyut sikisik.jpg) * 97 / 100 / 1000 ))
"$KU" --cli --tahmin --opts "{\"imageMode\":\"targetSize\",\"imageTargetKB\":$KB}" sikisik.jpg > t.txt 2>&1
check "hedef kipinde tahmin 'küçülmez' demez" "grep -q '^TAHMIN	sikisik.jpg	[0-9]*	-	≈ [0-9]' t.txt"
yeni foto.jpg
mkdir -p "$S/klasor"
KU_FILES="$S/foto.jpg" KU_AUTOSTART=1 KU_OPTS='{"outputPlace":"replace"}' KU_RERUN_SEQ="[{\"outputPlace\":\"folder\",\"outputFolder\":\"$S/klasor\"},{\"outputPlace\":\"replace\"}]" KU_SNAPSHOT="$T/sira.png" timeout 180 "$KU" > sira.log 2>&1
grep '^KU_COP=' sira.log | cut -d= -f2- >> "$T/cop.txt"
check "yerine → klasör → yerine: klasörde tek dosya" '[[ $(ls | grep -c "^foto") == 1 ]]'
check "yerine → klasör → yerine: klasör çıktısı durur" '[[ $(ls klasor | wc -l | tr -d " ") == 1 ]]'
yeni foto.jpg
KU_FILES="$S/foto.jpg" KU_AUTOSTART=1 KU_DELETE_ORIGINAL=1 KU_SNAPSHOT="$T/neden.png" timeout 120 "$KU" > neden.log 2>&1
check "silinen orijinal için doğru mesaj" "grep -q '^KU_RERUN_NEDEN=Orijinal bulunamadı$' neden.log"
yeni buyuk.png
/usr/bin/time -l "$KU" --cli --opts '{"imageMaxSide":0}' buyuk.png > son.txt 2> zaman.txt
check "büyük fotoğraf gibi PNG'de bellek sınırlı (< 500 MB)" '(( $(awk "/maximum resident/ {print \$1}" zaman.txt) < 500000000 ))'

print "Yeni düzeltmeler"
yeni imzali.docx sifreli.docx null-imza.pdf dpi.png genis.png foto.jpg duz.pdf
cli imzali.docx sifreli.docx null-imza.pdf
check "imzalı docx atlandı" "grep -q '^ATLANDI	imzali.docx	İmzalı Office belgesi' son.txt"
check "şifreli docx atlandı" "grep -q '^ATLANDI	sifreli.docx	Şifreli Office belgesi' son.txt"
check "/V null imza alanı işlenir" "grep -q '^TAMAM	null-imza.pdf' son.txt"
cli dpi.png
check "paletli PNG pHYs korur" '[[ $(incele dpi-kucuk.png palette) == 1 && $(incele dpi-kucuk.png phys) == 1 ]]'
cli --opts '{"imageMaxSide":0}' genis.png
check "2560x1600 PNG düzgün paletlenir" '[[ $(incele genis-kucuk.png palette) == 1 ]]'
ln -s foto.jpg foto-bag.jpg
cli foto-bag.jpg
check "sembolik bağ (symlink) küçültülür" "grep -q '^TAMAM	foto-bag.jpg' son.txt"
check "eksik CLI parametresi çökmeden 2 döner" '"$KU" --cli --level > /dev/null 2>&1; [[ $? -eq 2 ]]'
HEDEF_MB=$(LC_ALL=C awk "BEGIN {printf \"%.2f\", $(boyut duz.pdf) * 0.95 / 1000000}")
cli --opts "{\"pdfUseTarget\":true,\"pdfTargetMB\":$HEDEF_MB,\"pdfDPI\":200,\"suffix\":\"-yakin\"}" duz.pdf
check "akıllı PDF hedefe yakın boyutta başarılı" "grep -q '^TAMAM	duz.pdf' son.txt"

# --- sınamalar sonu ---
# Yalnızca sınamaların Çöp'e attığı dosyalar, yalnızca ~/.Trash altındaysa silinir
SILINEN=0
if [[ -f "$T/cop.txt" ]]; then
  while IFS= read -r p; do
    if [[ -n "$p" && "$p" == "$HOME/.Trash/"* && -f "$p" ]]; then rm -f "$p" && SILINEN=$((SILINEN + 1)); fi
  done < "$T/cop.txt"
fi
print "Çöp'ten silinen sınama dosyası: $SILINEN"

cd "$HERE"
print "\n$GECEN/$TOPLAM geçti"
(( SAKLA )) || [[ -n "${KU_TEST_DIR:-}" ]] || rm -rf "$T"
(( GECEN == TOPLAM ))
