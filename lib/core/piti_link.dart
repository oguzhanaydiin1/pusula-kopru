import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Pıtı'ya (OA Labs masaüstü yol arkadaşı) yerel bir olay gönderir.
///
/// Yalnızca Windows'ta ve yalnızca bu bilgisayarın içinde (127.0.0.1:47831) çalışır.
/// Pıtı kapalıysa ya da kurulu değilse hiçbir şey olmaz, hata da vermez.
/// Tür: say, bill, mail, update, radio. Ayrıntı: https://github.com/oguzhanaydiin1/oa-piti
class PitiLink {
  PitiLink._();

  static void send(String type, {String? text, String? source}) {
    if (!Platform.isWindows) return;
    final body = <String, dynamic>{'type': type};
    if (text != null && text.isNotEmpty) body['text'] = text.length > 150 ? text.substring(0, 150) : text;
    if (source != null && source.isNotEmpty) body['source'] = source;
    unawaited(_post(body));
  }

  static Future<void> _post(Map<String, dynamic> body) async {
    final c = HttpClient()..connectionTimeout = const Duration(milliseconds: 400);
    try {
      final r = await c.postUrl(Uri.parse('http://127.0.0.1:47831/event')).timeout(const Duration(seconds: 1));
      r.headers.set('X-OA-Piti', '1');
      r.headers.contentType = ContentType.json;
      r.add(utf8.encode(jsonEncode(body)));
      final resp = await r.close().timeout(const Duration(seconds: 1));
      await resp.drain<void>();
    } catch (_) {
      // Pıtı çalışmıyor: sorun değil.
    } finally {
      c.close(force: true);
    }
  }
}
