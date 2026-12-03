import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'pq.dart';

/// Şifreleme: eşleşen iki cihazın ortak 32 baytlık anahtarıyla ChaCha20-Poly1305.
/// Eşleştirmede anahtar X25519 ile kurulur; QR'daki tek kullanımlık sır (ya da 6 haneli kod)
/// karşı tarafın gerçekten o cihaz olduğunu doğrular.

final _aead = Chacha20.poly1305Aead();
final _rnd = Random.secure();

Uint8List randomBytes(int n) => Uint8List.fromList(List<int>.generate(n, (_) => _rnd.nextInt(256)));

String b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');

Uint8List unb64u(String s) {
  var t = s.trim();
  while (t.length % 4 != 0) {
    t += '=';
  }
  return base64Url.decode(t);
}

bool sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    d |= a[i] ^ b[i];
  }
  return d == 0;
}

class PairKey {
  PairKey(List<int> bytes)
      : bytes = Uint8List.fromList(bytes),
        _key = SecretKey(List<int>.from(bytes));

  final Uint8List bytes;
  final SecretKey _key;

  /// nonce(12) | şifreli metin | mac(16)
  Future<Uint8List> seal(List<int> plain, {List<int> aad = const <int>[]}) async {
    final nonce = randomBytes(12);
    final box = await _aead.encrypt(plain, secretKey: _key, nonce: nonce, aad: aad);
    final out = BytesBuilder(copy: false)
      ..add(nonce)
      ..add(box.cipherText)
      ..add(box.mac.bytes);
    return out.toBytes();
  }

  /// Doğrulanamazsa hata fırlatır.
  Future<Uint8List> open(List<int> data, {List<int> aad = const <int>[]}) async {
    if (data.length < 28) throw const FormatException('Eksik veri');
    final box = SecretBox(
      data.sublist(12, data.length - 16),
      nonce: data.sublist(0, 12),
      mac: Mac(data.sublist(data.length - 16)),
    );
    final clear = await _aead.decrypt(box, secretKey: _key, aad: aad);
    return clear is Uint8List ? clear : Uint8List.fromList(clear);
  }

  Future<Uint8List> sealJson(Map<String, dynamic> m) => seal(utf8.encode(jsonEncode(m)));

  Future<Map<String, dynamic>> openJson(List<int> data) async {
    final v = jsonDecode(utf8.decode(await open(data)));
    if (v is! Map) throw const FormatException('Beklenmeyen ileti');
    return Map<String, dynamic>.from(v);
  }
}

/// Eşleştirme adımları.
class PairCrypto {
  PairCrypto._();
  static final _x = X25519();
  static final _hmac = Hmac.sha256();

  static Future<SimpleKeyPair> newKeyPair() => _x.newKeyPair();

  static Future<Uint8List> publicBytes(SimpleKeyPair kp) async =>
      Uint8List.fromList((await kp.extractPublicKey()).bytes);

  /// Ortak anahtar: HKDF(X25519(benim, onun), tuz = doğrulama sırrı).
  static Future<Uint8List> derive(SimpleKeyPair mine, List<int> theirPub, List<int> auth) async {
    final shared = await _x.sharedSecretKey(
      keyPair: mine,
      remotePublicKey: SimplePublicKey(theirPub, type: KeyPairType.x25519),
    );
    final key = await Hkdf(hmac: _hmac, outputLength: 32).deriveKey(
      secretKey: shared,
      nonce: auth,
      info: utf8.encode('pusula-kopru v1'),
    );
    return Uint8List.fromList(await key.extractBytes());
  }

  /// Sırrı bildiğini, açık anahtarları da ele vererek kanıtlar.
  static Future<Uint8List> proof(List<int> auth, String label, List<int> a, List<int> b) async {
    final mac = await _hmac.calculateMac(
      <int>[...utf8.encode(label), ...a, ...b],
      secretKey: SecretKey(List<int>.from(auth)),
    );
    return Uint8List.fromList(mac.bytes);
  }
}

// ============================================================ kuantuma dayanıklı oturumlar (1.0)
//
// Eşleşmiş iki cihaz her bağlantıda yeni bir oturum anahtarı kurar. Anahtar, birbirinden bağımsız
// üç yöntemin ortak sırrından türetilir; bulmak için üçünün birden kırılması gerekir:
//   X25519 (eliptik eğri) + ML-KEM-1024 (kafes, NIST FIPS 203) + HQC-5 (hata düzeltme kodları)
// Geçici anahtarlar yalnız bellekte durur ve iş bitince silinir (ileriye dönük gizlilik).
// El sıkışma iletileri eşleşme anahtarıyla şifrelenir; bu da karşı tarafın gerçekten eşleşilen
// cihaz olduğunu kanıtlar.

/// Oturum anahtarıyla şifrelenmiş veri: 'K2' | oturum kimliği (8) | nonce | şifreli metin | mac
const kSessionMagic = [0x4B, 0x32];

class SessionKey extends PairKey {
  SessionKey(this.sidBytes, List<int> bytes, {DateTime? created})
      : created = created ?? DateTime.now(),
        super(bytes);

  final Uint8List sidBytes;
  final DateTime created;
  String get sid => b64u(sidBytes);

  @override
  Future<Uint8List> seal(List<int> plain, {List<int> aad = const <int>[]}) async {
    final inner = await super.seal(plain, aad: <int>[...sidBytes, ...aad]);
    return (BytesBuilder(copy: false)
          ..add(kSessionMagic)
          ..add(sidBytes)
          ..add(inner))
        .toBytes();
  }

  @override
  Future<Uint8List> open(List<int> data, {List<int> aad = const <int>[]}) {
    if (sessionIdOf(data) != sid) throw const FormatException('Başka oturum');
    return super.open(data.sublist(10), aad: <int>[...sidBytes, ...aad]);
  }

  /// Verinin oturum kimliği (oturumla şifrelenmemişse null).
  static String? sessionIdOf(List<int> data) {
    if (data.length < 10 + 28 || data[0] != kSessionMagic[0] || data[1] != kSessionMagic[1]) return null;
    return b64u(data.sublist(2, 10));
  }
}

/// Başlatanın el sıkışma durumu (gizli anahtarlar yalnız burada, bellekte).
class HybridStart {
  HybridStart._(this.sid, this._x, this.xPub, this.mPub, this._mSec, this.hPub, this._hSec);
  final Uint8List sid;
  final SimpleKeyPair _x;
  final Uint8List xPub, mPub, hPub;
  Uint8List _mSec, _hSec;

  Map<String, dynamic> offer() => {'sid': b64u(sid), 'x': b64u(xPub), 'm': b64u(mPub), 'h': b64u(hPub)};

  void wipe() {
    _mSec.fillRange(0, _mSec.length, 0);
    _hSec.fillRange(0, _hSec.length, 0);
    _mSec = Uint8List(0);
    _hSec = Uint8List(0);
  }
}

/// İki tarafın da hesapladığı sonuç: oturum anahtarı ve kalıcı kuantuma dayanıklı sır adayı.
class HybridResult {
  HybridResult(this.session, this.pqSecret, this.confirm);
  final SessionKey session;
  final Uint8List pqSecret;

  /// Anahtar onayı: yanıt veren, aynı oturum anahtarını hesapladığını bununla kanıtlar.
  final Uint8List confirm;
}

/// Oturum tuzu: eşleşme anahtarı + (varsa) kuantuma dayanıklı kalıcı sır.
List<int> sessionSalt(PairKey pairKey, Uint8List? pq) => <int>[...pairKey.bytes, ...?pq];

/// Kalıcı sırrın kısa kimliği (el sıkışmada hangisinin kullanıldığını söylemek için; sırrı ele vermez).
Future<String> pqIdOf(List<int> pq) async =>
    b64u((await Sha256().hash(<int>[...utf8.encode('kopru-pq-kimlik'), ...pq])).bytes.sublist(0, 9));

/// Karşı cihaz kapalıyken sunucuda bekleyen iletiler için anahtar (canlı oturum kurulamaz).
/// Kalıcı kuantuma dayanıklı sırdan türetilir; oturum kimliği 'bekleyen' işaretidir.
Future<SessionKey> storeKeyFor(PairKey pairKey, Uint8List pq) async {
  final k = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: SecretKey(<int>[...pq]),
    nonce: pairKey.bytes,
    info: utf8.encode('pusula-kopru v2 bekleyen'),
  );
  return SessionKey(Uint8List.fromList(utf8.encode('bekleyen')), await k.extractBytes());
}

class Hybrid {
  Hybrid._();
  static final _x = X25519();
  static final _hmac = Hmac.sha256();

  // liboqs (pq.dart). Yüklenemezse PqUnavailable fırlar ve oturum kurulmaz.
  static (Uint8List, Uint8List) kemKeypair(String alg) => Oqs.i.kemKeypair(alg);
  static (Uint8List, Uint8List) kemEncaps(String alg, List<int> pk) => Oqs.i.kemEncaps(alg, pk);
  static Uint8List kemDecaps(String alg, List<int> ct, List<int> sk) => Oqs.i.kemDecaps(alg, ct, sk);

  static Future<HybridStart> start() async {
    final x = await _x.newKeyPair();
    final xPub = Uint8List.fromList((await x.extractPublicKey()).bytes);
    final (mPub, mSec) = kemKeypair('ML-KEM-1024');
    final (hPub, hSec) = kemKeypair('HQC-5');
    return HybridStart._(randomBytes(8), x, xPub, mPub, mSec, hPub, hSec);
  }

  /// Karşı taraf: teklife yanıt verir. (yanıt, sonuç)
  static Future<(Map<String, dynamic>, HybridResult)> respond(
    Map<String, dynamic> offer, {
    required List<int> salt,
    required String initiatorId,
    required String responderId,
  }) async {
    final sid = unb64u(offer['sid'].toString());
    final xA = unb64u(offer['x'].toString()), mPub = unb64u(offer['m'].toString()), hPub = unb64u(offer['h'].toString());
    if (sid.length != 8 || xA.length != 32) throw const FormatException('Bozuk teklif');
    final x = await _x.newKeyPair();
    final xB = Uint8List.fromList((await x.extractPublicKey()).bytes);
    final ssX = await _dh(x, xA);
    final (mCt, ssM) = kemEncaps('ML-KEM-1024', mPub);
    final (hCt, ssH) = kemEncaps('HQC-5', hPub);
    final res = await _combine(
      sid: sid,
      salt: salt,
      ss: [ssX, ssM, ssH],
      transcript: [utf8.encode(initiatorId), utf8.encode(responderId), xA, mPub, hPub, xB, mCt, hCt],
    );
    return (<String, dynamic>{'x': b64u(xB), 'mc': b64u(mCt), 'hc': b64u(hCt), 'cf': b64u(res.confirm)}, res);
  }

  /// Başlatan: yanıtı açar.
  static Future<HybridResult> finish(
    HybridStart st,
    Map<String, dynamic> reply, {
    required List<int> salt,
    required String initiatorId,
    required String responderId,
  }) async {
    try {
      final xB = unb64u(reply['x'].toString()), mCt = unb64u(reply['mc'].toString()), hCt = unb64u(reply['hc'].toString());
      if (xB.length != 32) throw const FormatException('Bozuk yanıt');
      final ssX = await _dh(st._x, xB);
      final ssM = kemDecaps('ML-KEM-1024', mCt, st._mSec);
      final ssH = kemDecaps('HQC-5', hCt, st._hSec);
      final res = await _combine(
        sid: st.sid,
        salt: salt,
        ss: [ssX, ssM, ssH],
        transcript: [utf8.encode(initiatorId), utf8.encode(responderId), st.xPub, st.mPub, st.hPub, xB, mCt, hCt],
      );
      if (!sameBytes(res.confirm, unb64u(reply['cf']?.toString() ?? ''))) {
        throw const FormatException('Anahtar onayı tutmadı');
      }
      return res;
    } finally {
      st.wipe();
    }
  }

  static Future<Uint8List> _dh(SimpleKeyPair mine, List<int> theirs) async {
    final s = await _x.sharedSecretKey(keyPair: mine, remotePublicKey: SimplePublicKey(theirs, type: KeyPairType.x25519));
    final b = Uint8List.fromList(await s.extractBytes());
    if (b.every((e) => e == 0)) throw const FormatException('Geçersiz X25519 anahtarı');
    return b;
  }

  /// HKDF-SHA-256(üç ortak sır, tuz = eşleşme anahtarı + kalıcı sır, bilgi = sürüm + tüm el sıkışmanın özeti)
  /// → oturum anahtarı (32) | kalıcı sır adayı (32) | anahtar onayı (32)
  static Future<HybridResult> _combine({
    required Uint8List sid,
    required List<int> salt,
    required List<Uint8List> ss,
    required List<List<int>> transcript,
  }) async {
    final th = BytesBuilder(copy: false)..add(sid);
    for (final part in transcript) {
      final len = ByteData(4)..setUint32(0, part.length);
      th
        ..add(len.buffer.asUint8List())
        ..add(part);
    }
    final digest = await Sha256().hash(th.toBytes());
    final ikm = <int>[for (final s in ss) ...s];
    final out = await Hkdf(hmac: _hmac, outputLength: 96).deriveKey(
      secretKey: SecretKey(ikm),
      nonce: salt,
      info: <int>[...utf8.encode('pusula-kopru v2 oturum'), ...digest.bytes],
    );
    final b = await out.extractBytes();
    for (final s in ss) {
      s.fillRange(0, s.length, 0);
    }
    ikm.fillRange(0, ikm.length, 0);
    return HybridResult(
      SessionKey(sid, b.sublist(0, 32)),
      Uint8List.fromList(b.sublist(32, 64)),
      Uint8List.fromList(b.sublist(64, 96)),
    );
  }
}
