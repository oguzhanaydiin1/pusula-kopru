part of 'node.dart';

// ============================================================ kuantuma dayanıklı oturumlar (1.1)
//
// Eşleşmiş iki cihaz arasındaki her ileti ve dosya, o bağlantı için kurulan geçici bir oturum
// anahtarıyla iki kat şifrelenir (crypto.dart → Hybrid, SessionKey: ChaCha20-Poly1305 + AES-256-GCM). Akış:
//
//   A → B  'hs'  {sid, X25519, ML-KEM-1024, FrodoKEM-1344, HQC-5 açık anahtarları, pq?}
//                (eşleşme anahtarıyla şifreli: yalnız eşleşilen cihaz açabilir)
//   B → A        {X25519 açık anahtarı, ML-KEM, FrodoKEM ve HQC şifreli metinleri, anahtar onayı, pq?}
//
// Oturum anahtarı = HKDF(dört ortak sır, tuz = eşleşme anahtarı + kalıcı sır, bilgi = el sıkışmanın özeti).
// "Kalıcı sır" (Peer.pq) ilk oturumda dörtlü sırdan türetilir ve sonraki her oturuma katılır. Böylece
// 1.0'dan önce yalnız X25519 ile kurulmuş eşleşmeler de, QR'ı yeniden okutmadan kuantuma dayanıklı hâle gelir.
// İki taraf da bu sırrı kullandıktan sonra (Peer.pqOk) sırsız oturum kabul edilmez.
//
// Kalıcı sırrı yalnız kimliği küçük olan cihazın başlattığı el sıkışma kurar; iki cihaz aynı anda
// el sıkışırsa iki farklı sır oluşmasın diye.
//
// Classic McEliece (1.1): kalıcı sır kurulduktan sonra, iki cihaz aynı Wi-Fi'deyken bir kez:
//   A (küçük kimlikli) → B  'mck'  {McEliece açık anahtarı (~1 MB), mevcut kalıcı sırrın kimliği}  (oturumla şifreli)
//   B → A                          {McEliece şifreli metni, yeni sırrın onayı}
//   yeni kalıcı sır = HKDF(McEliece ortak sırrı, tuz = eski kalıcı sır, ...)   (crypto.dart → McElieceMix)
// B yeni sırrı, A onu bir el sıkışmada kullanana kadar "beklemede" tutar (Peer.pqOk = false); A yarıda
// kaldıysa ve eski sırla gelirse B eskisine döner ve McEliece daha sonra yeniden denenir.
//
// Eski sürümden gelen (oturumsuz ya da FrodoKEM'siz) iletiler reddedilir: karşı cihaz güncellenene kadar
// konuşulmaz.

/// Oturum ömrü: bundan eskiyse yeni oturum kurulur.
const _kSessionLife = Duration(hours: 1);

/// Eski oturum, yoldaki aktarımlar bitebilsin diye biraz daha tutulur; sonra silinir.
const _kSessionKeep = Duration(minutes: 90);

/// McEliece'ten önceki kalıcı sır bu kadar tutulur (sunucuda en fazla 24 saat bekleyen iletiler açılabilsin).
const _kPqOldKeep = Duration(hours: 48);

/// McEliece güçlendirmesi olmazsa yeniden denemeden önce beklenecek süre.
const _kMcRetry = Duration(minutes: 10);

/// Karşı cihaz kapalıyken sunucuda bekleyebilen iletiler (bekleyen anahtarıyla).
const _storeTypes = {'text', 'unpair', 'rfile'};

final _handshakes = <String, Future<SessionKey?>>{};
final _storeKeys = <String, SessionKey>{};
final _mcRunning = <String>{};
final _mcFailedAt = <String, DateTime>{};

/// Açılmış ileti ve hangi anahtarla açıldığı (yanıt aynı anahtarla şifrelenir).
class _Opened {
  _Opened(this.m, this.key);
  final Map<String, dynamic> m;
  final PairKey key;
  bool get viaSession => key is SessionKey && !_isStore(key);
  bool get viaStore => _isStore(key);
  static bool _isStore(PairKey k) => k is SessionKey && k.sid == b64u(utf8.encode('bekleyen'));
}

/// Bilinmeyen oturum (karşı taraf yeniden başlamış ya da oturum süresi dolmuş).
class _StaleSession implements Exception {
  const _StaleSession();
}

extension KopruSessions on Kopru {
  /// Kayıtlı eşleşme mi (kodla/yakındakilerle kurulan tek seferlik bağlantılar değil)?
  bool _paired(Peer p) => peers.any((x) => x.id == p.id);

  Future<SessionKey?> _storeKey(Peer p) async {
    final pq = p.pq;
    if (!p.pqOk || pq == null) return null;
    return _storeKeys[p.id] ??= await storeKeyFor(p.key, pq);
  }

  void _addSession(Peer p, SessionKey s) {
    final now = DateTime.now();
    p.sessions.removeWhere((_, v) {
      final old = now.difference(v.created) > _kSessionKeep;
      if (old) v.wipe();
      return old;
    });
    p.sessions[s.sid] = s;
    final cur = p.sendSession;
    if (cur == null || !s.created.isBefore(cur.created)) p.sendSession = s;
  }

  void _forgetSession(Peer p, SessionKey s) {
    p.sessions.remove(s.sid);
    if (identical(p.sendSession, s)) p.sendSession = null;
  }

  void _setLinkProblem(Peer p, String? problem) {
    p.hsFailedAt = problem == null ? null : DateTime.now();
    if (p.linkProblem == problem) return;
    p.linkProblem = problem;
    _touch();
  }

  /// İleti/dosya şifrelemek için anahtar. Canlı oturum yoksa el sıkışır.
  /// [queued]: karşı taraf kapalıysa sunucuda bekleyecek (o zaman bekleyen anahtarı).
  Future<PairKey?> _wireKey(Peer p, {bool queued = false}) async {
    if (!_paired(p)) return p.key; // kodla ya da yakındakilerle tek seferlik bağlantı: kendi anahtarı
    final s = p.sendSession;
    if (s != null && DateTime.now().difference(s.created) < _kSessionLife) return s;
    if (queued && !p.online) return await _storeKey(p);
    final failed = p.hsFailedAt;
    if (p.linkProblem != null && failed != null && DateTime.now().difference(failed) < const Duration(seconds: 30)) {
      return queued ? await _storeKey(p) : null; // az önce olmadı (ör. eski sürüm): her iletide yeniden deneme
    }
    final n = await _handshake(p);
    if (n != null) return n;
    if (queued) return await _storeKey(p);
    return null;
  }

  Future<SessionKey?> _handshake(Peer p) {
    final running = _handshakes[p.id];
    if (running != null) return running;
    // Dikkat: geri çağırma bir şey döndürmemeli. remove() bu Future'ın kendisini döndürür;
    // whenComplete onu beklerse Future hiç tamamlanmaz (1.0'daki hata).
    final f = _doHandshake(p).whenComplete(() {
      _handshakes.remove(p.id);
    });
    _handshakes[p.id] = f;
    return f;
  }

  /// [withoutPq]: kalıcı sırsız dene (sır henüz iki tarafça onaylanmadıysa).
  /// [withOldPq]: McEliece'ten önceki sırla dene (yeni sır karşı tarafa ulaşmadıysa geri dönüş).
  Future<SessionKey?> _doHandshake(Peer p, {bool withoutPq = false, bool withOldPq = false}) async {
    final HybridStart st;
    try {
      st = await Hybrid.start();
    } on PqUnavailable catch (e) {
      debugPrint('$e');
      _setLinkProblem(p, 'kutuphane');
      return null;
    }
    final myPq = withoutPq ? null : (withOldPq ? p.pqOldValid : p.pq);
    final myPqId = myPq == null ? null : await pqIdOf(myPq);
    final r = await _sendWith(p, {'t': 'hs', ...st.offer(), 'v': appVersion, if (myPqId != null) 'pq': myPqId}, p.key,
        replyTimeout: const Duration(seconds: 20));
    if (r == null) {
      st.wipe();
      return null; // ulaşılamadı
    }
    if (r['x'] == null) {
      st.wipe();
      if (r['error'] == 'pq') {
        // Kalıcı sır tutmadı. Yeni (McEliece'li) sır henüz onaylanmadıysa önce eskisiyle,
        // hiç onaylanmamış bir sırsa sırsız yeniden dene.
        if (!p.pqOk && !withoutPq && !withOldPq && p.pqOldValid != null) return _doHandshake(p, withOldPq: true);
        if (!p.pqOk && !withoutPq && myPq != null && p.pqOldValid == null) return _doHandshake(p, withoutPq: true);
        _setLinkProblem(p, 'eslesme');
        return null;
      }
      // 'hs'yi tanımayan ya da FrodoKEM'siz (1.1 öncesi) sürüm
      p.outdatedVersion = r['v']?.toString() ?? '';
      _setLinkProblem(p, 'surum');
      return null;
    }
    final usedId = r['pq']?.toString();
    final Uint8List? used;
    if (usedId != null) {
      if (usedId != myPqId) {
        st.wipe();
        return null;
      }
      used = myPq;
    } else {
      if (p.pqOk) {
        // Sırrı ikimiz de biliyorken sırsız oturum: eski yola düşürme girişimi olabilir.
        st.wipe();
        _setLinkProblem(p, 'eslesme');
        return null;
      }
      used = null;
    }
    final HybridResult res;
    try {
      res = await Hybrid.finish(st, r, salt: sessionSalt(p.key, used), initiatorId: myId, responderId: p.id);
    } on OldPeerVersion {
      p.outdatedVersion = r['v']?.toString() ?? '';
      _setLinkProblem(p, 'surum');
      return null;
    } catch (_) {
      return null;
    }
    if (withOldPq && used != null) {
      // Karşı taraf yeni sırrı almamış: eskisine dön, McEliece sonra yeniden denenir
      p.pq = used;
      p.pqOk = true;
      p.mc = false;
      p.pqOld = null;
      p.pqOldUntil = null;
      _storeKeys.remove(p.id);
      res.pqSecret.fillRange(0, res.pqSecret.length, 0);
      await _savePeers();
    } else if (used == null && myId.compareTo(p.id) < 0) {
      // Kalıcı sırrı ilk kez kur (karşı taraf da aynısını hesapladı ve sakladı)
      p.pq = res.pqSecret;
      p.pqOk = true;
      _storeKeys.remove(p.id);
      await _savePeers();
    } else if (used != null && !p.pqOk) {
      p.pqOk = true; // karşı taraf bu sırrı kullandı: ikimizde de var
      await _savePeers();
      res.pqSecret.fillRange(0, res.pqSecret.length, 0);
    } else {
      res.pqSecret.fillRange(0, res.pqSecret.length, 0);
    }
    _addSession(p, res.session);
    _setLinkProblem(p, null);
    p.outdatedVersion = null;
    _maybeMcUpgrade(p);
    return res.session;
  }

  /// Karşı tarafın el sıkışma teklifine yanıt (eşleşme anahtarıyla gelir, öyle döner).
  Future<Map<String, dynamic>> _onHandshake(Peer p, Map<String, dynamic> m) async {
    final offered = m['pq']?.toString();
    Uint8List? used;
    final mine = p.pq;
    var rollback = false;
    if (offered != null) {
      final old = p.pqOldValid;
      if (mine != null && await pqIdOf(mine) == offered) {
        used = mine;
      } else if (!p.pqOk && old != null && await pqIdOf(old) == offered) {
        // Yeni (McEliece'li) sır karşıya ulaşmamış; eskisiyle geldi
        used = old;
        rollback = true;
      } else {
        return {'error': 'pq', 'v': appVersion};
      }
    } else if (p.pqOk) {
      return {'error': 'pq', 'v': appVersion}; // sırsız oturum artık kabul edilmez
    }
    final (Map<String, dynamic>, HybridResult) out;
    try {
      out = await Hybrid.respond(m, salt: sessionSalt(p.key, used), initiatorId: p.id, responderId: myId);
    } on OldPeerVersion {
      p.outdatedVersion = m['v']?.toString() ?? '';
      _setLinkProblem(p, 'surum');
      return {'error': 'surum', 'v': appVersion};
    } on PqUnavailable catch (e) {
      debugPrint('$e');
      _setLinkProblem(p, 'kutuphane');
      return {'error': 'kutuphane', 'v': appVersion};
    }
    final (reply, res) = out;
    if (rollback) {
      p.pq = used;
      p.pqOk = true;
      p.mc = false;
      p.pqOld = null;
      p.pqOldUntil = null;
      _storeKeys.remove(p.id);
      res.pqSecret.fillRange(0, res.pqSecret.length, 0);
      await _savePeers();
    } else if (used != null && !p.pqOk) {
      p.pqOk = true;
      res.pqSecret.fillRange(0, res.pqSecret.length, 0);
      await _savePeers();
    } else if (used == null && p.id.compareTo(myId) < 0) {
      // Başlatan küçük kimlikli: kalıcı sırrı o kuruyor. Bizde onaylanana kadar beklemede.
      p.pq = res.pqSecret;
      p.pqOk = false;
      _storeKeys.remove(p.id);
      await _savePeers();
    } else {
      res.pqSecret.fillRange(0, res.pqSecret.length, 0);
    }
    _addSession(p, res.session);
    _setLinkProblem(p, null);
    p.outdatedVersion = null;
    // Kalıcı sır henüz yoksa ve onu kurma sırası bizdeyse hemen bir el sıkışma da biz başlatalım
    if (p.pq == null && myId.compareTo(p.id) < 0) {
      Future.delayed(const Duration(seconds: 1), () {
        p.sendSession = null;
        _handshake(p);
      });
    } else {
      _maybeMcUpgrade(p);
    }
    return {...reply, 'v': appVersion, if (used != null) 'pq': offered};
  }

  // ------------------------------------------------------------ Classic McEliece (1.1)

  /// Kalıcı sır henüz McEliece ile güçlendirilmediyse ve sıra bizdeyse (küçük kimlik), aynı Wi-Fi'deyken başlat.
  void _maybeMcUpgrade(Peer p) {
    if (p.mc || !p.pqOk || p.pq == null || !_paired(p)) return;
    if (myId.compareTo(p.id) >= 0 || _mcRunning.contains(p.id)) return;
    final failed = _mcFailedAt[p.id];
    if (failed != null && DateTime.now().difference(failed) < _kMcRetry) return;
    Future.delayed(const Duration(seconds: 2), () => _mcUpgrade(p));
  }

  Future<void> _mcUpgrade(Peer p) async {
    if (p.mc || !p.pqOk || p.pq == null || !p.lanOnline || !_mcRunning.add(p.id)) return;
    Uint8List? sk;
    try {
      final oldPq = p.pq!;
      final (pk, secret) = await Oqs.kemKeypairAsync(kMcEliece);
      sk = secret;
      final key = await _wireKey(p);
      if (key is! SessionKey || !identical(p.pq, oldPq)) throw StateError('oturum yok');
      final r = await _sendWith(p, {'t': 'mck', 'pk': b64u(pk), 'pq': await pqIdOf(oldPq)}, key,
          replyTimeout: const Duration(seconds: 60), lanOnly: true);
      final ctS = r?['ct']?.toString(), cfS = r?['cf']?.toString();
      if (ctS == null || cfS == null) throw StateError('McEliece yanıtı yok: ${r?['error']}');
      final ct = unb64u(ctS);
      final ss = await Oqs.kemDecapsAsync(kMcEliece, ct, secret);
      final newPq = await McElieceMix.mix(oldPq, ss, pk, ct);
      ss.fillRange(0, ss.length, 0);
      if (!sameBytes(await McElieceMix.confirm(newPq), unb64u(cfS))) throw StateError('McEliece onayı tutmadı');
      if (!identical(p.pq, oldPq)) throw StateError('kalıcı sır bu arada değişti');
      p.pqOld = oldPq;
      p.pqOldUntil = DateTime.now().add(_kPqOldKeep);
      p.pq = newPq;
      p.pqOk = true;
      p.mc = true;
      _storeKeys.remove(p.id);
      await _savePeers();
      _mcFailedAt.remove(p.id);
      // Yeni sırla hemen bir oturum kur: karşı taraf da böylece onaylar
      p.sendSession = null;
      await _handshake(p);
    } catch (e) {
      debugPrint('McEliece: $e');
      _mcFailedAt[p.id] = DateTime.now();
    } finally {
      if (sk != null) sk.fillRange(0, sk.length, 0);
      _mcRunning.remove(p.id);
    }
  }

  /// Karşı tarafın McEliece açık anahtarı: kapsüller, kalıcı sırrı güçlendirir (onaylanana kadar beklemede).
  Future<Map<String, dynamic>> _onMcEliece(Peer p, Map<String, dynamic> m) async {
    final pkS = m['pk']?.toString(), id = m['pq']?.toString();
    if (pkS == null || id == null) return {'error': 'bozuk'};
    final cur = p.pq, old = p.pqOldValid;
    final Uint8List base;
    if (cur != null && await pqIdOf(cur) == id) {
      base = cur;
    } else if (!p.pqOk && old != null && await pqIdOf(old) == id) {
      base = old; // önceki deneme yarıda kalmış: eski sırdan yeniden
    } else {
      return {'error': 'pq'};
    }
    final pk = unb64u(pkS);
    final (Uint8List, Uint8List) enc;
    try {
      enc = await Oqs.kemEncapsAsync(kMcEliece, pk);
    } on PqUnavailable {
      return {'error': 'kutuphane'};
    } catch (_) {
      return {'error': 'bozuk'};
    }
    final (ct, ss) = enc;
    final newPq = await McElieceMix.mix(base, ss, pk, ct);
    ss.fillRange(0, ss.length, 0);
    p.pqOld = base;
    p.pqOldUntil = DateTime.now().add(_kPqOldKeep);
    p.pq = newPq;
    p.pqOk = false; // karşı taraf yeni sırla gelene kadar beklemede
    p.mc = true;
    _storeKeys.remove(p.id);
    await _savePeers();
    return {'ct': b64u(ct), 'cf': b64u(await McElieceMix.confirm(newPq))};
  }

  // ------------------------------------------------------------ gelen veriyi açma

  /// Gelen iletiyi açar. Eşleşmiş cihazlarda yalnız oturum (ya da bekleyen) anahtarı kabul edilir;
  /// eşleşme anahtarıyla yalnız el sıkışma gelebilir.
  Future<_Opened> _openMsg(Peer p, List<int> data) async {
    Object? err;
    for (final key in await _keysFor(p, data)) {
      try {
        return _Opened(await key.openJson(data), key);
      } catch (e) {
        err = e;
      }
    }
    throw err ?? const FormatException('Açılamadı');
  }

  /// Dosya parçası gibi ham veriyi açar (aynı kurallar).
  Future<Uint8List> _openData(Peer p, List<int> data, {List<int> aad = const <int>[]}) async {
    final keys = await _keysFor(p, data);
    if (_paired(p) && keys.first is! SessionKey) throw const FormatException('Oturumsuz veri');
    Object? err;
    for (final key in keys) {
      try {
        return await key.openChunk(data, aad: aad);
      } catch (e) {
        err = e;
      }
    }
    throw err ?? const FormatException('Açılamadı');
  }

  /// Veriyi açabilecek anahtarlar, denenme sırasıyla. Bekleyen iletilerde McEliece'ten önceki
  /// sırrın anahtarı da (kısa süre) denenir.
  Future<List<PairKey>> _keysFor(Peer p, List<int> data) async {
    final sid = SessionKey.sessionIdOf(data);
    if (sid == null) return [p.key];
    if (sid == b64u(utf8.encode('bekleyen'))) {
      final keys = <PairKey>[];
      final k = await _storeKey(p);
      if (k != null) keys.add(k);
      final pending = p.pq;
      if (!p.pqOk && pending != null) keys.add(await storeKeyFor(p.key, pending));
      final old = p.pqOldValid;
      if (old != null) keys.add(await storeKeyFor(p.key, old));
      if (keys.isEmpty) throw const _StaleSession();
      return keys;
    }
    final s = p.sessions[sid];
    if (s == null) throw const _StaleSession();
    return [s];
  }

  /// Eşleşmiş cihazdan gelen bu ileti kabul edilmeli mi? null: evet; yoksa hata kodu.
  String? _refuse(Peer p, _Opened o) {
    if (!_paired(p)) return null;
    final t = o.m['t']?.toString();
    if (o.viaSession) return null;
    if (o.viaStore) return _storeTypes.contains(t) ? null : 'oturum';
    if (t == 'hs') return null;
    // Oturumsuz, eşleşme anahtarıyla gelen sıradan ileti: 1.0 öncesi sürüm
    p.outdatedVersion = o.m['v']?.toString() ?? '';
    _setLinkProblem(p, 'surum');
    return 'surum';
  }

  /// Oturum anahtarlarını bellekten siler (uygulama arka plana geçerken ya da eşleşme kaldırılırken).
  void _wipeSessions() {
    for (final p in peers) {
      p.dropSessions();
    }
    _storeKeys.clear();
  }
}
