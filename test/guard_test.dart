// 1.1.1 güvenlik düzeltmelerinin testleri (bkz. "Pusula Köprü 1.1: güvenlik denetimi").
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pusula_kopru/core/crypto.dart';
import 'package:pusula_kopru/core/guard.dart';

Future<List<int>> codeClientMessage(String code) async => (await phoneSpake(code)).message;

/// Saldırganın kayıt üzerinden bir aday kodu denemesi: kendi yeni SPAKE2'siyle bilgisayarın onayını tutturabilir mi?
Future<bool> replayCheck(String code, Map<String, dynamic> reply) async {
  final p = await phoneSpake(code);
  final r = await p.finish(unb64u(reply['spake'] as String));
  return r.verify(unb64u(reply['confirm'] as String));
}

/// Telefonun /v1/pair/code isteğini doğrudan bilgisayarın kapısına götürür.
Future<Map<String, dynamic>> Function(Map<String, dynamic>) direct(CodeGate g) => (body) => g.start(body);

void main() {
  // ------------------------------------------------ bulgu 1 ve 2: kodla eşleştirme
  group('kodla eşleştirme (SPAKE2)', () {
    test('doğru kod: iki taraf aynı anahtarı bulur', () async {
      final g = CodeGate('482913');
      final (key, extra) = await codeClient('482913', direct(g));
      final pcKey = g.finish(extra['sid'] as String, extra['confirm'] as String);
      expect(pcKey != null && sameBytes(pcKey, key), isTrue);
      expect(key.length, 32);
    });

    test('yanlış kod: telefon anlar, bilgisayar anahtar vermez', () async {
      final g = CodeGate('482913');
      await expectLater(codeClient('482914', direct(g)), throwsA(isA<CodeWrong>()));
    });

    test('araya giren, kodu tahmin etmeden bilgisayarın onayını geçemez', () async {
      final g = CodeGate('482913');
      // Saldırgan telefon gibi davranıp yanlış bir onayla sonuçlandırmayı dener
      final r = await g.start({'spake': b64u((await codeClientMessage('000000')))});
      expect(g.finish(r['sid'] as String, b64u(List.filled(32, 7))), isNull);
    });

    test('kaydedilen konuşmadan kod çevrim dışı denenemez', () async {
      // Saldırgan yanlış kodla bir kez dener ve bilgisayarın yanıtını kaydeder. Eski sürümde bu kayıt
      // 0,65 saniyede kodu veriyordu. Şimdi her aday kod için onay tutmaz, doğru kod için bile.
      const code = '482913';
      final g = CodeGate(code);
      final sent = await codeClientMessage('111111');
      final reply = await g.start({'spake': b64u(sent)});
      var matches = 0;
      for (final c in ['000000', '111111', '482912', code, '999999']) {
        if (await replayCheck(c, reply)) matches++;
      }
      expect(matches, 0);
    });

    test('10 denemeden sonra kilitlenir, doğru kod bile kabul edilmez', () async {
      final g = CodeGate('482913');
      for (var i = 0; i < kMaxCodeTries; i++) {
        await expectLater(codeClient('00000$i', direct(g)), throwsA(isA<CodeWrong>()));
      }
      await expectLater(codeClient('482913', direct(g)), throwsA(isA<GateError>()));
      expect(g.locked, isTrue);
    });

    test('aynı deneme ikinci kez kullanılamaz', () async {
      final g = CodeGate('482913');
      final (_, extra) = await codeClient('482913', direct(g));
      expect(g.finish(extra['sid'] as String, extra['confirm'] as String), isNotNull);
      expect(g.finish(extra['sid'] as String, extra['confirm'] as String), isNull);
    });

    test('yarım kalan denemeler birikmez, en eskisi düşer', () async {
      final g = CodeGate('482913');
      final first = await g.start({'spake': b64u(await codeClientMessage('123456'))});
      for (var i = 0; i < 4; i++) {
        await g.start({'spake': b64u(await codeClientMessage('123456'))});
      }
      expect(g.finish(first['sid'] as String, b64u(List.filled(32, 0))), isNull);
      expect(g.tries, 5);
    });

    test('bozuk ileti reddedilir', () async {
      final g = CodeGate('482913');
      await expectLater(g.start({'spake': b64u(List.filled(65, 4))}), throwsA(isA<GateError>()));
      await expectLater(g.start({'spake': 'abc'}), throwsA(isA<GateError>()));
    });
  });

  // ------------------------------------------------ bulgu 4 ve 11: bekleyen iletiler, yeniden oynatma
  group('ileti tazeliği', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    Map<String, dynamic> msg(Duration age, [String? n]) => {'ts': now - age.inMilliseconds, 'n': n ?? b64u(randomBytes(12))};

    test('anlık ileti: 15 dakikaya kadar', () {
      final g = NonceGuard();
      expect(g.fresh(msg(const Duration(minutes: 14)), nowMs: now), isTrue);
      expect(g.fresh(msg(const Duration(minutes: 16)), nowMs: now), isFalse);
    });

    test('sunucuda bekleyen metin: 3 güne kadar teslim edilir', () {
      final g = NonceGuard();
      expect(g.fresh(msg(const Duration(hours: 2)), isQueued: true, nowMs: now), isTrue);
      expect(g.fresh(msg(const Duration(days: 2, hours: 23)), isQueued: true, nowMs: now), isTrue);
      expect(g.fresh(msg(const Duration(days: 3, hours: 1)), isQueued: true, nowMs: now), isFalse);
    });

    test('gelecekten gelen ileti reddedilir', () {
      expect(NonceGuard().fresh(msg(const Duration(minutes: -20)), isQueued: true, nowMs: now), isFalse);
    });

    test('aynı ileti ikinci kez reddedilir', () {
      final g = NonceGuard();
      final m = msg(const Duration(minutes: 1));
      expect(g.fresh(m, nowMs: now), isTrue);
      expect(g.fresh(m, nowMs: now), isFalse);
      expect(g.fresh(m, isQueued: true, nowMs: now), isFalse);
    });

    test('uygulama yeniden başlasa da bekleyen ileti ikinci kez kabul edilmez', () {
      final a = NonceGuard();
      final m = msg(const Duration(hours: 5));
      expect(a.fresh(m, isQueued: true), isTrue);
      final b = NonceGuard()..load(a.save()); // yeniden başladı
      expect(b.fresh(m, isQueued: true), isFalse);
    });

    test('kimliksiz ya da çok uzun kimlikli ileti reddedilir', () {
      final g = NonceGuard();
      expect(g.fresh({'ts': now}, nowMs: now), isFalse);
      expect(g.fresh({'ts': now, 'n': 'x' * 65}, nowMs: now), isFalse);
    });
  });

  // ------------------------------------------------ bulgu 5 ve 6: dosya adları ve kimlikleri
  group('dosya adları', () {
    test('yön değiştiren karakterle uzantı gizlenemez', () {
      expect(safeName('fatura\u202Efdp.exe'), 'faturafdp.exe');
      expect(safeName('resim\u2067gpj.scr'), 'resimgpj.scr');
      expect(safeName('a\u200Bb\uFEFF.txt'), 'ab.txt');
    });

    test('yol ve yasak karakterler', () {
      expect(safeName('../../Windows/win.ini'), '.._.._Windows_win.ini');
      expect(safeName('a:b*c?.txt'), 'a_b_c_.txt');
      expect(safeName('..'), 'dosya');
    });

    test('sondaki nokta/boşluk ve Windows\'un ayırdığı adlar', () {
      expect(safeName('belge.pdf. . '), 'belge.pdf');
      expect(safeName('CON'), '_CON');
      expect(safeName('nul.txt'), '_nul.txt');
      expect(safeName('com1.log'), '_com1.log');
      expect(safeName('console.txt'), 'console.txt');
    });

    test('aktarım kimliği yalnız güvenli karakterler', () {
      expect(guardValidId(b64u(randomBytes(9))), isTrue);
      expect(guardValidId('../../x'), isFalse);
      expect(guardValidId('a\\b'), isFalse);
      expect(guardValidId(''), isFalse);
      expect(guardValidId('a' * 65), isFalse);
    });

    test('cihaz adındaki görünmez karakterler silinir', () {
      expect(cleanLabel('Oğuzhan\u202E-PC\u200B'), 'Oğuzhan-PC');
    });
  });

  // ------------------------------------------------ bulgu 7: web sayfaları
  test('tarayıcıdan gelen istekler tanınır, Köprü\'nün kendi istekleri geçer', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final blocked = fromBrowser(req.headers, req.method);
      await req.drain<void>();
      req.response.statusCode = blocked ? 403 : 200;
      await req.response.close();
    });
    final c = HttpClient();
    Future<int> send(String method, Map<String, String> h) async {
      final r = await c.openUrl(method, Uri.parse('http://127.0.0.1:${server.port}/v1/near/offer'));
      h.forEach(r.headers.set);
      if (method == 'POST') r.write('{}');
      final res = await r.close();
      await res.drain<void>();
      return res.statusCode;
    }

    expect(await send('POST', {'content-type': 'application/json'}), 200);
    expect(await send('POST', {'content-type': 'application/octet-stream'}), 200);
    expect(await send('GET', {}), 200);
    expect(await send('POST', {'content-type': 'text/plain'}), 403); // form/fetch "basit istek"
    expect(await send('POST', {'content-type': 'application/x-www-form-urlencoded'}), 403);
    expect(await send('POST', {'content-type': 'application/json', 'origin': 'https://kotu.example'}), 403);
    expect(await send('GET', {'sec-fetch-site': 'cross-site', 'sec-fetch-mode': 'no-cors'}), 403);
    expect(await send('PUT', {'content-type': 'application/json'}), 403);
    c.close(force: true);
    await server.close(force: true);
  });

  // ------------------------------------------------ bulgu 9: yazdırma
  test('yalnız belge ve resimler yazdırılır', () {
    for (final n in ['a.pdf', 'b.DOCX', 'c.jpg', r'C:\x\d.txt']) {
      expect(guardCanPrint(n), isTrue, reason: n);
    }
    for (final n in ['a.exe', 'b.bat', 'c.lnk', 'd.js', 'e.ps1', 'f.hta', 'pdf', 'g.pdf.exe', 'h']) {
      expect(guardCanPrint(n), isFalse, reason: n);
    }
  });

  test('kodla eşleştirme iletisi JSON olarak gidip gelir', () async {
    final g = CodeGate('123123');
    final (k, extra) = await codeClient('123123', (b) async {
      final r = await g.start(jsonDecode(jsonEncode(b)) as Map<String, dynamic>);
      return jsonDecode(jsonEncode(r)) as Map<String, dynamic>;
    });
    expect(g.finish(extra['sid'] as String, extra['confirm'] as String) != null && k.length == 32, isTrue);
  });
}
