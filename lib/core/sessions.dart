part of 'node.dart';

// ============================================================ kuantuma dayanıklı oturumlar (1.0)
//
// Eşleşmiş iki cihaz arasındaki her ileti ve dosya, o bağlantı için kurulan geçici bir oturum
// anahtarıyla şifrelenir (crypto.dart → Hybrid). Akış:
//
//   A → B  'hs'  {sid, X25519 açık anahtarı, ML-KEM-1024 açık anahtarı, HQC-5 açık anahtarı, pq?}
//                (eşleşme anahtarıyla şifreli: yalnız eşleşilen cihaz açabilir)
//   B → A        {X25519 açık anahtarı, ML-KEM şifreli metni, HQC şifreli metni, anahtar onayı, pq?}
//
// Oturum anahtarı = HKDF(üç ortak sır, tuz = eşleşme anahtarı + kalıcı sır, bilgi = el sıkışmanın özeti).
// "Kalıcı sır" (Peer.pq) ilk oturumda üçlü sırdan türetilir ve sonraki her oturuma katılır. Böylece
// 1.0'dan önce yalnız X25519 ile kurulmuş eşleşmeler de, QR'ı yeniden okutmadan kuantuma dayanıklı hâle gelir.
// İki taraf da bu sırrı kullandıktan sonra (Peer.pqOk) sırsız oturum kabul edilmez.
//
// Kalıcı sırrı yalnız kimliği küçük olan cihazın başlattığı el sıkışma kurar; iki cihaz aynı anda
// el sıkışırsa iki farklı sır oluşmasın diye.
//
// Eski sürümden gelen (oturumsuz) iletiler reddedilir: karşı cihaz güncellenene kadar konuşulmaz.

/// Oturum ömrü: bundan eskiyse yeni oturum kurulur.
const _kSessionLife = Duration(hours: 1);

/// Eski oturum, yoldaki aktarımlar bitebilsin diye biraz daha tutulur; sonra silinir.
const _kSessionKeep = Duration(minutes: 90);

/// Karşı cihaz kapalıyken sunucuda bekleyebilen iletiler (bekleyen anahtarıyla).
const _storeTypes = {'text', 'unpair', 'rfile'};

final _handshakes = <String, Future<SessionKey?>>{};
final _storeKeys = <String, SessionKey>{};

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
      if (old) v.bytes.fillRange(0, v.bytes.length, 0);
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
    final f = _doHandshake(p).whenComplete(() => _handshakes.remove(p.id));
    _handshakes[p.id] = f;
    return f;
  }

  Future<SessionKey?> _doHandshake(Peer p, {bool withoutPq = false}) async {
    final HybridStart st;
    try {
      st = await Hybrid.start();
    } on PqUnavailable catch (e) {
      debugPrint('$e');
      _setLinkProblem(p, 'kutuphane');
      return null;
    }
    final myPq = withoutPq ? null : p.pq;
    final myPqId = myPq == null ? null : await pqIdOf(myPq);
    final r = await _sendWith(p, {'t': 'hs', ...st.offer(), if (myPqId != null) 'pq': myPqId}, p.key,
        replyTimeout: const Duration(seconds: 20));
    if (r == null) {
      st.wipe();
      return null; // ulaşılamadı
    }
    if (r['x'] == null) {
      st.wipe();
      if (r['error'] == 'pq') {
        // Kalıcı sır tutmadı. Henüz iki tarafça onaylanmadıysa sırsız yeniden dene.
        if (!p.pqOk && !withoutPq && myPq != null) return _doHandshake(p, withoutPq: true);
        _setLinkProblem(p, 'eslesme');
        return null;
      }
      // 'hs'yi tanımayan eski sürüm (yanıtta oturum bilgisi yok)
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
    } catch (_) {
      return null;
    }
    if (used == null && myId.compareTo(p.id) < 0) {
      // Kalıcı sırrı ilk kez kur (karşı taraf da aynısını hesapladı ve sakladı)
      p.pq = res.pqSecret;
      p.pqOk = true;
      _storeKeys.remove(p.id);
      await _savePeers();
    } else if (used != null && !p.pqOk) {
      p.pqOk = true; // karşı taraf bu sırrı kullandı: ikimizde de var
      await _savePeers();
    } else {
      res.pqSecret.fillRange(0, res.pqSecret.length, 0);
    }
    _addSession(p, res.session);
    _setLinkProblem(p, null);
    p.outdatedVersion = null;
    return res.session;
  }

  /// Karşı tarafın el sıkışma teklifine yanıt (eşleşme anahtarıyla gelir, öyle döner).
  Future<Map<String, dynamic>> _onHandshake(Peer p, Map<String, dynamic> m) async {
    final offered = m['pq']?.toString();
    Uint8List? used;
    final mine = p.pq;
    if (offered != null) {
      if (mine == null || await pqIdOf(mine) != offered) return {'error': 'pq'};
      used = mine;
      if (!p.pqOk) {
        p.pqOk = true;
        await _savePeers();
      }
    } else if (p.pqOk) {
      return {'error': 'pq'}; // sırsız oturum artık kabul edilmez
    }
    final (Map<String, dynamic>, HybridResult) out;
    try {
      out = await Hybrid.respond(m, salt: sessionSalt(p.key, used), initiatorId: p.id, responderId: myId);
    } on PqUnavailable catch (e) {
      debugPrint('$e');
      _setLinkProblem(p, 'kutuphane');
      return {'error': 'kutuphane'};
    }
    final (reply, res) = out;
    if (used == null && p.id.compareTo(myId) < 0) {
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
    }
    return {...reply, if (used != null) 'pq': offered};
  }

  /// Gelen iletiyi açar. Eşleşmiş cihazlarda yalnız oturum (ya da bekleyen) anahtarı kabul edilir;
  /// eşleşme anahtarıyla yalnız el sıkışma gelebilir.
  Future<_Opened> _openMsg(Peer p, List<int> data) async {
    final key = await _keyFor(p, data);
    return _Opened(await key.openJson(data), key);
  }

  /// Dosya parçası gibi ham veriyi açar (aynı kurallar).
  Future<Uint8List> _openData(Peer p, List<int> data, {List<int> aad = const <int>[]}) async {
    final key = await _keyFor(p, data);
    if (_paired(p) && key is! SessionKey) throw const FormatException('Oturumsuz veri');
    return key.open(data, aad: aad);
  }

  Future<PairKey> _keyFor(Peer p, List<int> data) async {
    final sid = SessionKey.sessionIdOf(data);
    if (sid == null) return p.key;
    if (sid == b64u(utf8.encode('bekleyen'))) {
      final k = await _storeKey(p);
      if (k == null) throw const _StaleSession();
      return k;
    }
    final s = p.sessions[sid];
    if (s == null) throw const _StaleSession();
    return s;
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
