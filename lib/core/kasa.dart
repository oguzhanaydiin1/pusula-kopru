import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'crypto.dart';
import 'crypto_pool.dart';
import 'native.dart';

// ============================================================================ Şifreli kasa
//
// Anahtarlar:
//   kasa anahtarı (VMK, 32 bayt, rastgele) → dosyaların ve dizinin anahtarı bundan türer
//   parola → Argon2id (64 MB, 3 tur) → KEK → VMK'yı sarar (ChaCha20-Poly1305)
//   kurtarma kodu (120 bit) → Argon2id → KEK2 → VMK'yı ayrıca sarar
// Parola değişince yalnız sarmalayan değişir; dosyalar yeniden şifrelenmez.
//
// Diskte (uygulamanın kendi klasöründe, kasa/):
//   kasa.json     başlık: sürüm, tuzlar, Argon2 ayarları, sarılı anahtarlar (açık metin yok)
//   dizin.bin     şifreli dizin: dosya adları, boyutları, türleri (adlar da gizli)
//   d/<id>.bin    şifreli dosya: 256 KB'lık parçalar, her parça ChaCha20-Poly1305,
//                 AAD = dosya kimliği | parça sırası | son parça işareti (parça takası/kesme olmaz)

const _kMagic = [0x4B, 0x53, 0x31]; // "KS1"
const _kChunk = 256 * 1024;

/// Argon2id ayarları. 64 MB bellek, 3 tur: telefonda ~1-2 sn, tahmin denemelerini çok pahalı yapar.
const kKasaArgonMemoryKiB = 64 * 1024;
const kKasaArgonIterations = 3;

class KasaItem {
  KasaItem({required this.id, required this.name, required this.size, this.mime, required this.added, this.origin});

  final String id;
  String name;
  final int size;
  final String? mime;
  final DateTime added;

  /// Nereden geldi (ör. "OFIS-PC'den"), yalnız gösterim için
  final String? origin;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'size': size,
        if (mime != null) 'mime': mime,
        'added': added.millisecondsSinceEpoch,
        if (origin != null) 'origin': origin,
      };

  static KasaItem fromJson(Map<String, dynamic> m) => KasaItem(
        id: m['id'] as String,
        name: m['name'] as String,
        size: (m['size'] as num).toInt(),
        mime: m['mime'] as String?,
        added: DateTime.fromMillisecondsSinceEpoch((m['added'] as num).toInt()),
        origin: m['origin'] as String?,
      );
}

class KasaError implements Exception {
  const KasaError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Parolayı ya da kurtarma kodunu Argon2id ile anahtara çevirir (ayrı isolate'te; arayüz donmaz).
Future<Uint8List> _deriveKek(String secret, List<int> salt, int memory, int iterations) {
  return Isolate.run(() async {
    final a = Argon2id(memory: memory, parallelism: 1, iterations: iterations, hashLength: 32);
    final k = await a.deriveKeyFromPassword(password: secret, nonce: salt);
    return Uint8List.fromList(await k.extractBytes());
  });
}

final _aead = Chacha20.poly1305Aead();

Future<Uint8List> _wrap(List<int> kek, List<int> plain, List<int> aad) async {
  final nonce = randomBytes(12);
  final box = await _aead.encrypt(plain, secretKey: SecretKey(kek), nonce: nonce, aad: aad);
  return Uint8List.fromList([...nonce, ...box.cipherText, ...box.mac.bytes]);
}

Future<Uint8List> _unwrap(List<int> kek, List<int> data, List<int> aad) async {
  if (data.length < 28) throw const KasaError('Bozuk kasa');
  final box = SecretBox(data.sublist(12, data.length - 16),
      nonce: data.sublist(0, 12), mac: Mac(data.sublist(data.length - 16)));
  return Uint8List.fromList(await _aead.decrypt(box, secretKey: SecretKey(kek), aad: aad));
}

Future<Uint8List> _hkdf(List<int> key, String info) async {
  final h = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  final k = await h.deriveKey(secretKey: SecretKey(key), info: utf8.encode(info), nonce: const <int>[]);
  return Uint8List.fromList(await k.extractBytes());
}

/// Kurtarma kodu: 24 harf (120 bit), karışmayan harflerle, 4'erli gruplar: ABCD-EFGH-...
String _newRecoveryCode() {
  const abc = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; // 32 harf: 0/O, 1/I yok
  final b = randomBytes(24);
  final s = String.fromCharCodes([for (final x in b) abc.codeUnitAt(x & 31)]);
  return [for (var i = 0; i < 24; i += 4) s.substring(i, i + 4)].join('-');
}

String normalizeRecoveryCode(String s) => s.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '').replaceAllMapped(
    RegExp(r'.{4}'), (m) => '${m[0]}-').replaceAll(RegExp(r'-$'), '');

class Kasa extends ChangeNotifier {
  Kasa._();
  static final Kasa i = Kasa._();

  Directory? _dir;
  Map<String, dynamic>? _head;
  Uint8List? _vmk; // açıkken bellekte; kilitlenince silinir
  final items = <KasaItem>[];
  Timer? _autoLock;
  DateTime? lockAt;

  /// Kaç dakika boşta kalınca kilitlenir
  int autoLockMinutes = 5;

  /// Açılmış dosyaların geçici kopyaları; kilitlenince silinir
  final _temps = <String>{};

  bool get exists => _head != null;
  bool get isOpen => _vmk != null;

  /// Zorlama parolasıyla açılmış sahte kasa mı? (Arayüz bunu hiçbir yerde göstermez.)
  bool _decoy = false;
  bool get isDecoy => _decoy;

  /// Zorlama ayarı (yalnız gerçek kasa açıkken bilinir)
  Map<String, dynamic>? _duress;
  bool get duressOn => !_decoy && _duress != null;
  String get duressMode => (_duress?['m'] as String?) ?? 'sahte';
  bool get duressAlert => _duress?['h'] == true;
  int decoyCount = 0;

  Future<Directory> _root() async {
    if (_dir != null) return _dir!;
    final base = await getApplicationSupportDirectory();
    final d = Directory('${base.path}${Platform.pathSeparator}kasa');
    if (!d.existsSync()) d.createSync(recursive: true);
    return _dir = d;
  }

  File _headFile(Directory d) => File('${d.path}${Platform.pathSeparator}kasa.json');
  // Sahte kasa (zorlama parolası) ayrı adlarla durur: dizinz.bin, dz/
  File _indexFile(Directory d, [bool? decoy]) => File('${d.path}${Platform.pathSeparator}dizin${(decoy ?? _decoy) ? 'z' : ''}.bin');
  File _dataFile(Directory d, String id, [bool? decoy]) =>
      File('${d.path}${Platform.pathSeparator}${(decoy ?? _decoy) ? 'dz' : 'd'}${Platform.pathSeparator}$id.bin');

  Future<void> load() async {
    final d = await _root();
    final f = _headFile(d);
    _head = f.existsSync() ? jsonDecode(f.readAsStringSync()) as Map<String, dynamic> : null;
    notifyListeners();
  }

  static List<int> get _aadVmk => utf8.encode('kopru-kasa-anahtar-1');

  /// Yeni kasa kurar; kurtarma kodunu döner (bir kez gösterilir, saklanmaz).
  Future<String> create(String password) async {
    if (password.length < 8) throw const KasaError('Parola en az 8 karakter olmalı');
    final d = await _root();
    if (_headFile(d).existsSync()) throw const KasaError('Kasa zaten var');
    final vmk = randomBytes(32);
    final salt = randomBytes(16);
    final rsalt = randomBytes(16);
    final code = _newRecoveryCode();
    final kek = await _deriveKek(password, salt, kKasaArgonMemoryKiB, kKasaArgonIterations);
    final rkek = await _deriveKek(code, rsalt, kKasaArgonMemoryKiB, kKasaArgonIterations);
    final head = <String, dynamic>{
      'v': 1,
      'kdf': {'alg': 'argon2id', 'm': kKasaArgonMemoryKiB, 't': kKasaArgonIterations, 'p': 1},
      'salt': b64u(salt),
      'wrap': b64u(await _wrap(kek, vmk, _aadVmk)),
      'rsalt': b64u(rsalt),
      'rwrap': b64u(await _wrap(rkek, vmk, _aadVmk)),
      'created': DateTime.now().millisecondsSinceEpoch,
      ..._duressFiller(),
    };
    Directory('${d.path}${Platform.pathSeparator}d').createSync(recursive: true);
    await _writeAtomic(_headFile(d), utf8.encode(jsonEncode(head)));
    await _ensureDecoyFiller();
    _head = head;
    _vmk = vmk;
    _decoy = false;
    _duress = null;
    items.clear();
    await _saveIndex();
    touch();
    notifyListeners();
    return code;
  }

  int get _m => ((_head!['kdf'] as Map)['m'] as num).toInt();
  int get _t => ((_head!['kdf'] as Map)['t'] as num).toInt();

  /// Parolayla açar. Yanlışsa KasaError. Zorlama parolası girilirse sahte kasa açılır (ve ayara göre
  /// gerçek kasa silinir); dışarıdan bakan biri ikisini ayırt edemez.
  Future<void> unlock(String password) async {
    if (_head == null) await load();
    if (_head == null) throw const KasaError('Kasa yok');
    final z = _head!['z'] as Map?;
    // Süre ikisinde de aynı olsun diye iki anahtar da her seferinde türetilir
    final kek = await _deriveKek(password, b64uDecode(_head!['salt'] as String), _m, _t);
    final zkek = z == null ? null : await _deriveKek(password, b64uDecode(z['s'] as String), _m, _t);
    try {
      _vmk = await _unwrap(kek, b64uDecode(_head!['wrap'] as String), _aadVmk);
      _decoy = false;
    } on SecretBoxAuthenticationError {
      Map<String, dynamic>? zd;
      if (zkek != null) {
        try {
          zd = jsonDecode(utf8.decode(await _unwrap(zkek, b64uDecode(z!['w'] as String), _aadDuress))) as Map<String, dynamic>;
        } on SecretBoxAuthenticationError {
          zd = null;
        }
      }
      if (zd == null) throw const KasaError('Parola yanlış');
      await _enterDecoy(zd);
      return;
    }
    await _afterRealUnlock();
    await _loadIndex();
    touch();
    notifyListeners();
  }

  /// Kurtarma koduyla açar ve yeni parola belirler.
  Future<void> recover(String code, String newPassword) async {
    if (newPassword.length < 8) throw const KasaError('Parola en az 8 karakter olmalı');
    if (_head == null) await load();
    if (_head == null) throw const KasaError('Kasa yok');
    final rkek = await _deriveKek(normalizeRecoveryCode(code), b64uDecode(_head!['rsalt'] as String), _m, _t);
    try {
      _vmk = await _unwrap(rkek, b64uDecode(_head!['rwrap'] as String), _aadVmk);
    } on SecretBoxAuthenticationError {
      throw const KasaError('Kurtarma kodu yanlış');
    }
    _decoy = false;
    await _setPassword(newPassword);
    await _afterRealUnlock();
    await _loadIndex();
    touch();
    notifyListeners();
  }

  Future<void> changePassword(String oldPassword, String newPassword) async {
    if (newPassword.length < 8) throw const KasaError('Parola en az 8 karakter olmalı');
    if (_decoy) return _changeDecoyPassword(oldPassword, newPassword);
    final kek = await _deriveKek(oldPassword, b64uDecode(_head!['salt'] as String), _m, _t);
    try {
      await _unwrap(kek, b64uDecode(_head!['wrap'] as String), _aadVmk);
    } on SecretBoxAuthenticationError {
      throw const KasaError('Eski parola yanlış');
    }
    await _setPassword(newPassword);
  }

  Future<void> _setPassword(String password) async {
    final salt = randomBytes(16);
    final kek = await _deriveKek(password, salt, kKasaArgonMemoryKiB, kKasaArgonIterations);
    final head = Map<String, dynamic>.from(_head!)
      ..['salt'] = b64u(salt)
      ..['wrap'] = b64u(await _wrap(kek, _vmk!, _aadVmk))
      ..['kdf'] = {'alg': 'argon2id', 'm': kKasaArgonMemoryKiB, 't': kKasaArgonIterations, 'p': 1};
    await _writeAtomic(_headFile(await _root()), utf8.encode(jsonEncode(head)));
    _head = head;
  }

  // ---------------------------------------------------------------- parmak izi (Android)

  bool get bioOn => _head?['bio'] is String;

  /// Parmak iziyle açmayı aç: kasa anahtarı Keystore'daki donanım anahtarıyla sarılır. Hata iletisi ya da null.
  Future<String?> enableBio() async {
    _need();
    if (_decoy) return null;
    if (!await Native.bioAvailable()) return 'Bu telefonda parmak izi ya da yüz tanıma kurulu değil';
    final (blob, err) = await Native.bio(true, _vmk!);
    if (blob == null) return err == 'iptal' ? null : 'Parmak izi açılamadı';
    final head = Map<String, dynamic>.from(_head!)..['bio'] = b64u(blob);
    await _writeAtomic(_headFile(await _root()), utf8.encode(jsonEncode(head)));
    _head = head;
    notifyListeners();
    return null;
  }

  Future<void> disableBio() async {
    final head = Map<String, dynamic>.from(_head!)..remove('bio');
    await _writeAtomic(_headFile(await _root()), utf8.encode(jsonEncode(head)));
    _head = head;
    await Native.bioRemove();
    notifyListeners();
  }

  /// Parmak iziyle aç. Hata iletisi ya da null (iptal de null döner; ekranda parola kalır).
  Future<String?> unlockBio() async {
    if (!bioOn) return 'Parmak izi açık değil';
    final (vmk, err) = await Native.bio(false, b64uDecode(_head!['bio'] as String));
    if (vmk == null) {
      if (err == 'gecersiz') {
        // Yeni parmak izi eklendi ya da ekran kilidi değişti: güvenlik için kapanır, parola gerekir
        await disableBio();
        return 'Telefona yeni bir parmak izi eklendiği için parmak iziyle açma kapandı. Parolayla aç, sonra yeniden açabilirsin.';
      }
      return null;
    }
    _vmk = vmk;
    _decoy = false;
    try {
      await _afterRealUnlock();
      await _loadIndex();
    } catch (_) {
      lock();
      return 'Kasa açılamadı';
    }
    touch();
    notifyListeners();
    return null;
  }

  // ---------------------------------------------------------------- telefondan onayla (bilgisayar)
  //
  // Bilgisayarın kasa anahtarı, telefonda saklanan rastgele bir anahtarla (K) ayrıca sarılır. Açmak için
  // bilgisayar telefona sorar; telefonda "Onayla" denirse K uçtan uca şifreli yoldan gelir.

  String? get phonePeerId => (_head?['phone'] as Map?)?['p'] as String?;

  static List<int> get _aadPhone => utf8.encode('kopru-kasa-telefon-1');

  Future<void> setPhoneKey(String peerId, List<int> k) async {
    _need();
    if (_decoy) return;
    final head = Map<String, dynamic>.from(_head!)..['phone'] = {'p': peerId, 'w': b64u(await _wrap(k, _vmk!, _aadPhone))};
    await _writeAtomic(_headFile(await _root()), utf8.encode(jsonEncode(head)));
    _head = head;
    notifyListeners();
  }

  Future<void> disablePhone() async {
    final head = Map<String, dynamic>.from(_head!)..remove('phone');
    await _writeAtomic(_headFile(await _root()), utf8.encode(jsonEncode(head)));
    _head = head;
    notifyListeners();
  }

  Future<String?> unlockWithPhoneKey(List<int> k) async {
    final ph = _head?['phone'] as Map?;
    if (ph == null) return 'Telefonla açma kurulu değil';
    try {
      _vmk = await _unwrap(k, b64uDecode(ph['w'] as String), _aadPhone);
      _decoy = false;
      await _afterRealUnlock();
      await _loadIndex();
    } catch (_) {
      lock();
      return 'Telefondan gelen anahtar tutmadı';
    }
    touch();
    notifyListeners();
    return null;
  }

  // ---------------------------------------------------------------- zorlama parolası
  //
  // Başlıkta her zaman 'z' (zorlama parolasıyla sarılmış ayar) ve 'zr' (aynı ayar, gerçek anahtarla
  // sarılı) alanları bulunur; kurulu değilken içleri rastgeledir. Böylece dosyalara bakan biri
  // zorlama parolası olup olmadığını anlayamaz. Ayarın kendisi ({k: sahte anahtar, m: 'sahte'|'sil',
  // h: sessiz haber}) yalnız zorlama parolasıyla açılır.

  static List<int> get _aadDuress => utf8.encode('kopru-kasa-zorlama-1');
  static List<int> get _aadDecoyKey => utf8.encode('kopru-kasa-sahte-1');

  static Map<String, dynamic> _duressFiller() => {
        'z': {'s': b64u(randomBytes(16)), 'w': b64u(randomBytes(16 + 12 + 140))},
        'zr': b64u(randomBytes(12 + 80 + 16)),
      };

  /// Gerçek kasa açılınca: eski başlıklara dolgu ekle, zorlama ayarını (varsa) gerçek anahtarla oku.
  Future<void> _afterRealUnlock() async {
    if (_head!['z'] == null || _head!['zr'] == null) {
      final head = Map<String, dynamic>.from(_head!)..addAll(_duressFiller());
      await _writeAtomic(_headFile(await _root()), utf8.encode(jsonEncode(head)));
      _head = head;
    }
    await _ensureDecoyFiller();
    _duress = null;
    decoyCount = 0;
    final zr = _head!['zr'];
    if (zr is String) {
      try {
        final k = await _key('zorlama');
        _duress = jsonDecode(utf8.decode(await _unwrap(k, b64uDecode(zr), _aadDecoyKey))) as Map<String, dynamic>;
        decoyCount = await _countDecoy();
      } catch (_) {
        _duress = null;
      }
    }
  }

  /// Sahte kasa dizini kurulu olmasa da diskte durur (rastgele dolgu); dz/ klasörü de hep vardır.
  Future<void> _ensureDecoyFiller() async {
    final d = await _root();
    Directory('${d.path}${Platform.pathSeparator}dz').createSync(recursive: true);
    final f = _indexFile(d, true);
    if (!f.existsSync()) await _writeAtomic(f, randomBytes(12 + 2 + 16));
  }

  Future<int> _countDecoy() async {
    final f = _indexFile(await _root(), true);
    if (!f.existsSync() || _duress == null) return 0;
    try {
      final k = await _hkdf(b64uDecode(_duress!['k'] as String), 'kopru-kasa-dizin');
      final list = jsonDecode(utf8.decode(await _unwrap(k, f.readAsBytesSync(), utf8.encode('dizin')))) as List;
      return list.length;
    } catch (_) {
      return 0;
    }
  }

  /// Zorlama parolasını kur ya da değiştir. [mode]: 'sahte' (sahte kasa) ya da 'sil' (gerçek kasayı sil).
  Future<void> setDuress(String password, {required String mode, required bool alert}) async {
    _need();
    if (_decoy) throw const KasaError('Kasa kilitli');
    if (password.length < 4) throw const KasaError('Zorlama parolası en az 4 karakter olmalı');
    // Gerçek parolayla aynı olamaz
    final kek = await _deriveKek(password, b64uDecode(_head!['salt'] as String), _m, _t);
    try {
      await _unwrap(kek, b64uDecode(_head!['wrap'] as String), _aadVmk);
      throw const KasaError('Zorlama parolası kasa parolanla aynı olamaz');
    } on SecretBoxAuthenticationError {
      // farklı: iyi
    }
    final fresh = _duress == null;
    final dk = _duress?['k'] as String? ?? b64u(randomBytes(32));
    final cfg = <String, dynamic>{'k': dk, 'm': mode == 'sil' ? 'sil' : 'sahte', 'h': alert};
    if (fresh) await _saveIndexWith(b64uDecode(dk), const [], true);
    await _writeDuress(password, cfg);
    decoyCount = await _countDecoy();
    notifyListeners();
  }

  /// Ayarı değiştir (parolayı bilmeden: yalnız mod ve haber). Parola gerekirse setDuress kullanılır.
  Future<void> _writeDuress(String password, Map<String, dynamic> cfg) async {
    final zsalt = randomBytes(16);
    final zkek = await _deriveKek(password, zsalt, kKasaArgonMemoryKiB, kKasaArgonIterations);
    final plain = utf8.encode(jsonEncode(cfg));
    // Dolguyla aynı boyda dursun (140 bayta tamamla)
    final padded = [...plain, for (var i = plain.length; i < 140; i++) 0x20];
    final head = Map<String, dynamic>.from(_head!)
      ..['z'] = {'s': b64u(zsalt), 'w': b64u(await _wrap(zkek, padded, _aadDuress))}
      ..['zr'] = b64u(await _wrap(await _key('zorlama'), [...plain, for (var i = plain.length; i < 80; i++) 0x20], _aadDecoyKey));
    await _writeAtomic(_headFile(await _root()), utf8.encode(jsonEncode(head)));
    _head = head;
    _duress = cfg;
  }

  /// Zorlama parolasını kaldır; sahte kasanın dosyaları da silinir.
  Future<void> disableDuress() async {
    _need();
    if (_decoy) return;
    final head = Map<String, dynamic>.from(_head!)..addAll(_duressFiller());
    final d = await _root();
    await _writeAtomic(_headFile(d), utf8.encode(jsonEncode(head)));
    _head = head;
    _duress = null;
    decoyCount = 0;
    try {
      _indexFile(d, true).deleteSync();
    } catch (_) {}
    try {
      Directory('${d.path}${Platform.pathSeparator}dz').deleteSync(recursive: true);
    } catch (_) {}
    await _ensureDecoyFiller();
    notifyListeners();
  }

  /// Gerçek kasa açıkken sahte kasaya dosya ekle.
  Future<void> addDecoyFiles(List<String> paths) async {
    _need();
    if (_duress == null || _decoy) return;
    final real = _vmk!;
    final realItems = List<KasaItem>.from(items);
    _vmk = Uint8List.fromList(b64uDecode(_duress!['k'] as String));
    _decoy = true;
    try {
      await _loadIndex();
      for (final p in paths) {
        await addFile(p);
      }
      decoyCount = items.length;
    } finally {
      _vmk = real;
      _decoy = false;
      items
        ..clear()
        ..addAll(realItems);
      notifyListeners();
    }
  }

  Future<void> _saveIndexWith(List<int> key, List<KasaItem> list, bool decoy) async {
    final k = await _hkdf(key, 'kopru-kasa-dizin');
    final data = await _wrap(k, utf8.encode(jsonEncode([for (final x in list) x.toJson()])), utf8.encode('dizin'));
    final d = await _root();
    Directory('${d.path}${Platform.pathSeparator}${decoy ? 'dz' : 'd'}').createSync(recursive: true);
    await _writeAtomic(_indexFile(d, decoy), data);
  }

  /// Zorlama parolası girildi: ayara göre gerçek kasayı sil, sahte kasayı aç, gerekirse sessizce haber ver.
  Future<void> _enterDecoy(Map<String, dynamic> cfg) async {
    final d = await _root();
    if (cfg['m'] == 'sil') {
      // Gerçek anahtarın bütün sarmalarını rastgeleyle değiştir: dosyalar bir daha açılamaz
      final head = Map<String, dynamic>.from(_head!)
        ..['wrap'] = b64u(randomBytes(32 + 12 + 16))
        ..['rwrap'] = b64u(randomBytes(32 + 12 + 16))
        ..remove('bio')
        ..remove('phone')
        ..['zr'] = b64u(randomBytes(12 + 80 + 16));
      await _writeAtomic(_headFile(d), utf8.encode(jsonEncode(head)));
      _head = head;
      if (Platform.isAndroid) {
        try {
          await Native.bioRemove();
        } catch (_) {}
      }
      try {
        _indexFile(d, false).deleteSync();
      } catch (_) {}
      try {
        Directory('${d.path}${Platform.pathSeparator}d').deleteSync(recursive: true);
      } catch (_) {}
      Directory('${d.path}${Platform.pathSeparator}d').createSync(recursive: true);
      await _writeAtomic(_indexFile(d, false), randomBytes(12 + 2 + 16));
    }
    _vmk = Uint8List.fromList(b64uDecode(cfg['k'] as String));
    _decoy = true;
    _duress = null;
    if (!_indexFile(d, true).existsSync()) await _saveIndexWith(_vmk!, const [], true);
    await _loadIndex();
    touch();
    notifyListeners();
    if (cfg['h'] == true) onDuress?.call();
  }

  /// Sahte kasadayken "parola değiştir": zorlama parolası değişir (gerçek kasaya dokunulmaz).
  Future<void> _changeDecoyPassword(String oldPassword, String newPassword) async {
    final z = _head!['z'] as Map;
    final zkek = await _deriveKek(oldPassword, b64uDecode(z['s'] as String), _m, _t);
    Map<String, dynamic> cfg;
    try {
      cfg = jsonDecode(utf8.decode(await _unwrap(zkek, b64uDecode(z['w'] as String), _aadDuress))) as Map<String, dynamic>;
    } on SecretBoxAuthenticationError {
      throw const KasaError('Eski parola yanlış');
    }
    final zsalt = randomBytes(16);
    final nkek = await _deriveKek(newPassword, zsalt, kKasaArgonMemoryKiB, kKasaArgonIterations);
    final plain = utf8.encode(jsonEncode(cfg));
    final padded = [...plain, for (var i = plain.length; i < 140; i++) 0x20];
    final head = Map<String, dynamic>.from(_head!)..['z'] = {'s': b64u(zsalt), 'w': b64u(await _wrap(nkek, padded, _aadDuress))};
    await _writeAtomic(_headFile(await _root()), utf8.encode(jsonEncode(head)));
    _head = head;
  }

  /// Zorlama parolası girildi ve "sessizce haber ver" açık: uygulama burada acil kişilere bildirir.
  void Function()? onDuress;

  /// Kilitle: anahtarı bellekten sil, açılmış geçici kopyaları sil.
  void lock() {
    final v = _vmk;
    if (v != null) v.fillRange(0, v.length, 0);
    _vmk = null;
    _decoy = false;
    _duress = null;
    items.clear();
    _autoLock?.cancel();
    lockAt = null;
    for (final p in _temps) {
      try {
        File(p).deleteSync();
      } catch (_) {}
    }
    _temps.clear();
    notifyListeners();
  }

  /// Kullanıcı bir şey yaptı: otomatik kilit sayacını yeniden başlat.
  void touch() {
    if (!isOpen) return;
    _autoLock?.cancel();
    final d = Duration(minutes: autoLockMinutes);
    lockAt = DateTime.now().add(d);
    _autoLock = Timer(d, lock);
  }

  Future<Uint8List> _key(String purpose) => _hkdf(_vmk!, 'kopru-kasa-$purpose');

  Future<void> _loadIndex() async {
    items.clear();
    final f = _indexFile(await _root());
    if (!f.existsSync()) return;
    final k = await _key('dizin');
    final plain = await _unwrap(k, f.readAsBytesSync(), utf8.encode('dizin'));
    final list = jsonDecode(utf8.decode(plain)) as List;
    items.addAll(list.map((e) => KasaItem.fromJson(Map<String, dynamic>.from(e as Map))));
    items.sort((a, b) => b.added.compareTo(a.added));
  }

  Future<void> _saveIndex() async {
    final k = await _key('dizin');
    final data = await _wrap(k, utf8.encode(jsonEncode([for (final x in items) x.toJson()])), utf8.encode('dizin'));
    await _writeAtomic(_indexFile(await _root()), data);
  }

  static Future<void> _writeAtomic(File f, List<int> data) async {
    final tmp = File('${f.path}.yeni');
    await tmp.writeAsBytes(data, flush: true);
    await tmp.rename(f.path);
  }

  List<int> _aad(String id, int index, int flags) => [...utf8.encode(id), 0, ...(ByteData(5)
        ..setUint32(0, index)
        ..setUint8(4, flags))
      .buffer
      .asUint8List()];

  void _need() {
    if (!isOpen) throw const KasaError('Kasa kilitli');
  }

  /// Bir dosyayı kasaya ekler (asıl dosyaya dokunmaz; taşımak için sonra sil).
  Future<KasaItem> addFile(String path, {String? name, String? mime, String? origin}) async {
    _need();
    final src = File(path);
    final size = await src.length();
    final id = b64u(randomBytes(12));
    final d = await _root();
    final out = _dataFile(d, id);
    out.parent.createSync(recursive: true);
    final tmp = File('${out.path}.yeni');
    final key = await _key('dosya-$id');
    final pool = await CryptoPool.get();
    final raf = await src.open();
    final sink = tmp.openWrite();
    try {
      sink.add(_kMagic);
      var pos = 0;
      var index = 0;
      while (true) {
        final n = (size - pos) < _kChunk ? size - pos : _kChunk;
        final chunk = await raf.read(n);
        final last = pos + chunk.length >= size;
        final aad = _aad(id, index, last ? 1 : 0);
        final sealed = pool != null ? await pool.seal(key, chunk, aad) : await PairKey(key).seal(chunk, aad: aad);
        sink.add((ByteData(4)..setUint32(0, sealed.length)).buffer.asUint8List());
        sink.add(sealed);
        pos += chunk.length;
        index++;
        if (last) break;
      }
      await sink.flush();
    } finally {
      await sink.close();
      await raf.close();
    }
    await tmp.rename(out.path);
    final item = KasaItem(
      id: id,
      name: name ?? src.uri.pathSegments.last,
      size: size,
      mime: mime,
      added: DateTime.now(),
      origin: origin,
    );
    items.insert(0, item);
    await _saveIndex();
    touch();
    notifyListeners();
    return item;
  }

  /// Dosyanın açık kopyasını [dest]'e yazar (doğrulayarak; bozulmuşsa hata).
  Future<void> exportTo(KasaItem item, String dest) async {
    _need();
    final f = _dataFile(await _root(), item.id);
    final key = await _key('dosya-${item.id}');
    final pool = await CryptoPool.get();
    final raf = await f.open();
    final tmp = File('$dest.yeni');
    final sink = tmp.openWrite();
    try {
      final magic = await raf.read(3);
      if (magic.length != 3 || magic[0] != _kMagic[0] || magic[1] != _kMagic[1] || magic[2] != _kMagic[2]) {
        throw const KasaError('Bozuk dosya');
      }
      var index = 0;
      var total = 0;
      var gotLast = false;
      while (!gotLast) {
        final lb = await raf.read(4);
        if (lb.length < 4) break;
        final len = ByteData.sublistView(lb).getUint32(0);
        final sealed = await raf.read(len);
        if (sealed.length != len) throw const KasaError('Bozuk dosya');
        // Son parça: dosyanın sonuna gelindiyse (yazarken de son parçaya işaret kondu)
        final remaining = await raf.length() - await raf.position();
        final last = remaining == 0;
        final aad = _aad(item.id, index, last ? 1 : 0);
        final plain = pool != null ? await pool.open(key, sealed, aad) : await PairKey(key).open(sealed, aad: aad);
        sink.add(plain);
        total += plain.length;
        index++;
        gotLast = last;
      }
      if (!gotLast || total != item.size) throw const KasaError('Bozuk dosya');
      await sink.flush();
    } catch (e) {
      await sink.close();
      try {
        tmp.deleteSync();
      } catch (_) {}
      if (e is KasaError) rethrow;
      throw const KasaError('Dosya doğrulanamadı');
    } finally {
      await raf.close();
    }
    await sink.close();
    await tmp.rename(dest);
    touch();
  }

  /// Açmak için geçici bir açık kopya hazırlar; kasa kilitlenince silinir.
  Future<String> openCopy(KasaItem item) async {
    _need();
    final tmp = await getTemporaryDirectory();
    final dir = Directory('${tmp.path}${Platform.pathSeparator}kasa-acik');
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final safe = item.name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final dest = '${dir.path}${Platform.pathSeparator}$safe';
    await exportTo(item, dest);
    _temps.add(dest);
    return dest;
  }

  Future<void> remove(KasaItem item) async {
    _need();
    items.removeWhere((x) => x.id == item.id);
    await _saveIndex();
    try {
      _dataFile(await _root(), item.id).deleteSync();
    } catch (_) {}
    touch();
    notifyListeners();
  }

  Future<void> rename(KasaItem item, String name) async {
    _need();
    item.name = name;
    await _saveIndex();
    touch();
    notifyListeners();
  }

  int get totalBytes => items.fold(0, (a, b) => a + b.size);

  /// Kasayı tamamen siler (kayıp modunda uzaktan silme dahil). Geri alınamaz.
  Future<void> destroy() async {
    lock();
    if (Platform.isAndroid) await Native.bioRemove();
    try {
      final d = await _root();
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {}
    _dir = null;
    _head = null;
    try {
      final tmp = await getTemporaryDirectory();
      final dir = Directory('${tmp.path}${Platform.pathSeparator}kasa-acik');
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    } catch (_) {}
    notifyListeners();
  }
}

Uint8List b64uDecode(String s) => base64Url.decode(s.padRight((s.length + 3) & ~3, '='));
