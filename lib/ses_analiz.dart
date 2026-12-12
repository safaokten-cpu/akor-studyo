// Sesten akor bulma: bir şarkı dosyasını (MP3, AAC, M4A, WAV, OGG, FLAC...)
// telefonun kendi çözücüsüyle açar, notalarına bakar ve her akor kutusu için
// en uygun akoru bulur. Her şey telefonun içinde, internetsiz çalışır.
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:audio_decoder/audio_decoder.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'akor.dart';
import 'akor_yazi.dart';
import 'durum.dart';
import 'kalip.dart';
import 'ortak.dart';

// Analiz için ses bu hıza indirilir (tek kanal, 16 bit).
const int _hedefHiz = 22050;
// Analiz penceresi ve kaydırma adımı (örnek sayısı).
const int _fftN = 8192;
const int _fftAdim = 4096;
// En fazla bu kadar saniyelik kısım analiz edilir.
const int _enUzunSn = 1200;

// ---------------------------------------------------------------------------
// Pencereyi açan fonksiyon (tablo.dart bunu çağırır)
// ---------------------------------------------------------------------------

Future<void> sestenAkorPenceresi(BuildContext context, StudyoDurumu d) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _SesAkorDialogu(d),
  );
}

// ---------------------------------------------------------------------------
// Ses çözme
// ---------------------------------------------------------------------------

// Seçilen dosyayı telefonun çözücüsüyle geçici bir WAV dosyasına çevirir
// (tek kanal, 22050 Hz, 16 bit) ve baytlarını verir.
Future<Uint8List> _sesiWavYap(String yol) async {
  final cikis =
      '${Directory.systemTemp.path}/akor_analiz_${DateTime.now().millisecondsSinceEpoch}.wav';
  try {
    await AudioDecoder.convertToWav(
      yol,
      cikis,
      sampleRate: _hedefHiz,
      channels: 1,
      bitDepth: 16,
    );
    return await File(cikis).readAsBytes();
  } finally {
    try {
      await File(cikis).delete();
    } catch (_) {}
  }
}

// Ayrı iş parçacığında çalıştırır, böylece ekran donmaz.
// (Kapanış, sınıfın içinde değil burada kuruluyor ki ekran nesnesi taşınmasın.)
Future<_Kroma> _kromaIsParcacigi(Uint8List wav) =>
    Isolate.run(() => _wavdanKroma(wav));

double _ornekOku(ByteData v, int o, int bayt, bool kayan) {
  switch (bayt) {
    case 1:
      return (v.getUint8(o) - 128) / 128.0;
    case 2:
      return v.getInt16(o, Endian.little) / 32768.0;
    case 3:
      int x = v.getUint8(o) |
          (v.getUint8(o + 1) << 8) |
          (v.getUint8(o + 2) << 16);
      if ((x & 0x800000) != 0) x -= 0x1000000;
      return x / 8388608.0;
    default:
      return kayan
          ? v.getFloat32(o, Endian.little)
          : v.getInt32(o, Endian.little) / 2147483648.0;
  }
}

// WAV baytlarını okur, gerekirse tek kanala ve ~22 kHz'e indirir,
// sonra nota (kroma) analizini yapar.
_Kroma _wavdanKroma(Uint8List b) {
  if (b.length < 44 ||
      String.fromCharCodes(b.sublist(0, 4)) != 'RIFF' ||
      String.fromCharCodes(b.sublist(8, 12)) != 'WAVE') {
    throw const FormatException('Ses dosyası çözülemedi.');
  }
  final v = ByteData.sublistView(b);
  int bicim = 1;
  int kanal = 1;
  int hiz = _hedefHiz;
  int bit = 16;
  int veriBas = -1;
  int veriBoy = 0;
  int pos = 12;
  while (pos + 8 <= b.length) {
    final ad = String.fromCharCodes(b.sublist(pos, pos + 4));
    int boy = v.getUint32(pos + 4, Endian.little);
    final govde = pos + 8;
    if (ad == 'fmt ' && govde + 16 <= b.length) {
      bicim = v.getUint16(govde, Endian.little);
      kanal = v.getUint16(govde + 2, Endian.little);
      hiz = v.getUint32(govde + 4, Endian.little);
      bit = v.getUint16(govde + 14, Endian.little);
    } else if (ad == 'data') {
      if (boy == 0 || govde + boy > b.length) boy = b.length - govde;
      veriBas = govde;
      veriBoy = boy;
      break;
    }
    pos = govde + boy + (boy & 1);
  }
  final bayt = bit ~/ 8;
  if (veriBas < 0 || kanal < 1 || hiz < 8000 || bayt < 1 || bayt > 4) {
    throw const FormatException('Ses biçimi desteklenmiyor.');
  }
  var kare = veriBoy ~/ (bayt * kanal);
  if (kare > _enUzunSn * hiz) kare = _enUzunSn * hiz;
  var x = Float32List(kare);
  for (int i = 0; i < kare; i++) {
    double toplam = 0;
    for (int c = 0; c < kanal; c++) {
      final o = veriBas + (i * kanal + c) * bayt;
      toplam += _ornekOku(v, o, bayt, bicim == 3);
    }
    x[i] = toplam / kanal;
  }
  final f = (hiz / _hedefHiz).round();
  if (f > 1) {
    final n2 = x.length ~/ f;
    final y = Float32List(n2);
    for (int i = 0; i < n2; i++) {
      double t = 0;
      for (int j = 0; j < f; j++) {
        t += x[i * f + j];
      }
      y[i] = t / f;
    }
    x = y;
    hiz = hiz ~/ f;
  }
  return _kromaCikar(x, hiz);
}

// ---------------------------------------------------------------------------
// Nota analizi (kroma): her pencerede 12 notanın (do, do#, re...) gücü
// ---------------------------------------------------------------------------

class _Kroma {
  // kare * 12 sayı: her karede 12 notanın payı (toplamı 1)
  final Float64List veri;
  // her karenin ses şiddeti
  final Float64List enerji;
  final double adimSn;
  final double pencereSn;
  final double sure;
  // "Yüksek ses" sayılan seviyenin ölçüsü
  final double referans;
  // Şarkının sessizlikten çıktığı an (saniye)
  final double otomatikBaslangic;
  // Kaydın standart akorttan (A=440) kayması, sent cinsinden
  final double akortSent;
  const _Kroma(this.veri, this.enerji, this.adimSn, this.pencereSn, this.sure,
      this.referans, this.otomatikBaslangic, this.akortSent);
  int get kare => enerji.length;
}

// Hızlı Fourier dönüşümü (2'nin kuvveti boyutunda).
class _Fft {
  final int n;
  final Float64List _cos;
  final Float64List _sin;
  final Int32List _ters;

  _Fft(this.n)
      : _cos = Float64List(n ~/ 2),
        _sin = Float64List(n ~/ 2),
        _ters = Int32List(n) {
    for (int i = 0; i < n ~/ 2; i++) {
      final a = -2 * math.pi * i / n;
      _cos[i] = math.cos(a);
      _sin[i] = math.sin(a);
    }
    int bitSayisi = 0;
    int m = n;
    while (m > 1) {
      m >>= 1;
      bitSayisi++;
    }
    for (int i = 0; i < n; i++) {
      int r = 0;
      int x = i;
      for (int k = 0; k < bitSayisi; k++) {
        r = (r << 1) | (x & 1);
        x >>= 1;
      }
      _ters[i] = r;
    }
  }

  void donustur(Float64List re, Float64List im) {
    for (int i = 0; i < n; i++) {
      final j = _ters[i];
      if (j > i) {
        final t = re[i];
        re[i] = re[j];
        re[j] = t;
        final u = im[i];
        im[i] = im[j];
        im[j] = u;
      }
    }
    for (int boy = 2; boy <= n; boy <<= 1) {
      final yarim = boy >> 1;
      final adim = n ~/ boy;
      for (int bas = 0; bas < n; bas += boy) {
        int k = 0;
        for (int j = bas; j < bas + yarim; j++) {
          final wr = _cos[k];
          final wi = _sin[k];
          final xr = re[j + yarim] * wr - im[j + yarim] * wi;
          final xi = re[j + yarim] * wi + im[j + yarim] * wr;
          re[j + yarim] = re[j] - xr;
          im[j + yarim] = im[j] - xi;
          re[j] += xr;
          im[j] += xi;
          k += adim;
        }
      }
    }
  }
}

_Kroma _kromaCikar(Float32List x, int hiz) {
  const n = _fftN;
  const adim = _fftAdim;
  if (x.length < n + adim) {
    throw const FormatException('Ses çok kısa.');
  }
  final fft = _Fft(n);
  final pencere = Float64List(n);
  for (int i = 0; i < n; i++) {
    pencere[i] = 0.5 - 0.5 * math.cos(2 * math.pi * i / (n - 1));
  }

  // 70 Hz - 2500 Hz arası bakılır.
  final altBin = (70 * n / hiz).ceil();
  var ustBin = (2500 * n / hiz).floor();
  if (ustBin > n ~/ 2 - 2) ustBin = n ~/ 2 - 2;

  final kare = (x.length - n) ~/ adim + 1;
  final enerji = Float64List(kare);
  final re = Float64List(n);
  final im = Float64List(n);
  final mag = Float64List(n ~/ 2 + 1);

  // 1. geçiş: her karedeki ses tepe noktalarını (frekans ve güç) bul.
  // Tepe noktasının yeri, kutular arasında hassas hesaplanır (parabol).
  final tepeFrek = <double>[];
  final tepeGuc = <double>[];
  final tepeBas = Int32List(kare + 1);
  double sx = 0;
  double sy = 0;
  for (int c = 0; c < kare; c++) {
    final bas = c * adim;
    double e = 0;
    for (int i = 0; i < n; i++) {
      final s = x[bas + i];
      e += s * s;
      re[i] = s * pencere[i];
      im[i] = 0;
    }
    enerji[c] = math.sqrt(e / n);
    fft.donustur(re, im);
    for (int k = altBin - 1; k <= ustBin + 1; k++) {
      mag[k] = math.sqrt(re[k] * re[k] + im[k] * im[k]);
    }
    tepeBas[c] = tepeFrek.length;
    for (int k = altBin; k <= ustBin; k++) {
      final m = mag[k];
      if (m > mag[k - 1] && m >= mag[k + 1]) {
        final la = math.log(mag[k - 1] + 1e-9);
        final lb = math.log(m + 1e-9);
        final lc = math.log(mag[k + 1] + 1e-9);
        final d = (0.5 * (la - lc) / (la - 2 * lb + lc + 1e-12))
            .clamp(-0.5, 0.5)
            .toDouble();
        final f = (k + d) * hiz / n;
        final g = math.sqrt(m);
        tepeFrek.add(f);
        tepeGuc.add(g);
        // Akort kayması: tepelerin en yakın notadan sapmasının ortalaması.
        final midi = 69 + 12 * math.log(f / 440) / math.ln2;
        final aci = 2 * math.pi * (midi - midi.roundToDouble());
        sx += g * math.cos(aci);
        sy += g * math.sin(aci);
      }
    }
  }
  tepeBas[kare] = tepeFrek.length;
  // Yarım ses cinsinden kayma (-0.5 ile 0.5 arası).
  final kayma = math.atan2(sy, sx) / (2 * math.pi);

  // 2. geçiş: akort kayması düzeltilerek her tepe en yakın notaya yazılır.
  // Notalara iyice oturmayan tepeler (gürültü, davul) sayılmaz.
  final veri = Float64List(kare * 12);
  for (int c = 0; c < kare; c++) {
    final o = c * 12;
    double toplam = 0;
    for (int i = tepeBas[c]; i < tepeBas[c + 1]; i++) {
      final f = tepeFrek[i];
      final midi = 69 + 12 * math.log(f / 440) / math.ln2 - kayma;
      final yuv = midi.round();
      if ((midi - yuv).abs() >= 0.35) continue;
      final w = (f < 1200 ? 1.0 : 1200 / f) * tepeGuc[i];
      veri[o + (((yuv % 12) + 12) % 12)] += w;
      toplam += w;
    }
    if (toplam > 0) {
      for (int p = 0; p < 12; p++) {
        veri[o + p] /= toplam;
      }
    }
  }

  // Yüksek ses seviyesinin ölçüsü: şiddetlerin %90'lık değeri.
  final sirali = Float64List.fromList(enerji)..sort();
  final refNo = (sirali.length * 0.9).floor().clamp(0, sirali.length - 1).toInt();
  final referans = sirali[refNo];

  // Şarkının sessizlikten çıktığı ilk an.
  double baslangic = 0;
  for (int c = 0; c < kare; c++) {
    if (enerji[c] > 0.2 * referans) {
      baslangic = c * adim / hiz;
      break;
    }
  }
  return _Kroma(veri, enerji, adim / hiz, n / hiz, x.length / hiz, referans,
      baslangic, kayma * 100);
}

// ---------------------------------------------------------------------------
// Akor seçimi
// ---------------------------------------------------------------------------

class _Aday {
  final int kok;
  final String tur;
  final Float64List sablon;
  // 7'li gibi süslü akorlar, açıkça daha iyi uymadıkça seçilmesin diye küçük ceza.
  final double ceza;
  const _Aday(this.kok, this.tur, this.sablon, this.ceza);
}

List<_Aday> _adaylariUret(bool yedili) {
  final turler = yedili
      ? const ['maj', 'm', '7', 'm7', 'maj7']
      : const ['maj', 'm'];
  final liste = <_Aday>[];
  for (int kok = 0; kok < 12; kok++) {
    for (final tur in turler) {
      final s = Float64List(12);
      for (final a in turBul(tur).aralik) {
        s[(kok + a) % 12] = 1;
      }
      // Kök notanın üst armonikleri (beşli ve majör üçlü yönünde) de duyulur.
      s[(kok + 7) % 12] += 0.15;
      s[(kok + 4) % 12] += 0.05;
      double ort = 0;
      for (final q in s) {
        ort += q;
      }
      ort /= 12;
      double norm = 0;
      for (int i = 0; i < 12; i++) {
        s[i] -= ort;
        norm += s[i] * s[i];
      }
      norm = math.sqrt(norm);
      for (int i = 0; i < 12; i++) {
        s[i] /= norm;
      }
      liste.add(_Aday(kok, tur, s, (tur == 'maj' || tur == 'm') ? 0.0 : 0.04));
    }
  }
  return liste;
}

// Majör ve minör tonların tipik nota dağılımı (Krumhansl profilleri).
const List<double> _majorProfil = [
  6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88
];
const List<double> _minorProfil = [
  6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17
];

double _korelasyon(List<double> a, List<double> b) {
  double ma = 0;
  double mb = 0;
  for (int i = 0; i < 12; i++) {
    ma += a[i];
    mb += b[i];
  }
  ma /= 12;
  mb /= 12;
  double ab = 0;
  double aa = 0;
  double bb = 0;
  for (int i = 0; i < 12; i++) {
    final x = a[i] - ma;
    final y = b[i] - mb;
    ab += x * y;
    aa += x * x;
    bb += y * y;
  }
  if (aa <= 0 || bb <= 0) return 0;
  return ab / math.sqrt(aa * bb);
}

// Şarkının tonunu tahmin eder; o tonun içindeki akorlara küçük bir artı puan
// verir (tonun dışındaki akorlar ancak açıkça daha iyi uyuyorsa seçilir).
Float64List _tonaliteBonusu(_Kroma k, List<_Aday> adaylar) {
  final bonus = Float64List(adaylar.length);
  final ort = Float64List(12);
  final esik = 0.1 * k.referans;
  int say = 0;
  for (int c = 0; c < k.kare; c++) {
    if (k.enerji[c] <= esik) continue;
    for (int p = 0; p < 12; p++) {
      ort[p] += k.veri[c * 12 + p];
    }
    say++;
  }
  if (say == 0) return bonus;
  double enPuan = -2;
  int enTonik = 0;
  for (int r = 0; r < 12; r++) {
    for (int mod = 0; mod < 2; mod++) {
      final prof = mod == 0 ? _majorProfil : _minorProfil;
      final q = List<double>.generate(12, (p) => prof[(p - r + 12) % 12]);
      final puan = _korelasyon(ort, q);
      if (puan > enPuan) {
        enPuan = puan;
        // Minör tonda, aynı notaları kullanan majör tonu esas alırız.
        enTonik = mod == 0 ? r : (r + 3) % 12;
      }
    }
  }
  const dia = {0: 'maj', 2: 'm', 4: 'm', 5: 'maj', 7: 'maj', 9: 'm'};
  for (int i = 0; i < adaylar.length; i++) {
    final ad = adaylar[i];
    final ucluTur = (ad.tur == 'm' || ad.tur == 'm7') ? 'm' : 'maj';
    final aralik = ((ad.kok - enTonik) % 12 + 12) % 12;
    if (dia[aralik] == ucluTur) bonus[i] = 0.08;
  }
  return bonus;
}

class _Deneme {
  final List<int> yol;
  final double puan;
  const _Deneme(this.yol, this.puan);
}

class _Sonuc {
  final List<Akor> akorlar;
  final double bpm;
  final double bas;
  const _Sonuc(this.akorlar, this.bpm, this.bas);
}

// Verilen tempo ve başlangıçla şarkıyı kutulara böler, her kutu için akor
// seçer. Titremesin diye ardışık kutularda aynı akor tercih edilir.
// puan: kutu başına ortalama uyum (ne kadar yüksekse ızgara o kadar iyi oturmuş).
_Deneme? _izgaraDene(_Kroma k, List<_Aday> adaylar, Float64List bonus,
    double kutuSn, double basSn, int enFazla) {
  final sa = adaylar.length;
  final kalan = k.sure - basSn;
  if (kalan < kutuSn * 0.5) return null;
  var kutu = (kalan / kutuSn).floor();
  if (kalan - kutu * kutuSn >= kutuSn * 0.5) kutu++;
  if (kutu > enFazla) kutu = enFazla;
  if (kutu < 1) return null;

  final esik = 0.1 * k.referans;
  final sesVar = List<bool>.filled(kutu, false);
  final emisyon = List<Float64List>.generate(kutu, (_) => Float64List(sa));
  final v = Float64List(12);

  for (int b = 0; b < kutu; b++) {
    final t0 = basSn + b * kutuSn;
    final t1 = t0 + kutuSn;
    var c0 = ((t0 - k.pencereSn / 2) / k.adimSn).ceil();
    var c1 = ((t1 - k.pencereSn / 2) / k.adimSn).ceil();
    if (c0 < 0) c0 = 0;
    if (c1 > k.kare) c1 = k.kare;
    for (int p = 0; p < 12; p++) {
      v[p] = 0;
    }
    int say = 0;
    for (int c = c0; c < c1; c++) {
      if (k.enerji[c] <= esik) continue;
      for (int p = 0; p < 12; p++) {
        v[p] += k.veri[c * 12 + p];
      }
      say++;
    }
    if (say == 0) continue;
    double ort = 0;
    for (int p = 0; p < 12; p++) {
      v[p] /= say;
      ort += v[p];
    }
    ort /= 12;
    double norm = 0;
    for (int p = 0; p < 12; p++) {
      v[p] -= ort;
      norm += v[p] * v[p];
    }
    if (norm < 1e-12) continue;
    norm = math.sqrt(norm);
    sesVar[b] = true;
    for (int a = 0; a < sa; a++) {
      final sb = adaylar[a].sablon;
      double d = 0;
      for (int p = 0; p < 12; p++) {
        d += sb[p] * v[p];
      }
      emisyon[b][a] = d / norm - adaylar[a].ceza + bonus[a];
    }
  }

  // Sondaki sessiz kutular atılır.
  int sonKutu = -1;
  for (int b = 0; b < kutu; b++) {
    if (sesVar[b]) sonKutu = b;
  }
  if (sonKutu < 0) return null;
  final toplamKutu = sonKutu + 1;

  // En olası akor dizisi (Viterbi): akor değiştirmenin küçük bir bedeli var.
  const gecis = 0.06;
  final dp = List<Float64List>.generate(toplamKutu, (_) => Float64List(sa));
  final geri = List<Int32List>.generate(toplamKutu, (_) => Int32List(sa));
  for (int a = 0; a < sa; a++) {
    dp[0][a] = emisyon[0][a];
  }
  for (int b = 1; b < toplamKutu; b++) {
    final onceki = dp[b - 1];
    int en = 0;
    for (int a = 1; a < sa; a++) {
      if (onceki[a] > onceki[en]) en = a;
    }
    final degisimle = onceki[en] - gecis;
    for (int a = 0; a < sa; a++) {
      final kalirsa = onceki[a];
      if (kalirsa >= degisimle) {
        dp[b][a] = kalirsa + emisyon[b][a];
        geri[b][a] = a;
      } else {
        dp[b][a] = degisimle + emisyon[b][a];
        geri[b][a] = en;
      }
    }
  }
  final son = dp[toplamKutu - 1];
  int enIyi = 0;
  for (int a = 1; a < sa; a++) {
    if (son[a] > son[enIyi]) enIyi = a;
  }
  final yol = List<int>.filled(toplamKutu, 0);
  yol[toplamKutu - 1] = enIyi;
  for (int b = toplamKutu - 1; b > 0; b--) {
    yol[b - 1] = geri[b][yol[b]];
  }
  return _Deneme(yol, son[enIyi] / toplamKutu);
}

// Akorları bulur. ayarla açıksa, girilen tempo ve başlangıcın biraz
// çevresini de dener (tempo ±%12, başlangıç ±0.4 sn) ve en iyi oturanı seçer.
_Sonuc? _akorlariBul(_Kroma k, double bpm, double basSn, int slot,
    bool yedili, bool ayarla, int enFazla) {
  final adaylar = _adaylariUret(yedili);
  final bonus = _tonaliteBonusu(k, adaylar);
  final bpmler = <double>[];
  final baslar = <double>[];
  if (ayarla) {
    for (int f = -12; f <= 12; f++) {
      final b = bpm * (1 + f / 100);
      if (b >= 60 && b <= 180) bpmler.add(b);
    }
    for (int i = -4; i <= 4; i++) {
      final s = basSn + i * 0.1;
      if (s >= 0 && s < k.sure) baslar.add(s);
    }
  }
  if (bpmler.isEmpty) bpmler.add(bpm);
  if (baslar.isEmpty) baslar.add(basSn);

  _Deneme? en;
  double enBpm = bpm;
  double enBas = basSn;
  for (final b in bpmler) {
    for (final s in baslar) {
      final dn = _izgaraDene(k, adaylar, bonus, slot * 30.0 / b, s, enFazla);
      if (dn == null) continue;
      if (en == null || dn.puan > en.puan) {
        en = dn;
        enBpm = b;
        enBas = s;
      }
    }
  }
  if (en == null) return null;
  return _Sonuc(
    [for (final i in en.yol) Akor(adaylar[i].kok, adaylar[i].tur)],
    enBpm,
    enBas,
  );
}

// ---------------------------------------------------------------------------
// Pencere
// ---------------------------------------------------------------------------

class _SesAkorDialogu extends StatefulWidget {
  final StudyoDurumu d;
  const _SesAkorDialogu(this.d);

  @override
  State<_SesAkorDialogu> createState() => _SesAkorDialoguDurumu();
}

class _SesAkorDialoguDurumu extends State<_SesAkorDialogu> {
  final TextEditingController _bpm = TextEditingController();
  final TextEditingController _baslangic = TextEditingController();
  final TextEditingController _akorlar = TextEditingController();
  _Kroma? _kroma;
  String _dosyaAdi = '';
  String? _mesgul;
  String? _hata;
  // 0: dosya seç, 1: ayarlar, 2: sonuç
  int _asama = 0;
  late Olcu _olcu;
  bool _yedili = false;
  bool _ayarla = true;
  bool _temizle = true;
  double _sonBpm = 100;
  double _sonBas = 0;
  List<Akor> _bulunan = <Akor>[];
  String _bulunanMetin = '';

  @override
  void initState() {
    super.initState();
    _olcu = widget.d.olcu;
    _bpm.text = widget.d.tempo.toString();
  }

  @override
  void dispose() {
    _bpm.dispose();
    _baslangic.dispose();
    _akorlar.dispose();
    super.dispose();
  }

  double? _sayi(String s) => double.tryParse(s.trim().replaceAll(',', '.'));

  Future<void> _dosyaSec() async {
    setState(() => _hata = null);
    try {
      final sonuc = await FilePicker.platform.pickFiles(type: FileType.any);
      if (sonuc == null || sonuc.files.isEmpty) return;
      final dosya = sonuc.files.single;
      final yol = dosya.path;
      if (yol == null) {
        if (!mounted) return;
        setState(() => _hata =
            'Dosyanın yolu alınamadı. Dosyayı telefonun hafızasından seçmeyi dene.');
        return;
      }
      if (!mounted) return;
      setState(() {
        _mesgul = 'Ses dosyası çözülüyor...';
        _dosyaAdi = dosya.name;
      });
      final wav = await _sesiWavYap(yol);
      if (!mounted) return;
      setState(() => _mesgul = 'Notalar analiz ediliyor... (şarkı uzunsa biraz sürer)');
      final kroma = await _kromaIsParcacigi(wav);
      if (!mounted) return;
      setState(() {
        _kroma = kroma;
        _baslangic.text = kroma.otomatikBaslangic.toStringAsFixed(1);
        _mesgul = null;
        _asama = 1;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _mesgul = null;
        _hata =
            'Bu dosya çözülemedi. Dosya bozuk ya da desteklenmiyor olabilir.\n($e)';
      });
    }
  }

  void _bul() {
    final k = _kroma;
    if (k == null) return;
    final bpm = _sayi(_bpm.text);
    final bas = _sayi(_baslangic.text);
    if (bpm == null || bpm < 60 || bpm > 180) {
      setState(() => _hata =
          'Tempo 60 ile 180 arasında olmalı. Şarkı daha yavaşsa iki katını (50 yerine 100), daha hızlıysa yarısını yaz.');
      return;
    }
    if (bas == null || bas < 0 || bas >= k.sure) {
      setState(() => _hata =
          'Başlangıç, 0 ile ${k.sure.toStringAsFixed(0)} saniye arasında olmalı.');
      return;
    }
    final sonuc = _akorlariBul(k, bpm, bas, _olcu.slot, _yedili, _ayarla,
        enFazlaSayfa * hucreSayisi);
    if (sonuc == null || sonuc.akorlar.isEmpty) {
      setState(() => _hata =
          'Akor bulunamadı. Başlangıç saniyesini ve tempoyu kontrol et.');
      return;
    }
    final liste = sonuc.akorlar;
    final metin = liste.map((a) => a.adi).join(' ');
    setState(() {
      _sonBpm = sonuc.bpm;
      _sonBas = sonuc.bas;
      _bulunan = liste;
      _bulunanMetin = metin;
      _akorlar.text = metin;
      _asama = 2;
      _hata = null;
    });
  }

  void _aktar() {
    List<Akor> liste;
    if (_akorlar.text.trim() == _bulunanMetin) {
      liste = _bulunan;
    } else {
      final cozum = akorlariCoz(_akorlar.text);
      if (cozum.hatali.isNotEmpty) {
        setState(() => _hata =
            'Okunamadı: ${cozum.hatali.join(', ')}. Düzeltip tekrar dene.');
        return;
      }
      liste = cozum.akorlar;
    }
    if (liste.isEmpty) {
      setState(() => _hata = 'Aktarılacak akor yok.');
      return;
    }
    final d = widget.d;
    final mesaj = ScaffoldMessenger.maybeOf(context);
    d.olcuSec(_olcu);
    d.tempoAyarla(_sonBpm.round());
    final yerlesen = d.yaziUygula(liste, null, _temizle);
    Navigator.pop(context);
    final atlanan = liste.length - yerlesen;
    mesaj?.showSnackBar(
      SnackBar(
        content: Text(
          atlanan > 0
              ? '$yerlesen akor aktarıldı, $atlanan akor sığmadı'
              : '$yerlesen akor tabloya aktarıldı',
        ),
      ),
    );
  }

  Widget _hataYazisi() {
    if (_hata == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Text(
        _hata!,
        style: TextStyle(fontSize: 12, color: Colors.red.shade700),
      ),
    );
  }

  Widget _birinciAsama() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'Bir şarkı dosyası seç (MP3, AAC, M4A, WAV, OGG, FLAC ve telefonun '
          'açabildiği diğer ses dosyaları). Akorlar telefonun içinde, '
          'internetsiz bulunur.\n\n'
          'Sade, akustik şarkılarda daha doğru çıkar. Bulunan akorları '
          'aktarmadan önce düzeltebilirsin.',
          style: TextStyle(fontSize: 12),
        ),
        const SizedBox(height: 12),
        if (_mesgul != null) ...[
          Text(_mesgul!, style: const TextStyle(fontSize: 12)),
          const SizedBox(height: 8),
          const LinearProgressIndicator(),
        ] else
          FilledButton.icon(
            onPressed: _dosyaSec,
            icon: const Icon(Icons.folder_open),
            label: const Text('Ses dosyası seç'),
          ),
        _hataYazisi(),
      ],
    );
  }

  Widget _ikinciAsama() {
    final k = _kroma!;
    final dk = (k.sure / 60).floor();
    final sn = (k.sure % 60).round();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '$_dosyaAdi  ($dk:${sn.toString().padLeft(2, '0')})',
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 2),
        Text(
          'Akort kayması: ${k.akortSent.toStringAsFixed(0)} sent (otomatik düzeltildi)',
          style: const TextStyle(fontSize: 11),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _bpm,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            isDense: true,
            labelText: 'Şarkının temposu (BPM)',
            helperText: '60-180 arası. Ondalıklı olabilir (örn. 96.5).',
          ),
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _baslangic,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            isDense: true,
            labelText: 'Başlangıç (saniye)',
            helperText:
                'İlk ölçünün başladığı an. Otomatik bulundu; sonuç kayıyorsa biraz değiştir.',
            helperMaxLines: 2,
          ),
        ),
        const SizedBox(height: 10),
        altBaslik('Ölçü (bir akor kutusu = bir ölçü):'),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 2,
          children: [
            for (final o in olculer)
              secChip(o.ad, _olcu.ad == o.ad, () => setState(() => _olcu = o)),
          ],
        ),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('7\'li akorları da dene',
              style: TextStyle(fontSize: 13)),
          value: _yedili,
          onChanged: (x) => setState(() => _yedili = x),
        ),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('Tempo ve başlangıcı otomatik ince ayarla',
              style: TextStyle(fontSize: 13)),
          subtitle: const Text(
              'Girdiğin tempodan en fazla %12 sapıp en uygununu arar.',
              style: TextStyle(fontSize: 11)),
          value: _ayarla,
          onChanged: (x) => setState(() => _ayarla = x),
        ),
        _hataYazisi(),
      ],
    );
  }

  Widget _ucuncuAsama() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${_bulunan.length} akor bulundu. Yanlış olanı düzeltebilirsin.\n'
          'Kullanılan tempo: ${_sonBpm.toStringAsFixed(1)} BPM, başlangıç: '
          '${_sonBas.toStringAsFixed(1)} sn. Aktarınca tempo ${_sonBpm.round()} '
          've ölçü ${_olcu.ad} olur.',
          style: const TextStyle(fontSize: 12),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _akorlar,
          minLines: 3,
          maxLines: 8,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            labelText: 'Akorlar (sırayla, her kutu bir akor)',
          ),
        ),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('Tabloyu temizle', style: TextStyle(fontSize: 13)),
          value: _temizle,
          onChanged: (x) => setState(() => _temizle = x),
        ),
        _hataYazisi(),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final Widget icerik;
    if (_asama == 0) {
      icerik = _birinciAsama();
    } else if (_asama == 1) {
      icerik = _ikinciAsama();
    } else {
      icerik = _ucuncuAsama();
    }
    return AlertDialog(
      title: const Text('Sesten akor bul'),
      content: SingleChildScrollView(child: icerik),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Vazgeç'),
        ),
        if (_asama == 2)
          TextButton(
            onPressed: () => setState(() {
              _asama = 1;
              _hata = null;
            }),
            child: const Text('Geri'),
          ),
        if (_asama == 1)
          TextButton(onPressed: _bul, child: const Text('Akorları bul')),
        if (_asama == 2)
          TextButton(onPressed: _aktar, child: const Text('Aktar')),
      ],
    );
  }
}
