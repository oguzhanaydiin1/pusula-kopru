import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:pusula_kopru/core/aes.dart';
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

    test('FrodoKEM-1344: iki taraf aynı sırrı bulur (ayrı isolate\'te de)', () async {
      final (pk, sk) = await Oqs.kemKeypairAsync(kFrodo);
      expect(pk.length, 21520);
      final (ct, ss1) = await Oqs.kemEncapsAsync(kFrodo, pk);
      final ss2 = Oqs.i.kemDecaps(kFrodo, ct, sk);
      expect(sameBytes(ss1, ss2), isTrue);
    });

    test('Classic McEliece 6688128: büyük yığınlı iş parçacığında çalışır', () async {
      final (pk, sk) = await Oqs.kemKeypairAsync(kMcEliece);
      expect(pk.length, 1044992);
      final (ct, ss1) = await Oqs.kemEncapsAsync(kMcEliece, pk);
      expect(ct.length, 208);
      final ss2 = await Oqs.kemDecapsAsync(kMcEliece, ct, sk);
      expect(sameBytes(ss1, ss2), isTrue);
      // Ana iş parçacığında da yardımcı üzerinden (yığın taşmadan)
      final ss3 = Oqs.i.kemDecaps(kMcEliece, ct, sk);
      expect(sameBytes(ss1, ss3), isTrue);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('ML-DSA-65 ve SLH-DSA: imza doğrulanır, değişen ileti reddedilir', () {
      for (final alg in [kMlDsa, kSlhDsa]) {
        final (pk, sk) = Oqs.i.sigKeypair(alg);
        final msg = utf8.encode('pusula-kopru');
        final sig = Oqs.i.sign(alg, msg, sk);
        expect(Oqs.i.verify(alg, msg, sig, pk), isTrue, reason: alg);
        expect(Oqs.i.verify(alg, utf8.encode('pusula-kopr0'), sig, pk), isFalse, reason: alg);
      }
    });

    // Windows (MSVC), Android (clang/ARM) ve CI imzalayıcı (Linux) aynı sonucu vermeli:
    // bu değerler Linux'ta üretildi (test/fixtures/kem_linux.json).
    test('platformlar arası: ML-KEM-1024 tohumlu anahtar ve kapsülleme Linux ile aynı', () async {
      final f = jsonDecode(File('test/fixtures/kem_linux.json').readAsStringSync()) as Map<String, dynamic>;
      final m = f['mlkem'] as Map<String, dynamic>;
      final (pk, ct, ss) = Oqs.i.kemDerandForTest(kMlKem, base64.decode(m['kpSeed']), base64.decode(m['encSeed']));
      String hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
      expect(hex((await Sha256().hash(pk)).bytes), m['pkSha256']);
      expect(hex((await Sha256().hash(ct)).bytes), m['ctSha256']);
      expect(base64.encode(ss), m['ss']);
    });

    test('platformlar arası: Linux\'ta kapsüllenen HQC-5, FrodoKEM ve McEliece burada açılır', () async {
      final f = jsonDecode(File('test/fixtures/kem_linux.json').readAsStringSync()) as Map<String, dynamic>;
      for (final (key, alg) in [('hqc', kHqc), ('frodo', kFrodo), ('mceliece', kMcEliece)]) {
        final h = f[key] as Map<String, dynamic>;
        final ss = await Oqs.kemDecapsAsync(alg, base64.decode(h['ct']), base64.decode(h['sk']));
        expect(base64.encode(ss), h['ss'], reason: alg);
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

    test('iki taraf aynı oturum anahtarlarını ve kalıcı sırrı bulur', () async {
      final (a, b) = await run();
      expect(sameBytes(a.session.bytes, b.session.bytes), isTrue);
      expect(sameBytes(a.session.aesKey, b.session.aesKey), isTrue);
      expect(sameBytes(a.session.bytes, a.session.aesKey), isFalse, reason: 'iki katmanın anahtarı ayrı');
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

    test('teklifte ya da yanıtta FrodoKEM yoksa (1.1 öncesi): eski sürüm sayılır', () async {
      final st = await Hybrid.start();
      final offer = Map<String, dynamic>.from(st.offer())..remove('f');
      expect(() => Hybrid.respond(offer, salt: randomBytes(32), initiatorId: 'a', responderId: 'b'),
          throwsA(isA<OldPeerVersion>()));
      final salt = randomBytes(32);
      final (reply, _) = await Hybrid.respond(st.offer(), salt: salt, initiatorId: 'a', responderId: 'b');
      expect(() => Hybrid.finish(st, Map<String, dynamic>.from(reply)..remove('fc'), salt: salt, initiatorId: 'a', responderId: 'b'),
          throwsA(isA<OldPeerVersion>()));
    });

    test('oturum anahtarı: K3 öneki, iki katman, başka oturumla açılmaz', () async {
      final (a, b) = await run();
      final sealed = await a.session.sealJson({'t': 'ping'});
      expect(sealed[0], 0x4B);
      expect(sealed[1], 0x33);
      expect(SessionKey.sessionIdOf(sealed), a.session.sid);
      expect((await b.session.openJson(sealed))['t'], 'ping');
      final (c, _) = await run();
      expect(() => c.session.openJson(sealed), throwsA(anything));
      // Eşleşme anahtarıyla şifrelenmiş eski biçim oturum kimliği taşımaz
      final legacy = await PairKey(randomBytes(32)).sealJson({'t': 'ping'});
      if (legacy[0] != 0x4B || (legacy[1] != 0x32 && legacy[1] != 0x33)) expect(SessionKey.sessionIdOf(legacy), isNull);
    });

    test('dosya parçası: değişen bir bayt (iki katmanın herhangi birinde) reddedilir', () async {
      final (a, b) = await run();
      final data = randomBytes(256 * 1024);
      final aad = [1, 2, 3];
      final sealed = await a.session.seal(data, aad: aad);
      expect(sealed.length, data.length + kSessionOverhead);
      expect(sameBytes(await b.session.open(sealed, aad: aad), data), isTrue);
      for (final i in [12, 30, 100, sealed.length - 20, sealed.length - 1]) {
        final bad = Uint8List.fromList(sealed)..[i] ^= 1;
        await expectLater(b.session.open(bad, aad: aad), throwsA(anything), reason: 'bayt $i');
      }
      await expectLater(b.session.open(sealed, aad: [1, 2, 4]), throwsA(anything), reason: 'başka parça sırası');
    });

    test('oturum, tek katmanlı (1.0) veriyi kabul etmez; bekleyen anahtarı eski iletiyi açar', () async {
      final (a, b) = await run();
      // 1.0 biçimi: 'K2' | sid | ChaCha(...): yalnız ChaCha anahtarıyla
      final inner = await PairKey(a.session.bytes).seal(utf8.encode('{"t":"text"}'), aad: a.session.sidBytes);
      final k2 = Uint8List.fromList([0x4B, 0x32, ...a.session.sidBytes, ...inner]);
      await expectLater(b.session.open(k2), throwsA(anything));

      final pair = PairKey(randomBytes(32)), pq = randomBytes(32);
      final store = await storeKeyFor(pair, pq);
      final innerS = await PairKey(store.bytes).seal(utf8.encode('{"t":"text"}'), aad: store.sidBytes);
      final k2s = Uint8List.fromList([0x4B, 0x32, ...store.sidBytes, ...innerS]);
      expect((await (await storeKeyFor(pair, pq)).openJson(k2s))['t'], 'text');
      final k3s = await store.sealJson({'t': 'text'});
      expect(k3s[1], 0x33);
      expect((await (await storeKeyFor(pair, pq)).openJson(k3s))['t'], 'text');
    });

    test('McEliece ile kalıcı sırrı güçlendirme: iki taraf aynı yeni sırrı bulur', () async {
      final old = randomBytes(32);
      final (pk, sk) = await Oqs.kemKeypairAsync(kMcEliece);
      final (ct, ssB) = await Oqs.kemEncapsAsync(kMcEliece, pk);
      final ssA = await Oqs.kemDecapsAsync(kMcEliece, ct, sk);
      final a = await McElieceMix.mix(old, ssA, pk, ct), b = await McElieceMix.mix(old, ssB, pk, ct);
      expect(sameBytes(a, b), isTrue);
      expect(sameBytes(a, old), isFalse);
      expect(sameBytes(await McElieceMix.confirm(a), await McElieceMix.confirm(b)), isTrue);
      final other = await McElieceMix.mix(randomBytes(32), ssB, pk, ct);
      expect(sameBytes(a, other), isFalse, reason: 'eski sır girdide');
    }, timeout: const Timeout(Duration(minutes: 2)));
  }, skip: skip);

  group('AES-256-GCM (ikinci katman)', () {
    test('platformlar arası: Python (OpenSSL) ile şifrelenen örnek burada açılır, aynısı üretilir', () async {
      final f = jsonDecode(File('test/fixtures/kem_linux.json').readAsStringSync()) as Map<String, dynamic>;
      final v = f['aes'] as Map<String, dynamic>;
      List<int> d(String k) => base64.decode(v[k] as String);
      for (final dart in [false, true]) {
        AesGcm256.forceDart = dart;
        try {
          expect(base64.encode(await AesGcm256.seal(d('key'), d('nonce'), d('pt'), aad: d('aad'))), v['ct'], reason: 'dart=$dart');
          expect(base64.encode(await AesGcm256.open(d('key'), d('nonce'), d('ct'), aad: d('aad'))), v['pt'], reason: 'dart=$dart');
          final bad = Uint8List.fromList(d('ct'))..[3] ^= 1;
          await expectLater(AesGcm256.open(d('key'), d('nonce'), bad, aad: d('aad')), throwsA(anything), reason: 'dart=$dart');
          await expectLater(AesGcm256.open(d('key'), d('nonce'), d('ct'), aad: [1]), throwsA(anything), reason: 'dart=$dart');
          expect((await AesGcm256.seal(d('key'), d('nonce'), const <int>[])).length, 16);
        } finally {
          AesGcm256.forceDart = false;
        }
      }
    });
  });

  group('güncelleme imzası', () {
    test('platformlar arası: Linux\'ta (CI) üç imzayla imzalanan örnek burada doğrulanır', () async {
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
