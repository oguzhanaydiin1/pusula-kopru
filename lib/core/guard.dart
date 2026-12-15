import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'crypto.dart';
import 'spake2.dart';

// Ağdan gelen her şeye karşı korumalar (1.1.1 güvenlik denetiminden sonra).
// Bu dosya Flutter'a bağlı değildir; test/guard_test.dart doğrudan dener.

// ============================================================ kodla eşleştirme (SPAKE2)

/// Bir eşleştirme penceresinde kodla en fazla bu kadar deneme yapılabilir.
const kMaxCodeTries = 10;

const _idPc = 'kopru-esles-pc';
const _idPhone = 'kopru-esles-tel';

class GateError implements Exception {
  const GateError(this.status, this.error);
  final int status;
  final String error;
}

/// Bilgisayar tarafı. 6 haneli kod ağdan hiç geçmez; geçen SPAKE2 iletilerinden kod
/// çevrim dışı bulunamaz. Her deneme tek bir tahmindir ve [kMaxCodeTries] denemeden sonra kilitlenir.
class CodeGate {
  CodeGate(this.code);
  final String code;
  int tries = 0;
  bool locked = false;
  final Map<String, _CodeTry> _pending = {};

  /// Telefonun SPAKE2 iletisini işler; yanıt telefona JSON olarak döner.
  Future<Map<String, dynamic>> start(Map<String, dynamic> j) async {
    if (locked) throw const GateError(403, 'kilit');
    final now = DateTime.now();
    _pending.removeWhere((_, t) => now.isAfter(t.expires));
    // Yanlış kodu gören telefon ikinci adıma geçmez; yarım kalan en eskisi düşer (deneme yine sayıldı)
    while (_pending.length >= 4) {
      _pending.remove(_pending.keys.first);
    }
    tries++;
    if (tries > kMaxCodeTries) {
      lock();
      throw const GateError(403, 'kilit');
    }
    final pake = await Spake2.start(isA: true, password: code, idA: _idPc, idB: _idPhone);
    final Spake2Result res;
    try {
      res = await pake.finish(unb64u(j['spake']?.toString() ?? ''));
    } on FormatException {
      throw const GateError(400, 'bicim');
    }
    final sid = b64u(randomBytes(12));
    _pending[sid] = _CodeTry(res.key, res.expectedConfirm);
    return {'sid': sid, 'spake': b64u(pake.message), 'confirm': b64u(res.myConfirm)};
  }

  /// Telefon kodu bildiğini onayladıysa ortak anahtarı (eşleştirmenin sırrı) döndürür.
  Uint8List? finish(String? sid, String? confirm) {
    if (locked) return null;
    final t = _pending.remove(sid ?? '');
    if (t == null || DateTime.now().isAfter(t.expires)) return null;
    if (!sameBytes(unb64u(confirm ?? ''), t.expectedConfirm)) {
      if (tries >= kMaxCodeTries) lock();
      return null;
    }
    return t.key;
  }

  void lock() {
    locked = true;
    _pending.clear();
  }
}

class _CodeTry {
  _CodeTry(this.key, this.expectedConfirm) : expires = DateTime.now().add(const Duration(seconds: 60));
  final Uint8List key;
  final List<int> expectedConfirm;
  final DateTime expires;
}

class CodeWrong implements Exception {
  const CodeWrong();
}

/// Telefon tarafının SPAKE2 başlangıcı.
Future<Spake2> phoneSpake(String code) => Spake2.start(isA: false, password: code, idA: _idPc, idB: _idPhone);

/// Telefon tarafı. [post]: bilgisayarın /v1/pair/code adresine JSON gönderip yanıtını döndürür.
/// Dönüş: ortak anahtar ve bilgisayara /v1/pair ile gönderilecek ek alanlar.
Future<(Uint8List, Map<String, dynamic>)> codeClient(
    String code, Future<Map<String, dynamic>> Function(Map<String, dynamic>) post) async {
  final pake = await phoneSpake(code);
  final k = await post({'spake': b64u(pake.message)});
  final res = await pake.finish(unb64u(k['spake']?.toString() ?? ''));
  if (!res.verify(unb64u(k['confirm']?.toString() ?? ''))) throw const CodeWrong();
  return (res.key, <String, dynamic>{'sid': k['sid'], 'confirm': b64u(res.myConfirm)});
}

// ============================================================ yeniden oynatmaya karşı

/// Görülen ileti kimlikleri. Sunucuda bekleyebilen iletiler (metin, eşleşme kaldırma) 3 güne kadar
/// eski olabilir ve kimlikleri diskte tutulur; böylece uygulama yeniden başlasa da ikinci kez
/// kabul edilmez. Anlık iletiler 15 dakika içinde gelmeli; onlar yeniden başlayınca zaten açılamaz
/// (oturum anahtarları yalnız bellektedir).
class NonceGuard {
  NonceGuard({this.onDirty});

  static const live = Duration(minutes: 15);
  static const queued = Duration(days: 3);

  final void Function()? onDirty;
  final _seen = <String, int>{};
  final _kept = <String, int>{};

  bool fresh(Map<String, dynamic> m, {bool isQueued = false, int? nowMs}) {
    final ts = (m['ts'] as num?)?.toInt() ?? 0;
    final n = m['n']?.toString() ?? '';
    if (n.isEmpty || n.length > 64) return false;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final age = now - ts;
    if (age < -live.inMilliseconds) return false; // gelecekten
    if (age > (isQueued ? queued : live).inMilliseconds) return false;
    if (_seen.containsKey(n) || _kept.containsKey(n)) return false;
    _seen[n] = ts;
    if (isQueued) {
      _kept[n] = ts;
      onDirty?.call();
    }
    _prune(now);
    return true;
  }

  void _prune(int now) {
    _seen.removeWhere((_, ts) => ts < now - 2 * live.inMilliseconds);
    _kept.removeWhere((_, ts) => ts < now - queued.inMilliseconds - live.inMilliseconds);
    while (_seen.length > 20000) {
      _seen.remove(_seen.keys.first);
    }
    while (_kept.length > 5000) {
      _kept.remove(_kept.keys.first);
    }
  }

  String save() => jsonEncode(_kept);

  void load(String? raw) {
    if (raw == null) return;
    try {
      final j = jsonDecode(raw) as Map;
      j.forEach((k, v) => _kept[k.toString()] = (v as num).toInt());
      _prune(DateTime.now().millisecondsSinceEpoch);
    } catch (_) {}
  }
}

// ============================================================ adlar, kimlikler, istekler

final _invisible = RegExp('[\u200B-\u200F\u202A-\u202E\u2060-\u2069\u061C\uFEFF\u00AD]');

/// Gelen dosya adını güvenli hale getirir:
/// - yol ayırıcıları ve Windows'ta yasak karakterler `_` olur,
/// - yön değiştiren ve görünmez karakterler silinir ("fatura\u202Efdp.exe" gibi, uzantıyı ters gösteren adlar),
/// - sondaki nokta ve boşluklar silinir, Windows'un ayırdığı adların (CON, NUL, COM1…) önüne `_` eklenir.
String safeName(String n) {
  var s = n.replaceAll(_invisible, '').replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f\x7f]'), '_').trim();
  s = s.replaceFirst(RegExp(r'[. ]+$'), '');
  if (s.isEmpty || s == '.' || s == '..') s = 'dosya';
  final base = s.split('.').first.trim().toUpperCase();
  if (RegExp(r'^(CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])$').hasMatch(base)) s = '_$s';
  if (s.length > 150) {
    final dot = s.lastIndexOf('.');
    s = dot > 0 && s.length - dot < 12 ? s.substring(0, 140) + s.substring(dot) : s.substring(0, 150);
  }
  return s;
}

/// Ağdan gelen bir cihaz adını gösterilecek hale getirir.
String cleanLabel(String s) => s.replaceAll(_invisible, '').replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '').trim();

/// Aktarım kimliği yalnız base64url karakterlerinden oluşabilir (geçici dosyanın adında ve
/// sunucu adresinde kullanılır).
bool guardValidId(String id) => RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id);

/// Web sayfaları Köprü'nün ağ kapısına hiç istek gönderemesin (ör. "dosya göndermek istiyor"
/// penceresini açtıramasın). Tarayıcılar Origin / Sec-Fetch-* ekler; Köprü eklemez. POST gövdesi de
/// JSON ya da ikili olmalı: bunları bir sayfa ancak CORS ön kontrolüyle gönderebilir, o da onaylanmaz.
bool fromBrowser(HttpHeaders h, String method) {
  if (h.value('origin') != null) return true;
  if (h.value('sec-fetch-site') != null || h.value('sec-fetch-mode') != null || h.value('sec-fetch-dest') != null) {
    return true;
  }
  if (method == 'POST') {
    final ct = h.contentType?.mimeType ?? '';
    if (ct != 'application/json' && ct != 'application/octet-stream') return true;
  } else if (method != 'GET') {
    return true;
  }
  return false;
}

/// Uzaktan yazdırılabilecek dosya türleri. "Yazdır" komutu dosyanın varsayılan uygulamasını
/// çalıştırdığı için yalnız belge ve resimler; .exe, .bat, .lnk, .js gibi türler asla.
const printable = {
  'pdf', 'txt', 'rtf', 'doc', 'docx', 'odt', 'xls', 'xlsx', 'ods', 'ppt', 'pptx', 'odp', 'csv', //
  'jpg', 'jpeg', 'png', 'gif', 'bmp', 'tif', 'tiff', 'webp', 'heic',
};

bool guardCanPrint(String name) {
  final base = name.split(RegExp(r'[\\/]')).last;
  final dot = base.lastIndexOf('.');
  return dot > 0 && printable.contains(base.substring(dot + 1).toLowerCase());
}
