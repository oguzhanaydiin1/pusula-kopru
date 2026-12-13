import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as c;
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

/// AES-256-GCM: verinin ikinci şifreleme katmanı (birincisi ChaCha20-Poly1305).
///
/// İşletim sisteminin kendi şifreleme motoru kullanılır; ikisi de işlemcinin AES donanımını kullanır
/// ve zamanlamaya dayalı saldırılara karşı tasarlanmıştır:
///   Windows: CNG (bcrypt.dll)
///   Android: javax.crypto (AES/GCM/NoPadding), "kopru/aes" kanalı (AesBridge.kt), arka plan iş kuyruğunda
/// Bunlar yoksa (yalnız Linux/macOS'ta testler) cryptography paketinin Dart uygulaması kullanılır.
/// Windows ve Android'de yerel motor çalışmazsa hata fırlatılır: daha zayıf bir yola düşülmez.
///
/// Biçim: şifreli metin | etiket (16). Nonce 12 bayt, anahtar 32 bayt.
class AesGcm256 {
  AesGcm256._();

  static const tagLength = 16;

  /// Testler için: yerel motor yerine Dart uygulamasını zorla (karşılaştırma).
  static bool forceDart = false;

  static Future<Uint8List> seal(List<int> key, List<int> nonce, List<int> plain, {List<int> aad = const <int>[]}) async {
    _check(key, nonce);
    if (!forceDart && Platform.isWindows) return _Cng.i.run(true, key, nonce, plain, aad);
    if (!forceDart && Platform.isAndroid) return _android('seal', key, nonce, plain, aad);
    final box = await _dart.encrypt(plain, secretKey: c.SecretKey(List<int>.from(key)), nonce: nonce, aad: aad);
    return (BytesBuilder(copy: false)
          ..add(box.cipherText)
          ..add(box.mac.bytes))
        .toBytes();
  }

  /// Etiket tutmazsa hata fırlatır.
  static Future<Uint8List> open(List<int> key, List<int> nonce, List<int> sealed, {List<int> aad = const <int>[]}) async {
    _check(key, nonce);
    if (sealed.length < tagLength) throw const FormatException('Eksik veri');
    if (!forceDart && Platform.isWindows) return _Cng.i.run(false, key, nonce, sealed, aad);
    if (!forceDart && Platform.isAndroid) return _android('open', key, nonce, sealed, aad);
    final box = c.SecretBox(
      sealed.sublist(0, sealed.length - tagLength),
      nonce: nonce,
      mac: c.Mac(sealed.sublist(sealed.length - tagLength)),
    );
    final clear = await _dart.decrypt(box, secretKey: c.SecretKey(List<int>.from(key)), aad: aad);
    return clear is Uint8List ? clear : Uint8List.fromList(clear);
  }

  static final _dart = c.AesGcm.with256bits();
  static const _ch = MethodChannel('kopru/aes');

  static void _check(List<int> key, List<int> nonce) {
    if (key.length != 32 || nonce.length != 12) throw ArgumentError('AES-256-GCM: anahtar 32, nonce 12 bayt olmalı');
  }

  static Future<Uint8List> _android(String op, List<int> key, List<int> nonce, List<int> data, List<int> aad) async {
    final Uint8List? r;
    try {
      r = await _ch.invokeMethod<Uint8List>(op, {
        'k': Uint8List.fromList(key),
        'n': Uint8List.fromList(nonce),
        'd': data is Uint8List ? data : Uint8List.fromList(data),
        'a': Uint8List.fromList(aad),
      });
    } on PlatformException catch (e) {
      throw FormatException('AES-GCM ${e.code}');
    }
    if (r == null) throw const FormatException('AES-GCM yanıt yok');
    return r;
  }
}

// ------------------------------------------------------------ Windows: CNG

final class _AuthInfo extends Struct {
  @Uint32()
  external int cbSize;
  @Uint32()
  external int dwInfoVersion;
  external Pointer<Uint8> pbNonce;
  @Uint32()
  external int cbNonce;
  external Pointer<Uint8> pbAuthData;
  @Uint32()
  external int cbAuthData;
  external Pointer<Uint8> pbTag;
  @Uint32()
  external int cbTag;
  external Pointer<Uint8> pbMacContext;
  @Uint32()
  external int cbMacContext;
  @Uint32()
  external int cbAAD;
  @Uint64()
  external int cbData;
  @Uint32()
  external int dwFlags;
}

typedef _OpenN = Int32 Function(Pointer<IntPtr>, Pointer<Utf16>, Pointer<Utf16>, Uint32);
typedef _OpenD = int Function(Pointer<IntPtr>, Pointer<Utf16>, Pointer<Utf16>, int);
typedef _SetN = Int32 Function(IntPtr, Pointer<Utf16>, Pointer<Uint8>, Uint32, Uint32);
typedef _SetD = int Function(int, Pointer<Utf16>, Pointer<Uint8>, int, int);
typedef _GenN = Int32 Function(IntPtr, Pointer<IntPtr>, Pointer<Uint8>, Uint32, Pointer<Uint8>, Uint32, Uint32);
typedef _GenD = int Function(int, Pointer<IntPtr>, Pointer<Uint8>, int, Pointer<Uint8>, int, int);
typedef _CryptN = Int32 Function(
    IntPtr, Pointer<Uint8>, Uint32, Pointer<_AuthInfo>, Pointer<Uint8>, Uint32, Pointer<Uint8>, Uint32, Pointer<Uint32>, Uint32);
typedef _CryptD = int Function(
    int, Pointer<Uint8>, int, Pointer<_AuthInfo>, Pointer<Uint8>, int, Pointer<Uint8>, int, Pointer<Uint32>, int);
typedef _DestroyN = Int32 Function(IntPtr);
typedef _DestroyD = int Function(int);

class _Cng {
  _Cng._() {
    final l = DynamicLibrary.open('bcrypt.dll');
    final open = l.lookupFunction<_OpenN, _OpenD>('BCryptOpenAlgorithmProvider');
    final set = l.lookupFunction<_SetN, _SetD>('BCryptSetProperty');
    _gen = l.lookupFunction<_GenN, _GenD>('BCryptGenerateSymmetricKey');
    _enc = l.lookupFunction<_CryptN, _CryptD>('BCryptEncrypt');
    _dec = l.lookupFunction<_CryptN, _CryptD>('BCryptDecrypt');
    _destroy = l.lookupFunction<_DestroyN, _DestroyD>('BCryptDestroyKey');
    final h = calloc<IntPtr>();
    final alg = 'AES'.toNativeUtf16(), prop = 'ChainingMode'.toNativeUtf16(), mode = 'ChainingModeGCM'.toNativeUtf16();
    try {
      _ok(open(h, alg, nullptr, 0), 'BCryptOpenAlgorithmProvider');
      _alg = h.value;
      // Değer, sonundaki boş karakterle birlikte UTF-16 bayt olarak verilir
      _ok(set(_alg, prop, mode.cast(), ('ChainingModeGCM'.length + 1) * 2, 0), 'BCryptSetProperty');
    } finally {
      calloc.free(h);
      calloc.free(alg);
      calloc.free(prop);
      calloc.free(mode);
    }
  }

  static _Cng? _i;
  static _Cng get i => _i ??= _Cng._();

  late final int _alg;
  late final _GenD _gen;
  late final _CryptD _enc, _dec;
  late final _DestroyD _destroy;

  static void _ok(int status, String what) {
    if (status != 0) throw StateError('$what: 0x${(status & 0xffffffff).toRadixString(16)}');
  }

  Uint8List run(bool encrypt, List<int> key, List<int> nonce, List<int> input, List<int> aad) {
    final n = encrypt ? input.length : input.length - AesGcm256.tagLength;
    final k = _alloc(key), iv = _alloc(nonce), a = _alloc(aad), tag = calloc<Uint8>(AesGcm256.tagLength);
    final inp = _alloc(encrypt ? input : input.sublist(0, n)), out = calloc<Uint8>(n == 0 ? 1 : n);
    final hk = calloc<IntPtr>(), got = calloc<Uint32>(), info = calloc<_AuthInfo>();
    var haveKey = false;
    try {
      if (!encrypt) tag.asTypedList(AesGcm256.tagLength).setAll(0, input.sublist(n));
      _ok(_gen(_alg, hk, nullptr, 0, k, key.length, 0), 'BCryptGenerateSymmetricKey');
      haveKey = true;
      info.ref
        ..cbSize = sizeOf<_AuthInfo>()
        ..dwInfoVersion = 1
        ..pbNonce = iv
        ..cbNonce = nonce.length
        ..pbAuthData = aad.isEmpty ? nullptr : a
        ..cbAuthData = aad.length
        ..pbTag = tag
        ..cbTag = AesGcm256.tagLength
        ..pbMacContext = nullptr
        ..cbMacContext = 0
        ..cbAAD = 0
        ..cbData = 0
        ..dwFlags = 0;
      final st = (encrypt ? _enc : _dec)(hk.value, inp, n, info, nullptr, 0, out, n, got, 0);
      if (st != 0) {
        if (encrypt) _ok(st, 'BCryptEncrypt');
        throw const FormatException('AES-GCM doğrulanamadı');
      }
      if (got.value != n) throw StateError('AES-GCM boyu tutmadı');
      final b = BytesBuilder(copy: false)..add(Uint8List.fromList(out.asTypedList(n)));
      if (encrypt) b.add(Uint8List.fromList(tag.asTypedList(AesGcm256.tagLength)));
      return b.toBytes();
    } finally {
      if (haveKey) _destroy(hk.value);
      k.asTypedList(key.isEmpty ? 1 : key.length).fillRange(0, key.isEmpty ? 1 : key.length, 0);
      if (!encrypt) out.asTypedList(n == 0 ? 1 : n).fillRange(0, n == 0 ? 1 : n, 0);
      for (final p in [k, iv, a, tag, inp, out]) {
        calloc.free(p);
      }
      calloc.free(hk);
      calloc.free(got);
      calloc.free(info);
    }
  }

  static Pointer<Uint8> _alloc(List<int> b) {
    final p = calloc<Uint8>(b.isEmpty ? 1 : b.length);
    p.asTypedList(b.isEmpty ? 1 : b.length).setRange(0, b.length, b);
    return p;
  }
}
