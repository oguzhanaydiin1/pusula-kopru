import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'crypto.dart';

// ============================================================================ Deprem modu
//
// İnternet ve şebeke yokken telefondan telefona (Wi-Fi Direct / Bluetooth, Nearby) taşınan küçük
// mesajlar. Her telefon taşıdığı mesajları saklar, yanına gelen telefonla eksiklerini takas eder
// ("sakla ve ilet"). Mesaj sahibine ulaşana ya da süresi dolana (7 gün) kadar yayılır.
//
// Kimlik: her telefonun bir imza anahtarı (Ed25519) ve bir şifreleme anahtarı (X25519) var.
// Acil durum kişileri önceden QR ile birbirinin açık anahtarlarını alır.
//
// Paket:
//   {v, id, k(tür), f(gönderen imza anahtarı), to(alıcı anahtar kimliği | '*'), t(zaman), h(kalan adım),
//    b(gövde), s(imza)}
//   to='*'  → herkese açık (yardım çağrısı: kaba bilgi, "yakındakiler" görür)
//   to=kimlik → yalnız o kişi açabilir: gövde = geçici X25519 + ChaCha20-Poly1305 (taşıyan okuyamaz)
//   İmza h dışındaki her alanı kapsar (h her adımda bir azalır). Sahte/değiştirilmiş paket atılır.

const kDepremMaxPackets = 3000;
const kDepremTtl = Duration(days: 7);
const kDepremHops = 16;

/// Bir gönderenden saatte en fazla bu kadar paket kabul edilir (sahte çağrı yağmuruna karşı)
const kDepremPerSenderHour = 40;

final _ed = Ed25519();
final _x = X25519();
final _aead = Chacha20.poly1305Aead();

Uint8List _u(List<int> b) => b is Uint8List ? b : Uint8List.fromList(b);
Uint8List _b64(String s) => base64Url.decode(s.padRight((s.length + 3) & ~3, '='));

/// Açık anahtardan kısa kimlik (12 karakter): paketlerde alıcıyı gösterir
Future<String> keyIdOf(List<int> xPub) async {
  final h = await Sha256().hash(xPub);
  return b64u(h.bytes.sublist(0, 9));
}

class DepremContact {
  DepremContact({required this.name, required this.sign, required this.xPub, required this.keyId});
  String name;
  final String sign; // Ed25519 açık anahtar (b64u)
  final String xPub; // X25519 açık anahtar (b64u)
  final String keyId;

  // Son bilinen durum (bellekte ve kayıtta)
  String? status; // iyi | yardim | cevapsiz | test
  DateTime? statusAt;
  Map<String, dynamic>? detail;
  int? hops; // kaç telefon üzerinden geldi
  String? lastSentId; // bizim ona son gönderdiğimiz
  bool delivered = false; // son gönderdiğimiz ulaştı mı (alındı geldi mi)

  Map<String, dynamic> toJson() => {
        'n': name,
        's': sign,
        'x': xPub,
        'id': keyId,
        if (status != null) 'st': status,
        if (statusAt != null) 'sa': statusAt!.millisecondsSinceEpoch,
        if (detail != null) 'd': detail,
        if (hops != null) 'hp': hops,
        if (lastSentId != null) 'ls': lastSentId,
        'dl': delivered,
      };

  static DepremContact fromJson(Map<String, dynamic> m) => DepremContact(
        name: m['n'] as String,
        sign: m['s'] as String,
        xPub: m['x'] as String,
        keyId: m['id'] as String,
      )
        ..status = m['st'] as String?
        ..statusAt = m['sa'] == null ? null : DateTime.fromMillisecondsSinceEpoch((m['sa'] as num).toInt())
        ..detail = (m['d'] as Map?)?.cast<String, dynamic>()
        ..hops = (m['hp'] as num?)?.toInt()
        ..lastSentId = m['ls'] as String?
        ..delivered = m['dl'] == true;
}

/// Yakındakilerin herkese açık yardım çağrıları
class DepremCall {
  DepremCall({required this.id, required this.from, required this.at, required this.body, required this.hops});
  final String id;
  final String from;
  final DateTime at;
  final Map<String, dynamic> body;
  final int hops;
  bool rescued = false;
}

/// Taşıma katmanı (Android'de Nearby; testte sahte)
abstract class DepremLink {
  Future<void> send(String endpoint, Uint8List data);
}

class Deprem extends ChangeNotifier {
  Deprem({this.homeOverride, this.memSecure});
  static final Deprem i = Deprem();

  static const _secure = FlutterSecureStorage(mOptions: MacOsOptions(useDataProtectionKeyChain: false));
  final String? homeOverride;

  /// Test için: güvenli depo yerine bellek
  final Map<String, String>? memSecure;

  Future<String?> _sRead(String k) async {
    final m = memSecure;
    if (m != null) return m[k];
    return _secure.read(key: k);
  }

  Future<void> _sWrite(String k, String v) async {
    final m = memSecure;
    if (m != null) {
      m[k] = v;
    } else {
      await _secure.write(key: k, value: v);
    }
  }

  Future<void> _sDelete(String k) async {
    final m = memSecure;
    if (m != null) {
      m.remove(k);
    } else {
      await _secure.delete(key: k);
    }
  }

  SimpleKeyPair? _signKp;
  SimpleKeyPair? _xKp;
  String mySign = ''; // b64u (yüklenmeden boş)
  String myXPub = '';
  String myKeyId = '';
  bool get ready => mySign.isNotEmpty;
  String myName = 'Telefon';

  final contacts = <DepremContact>[];
  final calls = <String, DepremCall>{}; // herkese açık yardım çağrıları
  final _store = <String, Map<String, dynamic>>{}; // id → paket (taşınanlar)
  final _rate = <String, List<int>>{}; // gönderen → son kabul zamanları
  final _peers = <String>{}; // şu an bağlı uçlar
  DepremLink? link;
  bool active = false;
  bool _loaded = false;

  /// Sağlık kartı (yalnız bu telefonda; çağrıya eklenir)
  Map<String, dynamic> health = {};
  bool healthPublic = true; // yakındakiler de görsün
  bool carryOthers = true; // başkalarının mesajlarını taşı
  bool autoOnShake = false; // sarsıntıda kendiliğinden aç

  /// Son durumum
  String? myStatus;
  /// Köprü'süz yakınlar: SMS ile haber verilecek (ad, numara)
  final List<Map<String, String>> smsPeople = [];
  /// Son bilinen konum [enlem, boylam], doğruluk (m) ve zamanı
  List<double>? myLoc;
  int? myLocAcc;
  DateTime? myLocAt;
  DateTime? myStatusAt;

  /// Olaylar (arayüz/bildirim için): ('durum', kişi) · ('cagri', çağrı) · ('alindi', kişi)
  final events = StreamController<(String, Object)>.broadcast();

  int get carried => _store.length;
  int get nearby => _peers.length;

  Future<File> _file(String name) async {
    final base = homeOverride != null ? Directory(homeOverride!) : await getApplicationSupportDirectory();
    final d = Directory('${base.path}${Platform.pathSeparator}deprem');
    if (!d.existsSync()) d.createSync(recursive: true);
    return File('${d.path}${Platform.pathSeparator}$name');
  }

  // ---------------------------------------------------------------- yükle / kaydet

  Future<void> load({String? name}) async {
    if (_loaded) return;
    _loaded = true;
    if (name != null) myName = name;
    final raw = await _sRead('deprem_kimlik');
    if (raw != null) {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      _signKp = await _ed.newKeyPairFromSeed(_b64(m['s'] as String));
      _xKp = await _x.newKeyPairFromSeed(_b64(m['x'] as String));
    } else {
      final ss = randomBytes(32);
      final xs = randomBytes(32);
      _signKp = await _ed.newKeyPairFromSeed(ss);
      _xKp = await _x.newKeyPairFromSeed(xs);
      await _sWrite('deprem_kimlik', jsonEncode({'s': b64u(ss), 'x': b64u(xs)}));
    }
    mySign = b64u((await _signKp!.extractPublicKey()).bytes);
    myXPub = b64u((await _xKp!.extractPublicKey()).bytes);
    myKeyId = await keyIdOf(_b64(myXPub));
    try {
      final f = await _file('durum.json');
      if (f.existsSync()) {
        final m = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        contacts.addAll(((m['c'] as List?) ?? const []).map((e) => DepremContact.fromJson(Map<String, dynamic>.from(e as Map))));
        health = Map<String, dynamic>.from((m['health'] as Map?) ?? const {});
        healthPublic = m['hp'] != false;
        carryOthers = m['co'] != false;
        autoOnShake = m['auto'] == true;
        myStatus = m['ms'] as String?;
        myStatusAt = m['msa'] == null ? null : DateTime.fromMillisecondsSinceEpoch((m['msa'] as num).toInt());
        active = m['on'] == true;
        smsPeople.addAll(((m['sp'] as List?) ?? const []).map((e) => Map<String, String>.from((e as Map).map((k, v) => MapEntry('$k', '$v')))));
        final ml = m['ml'] as List?;
        if (ml != null && ml.length == 2) myLoc = [(ml[0] as num).toDouble(), (ml[1] as num).toDouble()];
        myLocAcc = (m['mla'] as num?)?.toInt();
        myLocAt = m['mlt'] == null ? null : DateTime.fromMillisecondsSinceEpoch((m['mlt'] as num).toInt());
      }
      final pf = await _file('paketler.json');
      if (pf.existsSync()) {
        final list = jsonDecode(pf.readAsStringSync()) as List;
        for (final p in list) {
          final m = Map<String, dynamic>.from(p as Map);
          _store[m['id'] as String] = m;
        }
        _expire();
        for (final m in _store.values) {
          if (m['to'] == '*') _remember(m);
        }
      }
    } catch (_) {}
    notifyListeners();
  }

  Timer? _saveTimer;
  void _save() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), saveNow);
  }

  Future<void> saveNow() async {
    _saveTimer?.cancel();
    final f = await _file('durum.json');
    await f.writeAsString(jsonEncode({
      'c': [for (final c in contacts) c.toJson()],
      'health': health,
      'hp': healthPublic,
      'co': carryOthers,
      'auto': autoOnShake,
      if (myStatus != null) 'ms': myStatus,
      if (myStatusAt != null) 'msa': myStatusAt!.millisecondsSinceEpoch,
      'on': active,
      if (smsPeople.isNotEmpty) 'sp': smsPeople,
      if (myLoc != null) 'ml': myLoc,
      if (myLocAcc != null) 'mla': myLocAcc,
      if (myLocAt != null) 'mlt': myLocAt!.millisecondsSinceEpoch,
    }));
    final pf = await _file('paketler.json');
    await pf.writeAsString(jsonEncode(_store.values.toList()));
  }

  Future<void> setActive(bool on) async {
    active = on;
    _save();
    notifyListeners();
  }

  Future<void> setHealth(Map<String, dynamic> h, {bool? public}) async {
    health = h;
    if (public != null) healthPublic = public;
    _save();
    notifyListeners();
  }

  Future<void> setOptions({bool? carry, bool? auto}) async {
    if (carry != null) carryOthers = carry;
    if (auto != null) autoOnShake = auto;
    _save();
    notifyListeners();
  }

  // ---------------------------------------------------------------- kişiler (QR)

  /// QR'a konan kart: "KDEP1:" + b64u(json)
  String get myCard => 'KDEP1:${b64u(utf8.encode(jsonEncode({'n': myName, 's': mySign, 'x': myXPub})))}';

  /// QR'dan kişi ekler. Hatalıysa null.
  Future<DepremContact?> addContactFromCard(String card, {String? name}) async {
    if (!card.startsWith('KDEP1:')) return null;
    try {
      final m = jsonDecode(utf8.decode(_b64(card.substring(6)))) as Map<String, dynamic>;
      final s = m['s'] as String;
      final x = m['x'] as String;
      if (_b64(s).length != 32 || _b64(x).length != 32) return null;
      if (s == mySign) return null;
      final id = await keyIdOf(_b64(x));
      final old = contacts.where((c) => c.sign == s).firstOrNull;
      if (old != null) {
        if (name != null) old.name = name;
        _save();
        notifyListeners();
        return old;
      }
      final c = DepremContact(name: name ?? (m['n'] as String? ?? 'Kişi'), sign: s, xPub: x, keyId: id);
      contacts.add(c);
      _save();
      notifyListeners();
      return c;
    } catch (_) {
      return null;
    }
  }

  Future<void> removeContact(DepremContact c) async {
    contacts.remove(c);
    _save();
    notifyListeners();
  }

  // ---------------------------------------------------------------- paket yapımı

  static List<int> _signed(Map<String, dynamic> p) {
    // h (kalan adım) imzaya girmez; alanlar sabit sırayla
    final keys = ['v', 'id', 'k', 'f', 'to', 't', 'b'];
    return utf8.encode(jsonEncode([for (final k in keys) p[k]]));
  }

  Future<Map<String, dynamic>> _make(String kind, String to, Object body) async {
    final p = <String, dynamic>{
      'v': 1,
      'id': b64u(randomBytes(12)),
      'k': kind,
      'f': mySign,
      'to': to,
      't': DateTime.now().millisecondsSinceEpoch,
      'b': body,
      'h': kDepremHops,
    };
    final sig = await _ed.sign(_signed(p), keyPair: _signKp!);
    p['s'] = b64u(sig.bytes);
    return p;
  }

  /// Bir kişiye şifreli gövde: geçici X25519 ile anlaşma → HKDF → ChaCha20-Poly1305
  Future<String> _sealFor(DepremContact c, Map<String, dynamic> body) async {
    final eph = await _x.newKeyPair();
    final shared = await _x.sharedSecretKey(keyPair: eph, remotePublicKey: SimplePublicKey(_b64(c.xPub), type: KeyPairType.x25519));
    final ephPub = (await eph.extractPublicKey()).bytes;
    final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32)
        .deriveKey(secretKey: shared, nonce: ephPub, info: utf8.encode('kopru-deprem-1'));
    final nonce = randomBytes(12);
    final box = await _aead.encrypt(utf8.encode(jsonEncode(body)), secretKey: key, nonce: nonce, aad: utf8.encode(c.keyId));
    return b64u([...ephPub, ...nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  Future<Map<String, dynamic>?> _open(String sealed) async {
    try {
      final d = _b64(sealed);
      if (d.length < 32 + 12 + 16) return null;
      final ephPub = d.sublist(0, 32);
      final shared = await _x.sharedSecretKey(keyPair: _xKp!, remotePublicKey: SimplePublicKey(ephPub, type: KeyPairType.x25519));
      final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32)
          .deriveKey(secretKey: shared, nonce: ephPub, info: utf8.encode('kopru-deprem-1'));
      final box = SecretBox(d.sublist(44, d.length - 16), nonce: d.sublist(32, 44), mac: Mac(d.sublist(d.length - 16)));
      final plain = await _aead.decrypt(box, secretKey: key, aad: utf8.encode(myKeyId));
      return jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------- durum bildir

  /// "İyiyim" / "Yardım lazım" / tatbikat: her acil durum kişisine ayrı şifreli paket;
  /// yardım çağrısı ayrıca herkese açık kaba bir paket olarak da yayılır.
  Future<void> report(String status, {Map<String, dynamic>? detail, bool test = false, bool publicCall = true, bool silent = false}) async {
    final body = <String, dynamic>{
      'st': status,
      if (detail != null) ...detail,
      if (status == 'yardim' && health.isNotEmpty) 'saglik': health,
    };
    for (final c in contacts) {
      final p = await _make(test ? 'test' : 'durum', c.keyId, await _sealFor(c, body));
      c.lastSentId = p['id'] as String;
      c.delivered = false;
      await _accept(p, fromSelf: true);
    }
    if (status == 'yardim' && !test && publicCall) {
      final pub = <String, dynamic>{
        if (detail?['durum'] != null) 'durum': detail!['durum'],
        if (detail?['kisi'] != null) 'kisi': detail!['kisi'],
        if (detail?['konum'] != null) 'konum': detail!['konum'],
        if (detail?['adres'] != null) 'adres': detail!['adres'],
        if (detail?['bid'] != null) 'bid': detail!['bid'],
        if (healthPublic && health.isNotEmpty) 'saglik': health,
      };
      await _accept(await _make('cagri', '*', pub), fromSelf: true);
    }
    if (!test && !silent) {
      rememberLocation(detail);
      myStatus = status;
      myStatusAt = DateTime.now();
    }
    _save();
    notifyListeners();
  }

  /// Yardım çağrısına "Kurtarıldı" / "Geliyorum" işareti (herkese açık)
  Future<void> markCall(String callId, String mark) async {
    await _accept(await _make('isaret', '*', {'cagri': callId, 'isaret': mark}), fromSelf: true);
    if (mark == 'kurtarildi') calls[callId]?.rescued = true;
    notifyListeners();
  }

  // ---------------------------------------------------------------- alma / doğrulama

  Future<bool> _verify(Map<String, dynamic> p) async {
    try {
      if (p['v'] != 1) return false;
      final f = _b64(p['f'] as String);
      final s = _b64(p['s'] as String);
      if (f.length != 32 || s.length != 64) return false;
      return await _ed.verify(_signed(p), signature: Signature(s, publicKey: SimplePublicKey(f, type: KeyPairType.ed25519)));
    } catch (_) {
      return false;
    }
  }

  bool _rateOk(String from) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final l = _rate.putIfAbsent(from, () => <int>[]);
    l.removeWhere((t) => now - t > 3600000);
    if (l.length >= kDepremPerSenderHour) return false;
    l.add(now);
    return true;
  }

  void _expire() {
    final now = DateTime.now().millisecondsSinceEpoch;
    _store.removeWhere((_, p) => now - ((p['t'] as num?)?.toInt() ?? 0) > kDepremTtl.inMilliseconds);
    if (_store.length > kDepremMaxPackets) {
      final sorted = _store.values.toList()..sort((a, b) => (a['t'] as num).compareTo(b['t'] as num));
      for (final p in sorted.take(_store.length - kDepremMaxPackets)) {
        _store.remove(p['id']);
      }
    }
  }

  /// Yeni bir paket (kendimizden ya da komşudan). true: yeniydi ve kabul edildi.
  Future<bool> _accept(Map<String, dynamic> p, {bool fromSelf = false, bool viaServer = false}) async {
    final id = p['id'];
    if (id is! String || _store.containsKey(id)) return false;
    if (!fromSelf) {
      final t = (p['t'] as num?)?.toInt() ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - t > kDepremTtl.inMilliseconds || t - now > 10 * 60000) return false; // eski ya da gelecekten
      if (!await _verify(p)) return false;
      if (!_rateOk(p['f'] as String)) return false;
    }
    final to = p['to'];
    final forMe = to == myKeyId;
    if (forMe) {
      await _deliver(p);
    } else if (to == '*') {
      _remember(p);
    }
    // Taşı: bana gelmediyse ve taşımaya açıksam (kendi paketlerimi her zaman)
    if (fromSelf || (!forMe && (carryOthers || to == '*'))) {
      // Aynı kişiden aynı alıcıya yeni bir durum gelince eskisini taşımaya gerek yok
      if (p['k'] == 'durum' || p['k'] == 'cagri') {
        final t = (p['t'] as num).toInt();
        _store.removeWhere((_, q) => q['f'] == p['f'] && q['to'] == to && q['k'] == p['k'] && (q['t'] as num).toInt() < t);
      }
      _store[id] = p;
      _expire();
    }
    _save();
    notifyListeners();
    // Bağlı komşulara hemen yay
    if (!forMe) unawaited(_flood(p));
    return true;
  }

  void _remember(Map<String, dynamic> p) {
    final b = p['b'];
    if (b is! Map) return;
    final hops = kDepremHops - ((p['h'] as num?)?.toInt() ?? kDepremHops);
    if (p['k'] == 'cagri') {
      final c = DepremCall(
          id: p['id'] as String,
          from: p['f'] as String,
          at: DateTime.fromMillisecondsSinceEpoch((p['t'] as num).toInt()),
          body: Map<String, dynamic>.from(b),
          hops: hops);
      calls[c.id] = c;
      events.add(('cagri', c));
    } else if (p['k'] == 'isaret' && b['isaret'] == 'kurtarildi') {
      calls[b['cagri']]?.rescued = true;
    }
  }

  Future<void> _deliver(Map<String, dynamic> p) async {
    final from = contacts.where((c) => c.sign == p['f']).firstOrNull;
    final body = await _open(p['b'] as String);
    if (body == null) return;
    final hops = kDepremHops - ((p['h'] as num?)?.toInt() ?? kDepremHops);
    if (p['k'] == 'alindi') {
      final c = contacts.where((c) => c.lastSentId == body['ref']).firstOrNull;
      if (c != null) {
        c.delivered = true;
        events.add(('alindi', c));
      }
      return;
    }
    if (from == null) return; // tanımadığımız biri bize özel yazamaz
    if (p['k'] == 'durum' || p['k'] == 'test') {
      final at = DateTime.fromMillisecondsSinceEpoch((p['t'] as num).toInt());
      if (from.statusAt == null || at.isAfter(from.statusAt!) || p['k'] == 'test') {
        from.status = p['k'] == 'test' ? 'test' : body['st'] as String?;
        from.statusAt = at;
        from.detail = body;
        from.hops = hops;
      }
      events.add(('durum', from));
      // Alındı bildirimi geri yolla (o da telefondan telefona taşınır)
      await _accept(await _make('alindi', from.keyId, await _sealFor(from, {'ref': p['id']})), fromSelf: true);
    }
  }

  // ---------------------------------------------------------------- komşularla takas
  //
  // Bağlanınca: "elimde şunlar var" (kısa kimlik listesi) → karşı taraf eksiklerini ister → gönderilir.
  // Mesajlar JSON, her biri tek Nearby baytı (en fazla ~30 KB).

  Future<void> peerConnected(String endpoint) async {
    _peers.add(endpoint);
    notifyListeners();
    await _sendInventory(endpoint);
  }

  void peerDisconnected(String endpoint) {
    _peers.remove(endpoint);
    notifyListeners();
  }

  Future<void> _sendInventory(String endpoint) async {
    final ids = _store.keys.toList();
    // 1000 kimlik ≈ 22 KB (Nearby tek parça sınırı 32 KB); daha çoksa parçala
    for (var i = 0; i < ids.length || i == 0; i += 1000) {
      final part = ids.sublist(i, min(ids.length, i + 1000));
      await _sendTo(endpoint, {'m': 'var', 'ids': part});
      if (ids.isEmpty) break;
    }
  }

  Future<void> _sendTo(String endpoint, Map<String, dynamic> m) async {
    final l = link;
    if (l == null) return;
    try {
      await l.send(endpoint, Uint8List.fromList(utf8.encode(jsonEncode(m))));
    } catch (_) {}
  }

  Future<void> _flood(Map<String, dynamic> p) async {
    if (((p['h'] as num?)?.toInt() ?? 0) <= 0) return;
    for (final e in _peers.toList()) {
      await _sendTo(e, {'m': 'paket', 'p': _hop(p)});
    }
  }

  Map<String, dynamic> _hop(Map<String, dynamic> p) => Map<String, dynamic>.from(p)..['h'] = ((p['h'] as num?)?.toInt() ?? 1) - 1;

  /// Komşudan gelen veri
  Future<void> onData(String endpoint, Uint8List data) async {
    Map<String, dynamic> m;
    try {
      m = jsonDecode(utf8.decode(data)) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    switch (m['m']) {
      case 'var':
        final theirs = ((m['ids'] as List?) ?? const []).whereType<String>().toSet();
        final want = theirs.where((id) => !_store.containsKey(id)).take(500).toList();
        if (want.isNotEmpty) await _sendTo(endpoint, {'m': 'iste', 'ids': want});
        // Onda olmayanları da kendiliğinden gönder
        for (final p in _store.values.where((p) => !theirs.contains(p['id'])).take(500).toList()) {
          if (((p['h'] as num?)?.toInt() ?? 0) > 0) await _sendTo(endpoint, {'m': 'paket', 'p': _hop(p)});
        }
      case 'iste':
        for (final id in ((m['ids'] as List?) ?? const []).whereType<String>().take(500)) {
          final p = _store[id];
          if (p != null && ((p['h'] as num?)?.toInt() ?? 0) > 0) await _sendTo(endpoint, {'m': 'paket', 'p': _hop(p)});
        }
      case 'paket':
        final p = m['p'];
        if (p is Map) await _accept(Map<String, dynamic>.from(p));
    }
  }

  // ---------------------------------------------------------------- internete ulaşınca
  //
  // İnterneti olan telefon taşıdığı (başkalarına giden) paketleri sunucudaki alıcı kutularına bırakır
  // ve kendi kutusundakileri alır. Paketler zaten imzalı ve şifreli; sunucu yalnız saklar.

  /// Sunucu adresi (test için değiştirilebilir)
  String serverBase = 'https://api.oalabs.dev';
  final _uploaded = <String>{};
  bool _syncing = false;
  DateTime? lastInternetSync;

  /// true: sunucuya ulaşıldı
  Future<bool> syncInternet({HttpClient? client}) async {
    if (_syncing || !ready) return false;
    _syncing = true;
    final http = client ?? (HttpClient()..connectionTimeout = const Duration(seconds: 8));
    try {
      // 1) Bende olan, başkasına giden paketleri bırak
      for (final p in _store.values.toList()) {
        final to = p['to'];
        if (to is! String || to == '*' || to == myKeyId || _uploaded.contains(p['id'])) continue;
        final req = await http.postUrl(Uri.parse('$serverBase/v1/kopru/deprem/$to')).timeout(const Duration(seconds: 10));
        req.headers.contentType = ContentType.json;
        req.write(jsonEncode(p));
        final res = await req.close().timeout(const Duration(seconds: 10));
        await res.drain<void>();
        if (res.statusCode == 200 || res.statusCode == 429) _uploaded.add(p['id'] as String);
      }
      // 2) Kendi kutumu al
      final req = await http.getUrl(Uri.parse('$serverBase/v1/kopru/deprem/$myKeyId')).timeout(const Duration(seconds: 10));
      final res = await req.close().timeout(const Duration(seconds: 15));
      final body = await utf8.decodeStream(res);
      if (res.statusCode != 200) return false;
      final list = jsonDecode(body);
      if (list is List) {
        for (final p in list) {
          if (p is Map) await _accept(Map<String, dynamic>.from(p), viaServer: true);
        }
      }
      lastInternetSync = DateTime.now();
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    } finally {
      _syncing = false;
      if (client == null) http.close(force: true);
    }
  }

  /// Konumu hatırla ({'konum': [enlem, boylam], 'dogruluk': m} biçiminde)
  void rememberLocation(Map<String, dynamic>? d) {
    final k = d?['konum'];
    if (k is! List || k.length != 2) return;
    myLoc = [(k[0] as num).toDouble(), (k[1] as num).toDouble()];
    myLocAcc = (d?['dogruluk'] as num?)?.toInt();
    myLocAt = DateTime.now();
    _save();
    notifyListeners();
  }

  Future<void> addSmsPerson(String name, String phone) async {
    final tel = phone.replaceAll(RegExp(r'[^0-9+]'), '');
    if (tel.length < 7) return;
    smsPeople.removeWhere((p) => p['tel'] == tel);
    smsPeople.add({'n': name.trim().isEmpty ? tel : name.trim(), 'tel': tel});
    _save();
    notifyListeners();
  }

  Future<void> removeSmsPerson(String phone) async {
    smsPeople.removeWhere((p) => p['tel'] == phone);
    _save();
    notifyListeners();
  }

  /// SMS alıcıları (mesaj uygulamasına tek seferde)
  List<String> get smsNumbers => [for (final p in smsPeople) p['tel']!];

  /// Haritada açılan konum bağlantısı (internet gelince açılır; koordinatlar metinde de durur)
  String? get mapLink {
    final l = myLoc;
    if (l == null) return null;
    String f(double v) => v.toStringAsFixed(5);
    return 'https://maps.google.com/?q=${f(l[0])},${f(l[1])}';
  }

  /// SMS / paylaşım metni (Köprü'süz aileye; kullanıcı kendi mesaj uygulamasından gönderir)
  String smsText({String? status}) {
    final st = status ?? myStatus;
    final at = (status == null ? myStatusAt : null) ?? DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final hh = '${two(at.hour)}:${two(at.minute)}';
    final head = switch (st) {
      'yardim' => '$myName: YARDIM LAZIM ($hh).',
      'iyi' => '$myName: İyiyim ($hh).',
      _ => '$myName: Konumum ($hh).',
    };
    final link = mapLink;
    final loc = link == null
        ? ''
        : ' Konum: $link${myLocAcc != null ? ' (±$myLocAcc m)' : ''}'
            '${myLocAt != null && DateTime.now().difference(myLocAt!).inMinutes > 30 ? ' ${two(myLocAt!.hour)}:${two(myLocAt!.minute)} itibarıyla' : ''}.';
    return '$head$loc Pusula Köprü deprem modu.';
  }

  /// Bütün deprem verisini sil (kayıp modu)
  Future<void> wipe() async {
    contacts.clear();
    calls.clear();
    _store.clear();
    health = {};
    myStatus = null;
    smsPeople.clear();
    myLoc = null;
    myLocAcc = null;
    myLocAt = null;
    active = false;
    try {
      final f = await _file('durum.json');
      f.parent.deleteSync(recursive: true);
    } catch (_) {}
    await _sDelete('deprem_kimlik');
    _loaded = false;
    notifyListeners();
  }
}
