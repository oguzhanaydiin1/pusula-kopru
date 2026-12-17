import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Dosya parçalarının ChaCha20-Poly1305 katmanını ayrı çekirdeklerde (isolate) yapar.
///
/// ChaCha20-Poly1305 Dart'ta yazılı; tek çekirdekte saniyede ~20 MB civarı. Aktarımda her parça
/// sırayla şifrelenince hız buna takılıyordu. Havuz birkaç parçayı aynı anda farklı çekirdeklerde
/// şifreler/açar; biçim ve güvenlik aynıdır, yalnız iş bölünür.
///
/// Masaüstünde (Linux/macOS) AES katmanı da Dart'ta olduğundan o da burada yapılabilir ([withAes]).
class CryptoPool {
  CryptoPool._(this.size);

  static CryptoPool? _i;

  /// Havuz; tek çekirdekli cihazda ya da isolate kurulamazsa null (eski yol).
  static Future<CryptoPool?> get() async {
    if (_i != null) return _i;
    if (_failed) return null;
    final cores = Platform.numberOfProcessors;
    final n = int.tryParse(Platform.environment['KOPRU_HAVUZ'] ?? '') ?? max(1, min(4, cores - 1));
    if (cores < 2) {
      _failed = true;
      return null;
    }
    final p = CryptoPool._(n);
    try {
      await p._start();
      return _i = p;
    } catch (_) {
      _failed = true;
      return null;
    }
  }

  static bool _failed = false;

  final int size;
  final _workers = <SendPort>[];
  final _pending = <int, Completer<Object>>{};
  late final ReceivePort _rx;
  var _next = 0;
  var _rr = 0;

  Future<void> _start() async {
    _rx = ReceivePort();
    final ready = <Completer<SendPort>>[for (var i = 0; i < size; i++) Completer<SendPort>()];
    var readyCount = 0;
    _rx.listen((msg) {
      if (msg is SendPort) {
        ready[readyCount++].complete(msg);
        return;
      }
      final m = msg as List;
      final c = _pending.remove(m[0] as int);
      if (c == null) return;
      if (m[1] == true) {
        c.complete((m[2] as TransferableTypedData).materialize().asUint8List());
      } else {
        c.complete(FormatException(m[2] as String));
      }
    });
    for (var i = 0; i < size; i++) {
      await Isolate.spawn(_worker, _rx.sendPort, errorsAreFatal: false, debugName: 'kopru-sifre-$i');
    }
    for (final r in ready) {
      _workers.add(await r.future.timeout(const Duration(seconds: 10)));
    }
  }

  Future<Uint8List> _run(List<Object?> job) async {
    final id = _next++;
    final c = Completer<Object>();
    _pending[id] = c;
    _workers[_rr++ % _workers.length].send([id, ...job]);
    final r = await c.future;
    if (r is Uint8List) return r;
    throw r;
  }

  static TransferableTypedData _t(List<int> b) =>
      TransferableTypedData.fromList([b is Uint8List ? b : Uint8List.fromList(b)]);

  /// ChaCha20-Poly1305: nonce(12) | şifreli | mac(16). PairKey.seal ile birebir aynı biçim.
  Future<Uint8List> seal(Uint8List key, List<int> plain, List<int> aad) =>
      _run(['s', key, _t(plain), Uint8List.fromList(aad)]);

  Future<Uint8List> open(Uint8List key, List<int> data, List<int> aad) =>
      _run(['o', key, _t(data), Uint8List.fromList(aad)]);

  /// Dart'taki AES-256-GCM (yalnız Linux/macOS): şifreli | etiket(16)
  Future<Uint8List> aesSeal(Uint8List key, List<int> nonce, List<int> plain, List<int> aad) =>
      _run(['as', key, _t(plain), Uint8List.fromList(aad), Uint8List.fromList(nonce)]);

  Future<Uint8List> aesOpen(Uint8List key, List<int> nonce, List<int> sealed, List<int> aad) =>
      _run(['ao', key, _t(sealed), Uint8List.fromList(aad), Uint8List.fromList(nonce)]);
}

void _worker(SendPort main) {
  final rx = ReceivePort();
  main.send(rx.sendPort);
  final chacha = Chacha20.poly1305Aead();
  final aes = AesGcm.with256bits();
  final rnd = Random.secure();
  rx.listen((msg) async {
    final m = msg as List;
    final id = m[0] as int;
    try {
      final op = m[1] as String;
      final key = SecretKey(List<int>.from(m[2] as Uint8List));
      final data = (m[3] as TransferableTypedData).materialize().asUint8List();
      final aad = m[4] as Uint8List;
      Uint8List out;
      switch (op) {
        case 's':
          final nonce = Uint8List.fromList(List<int>.generate(12, (_) => rnd.nextInt(256)));
          final box = await chacha.encrypt(data, secretKey: key, nonce: nonce, aad: aad);
          out = (BytesBuilder(copy: false)
                ..add(nonce)
                ..add(box.cipherText)
                ..add(box.mac.bytes))
              .toBytes();
        case 'o':
          if (data.length < 28) throw const FormatException('Eksik veri');
          final box = SecretBox(
            Uint8List.sublistView(data, 12, data.length - 16),
            nonce: Uint8List.sublistView(data, 0, 12),
            mac: Mac(Uint8List.sublistView(data, data.length - 16)),
          );
          final c = await chacha.decrypt(box, secretKey: key, aad: aad);
          out = c is Uint8List ? c : Uint8List.fromList(c);
        case 'as':
          final box = await aes.encrypt(data, secretKey: key, nonce: m[5] as Uint8List, aad: aad);
          out = (BytesBuilder(copy: false)
                ..add(box.cipherText)
                ..add(box.mac.bytes))
              .toBytes();
        case 'ao':
          if (data.length < 16) throw const FormatException('Eksik veri');
          final box = SecretBox(
            Uint8List.sublistView(data, 0, data.length - 16),
            nonce: m[5] as Uint8List,
            mac: Mac(Uint8List.sublistView(data, data.length - 16)),
          );
          final c = await aes.decrypt(box, secretKey: key, aad: aad);
          out = c is Uint8List ? c : Uint8List.fromList(c);
        default:
          throw const FormatException('?');
      }
      main.send([id, true, TransferableTypedData.fromList([out])]);
    } catch (e) {
      main.send([id, false, e is SecretBoxAuthenticationError ? 'Doğrulanamadı' : '$e']);
    }
  });
}
