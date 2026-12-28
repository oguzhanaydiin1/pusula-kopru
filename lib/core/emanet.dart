import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../l10n.dart';
import 'crypto.dart';
import 'kasa.dart';

// ============================================================================ Dijital emanet
//
// Sahibi uzun süre (90/180/365 gün) kasasını açmazsa, seçtiği dosyalar güvendiği kişiye açılır.
//
//  - Dosyalar rastgele bir anahtarla (K) şifrelenip alıcının cihazına şimdiden gönderilir.
//  - K ikiye bölünür: K = R xor S. R alıcıda, S sunucuda durur. Hiçbiri tek başına bir şey açamaz.
//  - Sahibi kasasını her açtığında cihazı sunucuya imzalı, içeriksiz bir "buradayım" işareti gönderir.
//  - Süre + 48 saat dolunca sunucu S'yi alıcıya verir; alıcının cihazı R ile birleştirip dosyaları açar.
//  - Süre dolmadan önce sahibine üç kez sorulur (süre-30, süre-15, süre-1. günler).
//  - İptal: sunucudaki S silinir; alıcıdaki kopya kalıcı olarak açılamaz hale gelir.

const kEmanetGrace = Duration(hours: 48);
const _kChunk = 1 << 20;

class EmanetError implements Exception {
  const EmanetError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Benim bıraktığım emanet
class EmanetOut {
  EmanetOut({
    required this.id,
    required this.peerId,
    required this.peerName,
    required this.count,
    required this.size,
    required this.days,
    required this.created,
    required this.lastPing,
    this.delivered = false,
    this.askedAt = const [],
  });
  final String id;
  final String peerId;
  final String peerName;
  final int count;
  final int size;
  final int days;
  final DateTime created;
  DateTime lastPing;
  bool delivered;
  List<int> askedAt; // hangi soru günlerinde soruldu (son "buradayım"dan beri)

  DateTime get dueAt => lastPing.add(Duration(days: days));
  int get daysSincePing => DateTime.now().difference(lastPing).inDays;

  /// Soru günleri: süre-30, süre-15, süre-1
  List<int> get askDays => [days - 30, days - 15, days - 1];

  Map<String, dynamic> toJson() => {
        'id': id,
        'p': peerId,
        'pn': peerName,
        'c': count,
        's': size,
        'd': days,
        'cr': created.millisecondsSinceEpoch,
        'lp': lastPing.millisecondsSinceEpoch,
        'dl': delivered,
        'as': askedAt,
      };

  factory EmanetOut.fromJson(Map<String, dynamic> j) => EmanetOut(
        id: j['id'] as String,
        peerId: j['p'] as String,
        peerName: j['pn'] as String? ?? '',
        count: (j['c'] as num?)?.toInt() ?? 0,
        size: (j['s'] as num?)?.toInt() ?? 0,
        days: (j['d'] as num?)?.toInt() ?? 180,
        created: DateTime.fromMillisecondsSinceEpoch((j['cr'] as num).toInt()),
        lastPing: DateTime.fromMillisecondsSinceEpoch((j['lp'] as num).toInt()),
        delivered: j['dl'] == true,
        askedAt: ((j['as'] as List?) ?? const []).map((e) => (e as num).toInt()).toList(),
      );
}

/// Bana bırakılan emanet
class EmanetIn {
  EmanetIn({
    required this.id,
    required this.fromName,
    required this.fromPeerId,
    required this.count,
    required this.size,
    required this.days,
    required this.server,
    this.state = 'aktif',
    this.releaseAt,
    this.bundle,
    this.notified = '',
  });
  final String id;
  final String fromName;
  final String fromPeerId;
  final int count;
  final int size;
  final int days;
  final String server;

  /// aktif (sahibi ortada) | bekliyor (süre doldu, 48 saat sayıyor) | acik (açılabilir) | acildi | iptal
  String state;
  DateTime? releaseAt;
  String? bundle; // şifreli paketin yolu
  String notified; // en son hangi durum için bildirim gösterildi

  Map<String, dynamic> toJson() => {
        'id': id,
        'fn': fromName,
        'fp': fromPeerId,
        'c': count,
        's': size,
        'd': days,
        'sv': server,
        'st': state,
        if (releaseAt != null) 'ra': releaseAt!.millisecondsSinceEpoch,
        if (bundle != null) 'b': bundle,
        'nt': notified,
      };

  factory EmanetIn.fromJson(Map<String, dynamic> j) => EmanetIn(
        id: j['id'] as String,
        fromName: j['fn'] as String? ?? '',
        fromPeerId: j['fp'] as String? ?? '',
        count: (j['c'] as num?)?.toInt() ?? 0,
        size: (j['s'] as num?)?.toInt() ?? 0,
        days: (j['d'] as num?)?.toInt() ?? 180,
        server: j['sv'] as String? ?? 'https://api.oalabs.dev',
        state: j['st'] as String? ?? 'aktif',
        releaseAt: j['ra'] == null ? null : DateTime.fromMillisecondsSinceEpoch((j['ra'] as num).toInt()),
        bundle: j['b'] as String?,
        notified: j['nt'] as String? ?? '',
      );
}

/// Sunucuya istek: test için değiştirilebilir. (method, url, body) → (status, body)
typedef EmanetHttp = Future<(int, String)> Function(String method, String url, String? body);

Future<(int, String)> _defaultHttp(String method, String url, String? body) async {
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await c.openUrl(method, Uri.parse(url)).timeout(const Duration(seconds: 10));
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(body));
    }
    final res = await req.close().timeout(const Duration(seconds: 20));
    final text = await res.transform(utf8.decoder).join();
    return (res.statusCode, text);
  } finally {
    c.close(force: true);
  }
}

class Emanet extends ChangeNotifier {
  Emanet({this.homeOverride, this.memSecure, EmanetHttp? http}) : http = http ?? _defaultHttp;
  static final Emanet i = Emanet();

  final String? homeOverride;
  final Map<String, String>? memSecure;
  EmanetHttp http;
  String serverBase = 'https://api.oalabs.dev';

  /// Test için: imzalı isteklere yazılan saatin kayması
  Duration skew = Duration.zero;
  int get _ts => DateTime.now().add(skew).millisecondsSinceEpoch;

  final outs = <EmanetOut>[];
  final ins = <EmanetIn>[];

  /// Alıcıya teslim (uygulama bağlar): üst bilgi iletisi + şifreli paket dosyası
  Future<bool> Function(String peerId, Map<String, dynamic> offer, String bundlePath)? deliver;

  /// Bildirim göster (uygulama bağlar)
  void Function(String title, String body)? notify;

  static const _secure = FlutterSecureStorage(mOptions: MacOsOptions(useDataProtectionKeyChain: false));
  Future<String?> _sRead(String k) async {
    if (memSecure != null) return memSecure![k];
    return _secure.read(key: k);
  }

  Future<void> _sWrite(String k, String v) async {
    if (memSecure != null) {
      memSecure![k] = v;
    } else {
      await _secure.write(key: k, value: v);
    }
  }

  Future<void> _sDelete(String k) async {
    if (memSecure != null) {
      memSecure!.remove(k);
    } else {
      await _secure.delete(key: k);
    }
  }

  Directory? _dir;
  Future<Directory> _root() async {
    if (_dir != null) return _dir!;
    final base = homeOverride != null ? Directory(homeOverride!) : await getApplicationSupportDirectory();
    final d = Directory('${base.path}${Platform.pathSeparator}emanet');
    if (!d.existsSync()) d.createSync(recursive: true);
    return _dir = d;
  }

  File _stateFile(Directory d) => File('${d.path}${Platform.pathSeparator}emanet.json');

  Future<void> load() async {
    final d = await _root();
    final f = _stateFile(d);
    outs.clear();
    ins.clear();
    if (f.existsSync()) {
      try {
        final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        outs.addAll(((j['out'] as List?) ?? const []).map((e) => EmanetOut.fromJson(Map<String, dynamic>.from(e as Map))));
        ins.addAll(((j['in'] as List?) ?? const []).map((e) => EmanetIn.fromJson(Map<String, dynamic>.from(e as Map))));
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> _save() async {
    final d = await _root();
    final f = _stateFile(d);
    final tmp = File('${f.path}.yeni');
    await tmp.writeAsString(jsonEncode({'out': [for (final o in outs) o.toJson()], 'in': [for (final x in ins) x.toJson()]}), flush: true);
    await tmp.rename(f.path);
  }

  // ------------------------------------------------------------------ imza

  final _ed = Ed25519();

  Future<SimpleKeyPair> _keyFor(String id) async {
    final raw = await _sRead('emanet_$id');
    if (raw == null) throw const EmanetError('Emanet anahtarı bulunamadı');
    return _ed.newKeyPairFromSeed(b64uDecode(raw));
  }

  Future<String> _sign(SimpleKeyPair k, String msg) async => b64u((await _ed.sign(utf8.encode(msg), keyPair: k)).bytes);

  static Future<String> _sha(String s) async => b64u((await Sha256().hash(utf8.encode(s))).bytes);

  // ------------------------------------------------------------------ paket

  final _aead = Chacha20.poly1305Aead();

  List<int> _aad(String id, int index, bool last) => [...utf8.encode('kopru-emanet-1|$id|$index|'), last ? 1 : 0];

  /// Dosyaları tek bir şifreli pakete koy: [4 bayt üst bilgi uzunluğu][üst bilgi][dosyalar arka arkaya],
  /// 1 MB'lık parçalar halinde şifreli. Üst bilgi de şifreli parçaların içindedir.
  Future<File> _pack(String id, List<int> key, List<(String name, String? mime, String path)> files, File out) async {
    final meta = utf8.encode(jsonEncode({
      'v': 1,
      'f': [for (final f in files) {'n': f.$1, 'm': f.$2, 's': File(f.$3).lengthSync()}],
    }));
    Stream<List<int>> plain() async* {
      yield [...(ByteData(4)..setUint32(0, meta.length)).buffer.asUint8List(), ...meta];
      for (final f in files) {
        yield* File(f.$3).openRead();
      }
    }

    final sink = out.openWrite();
    final sk = SecretKey(key);
    var buf = BytesBuilder(copy: false);
    var index = 0;
    Future<void> flush(bool last) async {
      final data = buf.takeBytes();
      final nonce = randomBytes(12);
      final box = await _aead.encrypt(data, secretKey: sk, nonce: nonce, aad: _aad(id, index, last));
      final len = ByteData(4)..setUint32(0, box.cipherText.length);
      sink.add([...len.buffer.asUint8List(), ...nonce, ...box.cipherText, ...box.mac.bytes]);
      index++;
    }

    await for (final c in plain()) {
      var off = 0;
      while (off < c.length) {
        final take = (_kChunk - buf.length).clamp(0, c.length - off);
        buf.add(c.sublist(off, off + take));
        off += take;
        if (buf.length == _kChunk) await flush(false);
      }
    }
    await flush(true);
    await sink.close();
    return out;
  }

  /// Paketi aç: dosyaları [dest] klasörüne yazar, yollarını döner. Paket bozuksa ya da anahtar yanlışsa hata.
  Future<List<(String name, String? mime, String path)>> _unpack(String id, List<int> key, File bundle, Directory dest) async {
    final raf = bundle.openSync();
    final sk = SecretKey(key);
    final plain = BytesBuilder(copy: false);
    final out = <(String, String?, String)>[];
    try {
      var index = 0;
      var last = false;
      List<Map<String, dynamic>>? files;
      var fileIdx = 0;
      IOSink? cur;
      var curLeft = 0;
      Future<void> drain() async {
        while (true) {
          if (files == null) {
            final b = plain.toBytes();
            if (b.length < 4) return;
            final ml = ByteData.sublistView(b, 0, 4).getUint32(0);
            if (b.length < 4 + ml) return;
            final m = jsonDecode(utf8.decode(b.sublist(4, 4 + ml))) as Map<String, dynamic>;
            files = ((m['f'] as List?) ?? const []).map((e) => Map<String, dynamic>.from(e as Map)).toList();
            final rest = b.sublist(4 + ml);
            plain.clear();
            plain.add(rest);
          }
          if (cur == null) {
            if (fileIdx >= files!.length) {
              plain.clear();
              return;
            }
            final f = files![fileIdx];
            final name = (f['n'] as String).replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
            var path = '${dest.path}${Platform.pathSeparator}$name';
            for (var n = 2; File(path).existsSync(); n++) {
              path = '${dest.path}${Platform.pathSeparator}($n) $name';
            }
            cur = File(path).openWrite();
            curLeft = (f['s'] as num).toInt();
            out.add((f['n'] as String, f['m'] as String?, path));
          }
          final b = plain.takeBytes();
          final take = b.length < curLeft ? b.length : curLeft;
          cur!.add(b.sublist(0, take));
          curLeft -= take;
          plain.add(b.sublist(take));
          if (curLeft == 0) {
            await cur!.close();
            cur = null;
            fileIdx++;
            continue;
          }
          return;
        }
      }

      while (!last) {
        final lenB = raf.readSync(4);
        if (lenB.length < 4) throw const EmanetError('Emanet paketi eksik');
        final len = ByteData.sublistView(lenB).getUint32(0);
        if (len > _kChunk) throw const EmanetError('Emanet paketi bozuk');
        final nonce = raf.readSync(12);
        final ct = raf.readSync(len);
        final mac = raf.readSync(16);
        last = raf.positionSync() >= raf.lengthSync();
        final data = await _aead.decrypt(SecretBox(ct, nonce: nonce, mac: Mac(mac)), secretKey: sk, aad: _aad(id, index, last));
        index++;
        plain.add(data);
        await drain();
      }
      if (cur != null) {
        await cur!.close();
        throw const EmanetError('Emanet paketi eksik');
      }
      return out;
    } on SecretBoxAuthenticationError {
      throw const EmanetError('Emanet açılamadı: anahtar tutmadı');
    } finally {
      raf.closeSync();
    }
  }

  // ------------------------------------------------------------------ sahibi

  /// Yeni emanet kur: kasadaki [items], [peerId] cihazına, [days] gün sonra.
  Future<EmanetOut> create({required String peerId, required String peerName, required List<KasaItem> items, required int days}) async {
    final kasa = Kasa.i;
    if (!kasa.isOpen || kasa.isDecoy) throw const EmanetError('Önce kasayı aç');
    if (items.isEmpty) throw const EmanetError('En az bir dosya seç');
    if (deliver == null) throw const EmanetError('Alıcıya ulaşılamıyor');
    final id = b64u(randomBytes(12));
    final seed = randomBytes(32);
    final kp = await _ed.newKeyPairFromSeed(seed);
    final pub = b64u((await kp.extractPublicKey()).bytes);
    final k = randomBytes(32);
    final s = randomBytes(32);
    final r = Uint8List.fromList([for (var j = 0; j < 32; j++) k[j] ^ s[j]]);
    final token = b64u(randomBytes(18));

    final d = await _root();
    final tmp = Directory('${d.path}${Platform.pathSeparator}gecici-$id')..createSync(recursive: true);
    final bundle = File('${d.path}${Platform.pathSeparator}$id.kem');
    try {
      final files = <(String, String?, String)>[];
      for (final it in items) {
        final p = '${tmp.path}${Platform.pathSeparator}${it.id}';
        await kasa.exportTo(it, p);
        files.add((it.name, it.mime, p));
      }
      await _pack(id, k, files, bundle);
    } finally {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    }
    k.fillRange(0, 32, 0);

    // Sunucuya S ve imza anahtarı
    final body = {'pub': pub, 'share': b64u(s), 'days': days, 'th': await _sha(token)};
    final sig = await _sign(kp, 'emanet-kur|$id|${body['share']}|$days|${body['th']}');
    final (code, _) = await http('POST', '$serverBase/v1/kopru/emanet/$id', jsonEncode({...body, 'sig': sig}));
    s.fillRange(0, 32, 0);
    if (code != 200) {
      try {
        bundle.deleteSync();
      } catch (_) {}
      throw const EmanetError('Sunucuya ulaşılamadı. İnternet bağlantını kontrol et.');
    }
    await _sWrite('emanet_$id', b64u(seed));

    final size = items.fold<int>(0, (a, b) => a + b.size);
    final o = EmanetOut(
        id: id, peerId: peerId, peerName: peerName, count: items.length, size: size, days: days, created: DateTime.now(), lastPing: DateTime.now());
    outs.add(o);
    await _save();
    notifyListeners();

    // Alıcıya: R, jeton ve paket
    final ok = await deliver!(peerId, {
      'id': id,
      'half': b64u(r),
      'token': token,
      'count': items.length,
      'size': size,
      'days': days,
      'server': serverBase,
    }, bundle.path);
    r.fillRange(0, 32, 0);
    o.delivered = ok;
    await _save();
    notifyListeners();
    return o;
  }

  /// "Buradayım": bütün emanetlerin sayacını sıfırla. Kasa açılınca ve soru cevaplanınca çağrılır.
  Future<bool> ping({bool force = false}) async {
    if (outs.isEmpty) return true;
    var allOk = true;
    for (final o in outs) {
      if (!force && DateTime.now().difference(o.lastPing) < const Duration(hours: 12)) continue;
      try {
        final kp = await _keyFor(o.id);
        final ts = _ts;
        final sig = await _sign(kp, 'emanet-burada|${o.id}|$ts');
        final (code, _) = await http('POST', '$serverBase/v1/kopru/emanet/${o.id}/burada', jsonEncode({'ts': ts, 'sig': sig}));
        if (code == 200) {
          o.lastPing = DateTime.now();
          o.askedAt = const [];
        } else {
          allOk = false;
        }
      } catch (_) {
        allOk = false;
      }
    }
    await _save();
    notifyListeners();
    return allOk;
  }

  /// İptal: sunucudaki yarım anahtar silinir, alıcıdaki kopya açılamaz olur.
  Future<bool> cancel(EmanetOut o) async {
    try {
      final kp = await _keyFor(o.id);
      final ts = _ts;
      final sig = await _sign(kp, 'emanet-sil|${o.id}|$ts');
      final (code, _) = await http('DELETE', '$serverBase/v1/kopru/emanet/${o.id}', jsonEncode({'ts': ts, 'sig': sig}));
      if (code != 200 && code != 404) return false;
    } catch (_) {
      return false;
    }
    outs.remove(o);
    await _sDelete('emanet_${o.id}');
    try {
      File('${(await _root()).path}${Platform.pathSeparator}${o.id}.kem').deleteSync();
    } catch (_) {}
    await _save();
    notifyListeners();
    return true;
  }

  /// Sorulması gereken bir soru var mı? (en yakın soru günü geldiyse ve henüz sorulmadıysa)
  EmanetOut? get askDue {
    for (final o in outs) {
      final d = o.daysSincePing;
      for (final a in o.askDays) {
        if (d >= a && !o.askedAt.contains(a)) return o;
      }
    }
    return null;
  }

  /// Zamanlayıcıdan: soru gününe gelindiyse bildirim göster
  Future<void> tick() async {
    final o = askDue;
    if (o != null) {
      final d = o.daysSincePing;
      final left = o.days - d;
      notify?.call(L('Orada mısın?'), L('Kasanı {0} gündür açmadın. {1} gün içinde cevap vermezsen emanetin {2} kişisine açılmaya başlayacak.', [d, left, o.peerName]));
      o.askedAt = [...o.askedAt, ...o.askDays.where((a) => d >= a)];
      await _save();
      notifyListeners();
    }
    await checkIncoming();
  }

  // ------------------------------------------------------------------ alıcı

  /// Karşıdan emanet teklifi geldi (paket dosyası ayrıca gelir)
  Future<void> onOffer(String fromPeerId, String fromName, Map<String, dynamic> m, {Map<String, String>? secretOut}) async {
    final id = m['id']?.toString() ?? '';
    if (!RegExp(r'^[A-Za-z0-9_-]{12,24}$').hasMatch(id) || m['half'] is! String || m['token'] is! String) return;
    ins.removeWhere((x) => x.id == id);
    ins.add(EmanetIn(
      id: id,
      fromName: fromName,
      fromPeerId: fromPeerId,
      count: (m['count'] as num?)?.toInt() ?? 0,
      size: (m['size'] as num?)?.toInt() ?? 0,
      days: (m['days'] as num?)?.toInt() ?? 180,
      server: (m['server'] as String?)?.startsWith('https://') == true ? m['server'] as String : serverBase,
    ));
    await _sWrite('emanetR_$id', jsonEncode({'r': m['half'], 't': m['token']}));
    await _save();
    notifyListeners();
  }

  /// Paket dosyası geldi: uygulamanın klasörüne taşı
  Future<bool> onBundle(String id, String path) async {
    final e = ins.where((x) => x.id == id).firstOrNull;
    if (e == null) {
      try {
        File(path).deleteSync();
      } catch (_) {}
      return false;
    }
    final d = await _root();
    final dest = File('${d.path}${Platform.pathSeparator}gelen-$id.kem');
    if (dest.existsSync()) dest.deleteSync();
    try {
      await File(path).rename(dest.path);
    } catch (_) {
      await File(path).copy(dest.path);
      File(path).deleteSync();
    }
    e.bundle = dest.path;
    await _save();
    notifyListeners();
    return true;
  }

  /// Sunucuya sor: emanetler ne durumda? Açılacak olana ve açılabilene bildirim.
  Future<void> checkIncoming() async {
    var changed = false;
    for (final e in [...ins]) {
      if (e.state == 'acildi' || e.state == 'iptal') continue;
      final sec = await _sRead('emanetR_${e.id}');
      if (sec == null) continue;
      final token = (jsonDecode(sec) as Map)['t'] as String;
      try {
        final (code, body) = await http('GET', '${e.server}/v1/kopru/emanet/${e.id}?t=${Uri.encodeQueryComponent(token)}', null);
        if (code == 404) {
          e.state = 'iptal';
          await _sDelete('emanetR_${e.id}');
          if (e.bundle != null) {
            try {
              File(e.bundle!).deleteSync();
            } catch (_) {}
            e.bundle = null;
          }
          changed = true;
          continue;
        }
        if (code != 200) continue;
        final j = jsonDecode(body) as Map<String, dynamic>;
        final st = j['state']?.toString() ?? 'aktif';
        final ra = (j['releaseAt'] as num?)?.toInt();
        if (st != e.state || (ra != null && e.releaseAt?.millisecondsSinceEpoch != ra)) {
          e.state = st;
          e.releaseAt = ra == null ? null : DateTime.fromMillisecondsSinceEpoch(ra);
          changed = true;
        }
        if (st == 'acik' && j['share'] is String) {
          await _sWrite('emanetS_${e.id}', j['share'] as String);
        }
        if (e.notified != st && (st == 'bekliyor' || st == 'acik')) {
          e.notified = st;
          changed = true;
          notify?.call(
            L('{0} sana bir emanet bıraktı', [e.fromName]),
            st == 'bekliyor' ? L('{0} uzun süredir ortada değil. Emanet 48 saat sonra açılacak.', [e.fromName]) : L('Emanet artık açılabilir.'),
          );
        }
      } catch (_) {}
    }
    if (changed) {
      await _save();
      notifyListeners();
    }
  }

  /// Açılabilir emaneti çöz: dosyaları geçici klasöre yazar, yollarını döner (çağıran kasaya koyar ve siler).
  Future<List<(String name, String? mime, String path)>> openIncoming(EmanetIn e, Directory dest) async {
    if (e.state != 'acik') throw const EmanetError('Emanet henüz açılmadı');
    if (e.bundle == null || !File(e.bundle!).existsSync()) throw const EmanetError('Emanet paketi bu cihazda yok');
    final sec = await _sRead('emanetR_${e.id}');
    final sh = await _sRead('emanetS_${e.id}');
    if (sec == null || sh == null) throw const EmanetError('Emanet anahtarı eksik');
    final r = b64uDecode((jsonDecode(sec) as Map)['r'] as String);
    final s = b64uDecode(sh);
    if (r.length != 32 || s.length != 32) throw const EmanetError('Emanet anahtarı bozuk');
    final k = Uint8List.fromList([for (var j = 0; j < 32; j++) r[j] ^ s[j]]);
    try {
      return await _unpack(e.id, k, File(e.bundle!), dest);
    } finally {
      k.fillRange(0, 32, 0);
    }
  }

  /// Açıldı ve kasaya kondu: paketi ve anahtarları sil
  Future<void> markOpened(EmanetIn e) async {
    e.state = 'acildi';
    if (e.bundle != null) {
      try {
        File(e.bundle!).deleteSync();
      } catch (_) {}
      e.bundle = null;
    }
    await _sDelete('emanetR_${e.id}');
    await _sDelete('emanetS_${e.id}');
    await _save();
    notifyListeners();
  }

  /// Sahibi iptal ettiğini bildirdi
  Future<void> onCancelled(String id) async {
    final e = ins.where((x) => x.id == id).firstOrNull;
    if (e == null) return;
    await checkIncoming();
  }

  /// Bütün emanet verisini sil (uzaktan silme)
  Future<void> wipe() async {
    for (final o in outs) {
      await _sDelete('emanet_${o.id}');
    }
    for (final e in ins) {
      await _sDelete('emanetR_${e.id}');
      await _sDelete('emanetS_${e.id}');
    }
    outs.clear();
    ins.clear();
    try {
      final d = await _root();
      if (d.existsSync()) d.deleteSync(recursive: true);
    } catch (_) {}
    _dir = null;
    notifyListeners();
  }
}
