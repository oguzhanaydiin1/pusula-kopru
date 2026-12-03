import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pusula_kopru/core/crypto.dart';
import 'package:pusula_kopru/core/pq.dart';
import 'package:pusula_kopru/updater.dart';

// liboqs gerekir: CI'da KOPRU_OQS ortam değişkeni derlenen oqs.dll'i gösterir.
void main() {
  // CI'da kütüphane yoksa testler atlanmasın, düşsün
  final inCi = Platform.environment['CI'] == 'true';
  final skip = Oqs.available || inCi ? null : 'liboqs yok (KOPRU_OQS ayarlı değil)';

  group('liboqs', () {
    test('ML-KEM-1024 ve HQC-5: iki taraf aynı sırrı bulur', () {
      for (final alg in [kMlKem, kHqc]) {
        final (pk, sk) = Oqs.i.kemKeypair(alg);
        final (ct, ss1) = Oqs.i.kemEncaps(alg, pk);
        final ss2 = Oqs.i.kemDecaps(alg, ct, sk);
        expect(ss1.length, 32, reason: alg);
        expect(sameBytes(ss1, ss2), isTrue, reason: alg);
      }
      final (pk, _) = Oqs.i.kemKeypair(kMlKem);
      expect(pk.length, 1568);
      final (hpk, _) = Oqs.i.kemKeypair(kHqc);
      expect(hpk.length, 7237);
    });

    test('ML-DSA-65 ve SLH-DSA: imza doğrulanır, değişen ileti reddedilir', () {
      for (final alg in [kMlDsa, kSlhDsa]) {
        final (pk, sk) = Oqs.i.sigKeypair(alg);
        final msg = utf8.encode('pusula-kopru');
        final sig = Oqs.i.sign(alg, msg, sk);
        expect(Oqs.i.verify(alg, msg, sig, pk), isTrue, reason: alg);
        expect(Oqs.i.verify(alg, utf8.encode('pusula-kopr0'), sig, pk), isFalse, reason: alg);
      }
    });
  }, skip: skip);

  group('hibrit oturum', () {
    Future<(HybridResult, HybridResult)> run({Uint8List? pq}) async {
      final pair = PairKey(randomBytes(32));
      final salt = sessionSalt(pair, pq);
      final st = await Hybrid.start();
      final offer = st.offer();
      final (reply, rb) = await Hybrid.respond(offer, salt: salt, initiatorId: 'a', responderId: 'b');
      final ra = await Hybrid.finish(st, reply, salt: salt, initiatorId: 'a', responderId: 'b');
      return (ra, rb);
    }

    test('iki taraf aynı oturum anahtarını ve kalıcı sırrı bulur', () async {
      final (a, b) = await run();
      expect(sameBytes(a.session.bytes, b.session.bytes), isTrue);
      expect(sameBytes(a.pqSecret, b.pqSecret), isTrue);
      expect(a.session.sid, b.session.sid);
      final (c, _) = await run();
      expect(sameBytes(a.session.bytes, c.session.bytes), isFalse, reason: 'her oturum yeni anahtar');
    });

    test('kalıcı sır tuza katılır', () async {
      final (a, b) = await run(pq: randomBytes(32));
      expect(sameBytes(a.session.bytes, b.session.bytes), isTrue);
    });

    test('farklı tuz ya da değiştirilmiş yanıt: anahtar onayı tutmaz', () async {
      final st = await Hybrid.start();
      final (reply, _) = await Hybrid.respond(st.offer(), salt: randomBytes(32), initiatorId: 'a', responderId: 'b');
      expect(() => Hybrid.finish(st, reply, salt: randomBytes(32), initiatorId: 'a', responderId: 'b'),
          throwsA(isA<FormatException>()));

      final st2 = await Hybrid.start();
      final salt = randomBytes(32);
      final (reply2, _) = await Hybrid.respond(st2.offer(), salt: salt, initiatorId: 'a', responderId: 'b');
      final bad = Map<String, dynamic>.from(reply2);
      final mc = unb64u(bad['mc'] as String)..[10] ^= 1;
      bad['mc'] = b64u(mc);
      expect(() => Hybrid.finish(st2, bad, salt: salt, initiatorId: 'a', responderId: 'b'), throwsA(anything));
    });

    test('kimlikler karışırsa (yansıtma) anahtarlar tutmaz', () async {
      final st = await Hybrid.start();
      final salt = randomBytes(32);
      final (reply, _) = await Hybrid.respond(st.offer(), salt: salt, initiatorId: 'b', responderId: 'a');
      expect(() => Hybrid.finish(st, reply, salt: salt, initiatorId: 'a', responderId: 'b'), throwsA(anything));
    });

    test('oturum anahtarı: K2 öneki, başka oturumla açılmaz', () async {
      final (a, b) = await run();
      final sealed = await a.session.sealJson({'t': 'ping'});
      expect(SessionKey.sessionIdOf(sealed), a.session.sid);
      expect((await b.session.openJson(sealed))['t'], 'ping');
      final (c, _) = await run();
      expect(() => c.session.openJson(sealed), throwsA(anything));
      // Eşleşme anahtarıyla şifrelenmiş eski biçim oturum kimliği taşımaz
      final legacy = await PairKey(randomBytes(32)).sealJson({'t': 'ping'});
      if (legacy[0] != 0x4B || legacy[1] != 0x32) expect(SessionKey.sessionIdOf(legacy), isNull);
    });
  }, skip: skip);

  group('güncelleme imzası', () {
    test('gerçek anahtarlarla imzalı örnek doğrulanır', () async {
      final raw = File('test/fixtures/imzalar_ornek.json').readAsBytesSync();
      final r = await verifySignedRelease(raw);
      expect(r, isNotNull);
      expect(r!.version, '0.0.1');
      expect(r.files['Pusula-Kopru-Kurulum.exe']!.$1, 13);
    });

    test('gövdesi ya da imzalarından biri değişirse reddedilir', () async {
      final raw = File('test/fixtures/imzalar_ornek.json').readAsStringSync();
      final doc = jsonDecode(raw) as Map<String, dynamic>;
      for (final field in ['govde', 'ed25519', 'mldsa65', 'slhdsa']) {
        final d = Map<String, dynamic>.from(doc);
        final b = base64.decode(d[field] as String)..[5] ^= 1;
        d[field] = base64.encode(b);
        expect(await verifySignedRelease(utf8.encode(jsonEncode(d))), isNull, reason: field);
      }
      final noPq = Map<String, dynamic>.from(doc)..remove('slhdsa');
      expect(await verifySignedRelease(utf8.encode(jsonEncode(noPq))), isNull);
    });
  }, skip: skip);
}
