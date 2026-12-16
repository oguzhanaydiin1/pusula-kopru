import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Kuantum bilgisayarlara dayanıklı algoritmalar: Open Quantum Safe projesinin liboqs kütüphanesi.
/// Windows'ta oqs.dll uygulamanın yanında, Android'de liboqs.so APK'nın içinde gelir
/// (CI derler: scripts/liboqs_derle.sh).
///
/// Kullanılanlar:
///   ML-KEM-1024 (NIST FIPS 203), FrodoKEM-1344-SHAKE ve HQC-5: her oturumun anahtarı (X25519 ile birlikte)
///   Classic McEliece 6688128: eşleşmede bir kez, kalıcı sırra katılır
///   ML-DSA-65 (NIST FIPS 204) ve SLH-DSA-SHAKE-256s (NIST FIPS 205): güncelleme imzası (Ed25519 ile birlikte)
///
/// Classic McEliece'in taşınabilir uygulaması 1 MB'tan fazla yığın (stack) ister; Dart'ın iş parçacıkları
/// bunu karşılamaz. Bu yüzden McEliece işlemleri yanındaki küçük yardımcı kütüphanenin (kopru_oqs,
/// scripts/kopru_oqs) açtığı 32 MB yığınlı iş parçacığında, ayrı bir isolate'te çalışır.

const kMlKem = 'ML-KEM-1024';
const kFrodo = 'FrodoKEM-1344-SHAKE';
const kHqc = 'HQC-5';
const kMcEliece = 'Classic-McEliece-6688128';
const kMlDsa = 'ML-DSA-65';
const kSlhDsa = 'SLH_DSA_PURE_SHAKE_256S';

final class _OqsKem extends Struct {
  external Pointer<Utf8> methodName;
  external Pointer<Utf8> algVersion;
  @Uint8()
  external int claimedNistLevel;
  @Bool()
  external bool indCca;
  @Size()
  external int lengthPublicKey;
  @Size()
  external int lengthSecretKey;
  @Size()
  external int lengthCiphertext;
  @Size()
  external int lengthSharedSecret;
}

final class _OqsSig extends Struct {
  external Pointer<Utf8> methodName;
  external Pointer<Utf8> algVersion;
  @Uint8()
  external int claimedNistLevel;
  @Bool()
  external bool eufCma;
  @Bool()
  external bool sufCma;
  @Bool()
  external bool sigWithCtxSupport;
  @Size()
  external int lengthPublicKey;
  @Size()
  external int lengthSecretKey;
  @Size()
  external int lengthSignature;
}

typedef _NewN = Pointer<Void> Function(Pointer<Utf8>);
typedef _FreeN = Void Function(Pointer<Void>);
typedef _FreeD = void Function(Pointer<Void>);
typedef _InitN = Void Function();
typedef _InitD = void Function();
typedef _Kp = Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>);
typedef _KpD = int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>);
typedef _Enc = Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _EncD = int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _KpDr = Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _KpDrD = int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _EncDr = Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _EncDrD = int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>, Pointer<Uint8>);
typedef _Ver = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size, Pointer<Uint8>, Size, Pointer<Uint8>);
typedef _VerD = int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Uint8>, int, Pointer<Uint8>);
typedef _Sign = Int32 Function(Pointer<Void>, Pointer<Uint8>, Pointer<Size>, Pointer<Uint8>, Size, Pointer<Uint8>);
typedef _SignD = int Function(Pointer<Void>, Pointer<Uint8>, Pointer<Size>, Pointer<Uint8>, int, Pointer<Uint8>);
typedef _Run3 = Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>);
typedef _Run3D = int Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>);
typedef _Run4 = Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>);
typedef _Run4D = int Function(Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>);
typedef _VerN = Int32 Function();
typedef _VerND = int Function();

class PqUnavailable implements Exception {
  const PqUnavailable(this.reason);
  final String reason;
  @override
  String toString() => 'Kuantuma dayanıklı şifreleme kütüphanesi yüklenemedi: $reason';
}

/// liboqs'a erişim. İlk kullanımda yüklenir; yüklenemezse [PqUnavailable] fırlatır
/// (o durumda bağlantı kurulmaz: daha zayıf bir yola düşülmez).
class Oqs {
  Oqs._(DynamicLibrary l)
      : _kemNew = l.lookupFunction<_NewN, _NewN>('OQS_KEM_new'),
        _kemFree = l.lookupFunction<_FreeN, _FreeD>('OQS_KEM_free'),
        _kemKeypair = l.lookupFunction<_Kp, _KpD>('OQS_KEM_keypair'),
        _kemEncaps = l.lookupFunction<_Enc, _EncD>('OQS_KEM_encaps'),
        _kemDecaps = l.lookupFunction<_Enc, _EncD>('OQS_KEM_decaps'),
        _kemKeypairDr = l.lookupFunction<_KpDr, _KpDrD>('OQS_KEM_keypair_derand'),
        _kemEncapsDr = l.lookupFunction<_EncDr, _EncDrD>('OQS_KEM_encaps_derand'),
        _sigNew = l.lookupFunction<_NewN, _NewN>('OQS_SIG_new'),
        _sigFree = l.lookupFunction<_FreeN, _FreeD>('OQS_SIG_free'),
        _sigKeypair = l.lookupFunction<_Kp, _KpD>('OQS_SIG_keypair'),
        _sigSign = l.lookupFunction<_Sign, _SignD>('OQS_SIG_sign'),
        _sigVerify = l.lookupFunction<_Ver, _VerD>('OQS_SIG_verify'),
        _pKeypair = l.lookup<NativeFunction<_Kp>>('OQS_KEM_keypair').cast<Void>(),
        _pEncaps = l.lookup<NativeFunction<_Enc>>('OQS_KEM_encaps').cast<Void>(),
        _pDecaps = l.lookup<NativeFunction<_Enc>>('OQS_KEM_decaps').cast<Void>() {
    l.lookupFunction<_InitN, _InitD>('OQS_init')();
  }

  final Pointer<Void> _pKeypair, _pEncaps, _pDecaps;

  // Büyük yığınlı çalıştırıcı (kopru_oqs). Yalnız McEliece için, ilk gerektiğinde yüklenir.
  _Run3D? _run3;
  _Run4D? _run4;

  void _loadShim() {
    if (_run3 != null) return;
    final l = _openShim();
    if (l.lookupFunction<_VerN, _VerND>('kopru_oqs_version')() != 1) throw const PqUnavailable('kopru_oqs sürümü uyumsuz');
    _run4 = l.lookupFunction<_Run4, _Run4D>('kopru_oqs_run4');
    _run3 = l.lookupFunction<_Run3, _Run3D>('kopru_oqs_run3');
  }

  static bool _big(String alg) => alg.startsWith('Classic-McEliece');

  final Pointer<Void> Function(Pointer<Utf8>) _kemNew;
  final _FreeD _kemFree;
  final _KpD _kemKeypair;
  final _EncD _kemEncaps;
  final _EncD _kemDecaps;
  final _KpDrD _kemKeypairDr;
  final _EncDrD _kemEncapsDr;
  final Pointer<Void> Function(Pointer<Utf8>) _sigNew;
  final _FreeD _sigFree;
  final _KpD _sigKeypair;
  final _SignD _sigSign;
  final _VerD _sigVerify;

  static Oqs? _i;
  static Object? _err;

  static Oqs get i {
    final x = _i;
    if (x != null) return x;
    if (_err != null) throw PqUnavailable('$_err');
    try {
      return _i = Oqs._(_open());
    } catch (e) {
      _err = e;
      throw PqUnavailable('$e');
    }
  }

  /// Kütüphane yüklenemiyorsa [PqUnavailable] fırlatır.
  static void ensure() => i;

  static bool get available {
    try {
      i;
      return true;
    } catch (_) {
      return false;
    }
  }

  static DynamicLibrary _open() {
    final custom = Platform.environment['KOPRU_OQS'];
    if (custom != null && custom.isNotEmpty) return DynamicLibrary.open(custom);
    if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final here = File('$exeDir\\oqs.dll');
      return DynamicLibrary.open(here.existsSync() ? here.path : 'oqs.dll');
    }
    if (Platform.isLinux || Platform.isMacOS) return DynamicLibrary.open(_bundled(Platform.isLinux ? 'liboqs.so' : 'liboqs.dylib'));
    if (Platform.isAndroid) return DynamicLibrary.open('liboqs.so');
    throw UnsupportedError(Platform.operatingSystem);
  }

  /// Linux: uygulama klasöründeki lib/; macOS: .app/Contents/Frameworks. Yoksa sistemdeki.
  static String _bundled(String name) {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    for (final c in ['$exeDir/lib/$name', '$exeDir/../Frameworks/$name', '$exeDir/$name']) {
      if (File(c).existsSync()) return c;
    }
    return name;
  }

  static DynamicLibrary _openShim() {
    final custom = Platform.environment['KOPRU_OQS'];
    if (custom != null && custom.isNotEmpty) {
      final dir = File(custom).parent.path;
      final sep = Platform.pathSeparator;
      return DynamicLibrary.open(Platform.isWindows
          ? '$dir${sep}kopru_oqs.dll'
          : Platform.isMacOS
              ? '$dir${sep}libkopru_oqs.dylib'
              : '$dir${sep}libkopru_oqs.so');
    }
    if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      final here = File('$exeDir\\kopru_oqs.dll');
      return DynamicLibrary.open(here.existsSync() ? here.path : 'kopru_oqs.dll');
    }
    if (Platform.isLinux || Platform.isMacOS) {
      return DynamicLibrary.open(_bundled(Platform.isLinux ? 'libkopru_oqs.so' : 'libkopru_oqs.dylib'));
    }
    if (Platform.isAndroid) return DynamicLibrary.open('libkopru_oqs.so');
    throw UnsupportedError(Platform.operatingSystem);
  }

  int _callKeypair(String alg, Pointer<Void> k, Pointer<Uint8> pk, Pointer<Uint8> sk) {
    if (!_big(alg)) return _kemKeypair(k, pk, sk);
    _loadShim();
    return _run3!(_pKeypair, k, pk.cast(), sk.cast());
  }

  int _callEncaps(String alg, Pointer<Void> k, Pointer<Uint8> ct, Pointer<Uint8> ss, Pointer<Uint8> pk) {
    if (!_big(alg)) return _kemEncaps(k, ct, ss, pk);
    _loadShim();
    return _run4!(_pEncaps, k, ct.cast(), ss.cast(), pk.cast());
  }

  int _callDecaps(String alg, Pointer<Void> k, Pointer<Uint8> ss, Pointer<Uint8> ct, Pointer<Uint8> sk) {
    if (!_big(alg)) return _kemDecaps(k, ss, ct, sk);
    _loadShim();
    return _run4!(_pDecaps, k, ss.cast(), ct.cast(), sk.cast());
  }

  /// Uzun süren işler (McEliece: telefonda birkaç saniye) arayüzü dondurmasın diye ayrı isolate'te.
  static Future<(Uint8List, Uint8List)> kemKeypairAsync(String alg) => Isolate.run(() => Oqs.i.kemKeypair(alg));

  static Future<(Uint8List, Uint8List)> kemEncapsAsync(String alg, Uint8List publicKey) =>
      Isolate.run(() => Oqs.i.kemEncaps(alg, publicKey));

  static Future<Uint8List> kemDecapsAsync(String alg, Uint8List ciphertext, Uint8List secretKey) =>
      Isolate.run(() => Oqs.i.kemDecaps(alg, ciphertext, secretKey));

  Pointer<Void> _kem(String alg) {
    final name = alg.toNativeUtf8();
    try {
      final k = _kemNew(name);
      if (k == nullptr) throw PqUnavailable('$alg kapalı');
      return k;
    } finally {
      malloc.free(name);
    }
  }

  Pointer<Void> _sig(String alg) {
    final name = alg.toNativeUtf8();
    try {
      final s = _sigNew(name);
      if (s == nullptr) throw PqUnavailable('$alg kapalı');
      return s;
    } finally {
      malloc.free(name);
    }
  }

  /// (açık anahtar, gizli anahtar)
  (Uint8List, Uint8List) kemKeypair(String alg) {
    final k = _kem(alg);
    final info = k.cast<_OqsKem>().ref;
    final pk = calloc<Uint8>(info.lengthPublicKey), sk = calloc<Uint8>(info.lengthSecretKey);
    try {
      if (_callKeypair(alg, k, pk, sk) != 0) throw StateError('$alg anahtar üretilemedi');
      return (_copy(pk, info.lengthPublicKey), _copy(sk, info.lengthSecretKey));
    } finally {
      _wipe(sk, info.lengthSecretKey);
      calloc.free(pk);
      calloc.free(sk);
      _kemFree(k);
    }
  }

  /// (şifreli metin, ortak sır)
  (Uint8List, Uint8List) kemEncaps(String alg, List<int> publicKey) {
    final k = _kem(alg);
    final info = k.cast<_OqsKem>().ref;
    if (publicKey.length != info.lengthPublicKey) {
      _kemFree(k);
      throw const FormatException('Açık anahtar boyu yanlış');
    }
    final pk = _alloc(publicKey), ct = calloc<Uint8>(info.lengthCiphertext), ss = calloc<Uint8>(info.lengthSharedSecret);
    try {
      if (_callEncaps(alg, k, ct, ss, pk) != 0) throw StateError('$alg kapsülleme başarısız');
      return (_copy(ct, info.lengthCiphertext), _copy(ss, info.lengthSharedSecret));
    } finally {
      _wipe(ss, info.lengthSharedSecret);
      calloc.free(pk);
      calloc.free(ct);
      calloc.free(ss);
      _kemFree(k);
    }
  }

  Uint8List kemDecaps(String alg, List<int> ciphertext, List<int> secretKey) {
    final k = _kem(alg);
    final info = k.cast<_OqsKem>().ref;
    if (ciphertext.length != info.lengthCiphertext || secretKey.length != info.lengthSecretKey) {
      _kemFree(k);
      throw const FormatException('Şifreli metin boyu yanlış');
    }
    final ct = _alloc(ciphertext), sk = _alloc(secretKey), ss = calloc<Uint8>(info.lengthSharedSecret);
    try {
      if (_callDecaps(alg, k, ss, ct, sk) != 0) throw StateError('$alg açılamadı');
      return _copy(ss, info.lengthSharedSecret);
    } finally {
      _wipe(sk, info.lengthSecretKey);
      _wipe(ss, info.lengthSharedSecret);
      calloc.free(ct);
      calloc.free(sk);
      calloc.free(ss);
      _kemFree(k);
    }
  }

  bool verify(String alg, List<int> message, List<int> signature, List<int> publicKey) {
    final s = _sig(alg);
    final info = s.cast<_OqsSig>().ref;
    if (publicKey.length != info.lengthPublicKey || signature.length > info.lengthSignature) {
      _sigFree(s);
      return false;
    }
    final m = _alloc(message), sig = _alloc(signature), pk = _alloc(publicKey);
    try {
      return _sigVerify(s, m, message.length, sig, signature.length, pk) == 0;
    } finally {
      calloc.free(m);
      calloc.free(sig);
      calloc.free(pk);
      _sigFree(s);
    }
  }

  /// Yalnız testler için: tohumdan belirlenen anahtar ve kapsülleme (platformlar arası karşılaştırma).
  (Uint8List, Uint8List, Uint8List) kemDerandForTest(String alg, List<int> keypairSeed, List<int> encapsSeed) {
    final k = _kem(alg);
    final info = k.cast<_OqsKem>().ref;
    final pk = calloc<Uint8>(info.lengthPublicKey), sk = calloc<Uint8>(info.lengthSecretKey);
    final ct = calloc<Uint8>(info.lengthCiphertext), ss = calloc<Uint8>(info.lengthSharedSecret);
    final s1 = _alloc(keypairSeed), s2 = _alloc(encapsSeed);
    try {
      if (_kemKeypairDr(k, pk, sk, s1) != 0) throw StateError('$alg tohumlu anahtar üretilemedi');
      if (_kemEncapsDr(k, ct, ss, pk, s2) != 0) throw StateError('$alg tohumlu kapsülleme başarısız');
      return (
        _copy(pk, info.lengthPublicKey),
        _copy(ct, info.lengthCiphertext),
        _copy(ss, info.lengthSharedSecret),
      );
    } finally {
      for (final p in [pk, sk, ct, ss, s1, s2]) {
        calloc.free(p);
      }
      _kemFree(k);
    }
  }

  /// Yalnız testler için (uygulama imzalamaz; imza CI'da atılır).
  (Uint8List, Uint8List) sigKeypair(String alg) {
    final s = _sig(alg);
    final info = s.cast<_OqsSig>().ref;
    final pk = calloc<Uint8>(info.lengthPublicKey), sk = calloc<Uint8>(info.lengthSecretKey);
    try {
      if (_sigKeypair(s, pk, sk) != 0) throw StateError('$alg anahtar üretilemedi');
      return (_copy(pk, info.lengthPublicKey), _copy(sk, info.lengthSecretKey));
    } finally {
      calloc.free(pk);
      calloc.free(sk);
      _sigFree(s);
    }
  }

  Uint8List sign(String alg, List<int> message, List<int> secretKey) {
    final s = _sig(alg);
    final info = s.cast<_OqsSig>().ref;
    final m = _alloc(message), sk = _alloc(secretKey), sig = calloc<Uint8>(info.lengthSignature), len = calloc<Size>();
    try {
      len.value = info.lengthSignature;
      if (_sigSign(s, sig, len, m, message.length, sk) != 0) throw StateError('$alg imzalanamadı');
      return _copy(sig, len.value);
    } finally {
      _wipe(sk, secretKey.length);
      calloc.free(m);
      calloc.free(sk);
      calloc.free(sig);
      calloc.free(len);
      _sigFree(s);
    }
  }

  static Pointer<Uint8> _alloc(List<int> b) {
    final p = calloc<Uint8>(b.isEmpty ? 1 : b.length);
    p.asTypedList(b.isEmpty ? 1 : b.length).setRange(0, b.length, b);
    return p;
  }

  static Uint8List _copy(Pointer<Uint8> p, int n) => Uint8List.fromList(p.asTypedList(n));

  static void _wipe(Pointer<Uint8> p, int n) => p.asTypedList(n).fillRange(0, n, 0);
}
