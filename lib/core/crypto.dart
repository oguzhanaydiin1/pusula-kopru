import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'dart:io' show Platform;

import 'aes.dart';
import 'crypto_pool.dart';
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

  /// Dosya parçası için: [seal] ile aynı biçim; ChaCha katmanı varsa ayrı çekirdekte yapılır.
  Future<Uint8List> sealChunk(List<int> plain, {List<int> aad = const <int>[]}) async {
    final pool = await CryptoPool.get();
    return pool == null ? seal(plain, aad: aad) : pool.seal(bytes, plain, aad);
  }

  /// Dosya parçası için: [open] ile aynı kurallar; ayrı çekirdekte.
  Future<Uint8List> openChunk(List<int> data, {List<int> aad = const <int>[]}) async {
    final pool = await CryptoPool.get();
    if (pool == null) return open(data, aad: aad);
    if (data.length < 28) throw const FormatException('Eksik veri');
    return pool.open(bytes, data, aad);
  }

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

// ============================================================ kuantuma dayanıklı oturumlar (1.1)
//
// Eşleşmiş iki cihaz her bağlantıda yeni bir oturum anahtarı kurar. Anahtar, birbirinden bağımsız
// dört yöntemin ortak sırrından ve eşleşmede Classic McEliece ile güçlendirilen kalıcı sırdan türetilir:
//   X25519 (eliptik eğri) + ML-KEM-1024 (kafes, NIST FIPS 203) + FrodoKEM-1344 (yapısız kafes)
//   + HQC-5 (hata düzeltme kodları) + [kalıcı sır: Classic McEliece 6688128 (Goppa kodları)]
// Geçici anahtarlar yalnız bellekte durur ve iş bitince silinir (ileriye dönük gizlilik).
// El sıkışma iletileri eşleşme anahtarıyla şifrelenir; bu da karşı tarafın gerçekten eşleşilen
// cihaz olduğunu kanıtlar.
//
// Veri iki kat şifrelenir: önce ChaCha20-Poly1305, sonra AES-256-GCM, iki ayrı anahtarla.
// Açmak için ikisinin birden kırılması gerekir.

/// 1.0 biçimi (yalnız ChaCha20-Poly1305): 'K2' | oturum kimliği (8) | nonce | şifreli metin | mac.
/// Yalnız sunucuda bekleyen eski iletileri açmak için tanınır.
const kSessionMagic = [0x4B, 0x32];

/// 1.1 biçimi: 'K3' | oturum kimliği (8) | AES nonce (12) | AES-GCM( ChaCha nonce | ChaCha şifreli metin | mac ) | AES etiketi
const kSessionMagic3 = [0x4B, 0x33];

/// Oturumla şifrelenmiş verinin, düz veriye göre fazlası (dosya boyu hesabı için).
const kSessionOverhead = 2 + 8 + 12 + 16 + 12 + 16;

class SessionKey extends PairKey {
  SessionKey(this.sidBytes, List<int> chacha, List<int> aes, {DateTime? created, this.acceptLegacy = false})
      : created = created ?? DateTime.now(),
        aesKey = Uint8List.fromList(aes),
        super(chacha);

  final Uint8List sidBytes;
  final DateTime created;

  /// İkinci katmanın (AES-256-GCM) anahtarı; ChaCha anahtarından bağımsız türetilir.
  final Uint8List aesKey;

  /// 1.0 biçimindeki (tek katmanlı) veriyi de açsın mı? Yalnız sunucuda bekleyen eski iletiler için.
  final bool acceptLegacy;

  String get sid => b64u(sidBytes);

  void wipe() {
    bytes.fillRange(0, bytes.length, 0);
    aesKey.fillRange(0, aesKey.length, 0);
  }

  List<int> _outerAad(List<int> aad) => <int>[...kSessionMagic3, ...sidBytes, ...aad];

  @override
  Future<Uint8List> seal(List<int> plain, {List<int> aad = const <int>[]}) async {
    final inner = await super.seal(plain, aad: <int>[...sidBytes, ...aad]);
    final nonce = randomBytes(12);
    final outer = await AesGcm256.seal(aesKey, nonce, inner, aad: _outerAad(aad));
    return (BytesBuilder(copy: false)
          ..add(kSessionMagic3)
          ..add(sidBytes)
          ..add(nonce)
          ..add(outer))
        .toBytes();
  }

  @override
  Future<Uint8List> open(List<int> data, {List<int> aad = const <int>[]}) async {
    if (sessionIdOf(data) != sid) throw const FormatException('Başka oturum');
    if (data[1] == kSessionMagic3[1]) {
      final inner = await AesGcm256.open(aesKey, data.sublist(10, 22), data.sublist(22), aad: _outerAad(aad));
      return super.open(inner, aad: <int>[...sidBytes, ...aad]);
    }
    if (!acceptLegacy) throw const FormatException('Tek katmanlı veri kabul edilmez');
    return super.open(data.sublist(10), aad: <int>[...sidBytes, ...aad]);
  }

  /// AES katmanı: Windows ve Android'de işletim sisteminin motoru (zaten ayrı iş parçacığında);
  /// Linux/macOS'ta Dart'taki uygulama, havuzda.
  static bool get _nativeAes => Platform.isWindows || Platform.isAndroid;

  @override
  Future<Uint8List> sealChunk(List<int> plain, {List<int> aad = const <int>[]}) async {
    final pool = await CryptoPool.get();
    if (pool == null) return seal(plain, aad: aad);
    final inner = await pool.seal(bytes, plain, <int>[...sidBytes, ...aad]);
    final nonce = randomBytes(12);
    final outer = _nativeAes
        ? await AesGcm256.seal(aesKey, nonce, inner, aad: _outerAad(aad))
        : await pool.aesSeal(aesKey, nonce, inner, _outerAad(aad));
    return (BytesBuilder(copy: false)
          ..add(kSessionMagic3)
          ..add(sidBytes)
          ..add(nonce)
          ..add(outer))
        .toBytes();
  }

  @override
  Future<Uint8List> openChunk(List<int> data, {List<int> aad = const <int>[]}) async {
    final pool = await CryptoPool.get();
    if (pool == null || data.length < 22 || data[1] != kSessionMagic3[1]) return open(data, aad: aad);
    if (sessionIdOf(data) != sid) throw const FormatException('Başka oturum');
    final nonce = data.sublist(10, 22);
    final body = Uint8List.sublistView(data is Uint8List ? data : Uint8List.fromList(data), 22);
    final inner = _nativeAes
        ? await AesGcm256.open(aesKey, nonce, body, aad: _outerAad(aad))
        : await pool.aesOpen(aesKey, nonce, body, _outerAad(aad));
    if (inner.length < 28) throw const FormatException('Eksik veri');
    return pool.open(bytes, inner, <int>[...sidBytes, ...aad]);
  }

  /// Verinin oturum kimliği (oturumla şifrelenmemişse null).
  static String? sessionIdOf(List<int> data) {
    if (data.length < 10 + 28 || data[0] != 0x4B) return null;
    if (data[1] == kSessionMagic3[1]) {
      if (data.length < kSessionOverhead) return null;
    } else if (data[1] != kSessionMagic[1]) {
      return null;
    }
    return b64u(data.sublist(2, 10));
  }
}

/// Karşı cihazda 1.1 öncesi sürüm var (el sıkışmada FrodoKEM yok).
class OldPeerVersion implements Exception {
  const OldPeerVersion();
}

/// Başlatanın el sıkışma durumu (gizli anahtarlar yalnız burada, bellekte).
class HybridStart {
  HybridStart._(this.sid, this._x, this.xPub, this.mPub, this._mSec, this.fPub, this._fSec, this.hPub, this._hSec);
  final Uint8List sid;
  final SimpleKeyPair _x;
  final Uint8List xPub, mPub, fPub, hPub;
  Uint8List _mSec, _fSec, _hSec;

  Map<String, dynamic> offer() =>
      {'sid': b64u(sid), 'x': b64u(xPub), 'm': b64u(mPub), 'f': b64u(fPub), 'h': b64u(hPub), 'hv': 3};

  void wipe() {
    for (final k in [_mSec, _fSec, _hSec]) {
      k.fillRange(0, k.length, 0);
    }
    _mSec = Uint8List(0);
    _fSec = Uint8List(0);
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
/// ChaCha anahtarı 1.0'dakiyle aynıdır (sunucuda kalmış eski iletiler açılabilsin); AES anahtarı ayrıca türetilir.
Future<SessionKey> storeKeyFor(PairKey pairKey, Uint8List pq) async {
  Future<List<int>> derive(String info) async => (await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
        secretKey: SecretKey(<int>[...pq]),
        nonce: pairKey.bytes,
        info: utf8.encode(info),
      ))
          .extractBytes();
  return SessionKey(
    Uint8List.fromList(utf8.encode('bekleyen')),
    await derive('pusula-kopru v2 bekleyen'),
    await derive('pusula-kopru v3 bekleyen aes'),
    acceptLegacy: true,
  );
}

/// Classic McEliece ile kalıcı sırrı güçlendirme (eşleşmede bir kez, aynı Wi-Fi'de).
/// Yeni sır = HKDF(McEliece ortak sırrı, tuz = eski kalıcı sır, bilgi = sürüm + açık anahtar ve şifreli metnin özeti).
/// Eski sır da girdide olduğundan, McEliece kırılsa bile yeni sır en az eskisi kadar güçlüdür.
class McElieceMix {
  McElieceMix._();

  static Future<Uint8List> mix(List<int> oldPq, List<int> ss, List<int> publicKey, List<int> ciphertext) async {
    final th = BytesBuilder(copy: false);
    for (final part in [publicKey, ciphertext]) {
      th
        ..add((ByteData(4)..setUint32(0, part.length)).buffer.asUint8List())
        ..add(part);
    }
    final digest = await Sha256().hash(th.toBytes());
    final k = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(List<int>.from(ss)),
      nonce: oldPq,
      info: <int>[...utf8.encode('pusula-kopru v3 mceliece'), ...digest.bytes],
    );
    return Uint8List.fromList(await k.extractBytes());
  }

  /// Karşı tarafın yeni sırrı gerçekten hesapladığını kanıtı (sırrı ele vermez).
  static Future<Uint8List> confirm(List<int> newPq) async => Uint8List.fromList((await Hmac.sha256()
          .calculateMac(utf8.encode('pusula-kopru v3 mceliece onay'), secretKey: SecretKey(List<int>.from(newPq))))
      .bytes);
}

class Hybrid {
  Hybrid._();
  static final _x = X25519();
  static final _hmac = Hmac.sha256();

  // liboqs (pq.dart). Yüklenemezse PqUnavailable fırlar ve oturum kurulmaz.
  static (Uint8List, Uint8List) kemKeypair(String alg) => Oqs.i.kemKeypair(alg);
  static (Uint8List, Uint8List) kemEncaps(String alg, List<int> pk) => Oqs.i.kemEncaps(alg, pk);
  static Uint8List kemDecaps(String alg, List<int> ct, List<int> sk) => Oqs.i.kemDecaps(alg, ct, sk);

  /// FrodoKEM telefonda onlarca milisaniye sürer: arayüz takılmasın diye ayrı isolate'te.
  static bool frodoInIsolate = true;

  static Future<(Uint8List, Uint8List)> _frodoKeypair() async {
    if (!frodoInIsolate) return kemKeypair(kFrodo);
    Oqs.ensure(); // kütüphane yoksa burada, PqUnavailable ile düşsün
    return Oqs.kemKeypairAsync(kFrodo);
  }

  static Future<(Uint8List, Uint8List)> _frodoEncaps(Uint8List pk) =>
      frodoInIsolate ? Oqs.kemEncapsAsync(kFrodo, pk) : Future.value(kemEncaps(kFrodo, pk));

  static Future<Uint8List> _frodoDecaps(Uint8List ct, Uint8List sk) =>
      frodoInIsolate ? Oqs.kemDecapsAsync(kFrodo, ct, sk) : Future.value(kemDecaps(kFrodo, ct, sk));

  static Future<HybridStart> start() async {
    final x = await _x.newKeyPair();
    final xPub = Uint8List.fromList((await x.extractPublicKey()).bytes);
    final (mPub, mSec) = kemKeypair(kMlKem);
    final (hPub, hSec) = kemKeypair(kHqc);
    final (fPub, fSec) = await _frodoKeypair();
    return HybridStart._(randomBytes(8), x, xPub, mPub, mSec, fPub, fSec, hPub, hSec);
  }

  /// Karşı taraf: teklife yanıt verir. (yanıt, sonuç)
  /// Teklifte FrodoKEM yoksa karşı tarafta 1.1 öncesi sürüm vardır: [OldPeerVersion].
  static Future<(Map<String, dynamic>, HybridResult)> respond(
    Map<String, dynamic> offer, {
    required List<int> salt,
    required String initiatorId,
    required String responderId,
  }) async {
    if (offer['f'] == null) throw const OldPeerVersion();
    final sid = unb64u(offer['sid'].toString());
    final xA = unb64u(offer['x'].toString()), mPub = unb64u(offer['m'].toString());
    final fPub = unb64u(offer['f'].toString()), hPub = unb64u(offer['h'].toString());
    if (sid.length != 8 || xA.length != 32) throw const FormatException('Bozuk teklif');
    final x = await _x.newKeyPair();
    final xB = Uint8List.fromList((await x.extractPublicKey()).bytes);
    final ssX = await _dh(x, xA);
    final (mCt, ssM) = kemEncaps(kMlKem, mPub);
    final (hCt, ssH) = kemEncaps(kHqc, hPub);
    final (fCt, ssF) = await _frodoEncaps(fPub);
    final res = await _combine(
      sid: sid,
      salt: salt,
      ss: [ssX, ssM, ssF, ssH],
      transcript: [utf8.encode(initiatorId), utf8.encode(responderId), xA, mPub, fPub, hPub, xB, mCt, fCt, hCt],
    );
    return (
      <String, dynamic>{'x': b64u(xB), 'mc': b64u(mCt), 'fc': b64u(fCt), 'hc': b64u(hCt), 'cf': b64u(res.confirm)},
      res,
    );
  }

  /// Başlatan: yanıtı açar. Yanıtta FrodoKEM yoksa karşı tarafta 1.1 öncesi sürüm vardır: [OldPeerVersion].
  static Future<HybridResult> finish(
    HybridStart st,
    Map<String, dynamic> reply, {
    required List<int> salt,
    required String initiatorId,
    required String responderId,
  }) async {
    try {
      if (reply['fc'] == null) throw const OldPeerVersion();
      final xB = unb64u(reply['x'].toString()), mCt = unb64u(reply['mc'].toString());
      final fCt = unb64u(reply['fc'].toString()), hCt = unb64u(reply['hc'].toString());
      if (xB.length != 32) throw const FormatException('Bozuk yanıt');
      final ssX = await _dh(st._x, xB);
      final ssM = kemDecaps(kMlKem, mCt, st._mSec);
      final ssH = kemDecaps(kHqc, hCt, st._hSec);
      final ssF = await _frodoDecaps(fCt, st._fSec);
      final res = await _combine(
        sid: st.sid,
        salt: salt,
        ss: [ssX, ssM, ssF, ssH],
        transcript: [utf8.encode(initiatorId), utf8.encode(responderId), st.xPub, st.mPub, st.fPub, st.hPub, xB, mCt, fCt, hCt],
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

  /// HKDF-SHA-256(dört ortak sır, tuz = eşleşme anahtarı + kalıcı sır, bilgi = sürüm + tüm el sıkışmanın özeti)
  /// → ChaCha anahtarı (32) | AES anahtarı (32) | kalıcı sır adayı (32) | anahtar onayı (32)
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
    final out = await Hkdf(hmac: _hmac, outputLength: 128).deriveKey(
      secretKey: SecretKey(ikm),
      nonce: salt,
      info: <int>[...utf8.encode('pusula-kopru v3 oturum'), ...digest.bytes],
    );
    final b = await out.extractBytes();
    for (final s in ss) {
      s.fillRange(0, s.length, 0);
    }
    ikm.fillRange(0, ikm.length, 0);
    final r = HybridResult(
      SessionKey(sid, b.sublist(0, 32), b.sublist(32, 64)),
      Uint8List.fromList(b.sublist(64, 96)),
      Uint8List.fromList(b.sublist(96, 128)),
    );
    return r;
  }
}
