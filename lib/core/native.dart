import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

/// Android'deki "kopru/native" kanalı (NativeBridge.kt). Windows'ta çağrılar boş döner.
class Native {
  Native._();
  static const _ch = MethodChannel('kopru/native');

  static void Function(Map<String, dynamic>)? onShared;
  static void Function()? onRingStopped;
  static void Function(Map<String, dynamic>)? onNotification; // bildirim aynası (0.3)
  static void Function(String key)? onNotificationRemoved;
  static void Function(String dir)? onVolumeKey;
  static void Function(Map<String, dynamic>)? onBt; // internetsiz gönderme olayları (NearbyConn.kt)

  static void init() {
    if (!Platform.isAndroid) return;
    _ch.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'shared':
          if (call.arguments is Map) onShared?.call(Map<String, dynamic>.from(call.arguments as Map));
        case 'ringStopped':
          onRingStopped?.call();
        case 'notification':
          if (call.arguments is Map) onNotification?.call(Map<String, dynamic>.from(call.arguments as Map));
        case 'volumeKey':
          onVolumeKey?.call(call.arguments?.toString() ?? '');
        case 'bt':
          if (call.arguments is Map) onBt?.call(Map<String, dynamic>.from(call.arguments as Map));
        case 'mesh':
          if (call.arguments is Map) onMesh?.call(Map<String, dynamic>.from(call.arguments as Map));
        case 'notificationRemoved':
          onNotificationRemoved?.call(call.arguments?.toString() ?? '');
      }
      return null;
    });
  }

  static Future<T?> _call<T>(String m, [Map<String, dynamic>? args]) async {
    if (!Platform.isAndroid) return null;
    try {
      return await _ch.invokeMethod<T>(m, args);
    } catch (_) {
      return null;
    }
  }

  static Future<Map<String, dynamic>?> initialShare() async {
    final v = await _call<Map>('initialShare');
    return v == null ? null : Map<String, dynamic>.from(v);
  }

  static Future<String?> deviceName() => _call<String>('deviceName');

  static Future<(int, bool)?> battery() async {
    final v = await _call<Map>('battery');
    if (v == null) return null;
    return ((v['level'] as num?)?.toInt() ?? -1, v['charging'] == true);
  }

  static Future<void> multicast() => _call('multicast');
  static Future<void> ring(String from) => _call('ring', {'from': from});
  static Future<void> stopRing() => _call('stopRing');

  /// SMS (yalnız KOPRU_SMS=1 ile derlenen APK'da)
  static Future<bool> smsAvailable() async => (await _call<bool>('smsAvailable')) ?? false;
  static Future<bool> smsPermission() async => (await _call<bool>('smsPermission')) ?? false;
  static Future<void> smsRequest() => _call('smsRequest');
  static Future<List<Map<String, dynamic>>?> smsThreads(int limit) async =>
      (await _call<List>('smsThreads', {'limit': limit}))?.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  static Future<List<Map<String, dynamic>>?> smsMessages(int thread, int limit) async =>
      (await _call<List>('smsMessages', {'thread': thread, 'limit': limit}))?.map((e) => Map<String, dynamic>.from(e as Map)).toList();
  static Future<bool> smsSend(String to, String body) async => (await _call<bool>('smsSend', {'to': to, 'body': body})) ?? false;

  /// Telefonun bütün dosyalarına erişim (Android 11+: "Tüm dosyalara erişim" özel izni)
  static Future<bool> allFilesGranted() async => (await _call<bool>('allFilesGranted')) ?? false;
  static Future<void> requestAllFiles() => _call('requestAllFiles');
  static Future<String?> storageRoot() => _call<String>('storageRoot');

  /// Kaybolma modu: kilit ekranının üstünde mesaj ve kalıcı bildirim
  static Future<void> lostMode(bool on, String msg) => _call('lostMode', {'on': on, 'msg': msg});

  /// Kaybolma modunu kapatmadan önce telefonun kilidini açtırır. Kilit yoksa ya da açıldıysa true.
  static Future<bool> unlockToDismiss() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _ch.invokeMethod<bool>('unlockToDismiss') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Dosyayı İndirilenler/Pusula Köprü(/alt klasör)'e taşır; açmak için adresini döndürür.
  static Future<String?> saveToDownloads(String path, String name, String mime, {String sub = ''}) async {
    if (!Platform.isAndroid) return null;
    return _ch.invokeMethod<String>('saveToDownloads', {'path': path, 'name': name, 'mime': mime, 'sub': sub});
  }

  /// Gelen dosyayı uygun uygulamada aç (content:// ya da dosya yolu). "ok" | "izin" | "yok"
  static Future<String> openUri(String uri, String? mime) async {
    if (!Platform.isAndroid) return 'yok';
    try {
      final r = await _ch.invokeMethod<Object>('openUri', {'uri': uri, 'mime': mime});
      return r is String ? r : (r == true ? 'ok' : 'yok');
    } catch (_) {
      return 'yok';
    }
  }

  /// content:// ya da dosya yolunu geçici bir dosyaya kopyalar (kasaya almak için)
  static Future<String?> copyUri(String uri, String name) => _call<String>('copyUri', {'uri': uri, 'name': name});

  /// Köprü'nün kaydettiği bir dosyayı siler
  static Future<bool> deleteUri(String uri) async => (await _call<bool>('deleteUri', {'uri': uri})) ?? false;

  static Future<bool> openDownloads() async => await _call<bool>('openDownloads') ?? false;

  static Future<bool> openInPusula(String url) async => await _call<bool>('openInPusula', {'url': url}) ?? false;

  /// Arka plan hizmeti (bildirim çubuğunda "Pusula Köprü açık").
  static Future<void> setBackground(bool on) => _call('setBackground', {'on': on});

  static Future<void> requestNotifications() => _call('requestNotifications');

  static Future<void> notify(String title, String text, {String? uri, String? mime, String? url}) =>
      _call('notify', {'title': title, 'text': text, 'uri': uri, 'mime': mime, 'url': url});

  /// Ekran açık ve uygulama önde mi?
  static Future<bool> isForeground() async => await _call<bool>('isForeground') ?? false;

  /// Son ekran görüntüsü: {path} | {none: true} | {permission: true} (izin istendi)
  static Future<Map<String, dynamic>?> latestScreenshot() async {
    final v = await _call<Map>('latestScreenshot');
    return v == null ? null : Map<String, dynamic>.from(v);
  }

  // Medya: göz atma ve yedekleme
  static Future<bool> mediaPermission() async => await _call<bool>('mediaPermission') ?? false;
  static Future<bool> requestMedia() async => await _call<bool>('requestMedia') ?? false;

  static List<Map<String, dynamic>>? _list(Object? v) =>
      v is List ? v.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList() : null;

  /// kind: img | vid | dl. İzin yoksa null.
  static Future<List<Map<String, dynamic>>?> listMedia(String kind, int offset, int limit) async =>
      _list(await _call<Object>('listMedia', {'kind': kind, 'offset': offset, 'limit': limit}));

  static Future<List<Map<String, dynamic>>?> newMedia(int sinceSeconds, int limit) async =>
      _list(await _call<Object>('newMedia', {'since': sinceSeconds, 'limit': limit}));

  static Future<Uint8List?> thumb(String id, int px) => _call<Uint8List>('thumb', {'id': id, 'px': px});

  static Future<String?> copyMedia(String id, String name) => _call<String>('copyMedia', {'id': id, 'name': name});

  /// Telefonun konumu: {lat, lon, acc, time, provider} | {permission: false} | null
  static Future<Map<String, dynamic>?> locate() async {
    final v = await _call<Map>('locate');
    return v == null ? null : Map<String, dynamic>.from(v);
  }

  static Future<bool> locationPermission() async => await _call<bool>('locationPermission') ?? false;
  static Future<void> requestLocation({bool background = false}) => _call('requestLocation', {'background': background});

  // İnternetsiz gönderme (Bluetooth + doğrudan Wi-Fi)
  static Future<bool> btAvailable() async => await _call<bool>('btAvailable') ?? false;
  static Future<bool> btPermission() async => await _call<bool>('btPermission') ?? false;
  static Future<bool> btRequest() async => await _call<bool>('btRequest') ?? false;
  static Future<bool> btAdvertise(bool on, String name) async => await _call<bool>('btAdvertise', {'on': on, 'name': name}) ?? false;
  static Future<bool> btDiscover(bool on) async => await _call<bool>('btDiscover', {'on': on}) ?? false;
  static Future<bool> btConnect(String id, String label) async => await _call<bool>('btConnect', {'id': id, 'label': label}) ?? false;
  static Future<void> btAnswer(String id, bool accept) => _call('btAnswer', {'id': id, 'accept': accept});
  static Future<List<int>> btSend(String id, List<Map<String, String>> files) async =>
      ((await _call<List>('btSend', {'id': id, 'files': files})) ?? const []).map((e) => (e as num).toInt()).toList();
  static Future<void> btCancel(int pid) => _call('btCancel', {'pid': pid});
  static Future<void> btDisconnect(String id) => _call('btDisconnect', {'id': id});
  static Future<void> btStop() => _call('btStop');


  static Future<void> setLang(String lang) => _call('setLang', {'lang': lang});

  static Future<void> captureVolume(bool on) => _call('captureVolume', {'on': on});

  // Bildirim aynası (0.3)
  /// Bu APK'da bildirim aynası var mı (standart APK'da yok; bkz. android_ayarla.py)
  static Future<bool> mirrorAvailable() async => await _call<bool>('mirrorAvailable') ?? false;
  static Future<bool> notificationAccess() async => await _call<bool>('notificationAccess') ?? false;
  static Future<void> openNotificationAccess() => _call('openNotificationAccess');
  static Future<bool> replyNotification(String key, String text) async =>
      await _call<bool>('replyNotification', {'key': key, 'text': text}) ?? false;
  static Future<void> setMirror(bool on) => _call('setMirror', {'on': on});

  /// Hızlı ayarlar kutucuğunu ekleme penceresi (Android 13+). 'ok' | 'iptal' | 'eski'
  static Future<String> addTile() async => (await _call<String>('addTile')) ?? 'eski';

  /// Widget'ı ana ekrana ekleme penceresi (başlatıcı destekliyorsa).
  static Future<bool> pinWidget() async => (await _call<bool>('pinWidget')) ?? false;

  // ---------------------------------------------------------------- kasa: parmak izi
  static Future<bool> bioAvailable() async => (await _call<bool>('bioAvailable')) ?? false;
  static Future<void> bioRemove() => _call('bioRemove');

  /// Parmak iziyle sar / aç. Sonuç: (veri, hata: 'iptal' | 'gecersiz' | 'yok')
  static Future<(Uint8List?, String?)> bio(bool wrap, Uint8List b) async {
    final r = await _call<Map>(wrap ? 'bioWrap' : 'bioUnwrap', {'b': b});
    if (r == null) return (null, 'yok');
    final out = r['b'];
    return (out is Uint8List ? out : null, r['e'] as String?);
  }

  // ---------------------------------------------------------------- deprem modu
  static void Function(Map<String, dynamic>)? onMesh;
  static Future<bool> meshStart(String name) async => (await _call<bool>('meshStart', {'name': name})) ?? false;
  static Future<void> meshStop() => _call('meshStop');
  static Future<bool> meshSend(String id, Uint8List b) async => (await _call<bool>('meshSend', {'id': id, 'b': b})) ?? false;
  static Future<bool> meshBeacon(bool on, Uint8List sid) async => (await _call<bool>('meshBeacon', {'on': on, 'sid': sid})) ?? false;
  static Future<bool> meshScan(bool on) async => (await _call<bool>('meshScan', {'on': on})) ?? false;
  static Future<void> shakeWatch(bool on) => _call('shakeWatch', {'on': on});
  static Future<bool> smsCompose(String to, String body) async => (await _call<bool>('smsCompose', {'to': to, 'body': body})) ?? false;
  static Future<bool> shareText(String text, String title) async => (await _call<bool>('shareText', {'text': text, 'title': title})) ?? false;
  /// Belge tara: {'path': pdf, 'pages': n} ya da {'err': 'iptal'|'yok'|...}
  static Future<Map<String, dynamic>> docScan() async {
    final r = await _call<Map>('docScan');
    return r == null ? {'err': 'yok'} : Map<String, dynamic>.from(r);
  }
  /// Ağsız doğrudan aktarım için yerel erişim noktası: {'ssid','pass','ip'} ya da {'err'}
  static Future<Map<String, dynamic>> apStart() async {
    final r = await _call<Map>('apStart');
    return r == null ? {'err': 'yok'} : Map<String, dynamic>.from(r);
  }
  static Future<void> apStop() async => _call('apStop');
  static Future<bool> apPermission() async => (await _call<bool>('apPermission')) ?? false;
  static Future<bool> dial(String tel) async => (await _call<bool>('dial', {'tel': tel})) ?? false;
  /// Yüklüyse açar ('app'), değilse mağazada arar ('store'); olmazsa ''
  static Future<String> openApp(List<String> pkgs, String search) async => (await _call<String>('openApp', {'pkgs': pkgs, 'search': search})) ?? '';

  /// Ana ekran widget'ının gösterdiği durum.
  static Future<void> widgetState(String title, String sub, bool on) =>
      _call('widgetState', {'title': title, 'sub': sub, 'on': on});
}
