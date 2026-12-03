import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'core/pq.dart';
import 'update_keys.dart';

/// Bulunan yeni sürüm: üst çubuktaki "Güncelle" düğmesi ve Ayarlar bunu izler.
final updateAvailable = ValueNotifier<UpdateInfo?>(null);

/// Derlenirken verilen sürüm (CI: --dart-define=APP_VERSION=0.1.0).
const appVersion = String.fromEnvironment('APP_VERSION', defaultValue: '0.0.0');

class UpdateInfo {
  const UpdateInfo(this.version, this.assetUrl, this.assetName, this.pageUrl, {this.signaturesUrl});
  final String version;
  final String assetUrl;
  final String assetName;
  final String pageUrl;

  /// Pusula-Kopru-Imzalar.json (üç imzalı dosya listesi). Yoksa otomatik kurulmaz.
  final String? signaturesUrl;
}

const kSignaturesAsset = 'Pusula-Kopru-Imzalar.json';

/// Doğrulanmış sürüm bilgisi: hangi dosyanın boyu ve SHA-512 özeti ne olmalı.
class SignedRelease {
  SignedRelease(this.version, this.files);
  final String version;
  final Map<String, (int, String)> files; // ad → (boyut, sha512 hex)
}

/// Üç imzanın da (Ed25519 + ML-DSA-65 + SLH-DSA) gömülü açık anahtarlarla tuttuğunu denetler.
/// Biri bile tutmazsa null.
Future<SignedRelease?> verifySignedRelease(List<int> manifestJson) async {
  try {
    final doc = jsonDecode(utf8.decode(manifestJson)) as Map;
    final body = base64.decode(doc['govde'] as String);
    final msg = <int>[...utf8.encode('pusula-kopru guncelleme v1\n'), ...body];

    final edOk = await Ed25519().verify(
      msg,
      signature: Signature(base64.decode(doc['ed25519'] as String),
          publicKey: SimplePublicKey(base64.decode(kEd25519Pub), type: KeyPairType.ed25519)),
    );
    if (!edOk) {
      debugPrint('Güncelleme imzası: Ed25519 tutmadı');
      return null;
    }
    final oqs = Oqs.i;
    if (!oqs.verify(kMlDsa, msg, base64.decode(doc['mldsa65'] as String), base64.decode(kMldsa65Pub))) {
      debugPrint('Güncelleme imzası: ML-DSA-65 tutmadı');
      return null;
    }
    if (!oqs.verify(kSlhDsa, msg, base64.decode(doc['slhdsa'] as String), base64.decode(kSlhdsaPub))) {
      debugPrint('Güncelleme imzası: SLH-DSA tutmadı');
      return null;
    }

    final b = jsonDecode(utf8.decode(body)) as Map;
    if (b['uygulama'] != 'pusula-kopru') {
      debugPrint('Güncelleme imzası: başka uygulamanın listesi');
      return null;
    }
    final files = <String, (int, String)>{};
    for (final e in (b['dosyalar'] as Map).entries) {
      final v = e.value as Map;
      files[e.key.toString()] = ((v['boyut'] as num).toInt(), v['sha512'].toString().toLowerCase());
    }
    return SignedRelease(b['surum'].toString(), files);
  } catch (e) {
    debugPrint('Güncelleme imzası okunamadı: $e');
    return null;
  }
}

String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();

/// GitHub'daki pusula-kopru sürümlerine bakar.
class Updater {
  Updater._();
  static const _api = 'https://api.github.com/repos/oguzhanaydiin1/pusula-kopru/releases?per_page=5';

  static List<int> _parts(String v) =>
      v.replaceFirst(RegExp(r'^v'), '').split(RegExp(r'[.+-]')).take(3).map((p) => int.tryParse(p) ?? 0).toList();

  static bool isNewer(String remote, String local) {
    final a = _parts(remote), b = _parts(local);
    for (var i = 0; i < 3; i++) {
      final x = i < a.length ? a[i] : 0, y = i < b.length ? b[i] : 0;
      if (x != y) return x > y;
    }
    return false;
  }

  static Future<UpdateInfo?> check({bool force = false}) async {
    if (appVersion == '0.0.0' && !force) return null; // geliştirme derlemesi
    try {
      final r = await http.get(Uri.parse(_api), headers: {
        'Accept': 'application/vnd.github+json',
        'User-Agent': 'PusulaKopru/$appVersion',
      }).timeout(const Duration(seconds: 10));
      if (r.statusCode != 200) return updateAvailable.value;
      final list = jsonDecode(utf8.decode(r.bodyBytes)) as List;
      final wanted = Platform.isAndroid ? 'Pusula-Kopru-Android.apk' : 'Pusula-Kopru-Kurulum.exe';
      for (final rel in list.whereType<Map>()) {
        if (rel['draft'] == true) continue;
        final tag = rel['tag_name']?.toString() ?? '';
        if (!isNewer(tag, appVersion)) return null;
        final assets = (rel['assets'] as List? ?? const []).whereType<Map>().toList();
        String? sigUrl;
        for (final a in assets) {
          if (a['name'] == kSignaturesAsset) sigUrl = a['browser_download_url'].toString();
        }
        for (final a in assets) {
          if (a['name'] == wanted) {
            final u = UpdateInfo(tag.replaceFirst(RegExp(r'^v'), ''), a['browser_download_url'].toString(), wanted,
                rel['html_url']?.toString() ?? '',
                signaturesUrl: sigUrl);
            updateAvailable.value = u;
            return u;
          }
        }
      }
    } catch (_) {}
    return null;
  }
}

/// Güncelleme sonucu: kuruldu | indirilemedi | imza (doğrulanamadı: kurulmadı)
enum InstallResult { started, downloadFailed, badSignature }

/// Windows: kurulum dosyasını indirir, üç imzayı ve dosyanın özetini doğrular, ancak o zaman kurar
/// (uygulama kapanıp yenisi açılır). İmza tutmazsa dosya silinir ve hiçbir şey kurulmaz.
Future<InstallResult> downloadAndInstall(UpdateInfo u, void Function(double) onProgress) async {
  final client = http.Client();
  File? f;
  try {
    final sigUrl = u.signaturesUrl;
    if (sigUrl == null) return InstallResult.badSignature;
    final sr = await client.get(Uri.parse(sigUrl), headers: {'User-Agent': 'PusulaKopru/$appVersion'}).timeout(const Duration(seconds: 30));
    if (sr.statusCode != 200) return InstallResult.downloadFailed;
    final signed = await verifySignedRelease(sr.bodyBytes);
    // İmzalı sürüm numarası, sunulan sürümle aynı ve kurulu olandan yeni olmalı (eski imzalı sürüme geri döndürülemez)
    if (signed == null || signed.version != u.version || !Updater.isNewer(signed.version, appVersion)) {
      return InstallResult.badSignature;
    }
    final want = signed.files[u.assetName];
    if (want == null) return InstallResult.badSignature;

    final res = await client.send(http.Request('GET', Uri.parse(u.assetUrl))..headers['User-Agent'] = 'PusulaKopru/$appVersion');
    if (res.statusCode != 200) return InstallResult.downloadFailed;
    f = File('${Directory.systemTemp.path}${Platform.pathSeparator}Pusula-Kopru-Kurulum-${u.version}.exe');
    final sink = f.openWrite();
    final hasher = Sha512().newHashSink();
    final total = want.$1;
    var got = 0;
    await for (final chunk in res.stream) {
      got += chunk.length;
      if (got > total) break; // listeden büyük: kesinlikle sahte
      sink.add(chunk);
      hasher.add(chunk);
      onProgress(got / total);
    }
    await sink.close();
    hasher.close();
    final digest = _hex((await hasher.hash()).bytes);
    if (got != total || digest != want.$2) {
      await f.delete().catchError((_) => f!);
      return InstallResult.badSignature;
    }
    await Process.start(f.path, ['/SILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CLOSEAPPLICATIONS', '/NOCANCEL'],
        mode: ProcessStartMode.detached);
    return InstallResult.started;
  } catch (_) {
    return InstallResult.downloadFailed;
  } finally {
    client.close();
  }
}
