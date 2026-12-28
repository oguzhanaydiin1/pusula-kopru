import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show Random, min;
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' show Hmac, SecretKey, Sha256;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../updater.dart' show appVersion;
import '../l10n.dart';
import 'crypto.dart';
import 'deprem.dart';
import 'deprem_android.dart';
import 'emanet.dart';
import 'kasa.dart';
import 'models.dart';
import 'native.dart';
import 'notifier.dart';
import 'piti_link.dart';
import 'pq.dart';
import 'relay.dart';
import 'guard.dart';
import 'spake2.dart';
import 'win_input.dart';
import 'words.dart';

part 'bt_send.dart';
part 'code_send.dart';
part 'sessions.dart';

/// Pusula Köprü'nün çekirdeği.
///
/// Her cihaz yerel ağda küçük bir HTTP sunucusu açar ([kPort]) ve UDP yayınıyla ([kDiscoveryPort])
/// varlığını duyurur. Eşleşmiş iki cihaz arasındaki her ileti ve dosya parçası ortak anahtarla
/// şifrelenir (ChaCha20-Poly1305); ağdaki biri ne gönderildiğini göremez, araya bir şey ekleyemez.
const kPort = 47821;
const kDiscoveryPort = 47822;
const kChunk = 256 * 1024;

/// Aktarımda aynı anda hazırlanan (şifrelenen / açılan) en fazla parça sayısı.
const _kPipeline = 6;
const _kMagic = 'pusula-kopru';

/// Karşı taraf çevrim dışıyken sunucuda bekleyebilen (3 güne kadar) ileti türleri.
const kKeepable = {'text', 'unpair', 'lost', 'wipe'};

class PairSession {
  PairSession(this.keyPair, this.pub, this.token, this.code, this.expires);
  final dynamic keyPair; // SimpleKeyPair
  final Uint8List pub;
  final Uint8List token;
  final String code;
  final DateTime expires;
  late final CodeGate gate = CodeGate(code);
  bool get locked => gate.locked;
  bool get expired => DateTime.now().isAfter(expires);
}

/// Yakındaki, eşleşmeye açık bir cihaz (bilgisayarda "Yeni cihaz eşleştir" penceresi açıkken).
class NearbyDevice {
  NearbyDevice(this.id, this.name, this.platform, this.address, this.port, this.seen, {this.pub});
  final String id;
  final String name;
  final String platform;
  String address;
  int port;
  DateTime seen;
  Uint8List? pub; // "Yakındakilerden al" açıkken tek seferlik açık anahtar
}

class Kopru extends ChangeNotifier {
  String? _widgetSig;

  @override
  void notifyListeners() {
    super.notifyListeners();
    if (Platform.isAndroid) _pushWidget();
  }

  /// Ana ekran widget'ı: yalnız gösterilen şey değişince yazılır.
  void _pushWidget() {
    final p = selected;
    final String title, sub;
    final bool on;
    if (peers.isEmpty) {
      title = 'Pusula Köprü';
      sub = L('Henüz eşleşmiş cihaz yok');
      on = false;
    } else if (allMode) {
      final n = peers.where((x) => x.online).length;
      title = L('Bütün cihazlar');
      sub = L('{0}/{1} cihaz bağlı', ['$n', '${peers.length}']);
      on = n > 0;
    } else {
      title = p!.name;
      on = p.online;
      sub = on ? L('Bağlı') : L('Bağlı değil; gönderilenler bağlanınca iletilir');
    }
    final sig = '$title|$sub|$on';
    if (sig == _widgetSig) return;
    _widgetSig = sig;
    Native.widgetState(title, sub, on);
  }

  Kopru._();
  static final Kopru i = Kopru._();

  // macOS: veri koruma anahtar zinciri imzalı (geliştirici hesaplı) uygulama ister; klasik anahtar zinciri yeter
  final _secure = const FlutterSecureStorage(mOptions: MacOsOptions(useDataProtectionKeyChain: false));

  /// Linux'ta anahtar zinciri (Secret Service) her masaüstünde yok: yoksa yalnız kullanıcının
  /// okuyabildiği bir dosyaya (0600) düşülür.
  File get _peersFile => File('$homeDir/.local/share/pusula-kopru/peers.json');

  /// Linux: Secret Service var mı? Yoksa flutter_secure_storage yerel kodda çöküyor (yakalanamıyor),
  /// bu yüzden önce D-Bus'a sorulur.
  bool? _secretOk;
  Future<bool> _secretAvailable() async {
    if (!Platform.isLinux) return true;
    if (_secretOk != null) return _secretOk!;
    var ok = false;
    for (final m in ['ListNames', 'ListActivatableNames']) {
      try {
        final r = await Process.run('dbus-send', [
          '--session', '--print-reply', '--dest=org.freedesktop.DBus', '/org/freedesktop/DBus', 'org.freedesktop.DBus.$m'
        ]).timeout(const Duration(seconds: 3));
        if (r.exitCode == 0 && '${r.stdout}'.contains('"org.freedesktop.secrets"')) ok = true;
      } catch (_) {}
      if (ok) break;
      try {
        final r = await Process.run('gdbus', [
          'call', '--session', '--dest', 'org.freedesktop.DBus', '--object-path', '/org/freedesktop/DBus', '--method', 'org.freedesktop.DBus.$m'
        ]).timeout(const Duration(seconds: 3));
        if (r.exitCode == 0 && '${r.stdout}'.contains("'org.freedesktop.secrets'")) ok = true;
      } catch (_) {}
      if (ok) break;
    }
    return _secretOk = ok;
  }

  /// Küçük gizli değerler (eşleşme listesinden ayrı). Linux'ta anahtarlık yoksa 0600 dosya.
  Future<String?> _secGet(String key) async {
    if (await _secretAvailable()) {
      try {
        return await _secure.read(key: key);
      } catch (_) {
        if (!Platform.isLinux) return null;
      }
    }
    final f = File('${_peersFile.parent.path}/k_$key');
    return f.existsSync() ? f.readAsStringSync() : null;
  }

  Future<void> _secPut(String key, String value) async {
    if (await _secretAvailable()) {
      try {
        await _secure.write(key: key, value: value);
        return;
      } catch (_) {
        if (!Platform.isLinux) rethrow;
      }
    }
    final f = File('${_peersFile.parent.path}/k_$key');
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(value, flush: true);
    await Process.run('chmod', ['600', f.path]);
  }

  Future<String?> _readSecret(String key) async {
    if (!await _secretAvailable()) {
      final f = _peersFile;
      return f.existsSync() ? f.readAsStringSync() : null;
    }
    try {
      final v = await _secure.read(key: key);
      if (v != null || !Platform.isLinux) return v;
    } catch (_) {
      if (!Platform.isLinux) rethrow;
    }
    final f = _peersFile;
    return f.existsSync() ? f.readAsStringSync() : null;
  }

  Future<void> _writeSecret(String key, String value) async {
    if (await _secretAvailable()) {
      try {
        await _secure.write(key: key, value: value);
        if (Platform.isLinux && _peersFile.existsSync()) _peersFile.deleteSync();
        return;
      } catch (_) {
        if (!Platform.isLinux) rethrow;
      }
    }
    final f = _peersFile;
    f.parent.createSync(recursive: true);
    f.writeAsStringSync(value, flush: true);
    await Process.run('chmod', ['600', f.path]);
  }
  late SharedPreferences _prefs;

  String myId = '';
  String myName = '';
  String get platform => Platform.isAndroid ? 'android' : (Platform.isWindows ? 'windows' : Platform.operatingSystem);
  bool get isPhone => Platform.isAndroid;

  final peers = <Peer>[];
  String? _selectedId;
  final history = <HistoryItem>[];

  /// Eşleşme geçmişi: bu cihazın ve eşleştiği cihazların bildirdiği eşleşmeler (en çok 60)
  final pairLog = <PairEvent>[];
  final active = <ActiveTransfer>[];
  final nearby = <String, NearbyDevice>{};
  IncomingText? lastIncoming;
  PairSession? pairSession;

  bool clipShare = true;
  bool background = true; // Android: arka planda çalış
  bool autostart = true; // Windows: Windows açılınca başla
  bool mirror = false; // Android: bildirimleri bilgisayara ilet
  bool sendToAll = false; // "Hepsine gönder": gönderilen her şey eşli bütün cihazlara gider
  bool relayOn = true; // farklı ağdayken sunucu üzerinden bağlan
  final _relays = <String, RelayLink>{};
  final _pendingReplies = <String, Completer<Map<String, dynamic>?>>{};

  // Pano geçmişi (yalnız bellekte; şifre gibi görünenler yazılmaz)
  final clipHistory = <ClipItem>[];

  // Fotoğraf yedekleme (telefon)
  bool backupOn = false;
  String? backupPeerId;
  int backupSince = 0; // saniye
  int backupCount = 0;
  DateTime? backupLast;
  bool backupRunning = false;
  Timer? _backupTimer;
  // Bilgisayar: telefonlardan gelen yedek sayısı
  final backupReceived = <String, int>{};
  bool browseAllowed = true; // bilgisayar bu telefonun fotoğraflarına göz atabilsin
  bool smsAllowed = false; // bilgisayar SMS'leri okuyup gönderebilsin (yalnız SMS'li APK'da)
  bool smsSupported = false; // bu APK'da SMS izinleri var mı

  // Sağ tık menüsünden gelen dosyalar (Windows, "--send")
  List<String> pendingSend = const [];

  /// Sağ tık alt menüsünden: hedef cihaz kimliği, '*' (hepsine) ya da 'kasa:<kimlik>'
  String? pendingTo;

  // Telefonu bul
  bool locateAllowed = false; // telefon: bilgisayar konumu görebilsin

  /// GEÇİCİ: bu telefon arama kayıtlarına erişebilen özel APK mı (telefon tarafı)


  // Otomatik eylemler
  bool autoLock = false; // bilgisayar: telefon uzaklaşınca kilitle
  bool autoWake = false; // telefon: eve gelince bilgisayarı uyandır
  bool batteryAlerts = true; // bilgisayar: telefonun pili azaldı / doldu
  final _wasNear = <String, DateTime>{};
  final _lockedFor = <String>{};
  final _lastBatteryAlert = <String, String>{};
  DateTime? _lastWake;
  Timer? _autoTimer;

  // Eşleştirmeden gönderme
  final visible = <String, NearbyDevice>{}; // "Yakındakilerden al" açık olan cihazlar
  DateTime? visibleUntil; // bu cihaz görünür mü
  dynamic _nearKeyPair; // SimpleKeyPair
  Uint8List? _nearPub;
  final _offers = <String, NearOffer>{};
  bool get isVisible => visibleUntil != null && DateTime.now().isBefore(visibleUntil!);
  final phoneNotifs = <PhoneNotif>[]; // Windows: telefondan gelen bildirimler
  String? myClip; // bilgisayarda son kopyalanan
  DateTime? myClipAt;
  String? _lastClipSeen;
  bool _clipPrimed = false;

  HttpServer? _server;
  int port = kPort;
  RawDatagramSocket? _udp;
  Timer? _announceTimer, _statusTimer, _clipTimer, _probeTimer;
  /// Yeniden oynatmaya karşı: görülen ileti kimlikleri (bkz. guard.dart)
  late final _nonces = NonceGuard(onDirty: () => _nonceSave ??= Timer(const Duration(seconds: 2), _saveNonces));
  Timer? _nonceSave;
  bool started = false;
  String? startError;

  final _events = StreamController<KopruEvent>.broadcast();

  /// İnternetsiz gönderme (Android, Bluetooth + doğrudan Wi-Fi)
  late final BtHub bt = BtHub._(this);
  Stream<KopruEvent> get events => _events.stream;
  void _emit(KopruEvent e) => _events.add(e);

  void _touch() => notifyListeners();

  Peer? get selected {
    if (peers.isEmpty) return null;
    return peers.firstWhere((p) => p.id == _selectedId, orElse: () => peers.first);
  }

  set selectedPeer(Peer? p) {
    _selectedId = p?.id;
    _prefs.setString('selected', p?.id ?? '');
    notifyListeners();
  }

  Peer? peerById(String? id) {
    if (id == null) return null;
    for (final p in peers) {
      if (p.id == id) return p;
    }
    return null;
  }

  // ---------------------------------------------------------------- başlangıç

  Future<void> start() async {
    if (started) return;
    started = true;
    _prefs = await SharedPreferences.getInstance();
    _loadNonces();
    await Kasa.i.load();
    Kasa.i.autoLockMinutes = _prefs.getInt('kasaKilit') ?? 5;
    await _initEmanet();
    if (Platform.isAndroid && (_prefs.getBool('lost') ?? false)) {
      unawaited(Native.lostMode(true, _prefs.getString('lostMsg') ?? ''));
    }
    try {
      final raw = _prefs.getString('pairLog');
      if (raw != null) {
        pairLog.addAll((jsonDecode(raw) as List).map((e) => PairEvent.fromJson(Map<String, dynamic>.from(e as Map))));
      }
    } catch (_) {}
    unawaited(_cleanOldParts());
    myId = _prefs.getString('id') ?? '';
    if (myId.isEmpty) {
      myId = b64u(randomBytes(12));
      await _prefs.setString('id', myId);
    }
    clipShare = _prefs.getBool('clipShare') ?? true;
    background = _prefs.getBool('background') ?? true;
    autostart = _prefs.getBool('autostart') ?? true;
    mirror = _prefs.getBool('mirror') ?? false;
    sendToAll = _prefs.getBool('sendAll') ?? false;
    relayOn = _prefs.getBool('relay') ?? true;
    backupOn = _prefs.getBool('backupOn') ?? false;
    backupPeerId = _prefs.getString('backupPeer');
    backupSince = _prefs.getInt('backupSince') ?? 0;
    backupCount = _prefs.getInt('backupCount') ?? 0;
    final bl = _prefs.getInt('backupLast');
    if (bl != null) backupLast = DateTime.fromMillisecondsSinceEpoch(bl);
    browseAllowed = _prefs.getBool('browseAllowed') ?? true;
    smsAllowed = _prefs.getBool('smsAllowed') ?? false;
    if (Platform.isAndroid) unawaited(Native.smsAvailable().then((v) => smsSupported = v));
    locateAllowed = _prefs.getBool('locateAllowed') ?? false;
    autoLock = _prefs.getBool('autoLock') ?? false;
    autoWake = _prefs.getBool('autoWake') ?? false;
    batteryAlerts = _prefs.getBool('batteryAlerts') ?? true;
    try {
      final r = jsonDecode(_prefs.getString('backupReceived') ?? '{}') as Map;
      r.forEach((k, v) => backupReceived[k.toString()] = (v as num).toInt());
    } catch (_) {}
    _selectedId = _prefs.getString('selected');
    myName = _prefs.getString('name') ?? '';
    if (myName.isEmpty) myName = await _defaultName();
    if (Platform.isAndroid) unawaited(DepremCtl.i.init(myName));

    try {
      final raw = await _readSecret('peers');
      if (raw != null && raw.isNotEmpty) {
        for (final j in (jsonDecode(raw) as List)) {
          try {
            final p = Peer.fromJson(Map<String, dynamic>.from(j as Map));
            p.lastSeen = null; // açılışta bağlı sayma
            peers.add(p);
          } catch (_) {}
        }
      }
    } catch (_) {}
    try {
      final raw = _prefs.getString('history');
      if (raw != null) {
        for (final j in (jsonDecode(raw) as List)) {
          history.add(HistoryItem.fromJson(Map<String, dynamic>.from(j as Map)));
        }
      }
    } catch (_) {}
    _loadPaused();

    if (Platform.isWindows && await _otherInstance()) {
      // Pusula Köprü zaten açık: onun penceresi öne geldi, bu kopya kapanır.
      exit(0);
    }
    if (Platform.isAndroid) {
      await Native.multicast();
      unawaited(bt.init());
      Native.onNotification = _mirrorOut;
      Native.onNotificationRemoved = (key) {
        if (!mirror) return;
        for (final p in peers.where((p) => p.online && p.isComputer)) {
          _send(p, {'t': 'notifGone', 'key': key});
        }
      };
      if (peers.isNotEmpty && background) Native.setBackground(true);
    }
    if (Platform.isWindows) _loadMacs();
    if (isDesktopOS && Platform.environment['KOPRU_HOME'] == null) _applyAutostart(autostart);
    await _startServer();
    await _startDiscovery();

    _announceTimer = Timer.periodic(const Duration(seconds: 4), (_) => _announce());
    _probeTimer = Timer.periodic(const Duration(seconds: 10), (_) => _probeOffline());
    if (isPhone) {
      _statusTimer = Timer.periodic(const Duration(seconds: 60), (_) => sendStatus());
      Future.delayed(const Duration(seconds: 2), sendStatus);
    } else {
      _clipTimer = Timer.periodic(const Duration(milliseconds: 1200), (_) => _pollClipboard());
    }
    _announce();
    Future.delayed(const Duration(milliseconds: 600), _probeOffline);
    _ensureRelays();
    _autoTimer = Timer.periodic(const Duration(seconds: 15), (_) => _automations());
    if (Platform.isWindows) {
      _registerContextMenu();
      if (pendingSend.isNotEmpty) {
        final paths = pendingSend;
        final to = pendingTo;
        pendingSend = const [];
        pendingTo = null;
        Future.delayed(const Duration(seconds: 3), () => _sendFromShell(paths, to: to));
      }
    }
    if (isPhone) {
      _backupTimer = Timer.periodic(const Duration(minutes: 10), (_) => runBackup());
      Future.delayed(const Duration(seconds: 20), runBackup);
    }
    notifyListeners();
  }

  // ---------------------------------------------------------------- sunucu üzerinden

  Future<void> setRelay(bool v) async {
    relayOn = v;
    await _prefs.setBool('relay', v);
    if (v) {
      _ensureRelays();
    } else {
      for (final l in _relays.values) {
        await l.close();
      }
      _relays.clear();
    }
    notifyListeners();
  }

  Future<void> _ensureRelays() async {
    if (!relayOn) return;
    for (final p in peers.toList()) {
      if (_relays.containsKey(p.id)) continue;
      final box = await relayBox(p.key);
      if (_relays.containsKey(p.id) || !peers.contains(p)) continue;
      final link = RelayLink(
        peer: p,
        box: box,
        myId: myId,
        onMessage: (sealed) => _onRelayed(p, sealed),
        onChange: notifyListeners,
      );
      _relays[p.id] = link;
      link.start();
    }
  }

  Future<void> _dropRelay(String id) async {
    await _relays.remove(id)?.close();
  }

  Future<void> _onRelayed(Peer p, Uint8List sealed) async {
    try {
      final _Opened o;
      try {
        o = await _openMsg(p, sealed);
      } on _StaleSession {
        // Bilmediğimiz oturum (yeniden başladık): karşı taraf yeni oturum kursun
        if (p.pqOk) {
          final k = await _storeKey(p);
          if (k != null) _relays[p.id]?.send(await k.sealJson(_stamp({'t': 'text', 'resync': true, 'text': ''})));
        }
        return;
      }
      final m = o.m;
      if (!_fresh(m, queued: kKeepable.contains(m['t']))) return;
      if (m['resync'] == true) {
        p.dropSessions();
        return;
      }
      p.relayOnline = true;
      final t = m['t']?.toString();
      if (t == 'mck') return; // McEliece yalnız aynı ağda
      if (t == 'rfile') {
        if (_refuse(p, o) == null) _receiveRelayed(p, m, o.key);
        return;
      }
      if (t == 'reply') {
        final c = _pendingReplies.remove(m['rid']?.toString());
        final d = m['data'];
        c?.complete(d is Map ? Map<String, dynamic>.from(d) : <String, dynamic>{'ok': true});
        return;
      }
      final out = await _dispatch(p, o);
      final rid = m['rid']?.toString();
      if (rid != null) {
        // Sunucu üzerinden gelen soruya yanıt (ör. telefondaki fotoğraf listesi): geldiği anahtarla
        _relays[p.id]?.send(await o.key.sealJson(_stamp({'t': 'reply', 'rid': rid, 'data': out ?? {'ok': true}})));
      }
    } catch (_) {}
  }

  /// Yanıt gerektiren iletiler: sunucu üzerinden de yanıt beklenir.
  static const _needsReply = {'dogrudan', 'dogrudanAc', 'kasaHave', 'kasaAnahtar', 'kasaOnay', 'hs', 'mck', 'mlist', 'mthumb', 'mpull', 'notifReply', 'ping', 'locate', 'fileHave', 'flist', 'fpull', 'fdel', 'smsThreads', 'smsThread', 'smsSend'};

  /// Bağlantı yolu: arayüzde "Aynı Wi-Fi · doğrudan" ya da "İnternet üzerinden · şifreli"
  bool viaRelay(Peer p) => !p.lanOnline && p.relayOnline;

  Future<String> _defaultName() async {
    if (Platform.isAndroid) return await Native.deviceName() ?? 'Android telefon';
    final h = Platform.localHostname;
    return h.isEmpty ? 'Bilgisayar' : h;
  }

  Future<void> setMyName(String name) async {
    final n = name.trim();
    myName = n.isEmpty ? await _defaultName() : n;
    await _prefs.setString('name', n);
    notifyListeners();
    _announce();
    for (final p in peers.where((p) => p.online)) {
      _send(p, {'t': 'status', ..._statusFields()});
    }
  }

  Future<void> setBackground(bool v) async {
    background = v;
    await _prefs.setBool('background', v);
    await Native.setBackground(v && peers.isNotEmpty);
    notifyListeners();
  }

  Future<void> setAutostart(bool v) async {
    autostart = v;
    await _prefs.setBool('autostart', v);
    await _applyAutostart(v);
    notifyListeners();
  }

  Future<void> setSendToAll(bool v) async {
    sendToAll = v;
    await _prefs.setBool('sendAll', v);
    notifyListeners();
  }

  /// "Hepsine gönder" açık ve birden çok eşli cihaz var mı.
  bool get allMode => sendToAll && peers.length > 1;

  /// "Hepsine gönder" hedefleri: eşli bütün cihazlar.
  List<Peer> get allTargets => peers.toList();

  /// Bir metni bütün eşli cihazlara gönderir; en az biri aldıysa true.
  /// Çevrimdışı olanlara bekleyen kuyruk üzerinden sonra iletilir.
  Future<bool> sendTextAll(String text, {bool open = false}) async {
    final r = await Future.wait([for (final p in allTargets) sendText(p, text, open: open)]);
    return r.any((x) => x);
  }

  /// Dosyaları bütün eşli cihazlara gönderir; hepsi tek paket numarası altında izlenir.
  String sendFilesAll(List<String> paths) {
    final batch = b64u(randomBytes(6));
    for (final p in allTargets) {
      sendFiles(p, paths, batch: batch);
    }
    return batch;
  }

  /// Panoyu bütün eşli cihazlara gönderir. null: pano boş.
  Future<bool?> sendClipboardAll() async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    if ((d?.text?.trim() ?? '').isEmpty) return null;
    final r = await Future.wait([for (final p in allTargets) sendClipboard(p)]);
    return r.any((x) => x == true);
  }

  Future<void> setMirror(bool v) async {
    mirror = v;
    await _prefs.setBool('mirror', v);
    await Native.setMirror(v);
    notifyListeners();
  }

  Future<void> _applyAutostart(bool on) async {
    if (Platform.isLinux) {
      // XDG otomatik başlatma: ~/.config/autostart/pusula-kopru.desktop
      final f = File('$homeDir/.config/autostart/pusula-kopru.desktop');
      try {
        if (on) {
          f.parent.createSync(recursive: true);
          f.writeAsStringSync('[Desktop Entry]\nType=Application\nName=Pusula Köprü\nExec="${Platform.resolvedExecutable}" --hidden\nX-GNOME-Autostart-enabled=true\n');
        } else if (f.existsSync()) {
          f.deleteSync();
        }
      } catch (_) {}
      return;
    }
    if (Platform.isMacOS) {
      // Oturum açılınca: ~/Library/LaunchAgents/dev.oalabs.pusula-kopru.plist
      final f = File('$homeDir/Library/LaunchAgents/dev.oalabs.pusula-kopru.plist');
      try {
        if (on) {
          f.parent.createSync(recursive: true);
          f.writeAsStringSync('<?xml version="1.0" encoding="UTF-8"?>\n'
              '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
              '<plist version="1.0"><dict><key>Label</key><string>dev.oalabs.pusula-kopru</string>'
              '<key>ProgramArguments</key><array><string>${Platform.resolvedExecutable}</string><string>--hidden</string></array>'
              '<key>RunAtLoad</key><true/></dict></plist>\n');
        } else if (f.existsSync()) {
          f.deleteSync();
        }
      } catch (_) {}
      return;
    }
    if (!Platform.isWindows) return;
    const key = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
    try {
      if (on) {
        await Process.run('reg', ['add', key, '/v', 'PusulaKopru', '/t', 'REG_SZ', '/d', '"${Platform.resolvedExecutable}" --hidden', '/f']);
      } else {
        await Process.run('reg', ['delete', key, '/v', 'PusulaKopru', '/f']);
      }
    } catch (_) {}
  }

  // ---------------------------------------------------------------- dijital emanet

  bool _kasaWasOpen = false;
  Timer? _emanetTimer;

  Future<void> _initEmanet() async {
    final e = Emanet.i;
    await e.load();
    e.notify = (t, b) => unawaited(Notifier.show(t, b, always: true));
    e.deliver = (peerId, offer, path) async {
      final p = peerById(peerId);
      if (p == null) return false;
      final r = await _send(p, {'t': 'emanet', ...offer});
      if (r == null) return false;
      sendFiles(p, [path], emanet: true);
      return true;
    };
    // Kasa (gerçek kasa) her açıldığında: "buradayım"
    Kasa.i.addListener(() {
      final open = Kasa.i.isOpen && !Kasa.i.isDecoy;
      if (open && !_kasaWasOpen) unawaited(e.ping(force: true));
      _kasaWasOpen = open;
    });
    _emanetTimer ??= Timer.periodic(const Duration(hours: 6), (_) => unawaited(e.tick()));
    Future.delayed(const Duration(seconds: 40), () => unawaited(e.tick()));
  }

  // ---------------------------------------------------------------- ağsız doğrudan aktarım
  //
  // Telefon ile Windows bilgisayar aynı Wi-Fi'de değilken: telefon yerel bir erişim noktası açar, adı
  // ve parolası şifreli bağlantıdan bilgisayara gider, bilgisayar `netsh` ile bağlanır. Aktarım bitince
  // bilgisayar erişim noktasının profilini siler (Windows bilinen ağına kendiliğinden döner), telefon kapatır.

  String? _directPeer;
  DateTime? _directSince;
  String? _directSsid;
  String? _prevProfile;
  Timer? _directTimer;
  bool get directActive => _directPeer != null;
  bool directWith(Peer p) => _directPeer == p.id;

  /// Bu cihazla doğrudan bağlanmak mümkün mü (ve gerekli mi)?
  bool canDirect(Peer p) {
    if (p.lanOnline || !p.relayOnline || _directPeer != null) return false;
    return (Platform.isAndroid && p.platform == 'windows') || (Platform.isWindows && p.isPhone);
  }

  /// Doğrudan bağlantıyı kur. Hata iletisi ya da null (başarılı: cihaz artık "aynı ağda").
  Future<String?> startDirect(Peer p) async {
    if (!canDirect(p)) return p.lanOnline ? null : 'Şu an doğrudan bağlanılamıyor';
    if (Platform.isAndroid) {
      final ap = await Native.apStart();
      if (ap['err'] != null || ap['ssid'] == null) {
        return switch (ap['err']) {
          'izin' => 'Yakındaki cihazlar izni gerekiyor. İzin verip tekrar dene.',
          'paylasim' => 'İnternet paylaşımı açıkken doğrudan bağlantı kurulamıyor. Paylaşımı kapatıp tekrar dene.',
          _ => 'Telefon erişim noktası açamadı',
        };
      }
      _directPeer = p.id;
      _directSince = DateTime.now();
      notifyListeners();
      final r = await _send(p, {'t': 'dogrudan', 'ssid': ap['ssid'], 'pass': ap['pass'], 'ip': ap['ip']}, replyTimeout: const Duration(seconds: 60));
      if (r?['ok'] != true) {
        await _endDirect(notify: false);
        return 'Bilgisayar telefona bağlanamadı';
      }
    } else {
      _directPeer = p.id;
      _directSince = DateTime.now();
      notifyListeners();
      final r = await _send(p, {'t': 'dogrudanAc'}, replyTimeout: const Duration(seconds: 40));
      if (r?['ok'] != true || r?['ssid'] == null) {
        _directPeer = null;
        notifyListeners();
        return r?['err'] == 'izin' ? 'Telefonda "Yakındaki cihazlar" izni verilmeli' : 'Telefon erişim noktası açamadı';
      }
      final err = await _joinAp(p, r!['ssid'].toString(), r['pass']?.toString() ?? '', r['ip']?.toString());
      if (err != null) {
        await _endDirect();
        return err;
      }
    }
    // Karşı taraf yerel ağda görünene kadar bekle (en fazla 25 sn)
    for (var i = 0; i < 50 && !p.lanOnline; i++) {
      await Future.delayed(const Duration(milliseconds: 500));
    }
    if (!p.lanOnline) {
      await _endDirect();
      return 'Bağlantı kuruldu ama cihaz görünmedi';
    }
    _watchDirect();
    return null;
  }

  /// Windows: erişim noktasına bağlan. Hata iletisi ya da null.
  Future<String?> _joinAp(Peer p, String ssid, String pass, String? ip) async {
    if (!Platform.isWindows || ssid.isEmpty || pass.length < 8) return 'Geçersiz erişim noktası';
    _directPeer = p.id;
    _directSince = DateTime.now();
    notifyListeners();
    String esc(String v) => v.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;').replaceAll('"', '&quot;');
    try {
      // Şu anki Wi-Fi profili (sonra geri dönmek için; dil bağımsız: "Profile"/"Profil" satırı)
      final cur = await Process.run('netsh', ['wlan', 'show', 'interfaces']);
      for (final line in cur.stdout.toString().split('\n')) {
        final i = line.indexOf(' : ');
        if (i < 0) continue;
        final key = line.substring(0, i).trim().toLowerCase();
        if (key == 'profile' || key == 'profil') _prevProfile = line.substring(i + 3).trim();
      }
      final dir = await Directory.systemTemp.createTemp('kopru-ap');
      final f = File('${dir.path}${Platform.pathSeparator}ap.xml');
      await f.writeAsString('<?xml version="1.0"?>\n'
          '<WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">'
          '<name>${esc(ssid)}</name><SSIDConfig><SSID><name>${esc(ssid)}</name></SSID></SSIDConfig>'
          '<connectionType>ESS</connectionType><connectionMode>manual</connectionMode>'
          '<MSM><security><authEncryption><authentication>WPA2PSK</authentication><encryption>AES</encryption>'
          '<useOneX>false</useOneX></authEncryption><sharedKey><keyType>passPhrase</keyType><protected>false</protected>'
          '<keyMaterial>${esc(pass)}</keyMaterial></sharedKey></security></MSM></WLANProfile>');
      final add = await Process.run('netsh', ['wlan', 'add', 'profile', 'filename=${f.path}', 'user=current']);
      try {
        dir.deleteSync(recursive: true); // parola diskte kalmasın
      } catch (_) {}
      if (add.exitCode != 0) return 'Bu bilgisayarda Wi-Fi yok ya da kapalı';
      _directSsid = ssid;
      final con = await Process.run('netsh', ['wlan', 'connect', 'name=$ssid', 'ssid=$ssid']);
      if (con.exitCode != 0) return 'Telefonun erişim noktasına bağlanılamadı';
      // Adres alınana kadar bekle (en fazla 25 sn)
      final prefix = ip != null && ip.contains('.') ? ip.substring(0, ip.lastIndexOf('.') + 1) : null;
      for (var i = 0; i < 50; i++) {
        await Future.delayed(const Duration(milliseconds: 500));
        final mine = await localAddresses();
        if (prefix == null ? mine.isNotEmpty : mine.any((a) => a.startsWith(prefix))) break;
      }
      if (ip != null) {
        p.candidates[ip] = p.port;
        unawaited(_verifyPeer(p));
      }
      _announce();
      _watchDirect();
      return null;
    } catch (_) {
      return 'Telefonun erişim noktasına bağlanılamadı';
    }
  }

  /// Aktarım bitince (30 sn boşta) ya da 20 dakika sonra kapat
  void _watchDirect() {
    _directTimer?.cancel();
    var idle = 0;
    _directTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      final id = _directPeer;
      if (id == null) {
        _directTimer?.cancel();
        return;
      }
      final busy = active.any((t) => t.peerId == id);
      idle = busy ? 0 : idle + 5;
      final tooLong = _directSince != null && DateTime.now().difference(_directSince!) > const Duration(minutes: 20) && !busy;
      if (idle >= 30 || tooLong) unawaited(_endDirect());
    });
  }

  Future<void> _endDirect({bool notify = true}) async {
    final id = _directPeer;
    if (id == null) return;
    _directTimer?.cancel();
    final p = peerById(id);
    if (notify && p != null && p.lanOnline) {
      try {
        await _send(p, {'t': 'dogrudanBitti'}).timeout(const Duration(seconds: 3));
      } catch (_) {}
    }
    _directPeer = null;
    _directSince = null;
    if (Platform.isAndroid) await Native.apStop();
    if (Platform.isWindows && _directSsid != null) {
      final ssid = _directSsid!;
      _directSsid = null;
      try {
        await Process.run('netsh', ['wlan', 'delete', 'profile', 'name=$ssid']);
        final prev = _prevProfile;
        if (prev != null && prev.isNotEmpty && prev != ssid) await Process.run('netsh', ['wlan', 'connect', 'name=$prev']);
      } catch (_) {}
      _prevProfile = null;
    }
    if (p != null) p.lanOnline = false;
    notifyListeners();
    Future.delayed(const Duration(seconds: 4), _announce);
  }

  /// Gezgin'deki sağ tık menüsü: "Pusula Köprü ile gönder ›" ve altında cihazlar, Hepsine gönder,
  /// telefondaki kasaya gönder (HKCU, yönetici izni gerekmez). Cihaz listesi değişince yeniden yazılır.
  String _menuSig = '';
  Future<void> _registerContextMenu() async {
    if (!Platform.isWindows) return;
    final exe = Platform.resolvedExecutable;
    final list = [...peers]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final sig = [Lang.en, exe, for (final p in list) '${p.id}:${p.name}:${p.isPhone}'].join('|');
    if (sig == _menuSig) return;
    _menuSig = sig;
    Future<void> reg(List<String> a) async {
      try {
        await Process.run('reg', a);
      } catch (_) {}
    }
    for (final root in [r'HKCU\Software\Classes\*\shell\PusulaKopru', r'HKCU\Software\Classes\Directory\shell\PusulaKopru']) {
      await reg(['delete', root, '/f']);
      if (list.isEmpty) continue;
      await reg(['add', root, '/v', 'MUIVerb', '/t', 'REG_SZ', '/d', L('Pusula Köprü ile gönder'), '/f']);
      await reg(['add', root, '/v', 'Icon', '/t', 'REG_SZ', '/d', exe, '/f']);
      await reg(['add', root, '/v', 'SubCommands', '/t', 'REG_SZ', '/d', '', '/f']);
      var n = 0;
      Future<void> item(String label, String args, {bool sepBefore = false}) async {
        n++;
        final key = '$root\\shell\\${n.toString().padLeft(2, '0')}';
        await reg(['add', key, '/v', 'MUIVerb', '/t', 'REG_SZ', '/d', label, '/f']);
        if (sepBefore) await reg(['add', key, '/v', 'CommandFlags', '/t', 'REG_DWORD', '/d', '32', '/f']);
        await reg(['add', '$key\\command', '/ve', '/t', 'REG_SZ', '/d', '"$exe" $args "%1"', '/f']);
      }
      for (final p in list) {
        await item(p.name.replaceAll('"', "'"), '--send-to ${p.id} --send');
      }
      if (list.length > 1) await item(L('Hepsine gönder'), '--send-to * --send', sepBefore: true);
      final phones = list.where((p) => p.isPhone).toList();
      for (final p in phones) {
        await item(phones.length == 1 ? L('Telefondaki kasaya gönder') : L('{0} kasasına gönder', [p.name.replaceAll('"', "'")]),
            '--send-to kasa:${p.id} --send', sepBefore: p == phones.first);
      }
    }
  }

  /// Sağ tık menüsünden gelen dosyaları seçili (ya da ilk) telefona gönderir. Arka arkaya gelenler birleşir.
  final _shellQueue = <String>[];
  Timer? _shellTimer;
  Future<bool> _sendFromShell(List<String> paths, {String? to}) async {
    final kasa = to?.startsWith('kasa:') == true;
    final all = to == '*';
    final named = peerById(kasa ? to!.substring(5) : to);
    final target = named ??
        (selected?.isPhone == true ? selected : null) ??
        peers.where((p) => p.isPhone && p.online).firstOrNull ??
        peers.where((p) => p.isPhone).firstOrNull;
    if (target == null && !all) {
      Notifier.showWindow?.call();
      await Notifier.show(L('Gönderilemedi'), L('Önce bir telefon eşleştir'), always: true);
      return false;
    }
    _shellQueue.addAll(paths.where((e) => e.isNotEmpty));
    _shellTimer?.cancel();
    _shellTimer = Timer(const Duration(milliseconds: 700), () {
      final list = _shellQueue.toSet().toList();
      _shellQueue.clear();
      if (list.isEmpty) return;
      if (all) {
        sendFilesAll(list);
        Notifier.show(L('Bütün cihazlara gönderiliyor'), list.length == 1 ? list.first.split(RegExp(r'[\\/]')).last : L('{0} öğe', [list.length]),
            always: true);
        return;
      }
      sendFiles(target!, list, kasa: kasa);
      Notifier.show(kasa ? L('{0} kasasına gönderiliyor', [target.name]) : L('{0} cihazına gönderiliyor', [target.name]),
          list.length == 1 ? list.first.split(RegExp(r'[\\/]')).last : L('{0} öğe', [list.length]),
          always: true);
    });
    return true;
  }

  /// Windows: aynı bilgisayarda Pusula Köprü zaten açıksa onu öne getirir.
  Future<bool> _otherInstance() async {
    try {
      final r = await http.get(Uri.parse('http://127.0.0.1:$kPort/v1/hello')).timeout(const Duration(milliseconds: 800));
      if (r.statusCode != 200) return false;
      final j = jsonDecode(utf8.decode(r.bodyBytes));
      if (j is! Map || j['id'] != myId) return false;
      if (pendingSend.isNotEmpty) {
        await http
            .post(Uri.parse('http://127.0.0.1:$kPort/v1/local/files'),
                headers: {'content-type': 'application/json'}, body: jsonEncode({'paths': pendingSend, if (pendingTo != null) 'to': pendingTo}))
            .timeout(const Duration(seconds: 5));
      } else {
        await http.get(Uri.parse('http://127.0.0.1:$kPort/v1/local/show')).timeout(const Duration(seconds: 2));
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> setClipShare(bool v) async {
    clipShare = v;
    await _prefs.setBool('clipShare', v);
    notifyListeners();
  }

  Future<void> _savePeers() async {
    await _writeSecret('peers', jsonEncode(peers.map((p) => p.toJson()).toList()));
    if (Platform.isWindows) unawaited(_registerContextMenu());
  }

  void _addClip(String text, String from) {
    final t = text.trim();
    if (t.isEmpty || looksSecret(t)) return;
    clipHistory.removeWhere((c) => c.text == t);
    clipHistory.insert(0, ClipItem(t.length > 5000 ? t.substring(0, 5000) : t, from, DateTime.now()));
    if (clipHistory.length > 20) clipHistory.removeRange(20, clipHistory.length);
  }

  void clearClipHistory() {
    clipHistory.clear();
    notifyListeners();
  }

  Future<void> _addHistory(HistoryItem h) async {
    // Şifre gibi görünen metin diske düz yazılmaz (pano geçmişindeki ayıklamanın aynısı)
    if (h.kind == 'text' && looksSecret(h.name)) {
      h = HistoryItem(kind: h.kind, name: L('•••• (şifre gibi görünen metin, kaydedilmedi)'), incoming: h.incoming, peerName: h.peerName, at: h.at, ok: h.ok);
    }
    history.insert(0, h);
    if (history.length > 200) history.removeRange(200, history.length);
    await _prefs.setString('history', jsonEncode(history.map((e) => e.toJson()).toList()));
    notifyListeners();
  }

  /// Gelen bir dosyayı kasaya taşır: şifreli kopya kasaya, asıl dosya silinir, geçmişte adı kalır.
  /// Hata olursa Türkçe ileti döner.
  Future<String?> moveToKasa(HistoryItem h) async {
    final loc = h.location;
    if (loc == null) return L('Dosya bulunamadı');
    if (!Kasa.i.isOpen) return L('Önce kasayı aç');
    String? path = loc;
    if (Platform.isAndroid) path = await Native.copyUri(loc, h.name);
    if (path == null || !File(path).existsSync()) return L('Dosya açılamadı. Silinmiş ya da taşınmış olabilir.');
    try {
      await Kasa.i.addFile(path, name: h.name, mime: h.mime, origin: L('{0} cihazından', [h.peerName]));
    } catch (e) {
      return '$e';
    } finally {
      if (Platform.isAndroid) {
        try {
          File(path).deleteSync();
        } catch (_) {}
      }
    }
    if (Platform.isAndroid) {
      await Native.deleteUri(loc);
    } else {
      try {
        File(loc).deleteSync();
      } catch (_) {}
    }
    final i = history.indexOf(h);
    if (i >= 0) {
      history[i] = HistoryItem(kind: h.kind, name: h.name, incoming: h.incoming, peerName: h.peerName, at: h.at, size: h.size, mime: h.mime, ok: h.ok);
      await _prefs.setString('history', jsonEncode(history.map((e) => e.toJson()).toList()));
    }
    notifyListeners();
    return null;
  }

  Future<void> setKasaAutoLock(int minutes) async {
    Kasa.i.autoLockMinutes = minutes;
    await _prefs.setInt('kasaKilit', minutes);
    Kasa.i.touch();
    notifyListeners();
  }

  Future<void> clearHistory() async {
    history.clear();
    await _prefs.remove('history');
    notifyListeners();
  }

  // ---------------------------------------------------------------- sunucu

  Future<void> _startServer() async {
    for (var p = kPort; p < kPort + 8; p++) {
      try {
        _server = await HttpServer.bind(InternetAddress.anyIPv4, p);
        port = p;
        break;
      } catch (_) {}
    }
    final s = _server;
    if (s == null) {
      startError = L('Bağlantı noktası açılamadı. Pusula Köprü başka bir pencerede açık olabilir.');
      return;
    }
    s.idleTimeout = const Duration(seconds: 30);
    s.listen(_handleLimited, onError: (_) {});
  }

  /// Aynı adresten aynı anda açık istek sayısı (yarım bırakılan binlerce istekle tıkamasın)
  final _openByAddr = <String, int>{};
  static const _maxOpenPerAddr = 48;

  Future<void> _handleLimited(HttpRequest req) async {
    final ip = req.connectionInfo?.remoteAddress.address ?? '?';
    final n = (_openByAddr[ip] ?? 0) + 1;
    if (n > _maxOpenPerAddr && ip != '127.0.0.1') {
      try {
        req.response.statusCode = 503;
        await req.response.close();
      } catch (_) {}
      return;
    }
    _openByAddr[ip] = n;
    try {
      await _handle(req);
    } finally {
      final m = (_openByAddr[ip] ?? 1) - 1;
      if (m <= 0) {
        _openByAddr.remove(ip);
      } else {
        _openByAddr[ip] = m;
      }
    }
  }

  Future<void> _reply(HttpRequest req, int code, [List<int>? body, String type = 'application/octet-stream']) async {
    try {
      req.response.statusCode = code;
      req.response.headers.set('content-type', type);
      if (body != null) req.response.add(body);
      await req.response.close();
    } catch (_) {}
  }

  Future<void> _replyJson(HttpRequest req, Map<String, dynamic> m, [int code = 200]) =>
      _reply(req, code, utf8.encode(jsonEncode(m)), 'application/json');

  Future<Uint8List> _readAll(HttpRequest req, int max) async {
    final b = BytesBuilder(copy: false);
    // Gövdesi yavaş yavaş (ya da hiç) gelen istek 15 saniyede kesilir
    await for (final d in req.timeout(const Duration(seconds: 15))) {
      b.add(d);
      if (b.length > max) throw const FormatException('Çok büyük');
    }
    return b.takeBytes();
  }

  Future<void> _handle(HttpRequest req) async {
    try {
      final path = req.uri.path;
      if (fromBrowser(req.headers, req.method)) {
        await _readAll(req, 1 << 16).catchError((_) => Uint8List(0));
        return await _reply(req, 403);
      }
      if (req.method == 'GET' && path == '/v1/hello') {
        // Sürüm söylenmez: ağdaki birinin eski sürümleri seçip hedef almasını kolaylaştırmasın
        return await _replyJson(req, {'k': _kMagic, 'id': myId, 'n': myName, 'p': platform});
      }
      if (req.method == 'GET' && path == '/v1/pair/info') {
        final s = pairSession;
        if (s == null || s.expired) return await _reply(req, 404);
        return await _replyJson(req, {'id': myId, 'n': myName, 'p': platform, 'pub': b64u(s.pub), 'spake': 1});
      }
      if (req.method == 'POST' && path == '/v1/pair/code') return await _handlePairCode(req);
      if (req.method == 'POST' && path == '/v1/pair') return await _handlePair(req);
      if (path.startsWith('/v1/local/')) return await _handleLocal(req, path);
      if (req.method == 'POST' && path == '/v1/near/offer') return await _handleOffer(req);
      if (req.method == 'POST' && path == '/v1/near/file') return await _handleNearFile(req);

      final peer = peerById(req.headers.value('x-k-from'));
      if (peer == null) {
        await _readAll(req, 1 << 20).catchError((_) => Uint8List(0));
        return await _reply(req, 403);
      }
      if (req.method == 'POST' && path == '/v1/msg') {
        final body = await _readAll(req, 4 << 20);
        final _Opened o;
        try {
          o = await _openMsg(peer, body);
        } catch (_) {
          return await _reply(req, 403); // açılamadı ya da bilinmeyen oturum: gönderen yeni oturum kurar
        }
        if (!_fresh(o.m)) return await _reply(req, 409);
        _seen(peer, req.connectionInfo?.remoteAddress.address, int.tryParse(req.headers.value('x-k-port') ?? ''));
        final out = await _dispatch(peer, o) ?? <String, dynamic>{'ok': true};
        return await _reply(req, 200, await o.key.sealJson(out));
      }
      if (req.method == 'POST' && path == '/v1/file') return await _receiveFile(req, peer);
      return await _reply(req, 404);
    } catch (_) {
      return await _reply(req, 400);
    }
  }

  /// Bu bilgisayardaki uygulamalar için (ör. Pusula Browser'ın "Telefona gönder" düğmesi).
  /// Yalnız aynı bilgisayardan (127.0.0.1) gelen istekler kabul edilir.
  Future<void> _handleLocal(HttpRequest req, String path) async {
    final from = req.connectionInfo?.remoteAddress;
    if (from == null || !from.isLoopback || !_trustedLocal(req)) {
      await _readAll(req, 1 << 16).catchError((_) => Uint8List(0));
      return await _reply(req, 403);
    }
    if (path == '/v1/local/show') {
      Notifier.showWindow?.call();
      return await _replyJson(req, {'ok': true});
    }
    if (path == '/v1/local/status') {
      return await _replyJson(req, {
        'ok': true,
        'name': myName,
        'peers': [
          for (final p in peers) {'id': p.id, 'name': p.name, 'platform': p.platform, 'online': p.online},
        ],
      });
    }
    if (path == '/v1/local/files' && req.method == 'POST') {
      final j = jsonDecode(utf8.decode(await _readAll(req, 1 << 20)));
      final paths = j is Map ? ((j['paths'] as List?) ?? const []).map((e) => e.toString()).toList() : <String>[];
      final ok = await _sendFromShell(paths, to: j is Map ? j['to']?.toString() : null);
      return await _replyJson(req, {'ok': ok});
    }
    if (path == '/v1/local/send' && req.method == 'POST') {
      final j = jsonDecode(utf8.decode(await _readAll(req, 1 << 20)));
      if (j is! Map) return await _reply(req, 400);
      final text = j['text']?.toString() ?? '';
      final target = peerById(j['peer']?.toString()) ??
          (selected?.isPhone == true ? selected : null) ??
          peers.where((p) => p.isPhone && p.online).firstOrNull ??
          peers.where((p) => p.isPhone).firstOrNull;
      if (target == null) return await _replyJson(req, {'ok': false, 'error': 'eslesme'});
      final ok = await sendText(target, text, open: j['open'] == true);
      return await _replyJson(req, {'ok': ok, 'peer': target.name, if (!ok) 'error': 'ulasilamadi'});
    }
    return await _reply(req, 404);
  }

  /// Yerel API'yi yalnız bu bilgisayardaki uygulamalar kullanabilsin, tarayıcıdaki web sayfaları değil.
  /// - Tarayıcılar Origin ve Sec-Fetch-* başlıklarını ekler; uygulamalar eklemez.
  /// - Host başlığı 127.0.0.1/localhost olmalı (DNS yeniden bağlama saldırısına karşı).
  /// - POST gövdesi JSON olmalı: web sayfası bunu ancak CORS ön kontrolüyle gönderebilir,
  ///   o ön kontrolü de hiç onaylamıyoruz.
  bool _trustedLocal(HttpRequest req) {
    final h = req.headers;
    if (h.value('origin') != null) return false;
    if (h.value('sec-fetch-site') != null || h.value('sec-fetch-mode') != null) return false;
    final host = (h.value('host') ?? '').toLowerCase().replaceFirst(RegExp(r':\d+$'), '');
    if (host != '127.0.0.1' && host != 'localhost') return false;
    if (req.method == 'POST') {
      final ct = h.contentType?.mimeType ?? '';
      if (ct != 'application/json') return false;
    } else if (req.method != 'GET') {
      return false;
    }
    return true;
  }

  /// Aynı ileti ikinci kez (araya giren biri tarafından) gönderilemesin. [queued]: ileti sunucuda
  /// beklemiş olabilir, o yüzden 3 güne kadar eski olabilir.
  bool _fresh(Map<String, dynamic> m, {bool queued = false}) => _nonces.fresh(m, isQueued: queued);

  void _loadNonces() => _nonces.load(_prefs.getString('nonces'));

  Future<void> _saveNonces() async {
    _nonceSave = null;
    try {
      await _prefs.setString('nonces', _nonces.save());
    } catch (_) {}
  }

  Map<String, dynamic> _stamp(Map<String, dynamic> m) =>
      {...m, 'ts': DateTime.now().millisecondsSinceEpoch, 'n': b64u(randomBytes(12))};

  /// Doğrulanmamış adresleri şifreli bir yoklamayla dener (en çok 10 saniyede bir).
  Future<void> _verifyPeer(Peer p) async {
    final now = DateTime.now();
    if (p.candidates.isEmpty) return;
    if (p.lastVerify != null && now.difference(p.lastVerify!) < const Duration(seconds: 10)) return;
    p.lastVerify = now;
    try {
      final key = await _wireKey(p);
      if (key == null) return;
      await _sendWith(p, {'t': 'ping'}, key, lanOnly: true, replyTimeout: const Duration(seconds: 3));
    } catch (_) {}
  }

  /// Yalnız doğrulanmış bir yanıttan ya da açılabilen bir iletiden sonra çağrılır.
  void _seen(Peer p, String? addr, int? port) {
    final wasOnline = p.lanOnline;
    if (addr != null) p.candidates.remove(addr);
    p.lastSeen = DateTime.now();
    if (port != null && port > 0) p.port = port;
    if (addr != null && addr.isNotEmpty && !addr.startsWith('127.')) {
      if (p.addrs.isEmpty || p.addrs.first != addr) {
        p.addrs.remove(addr);
        p.addrs.insert(0, addr);
        if (p.addrs.length > 6) p.addrs = p.addrs.sublist(0, 6);
        _savePeers();
      }
    }
    if (!wasOnline && addr != null && _paused.values.any((e) => e.$1 == p.id)) {
      Future.delayed(const Duration(seconds: 2), () => resumeTransfers(peerId: p.id));
    }
    if (!wasOnline && addr != null && isPhone) {
      sendStatus(only: p);
      if (p.id == backupPeerId || backupPeerId == null) Future.delayed(const Duration(seconds: 5), runBackup);
    }
    notifyListeners();
  }

  Map<String, dynamic> _statusFields() =>
      {'name': myName, 'platform': platform, if (_macs.isNotEmpty) 'macs': _macs};

  // Windows: ağ kartlarının MAC adresleri (telefon "eve gelince uyandır" için kullanır)
  Map<String, String> _macs = {};
  Future<void> _loadMacs() async {
    if (!Platform.isWindows) return;
    try {
      final r = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        r'Get-NetIPAddress -AddressFamily IPv4 | ForEach-Object { $a = Get-NetAdapter -InterfaceIndex $_.InterfaceIndex -ErrorAction SilentlyContinue; if ($a) { "$($_.IPAddress) $($a.MacAddress)" } }',
      ]);
      final out = <String, String>{};
      for (final line in r.stdout.toString().split('\n')) {
        final parts = line.trim().split(RegExp(r'\s+'));
        if (parts.length == 2 && RegExp(r'^([0-9A-Fa-f]{2}[-:]){5}[0-9A-Fa-f]{2}$').hasMatch(parts[1])) {
          out[parts[0]] = parts[1].replaceAll('-', ':').toUpperCase();
        }
      }
      _macs = out;
    } catch (_) {}
  }

  /// Açılmış iletiyi işler: önce sürüm/oturum kuralları, sonra el sıkışma ya da asıl ileti.
  Future<Map<String, dynamic>?> _dispatch(Peer p, _Opened o) async {
    final refuse = _refuse(p, o);
    if (refuse != null) return {'error': refuse, 'v': appVersion};
    if (o.m['t'] == 'hs') return _onHandshake(p, o.m);
    if (o.m['t'] == 'mck') {
      if (!o.viaSession || !_paired(p)) return {'error': 'oturum'};
      return _onMcEliece(p, o.m);
    }
    if (o.viaSession && p.linkProblem != null) _setLinkProblem(p, null);
    return _onMessage(p, o.m);
  }

  Future<Map<String, dynamic>?> _onMessage(Peer peer, Map<String, dynamic> m) async {
    final t = m['t']?.toString();
    switch (t) {
      case 'ping':
        return {'ok': true, ..._statusFields()};
      case 'newPair':
        // Eşleşmiş bir cihaz başka bir cihazla eşleşti: haber ver (biri gizlice eşleşirse fark edilsin)
        final name = _short(m['name']?.toString() ?? '', 40);
        final nid = m['id']?.toString();
        if (name.isEmpty || nid == null || nid == myId) return null;
        _logPair(PairEvent(kind: 'remote', name: name, how: m['h']?.toString() ?? '', at: DateTime.now(), via: peer.name, peerId: nid));
        _emit(KopruEvent('newPair', peer: peer, text: name));
        await Notifier.show(L('Yeni cihaz eşleşti'), L('{0}, {1} ile eşleşti. Bu sen değilsen kaldır.', [peer.name, name]), always: true);
        return null;
      case 'lost':
        // Kaybolma modu (bilgisayardan): kilit ekranında mesaj; kapatmak için telefonun kilidi açılmalı
        if (!isPhone) return null;
        await setLost(m['on'] == true, _short(m['msg']?.toString() ?? '', 300), from: peer.name);
        return null;
      case 'wipe':
        // Köprü verilerini sil (bilgisayardan): eşleşmeler, geçmiş, bekleyenler. Telefonun kendi dosyalarına dokunmaz.
        if (!isPhone) return null;
        await wipeAll();
        return null;
      case 'dropPeer':
        // Eşleşmiş bir cihaz "bu yeni eşleşme ben değilim" dedi: son 24 saatte eşleşen o cihazı kaldır
        final tid = m['id']?.toString();
        final target = peers.where((x) => x.id == tid && x.id != peer.id).firstOrNull;
        if (target == null || target.pairedAt == null || DateTime.now().difference(target.pairedAt!) > const Duration(hours: 24)) {
          return null;
        }
        await unpair(target);
        _emit(KopruEvent('error', text: L('{0}, {1} eşleşmesini kaldırdı.', [peer.name, target.name])));
        return null;
      case 'fileHave':
        return {'chunks': await _haveChunks(peer, m['id']?.toString() ?? '', (m['size'] as num?)?.toInt() ?? -1)};
      case 'emanet':
        // Eşleşmiş cihaz bana dijital emanet bırakıyor (paket ayrıca gelir)
        if (!_paired(peer)) return null;
        await Emanet.i.onOffer(peer.id, peer.name, m);
        unawaited(Notifier.show(L('{0} sana bir emanet bıraktı', [peer.name]),
            L('Kasasını uzun süre açmazsa sana açılacak. O güne kadar sen de içini göremezsin.'), always: true));
        return null;
      case 'dogrudanAc':
        // Bilgisayar ağsız doğrudan aktarım istiyor: erişim noktasını aç, adını ve parolasını ver
        if (!_paired(peer) || !Platform.isAndroid) return {'ok': false};
        final ap = await Native.apStart();
        if (ap['err'] != null || ap['ssid'] == null) return {'ok': false, 'err': ap['err'] ?? 'acilmadi'};
        _directPeer = peer.id;
        _directSince = DateTime.now();
        _watchDirect();
        notifyListeners();
        return {'ok': true, 'ssid': ap['ssid'], 'pass': ap['pass'], 'ip': ap['ip']};
      case 'dogrudan':
        // Telefon erişim noktası açtı: bilgisayar ona bağlansın
        if (!_paired(peer) || !Platform.isWindows) return {'ok': false};
        final err = await _joinAp(peer, m['ssid']?.toString() ?? '', m['pass']?.toString() ?? '', m['ip']?.toString());
        return {'ok': err == null, if (err != null) 'err': err};
      case 'dogrudanBitti':
        if (_directPeer == peer.id) await _endDirect(notify: false);
        return null;
      case 'kasaAnahtar':
        // Bilgisayar "telefondan onayla"yı kuruyor: anahtarı bu telefonun güvenli deposunda tut
        if (!_paired(peer) || m['anahtar'] is! String) return {'ok': false};
        await _secPut('kasaOnay_${peer.id}', m['anahtar'] as String);
        return {'ok': true};
      case 'kasaOnay':
        // Bilgisayar kasasını açmak istiyor: kullanıcıya sor (en fazla 80 sn)
        if (!_paired(peer)) return {'ok': false};
        final key = await _secGet('kasaOnay_${peer.id}');
        if (key == null) return {'ok': false, 'yok': true};
        _kasaAsk?.complete(false);
        final c = Completer<bool>();
        _kasaAsk = c;
        kasaAskPeer = peer;
        _emit(KopruEvent('kasaOnay', peer: peer));
        unawaited(Notifier.show(L('{0} kasasını açmak istiyor', [peer.name]), L('Sen misin? Onaylamak için dokun'), always: true));
        final ok = await c.future.timeout(const Duration(seconds: 80), onTimeout: () => false);
        if (identical(_kasaAsk, c)) {
          _kasaAsk = null;
          kasaAskPeer = null;
        }
        notifyListeners();
        return ok ? {'ok': true, 'anahtar': key} : {'ok': false};
      case 'kasaHave':
        // Karşı cihaz kasasındakileri göndermek istiyor: hangileri bende yok? (kasa açık olmalı)
        if (!_paired(peer)) return {'ok': false};
        if (!Kasa.i.isOpen) return {'ok': false, 'locked': true};
        final mine = {for (final x in Kasa.i.items) '${x.name}|${x.size}'};
        final list = (m['items'] as List?) ?? const [];
        return {
          'ok': true,
          'need': [
            for (var i = 0; i < list.length; i++)
              if (list[i] is List && (list[i] as List).length == 2 && !mine.contains('${list[i][0]}|${list[i][1]}')) i,
          ],
        };
      case 'status':
        final name = m['name']?.toString();
        if (name != null && name.isNotEmpty && name != peer.name) {
          peer.name = name;
          _savePeers();
        }
        if (m['battery'] is num) peer.battery = (m['battery'] as num).toInt();
        peer.charging = m['charging'] == true;
        peer.smsOk = m['sms'] == true;
        _batteryAlert(peer);
        notifyListeners();
        return {'ok': true, ..._statusFields()};
      case 'text':
        final text = m['text']?.toString() ?? '';
        if (text.isEmpty) return null;
        lastIncoming = IncomingText(peer.name, text, DateTime.now());
        await _addHistory(HistoryItem(
          kind: looksLikeLink(text) ? 'link' : 'text',
          name: text,
          incoming: true,
          peerName: peer.name,
          at: DateTime.now(),
        ));
        final link = looksLikeLink(text);
        if (m['open'] == true && link) {
          // "Telefona/Bilgisayara gönder": bağlantı hemen açılsın
          if (Platform.isWindows) {
            await launchUrl(Uri.parse(linkUrl(text)), mode: LaunchMode.externalApplication);
          } else if (await Native.isForeground()) {
            await Native.openInPusula(linkUrl(text));
          } else {
            await Notifier.show(L('{0}: bağlantı', [peer.name]), L('Dokun, Pusula\'da aç · {0}', [text]), url: linkUrl(text), always: true);
          }
        } else {
          await Notifier.show(link ? L('{0}: bağlantı', [peer.name]) : L('{0}: metin', [peer.name]), text,
              url: link ? linkUrl(text) : null);
        }
        _emit(KopruEvent('text', peer: peer, text: text));
        return null;
      case 'clip':
        final text = m['text']?.toString() ?? '';
        if (text.isEmpty) return null;
        if (isPhone) {
          // Bilgisayarın panosu: telefonda "Kopyala" ile alınır
          peer.clip = text;
          _addClip(text, peer.name);
          peer.clipAt = DateTime.now();
          notifyListeners();
        } else {
          // Telefondan "Panoyu gönder": doğrudan bilgisayarın panosuna
          _lastClipSeen = text;
          _addClip(text, peer.name);
          await Clipboard.setData(ClipboardData(text: text));
          myClip = text;
          myClipAt = DateTime.now();
          lastIncoming = IncomingText(peer.name, text, DateTime.now(), fromClipboard: true);
          await _addHistory(HistoryItem(
            kind: looksLikeLink(text) ? 'link' : 'text',
            name: text,
            incoming: true,
            peerName: peer.name,
            at: DateTime.now(),
          ));
          _emit(KopruEvent('clipCopied', peer: peer, text: text));
        }
        return null;
      case 'ring':
        if (isPhone) {
          await Native.ring(peer.name);
          _emit(KopruEvent('ring', peer: peer));
        }
        return null;
      case 'ringStop':
        if (isPhone) {
          await Native.stopRing();
          _emit(KopruEvent('ringStop', peer: peer));
        }
        return null;
      case 'media':
        if (!peer.control) return {'error': 'izin'};
        if (Platform.isWindows && !WinInput.key(m['key']?.toString() ?? '', times: (m['key'] == 'volup' || m['key'] == 'voldown') ? 2 : 1)) {
          await _mediaKey(m['key']?.toString() ?? '');
        }
        return null;
      case 'locate':
        if (!isPhone) return {'error': 'yok'};
        if (!locateAllowed) return {'error': 'kapali'};
        final loc = await Native.locate();
        if (loc == null) return {'error': 'yok'};
        if (loc['permission'] == false) return {'error': 'izin'};
        return {'loc': loc};
      case 'input':
        if (!peer.control) return {'error': 'izin'};
        if (Platform.isWindows) await _input(m);
        return null;
      case 'power':
        if (!peer.control) return {'error': 'izin'};
        if (Platform.isWindows) await _power(m['a']?.toString() ?? '');
        return null;
      case 'mlist':
        if (!isPhone) return {'error': 'yok'};
        if (!browseAllowed) return {'error': 'kapali'};
        final items = await Native.listMedia(m['kind']?.toString() ?? 'img', (m['offset'] as num?)?.toInt() ?? 0,
            ((m['limit'] as num?)?.toInt() ?? 60).clamp(1, 120));
        if (items == null) {
          await Notifier.show(L('{0} fotoğraflarına bakmak istiyor', [peer.name]),
              L('Pusula Köprü\'yü açıp fotoğraflara erişim izni ver.'), always: true);
          return {'error': 'izin'};
        }
        return {'items': items};
      case 'mthumb':
        if (!isPhone || !browseAllowed) return {'error': 'kapali'};
        final b = await Native.thumb(m['id']?.toString() ?? '', ((m['px'] as num?)?.toInt() ?? 200).clamp(64, 400));
        return b == null ? {'error': 'yok'} : {'data': base64Encode(b)};
      case 'mpull':
        if (!isPhone || !browseAllowed) return {'error': 'kapali'};
        final wanted = ((m['items'] as List?) ?? const []).whereType<Map>().take(200).toList();
        () async {
          final paths = <String>[];
          for (final it in wanted) {
            final path = await Native.copyMedia(it['id'].toString(), it['name']?.toString() ?? 'dosya');
            if (path != null) paths.add(path);
          }
          if (paths.isNotEmpty) sendFiles(peer, paths, deleteAfter: true);
        }();
        return {'ok': true, 'n': wanted.length};
      case 'smsThreads' || 'smsThread' || 'smsSend':
        // SMS: yalnız telefonda "Bilgisayar SMS'lerimi okuyup gönderebilsin" açıksa
        if (!isPhone || !smsSupported || !smsAllowed) return {'error': 'kapali'};
        if (!await Native.smsPermission()) {
          await Notifier.show(L('{0} SMS\'lerine bakmak istiyor', [peer.name]), L('Pusula Köprü\'yü açıp SMS iznini ver.'), always: true);
          return {'error': 'izin'};
        }
        switch (m['t']) {
          case 'smsThreads':
            return {'items': await Native.smsThreads(((m['limit'] as num?)?.toInt() ?? 50).clamp(1, 200)) ?? []};
          case 'smsThread':
            return {'items': await Native.smsMessages((m['thread'] as num?)?.toInt() ?? -1, ((m['limit'] as num?)?.toInt() ?? 100).clamp(1, 500)) ?? []};
          default:
            final to = m['to']?.toString().trim() ?? '';
            final body = m['body']?.toString() ?? '';
            if (to.isEmpty || body.isEmpty || body.length > 2000 || !RegExp(r'^[+0-9 ()-]{2,30}$').hasMatch(to)) return {'error': 'bicim'};
            return {'ok': await Native.smsSend(to, body)};
        }
      case 'flist' || 'fpull' || 'fdel':
        // Telefonun bütün dosyaları: yalnız "Dosyalarıma bakılabilsin" açıksa ve "Tüm dosyalara erişim" verildiyse
        if (!isPhone || !browseAllowed) return {'error': 'kapali'};
        if (!await Native.allFilesGranted()) {
          await Notifier.show(L('{0} telefonun dosyalarına bakmak istiyor', [peer.name]),
              L('Pusula Köprü\'yü açıp "Tüm dosyalara erişim" iznini ver.'), always: true);
          return {'error': 'izin'};
        }
        return await _phoneFiles(peer, m);
      case 'notif':
        if (!Platform.isWindows) return null;
        final n = PhoneNotif.fromMsg(m, peer.id);
        if (n.key.isEmpty) return null;
        phoneNotifs.removeWhere((x) => x.key == n.key);
        phoneNotifs.insert(0, n);
        if (phoneNotifs.length > 50) phoneNotifs.removeRange(50, phoneNotifs.length);
        notifyListeners();
        await Notifier.show(n.title.isEmpty ? n.app : '${n.app} · ${n.title}', n.text);
        return null;
      case 'notifGone':
        phoneNotifs.removeWhere((x) => x.key == m['key']);
        notifyListeners();
        return null;
      case 'notifReply':
        if (!Platform.isAndroid) return {'ok': false};
        return {'ok': await Native.replyNotification(m['key']?.toString() ?? '', m['text']?.toString() ?? '')};
      case 'lock':
        if (!peer.control) return {'error': 'izin'};
        if (Platform.isWindows) {
          await Process.run('rundll32.exe', ['user32.dll,LockWorkStation']);
        }
        return null;
      case 'unpair':
        peer.dropSessions();
        _storeKeys.remove(peer.id);
        _dropRelay(peer.id);
        peers.removeWhere((p) => p.id == peer.id);
        await _savePeers();
        _emit(KopruEvent('unpaired', peer: peer));
        notifyListeners();
        return null;
    }
    return null;
  }

  // ---------------------------------------------------------------- cihaz bulma

  Future<void> _startDiscovery() async {
    try {
      final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, kDiscoveryPort, reuseAddress: true);
      s.broadcastEnabled = true;
      s.listen((ev) {
        if (ev != RawSocketEvent.read) return;
        Datagram? d;
        while ((d = s.receive()) != null) {
          _onDatagram(d!);
        }
        // Ağ yokken (Wi-Fi kapalı, kablo çıkmış) yayın hatası buraya düşer; yakalanmazsa uygulama kapanır
      }, onError: (_) {});
      _udp = s;
    } catch (_) {
      // Başka bir kopya açıksa UDP kapalı kalır; bilinen adresler yine denenir.
      try {
        final s = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
        s.broadcastEnabled = true;
        _udp = s;
      } catch (_) {}
    }
  }

  void _onDatagram(Datagram d) {
    try {
      final j = jsonDecode(utf8.decode(d.data));
      if (j is! Map || j['k'] != _kMagic) return;
      final id = j['id']?.toString() ?? '';
      if (id.isEmpty || id == myId) return;
      final port = (j['port'] as num?)?.toInt() ?? kPort;
      final open = j['open']?.toString();
      if (open != null && open.isNotEmpty) {
        final v = visible[id];
        final pub = unb64u(open);
        if (v == null || !sameBytes(v.pub ?? Uint8List(0), pub)) {
          visible[id] = NearbyDevice(id, _short(j['n']?.toString() ?? 'Cihaz', 40), j['p']?.toString() ?? '', d.address.address, port,
              DateTime.now(), pub: pub);
          notifyListeners();
        } else {
          v
            ..address = d.address.address
            ..port = port
            ..seen = DateTime.now();
        }
      } else if (visible.remove(id) != null) {
        notifyListeners();
      }
      final peer = peerById(id);
      if (peer != null) {
        // Paket şifresiz: adresi hemen kabul etmeyiz. Zaten doğrulanmış adresten geliyorsa yalnız
        // "görüldü" tazelenir; yeni bir adresse aday olur ve şifreli bir yoklamayla doğrulanır.
        final addr = d.address.address;
        if (peer.lanOnline && peer.addrs.isNotEmpty && peer.addrs.first == addr && peer.port == port) {
          peer.lastSeen = DateTime.now();
        } else {
          if (peer.candidates.length >= 4 && !peer.candidates.containsKey(addr)) {
            peer.candidates.remove(peer.candidates.keys.first);
          }
          peer.candidates[addr] = port;
          _verifyPeer(peer);
        }
        return;
      }
      if (j['pair'] == true) {
        final n = nearby[id];
        if (n == null) {
          nearby[id] = NearbyDevice(id, _short(j['n']?.toString() ?? 'Cihaz', 40), j['p']?.toString() ?? '', d.address.address, port,
              DateTime.now());
        } else {
          n
            ..address = d.address.address
            ..port = port
            ..seen = DateTime.now();
        }
        notifyListeners();
      } else if (nearby.remove(id) != null) {
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<List<String>> localAddresses() async {
    final out = <String>[];
    try {
      final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4, includeLoopback: false);
      for (final i in ifs) {
        final name = i.name.toLowerCase();
        final virtual = name.contains('vethernet') || name.contains('virtual') || name.contains('vmware') ||
            name.contains('vbox') || name.contains('docker') || name.contains('wsl');
        for (final a in i.addresses) {
          final s = a.address;
          if (s.startsWith('169.254.') || s.startsWith('127.')) continue;
          if (virtual) {
            out.add(s); // sona
          } else {
            out.insert(0, s);
          }
        }
      }
    } catch (_) {}
    // Özel ağ adresleri öne
    int rank(String s) => s.startsWith('192.168.') ? 0 : (s.startsWith('10.') ? 1 : (s.startsWith('172.') ? 2 : 3));
    final sorted = [...out]..sort((a, b) => rank(a).compareTo(rank(b)));
    return sorted;
  }

  Future<void> _announce() async {
    final s = _udp;
    if (s == null) return;
    final pairing = pairSession != null && !pairSession!.expired;
    final data = utf8.encode(jsonEncode({
      'k': _kMagic,
      'v': 1,
      'id': myId,
      'n': myName,
      'p': platform,
      'port': port,
      if (pairing) 'pair': true,
      if (isVisible && _nearPub != null) 'open': b64u(_nearPub!),
    }));
    final targets = <String>{'255.255.255.255'};
    for (final a in await localAddresses()) {
      final parts = a.split('.');
      if (parts.length == 4) targets.add('${parts[0]}.${parts[1]}.${parts[2]}.255');
    }
    for (final t in targets) {
      try {
        s.send(data, InternetAddress(t), kDiscoveryPort);
      } catch (_) {}
    }
    // Eski yakın cihazlar
    final now = DateTime.now();
    final before = nearby.length;
    nearby.removeWhere((_, n) => now.difference(n.seen) > const Duration(seconds: 15));
    final vb = visible.length;
    visible.removeWhere((_, n) => now.difference(n.seen) > const Duration(seconds: 12));
    if (visibleUntil != null && !isVisible) {
      visibleUntil = null;
      _offers.clear();
      unawaited(bt.advertise(false));
      notifyListeners();
    }
    if (nearby.length != before || visible.length != vb) notifyListeners();
  }

  /// Yayın ulaşmayan ağlarda (misafir Wi-Fi, güvenlik duvarı) bilinen adresleri doğrudan dener.
  Future<void> _probeOffline() async {
    for (final p in peers.toList()) {
      if (p.lanOnline) continue;
      final addr = await _reachable(p, timeout: const Duration(milliseconds: 1500));
      if (addr != null) {
        // /v1/hello şifresiz: yanıt vereni aday say, şifreli yoklamayla doğrula
        p.candidates.putIfAbsent(addr, () => p.port);
        await _verifyPeer(p);
      }
    }
    notifyListeners(); // "Bağlı" yazısı süre dolunca da güncellensin
  }

  Future<String?> _hello(String addr, int port, Duration timeout, {String? expectId}) async {
    try {
      final r = await http.get(Uri.http('$addr:$port', '/v1/hello')).timeout(timeout);
      if (r.statusCode != 200) return null;
      final j = jsonDecode(utf8.decode(r.bodyBytes));
      if (j is! Map || j['k'] != _kMagic) return null;
      if (expectId != null && j['id'] != expectId) return null;
      return addr;
    } catch (_) {
      return null;
    }
  }

  /// Adreslerin hepsini aynı anda dener, ilk yanıt vereni döndürür.
  Future<String?> _firstReachable(List<String> addrs, int port, Duration timeout, {String? expectId}) async {
    if (addrs.isEmpty) return null;
    final c = Completer<String?>();
    var pending = addrs.length;
    for (final a in addrs) {
      _hello(a, port, timeout, expectId: expectId).then((r) {
        pending--;
        if (r != null && !c.isCompleted) c.complete(r);
        if (pending == 0 && !c.isCompleted) c.complete(null);
      });
    }
    return c.future;
  }

  Future<String?> _reachable(Peer p, {Duration timeout = const Duration(seconds: 3)}) async {
    if (p.lanOnline && p.addrs.isNotEmpty) return p.addrs.first;
    return _firstReachable(p.addrs, p.port, timeout, expectId: p.id);
  }

  // ---------------------------------------------------------------- eşleştirme

  /// Bilgisayar: QR ve 6 haneli kod üretir; 5 dakika açık kalır.
  Future<String> openPairing() async {
    final kp = await PairCrypto.newKeyPair();
    final pub = await PairCrypto.publicBytes(kp);
    pairSession = PairSession(kp, pub, randomBytes(16), _newCode(), DateTime.now().add(const Duration(minutes: 5)));
    _lockNoticed = false;
    _announce();
    notifyListeners();
    return pairingQr();
  }

  String _newCode() {
    final b = randomBytes(4);
    final v = ((b[0] << 24) | (b[1] << 16) | (b[2] << 8) | b[3]) & 0x7fffffff;
    return (v % 1000000).toString().padLeft(6, '0');
  }

  Future<String> pairingQr() async {
    final s = pairSession!;
    final addrs = await localAddresses();
    return Uri(scheme: 'pusulakopru', host: 'pair', queryParameters: {
      'v': '1',
      'id': myId,
      'n': myName,
      'p': platform,
      'a': addrs.take(5).join(','),
      'port': '$port',
      'k': b64u(s.pub),
      't': b64u(s.token),
    }).toString();
  }

  void closePairing() {
    pairSession = null;
    _announce();
    notifyListeners();
  }

  /// Kodla eşleştirmenin ilk adımı: SPAKE2 (RFC 9382). 6 haneli kod hiçbir zaman ağdan geçmez,
  /// kodun izi de geçmez; araya giren biri yalnız tek bir canlı tahmin hakkı kazanır.
  Future<void> _handlePairCode(HttpRequest req) async {
    final s = pairSession;
    final body = await _readAll(req, 16 * 1024);
    if (s == null || s.expired) return _reply(req, 404);
    final j = jsonDecode(utf8.decode(body));
    if (j is! Map) return _reply(req, 400);
    try {
      return await _replyJson(req, await s.gate.start(Map<String, dynamic>.from(j)));
    } on GateError catch (e) {
      if (e.error == 'kilit') _lockPairing(s);
      return _replyJson(req, {'error': e.error}, e.status);
    }
  }

  bool _lockNoticed = false;
  void _lockPairing(PairSession s) {
    s.gate.lock();
    if (_lockNoticed) return;
    _lockNoticed = true;
    _emit(KopruEvent('error', text: L('Kod çok kez yanlış girildi; eşleştirme penceresi kilitlendi. Yeniden açarak yeni kod alabilirsin.')));
    notifyListeners();
  }

  Future<void> _handlePair(HttpRequest req) async {
    final s = pairSession;
    final body = await _readAll(req, 64 * 1024);
    if (s == null || s.expired) return _reply(req, 404);
    final j = Map<String, dynamic>.from(jsonDecode(utf8.decode(body)) as Map);
    final mode = j['mode']?.toString() ?? 'qr';
    final clientPub = unb64u(j['pub'] as String);
    final proof = unb64u(j['proof'] as String);
    final Uint8List auth;
    if (mode == 'qr') {
      auth = s.token;
    } else if (mode == 'spake') {
      // Kodla eşleştirme: anahtar SPAKE2'den gelir; telefon da kodu bildiğini onaylamalı
      final key = s.gate.finish(j['sid']?.toString(), j['confirm']?.toString());
      if (key == null) {
        if (s.gate.locked) _lockPairing(s);
        return _replyJson(req, {'error': s.gate.locked ? 'kilit' : 'code'}, 403);
      }
      auth = key;
    } else {
      // 1.1 ve öncesinin kodla eşleştirmesi (kod, kanıttan çevrim dışı bulunabiliyordu): artık kabul edilmez
      if (mode == 'code') {
        _emit(KopruEvent('error', text: L('Telefondaki Pusula Köprü eski: kodla eşleşemiyor. Telefonu güncelle ya da QR kodunu okut.')));
      }
      return _replyJson(req, {'error': 'surum'}, 426);
    }
    final expected = await PairCrypto.proof(auth, 'kopru-pair-1', clientPub, s.pub);
    if (!sameBytes(expected, proof)) {
      return _replyJson(req, {'error': 'code'}, 403);
    }
    final key = await PairCrypto.derive(s.keyPair, clientPub, auth);
    final id = j['id'].toString();
    await _dropRelay(id);
    peers.removeWhere((p) => p.id == id);
    final peer = Peer(
      id: id,
      name: j['n']?.toString() ?? 'Cihaz',
      platform: j['p']?.toString() ?? '',
      key: PairKey(key),
      addrs: [if (req.connectionInfo != null) req.connectionInfo!.remoteAddress.address],
      port: (j['port'] as num?)?.toInt() ?? kPort,
    )
      ..lastSeen = DateTime.now()
      ..pairedAt = DateTime.now();
    peers.add(peer);
    _selectedId = peer.id;
    await _prefs.setString('selected', peer.id);
    await _savePeers();
    pairSession = null;
    _onNewPairing(peer, mode == 'qr' ? 'qr' : 'kod');
    final reply = await PairCrypto.proof(auth, 'kopru-pair-2', s.pub, clientPub);
    await _replyJson(req, {'id': myId, 'n': myName, 'p': platform, 'port': port, 'proof': b64u(reply)});
    _announce();
    _emit(KopruEvent('paired', peer: peer));
    _ensureRelays();
    notifyListeners();
  }

  /// Telefon: bilgisayardaki QR'ı okuttuktan sonra.
  Future<Peer> pairWithQr(String qr) async {
    final u = Uri.parse(qr.trim());
    if (u.scheme != 'pusulakopru' || u.host != 'pair') {
      throw KopruError(L('Bu bir Pusula Köprü kodu değil.'));
    }
    final q = u.queryParameters;
    final addrs = (q['a'] ?? '').split(',').where((e) => e.isNotEmpty).toList();
    final port = int.tryParse(q['port'] ?? '') ?? kPort;
    final pub = unb64u(q['k'] ?? '');
    final token = unb64u(q['t'] ?? '');
    if (pub.length != 32 || token.length < 16 || addrs.isEmpty) throw KopruError(L('Kod eksik okundu, tekrar dene.'));
    final addr = await _firstReachable(addrs, port, const Duration(seconds: 4), expectId: q['id']);
    if (addr == null) {
      throw KopruError(L('Bilgisayara ulaşılamadı. İki cihaz da aynı Wi-Fi\'de mi? Windows güvenlik duvarı sorduysa "İzin ver" de.'));
    }
    return _pairWith(addr, port, pub, token, 'qr');
  }

  /// Telefon: yakındaki bilgisayarı seçip 6 haneli kodu girince. SPAKE2 ile: kod ağdan geçmez,
  /// araya giren biri onu kayıttan çözemez.
  Future<Peer> pairWithCode(NearbyDevice d, String code) async {
    final c = code.replaceAll(RegExp(r'\D'), '');
    if (c.length != 6) throw KopruError(L('Kod 6 haneli olmalı.'));
    final http.Response r;
    try {
      r = await http.get(Uri.http('${d.address}:${d.port}', '/v1/pair/info')).timeout(const Duration(seconds: 4));
    } catch (_) {
      throw KopruError(L('Bilgisayara ulaşılamadı.'));
    }
    if (r.statusCode != 200) throw KopruError(L('Bilgisayarda eşleştirme penceresi kapanmış.'));
    final j = jsonDecode(utf8.decode(r.bodyBytes)) as Map;
    if (j['spake'] == null) {
      throw KopruError(L('Bilgisayardaki Pusula Köprü eski. Güncelle ya da QR koduyla eşleştir.'));
    }
    final serverPub = unb64u(j['pub'] as String);
    Future<Map<String, dynamic>> post(Map<String, dynamic> body) async {
      final http.Response r2;
      try {
        r2 = await http
            .post(Uri.http('${d.address}:${d.port}', '/v1/pair/code'),
                headers: {'content-type': 'application/json'}, body: jsonEncode(body))
            .timeout(const Duration(seconds: 8));
      } catch (_) {
        throw KopruError(L('Bilgisayara ulaşılamadı.'));
      }
      if (r2.statusCode == 403) {
        throw KopruError(L('Kod çok kez yanlış girildi. Bilgisayarda eşleştirme penceresini kapatıp yeniden aç.'));
      }
      if (r2.statusCode == 404) throw KopruError(L('Bilgisayarda eşleştirme penceresi kapanmış.'));
      if (r2.statusCode != 200) throw KopruError(L('Eşleştirme başarısız oldu.'));
      return Map<String, dynamic>.from(jsonDecode(utf8.decode(r2.bodyBytes)) as Map);
    }

    final Uint8List key;
    final Map<String, dynamic> extra;
    try {
      (key, extra) = await codeClient(c, post);
    } on CodeWrong {
      throw KopruError(L('Kod yanlış. Bilgisayardaki kodu tekrar gir.'));
    } on FormatException {
      throw KopruError(L('Eşleştirme başarısız oldu.'));
    }
    return _pairWith(d.address, d.port, serverPub, key, 'spake', extra: extra);
  }

  Future<Peer> _pairWith(String addr, int port, Uint8List serverPub, Uint8List auth, String mode,
      {Map<String, dynamic> extra = const {}}) async {
    final kp = await PairCrypto.newKeyPair();
    final pub = await PairCrypto.publicBytes(kp);
    final proof = await PairCrypto.proof(auth, 'kopru-pair-1', pub, serverPub);
    final http.Response r;
    try {
      r = await http
          .post(Uri.http('$addr:$port', '/v1/pair'),
              headers: {'content-type': 'application/json'},
              body: jsonEncode({
                'mode': mode,
                'id': myId,
                'n': myName,
                'p': platform,
                'port': this.port,
                'pub': b64u(pub),
                'proof': b64u(proof),
                ...extra,
              }))
          .timeout(const Duration(seconds: 8));
    } catch (_) {
      throw KopruError(L('Bilgisayara ulaşılamadı.'));
    }
    if (r.statusCode == 403) {
      throw KopruError(mode == 'spake' ? L('Kod yanlış. Bilgisayardaki kodu tekrar gir.') : L('Kod geçersiz, bilgisayarda yeni kod aç.'));
    }
    if (r.statusCode == 426) {
      throw KopruError(L('Bilgisayardaki Pusula Köprü eski. Güncelle ya da QR koduyla eşleştir.'));
    }
    if (r.statusCode == 404) throw KopruError(L('Bilgisayarda eşleştirme penceresi kapanmış.'));
    if (r.statusCode != 200) throw KopruError(L('Eşleştirme başarısız oldu.'));
    final j = Map<String, dynamic>.from(jsonDecode(utf8.decode(r.bodyBytes)) as Map);
    final expected = await PairCrypto.proof(auth, 'kopru-pair-2', serverPub, pub);
    if (!sameBytes(expected, unb64u(j['proof'] as String))) {
      throw KopruError(L('Bilgisayar doğrulanamadı; eşleştirme durduruldu.'));
    }
    final key = await PairCrypto.derive(kp, serverPub, auth);
    final id = j['id'].toString();
    await _dropRelay(id);
    peers.removeWhere((p) => p.id == id);
    final peer = Peer(
      id: id,
      name: j['n']?.toString() ?? 'Bilgisayar',
      platform: j['p']?.toString() ?? '',
      key: PairKey(key),
      addrs: [addr],
      port: (j['port'] as num?)?.toInt() ?? port,
    )
      ..lastSeen = DateTime.now()
      ..pairedAt = DateTime.now();
    peers.add(peer);
    _selectedId = peer.id;
    await _prefs.setString('selected', peer.id);
    await _savePeers();
    nearby.remove(id);
    _onNewPairing(peer, mode == 'qr' ? 'qr' : 'kod');
    _emit(KopruEvent('paired', peer: peer));
    _ensureRelays();
    notifyListeners();
    if (isPhone) {
      sendStatus(only: peer);
      Native.requestNotifications();
      if (background) Native.setBackground(true);
    }
    return peer;
  }

  /// Bu cihazın bilgisayarı yönetme izni (fare/klavye, medya, kilitle/kapat).
  Future<void> setControl(Peer p, bool v) async {
    p.control = v;
    await _savePeers();
    notifyListeners();
  }

  Future<void> unpair(Peer p) async {
    _logPair(PairEvent(kind: 'removed', name: p.name, how: '', at: DateTime.now()));
    await _send(p, {'t': 'unpair'});
    p.dropSessions();
    _storeKeys.remove(p.id);
    peers.removeWhere((x) => x.id == p.id);
    phoneNotifs.removeWhere((n) => n.peerId == p.id);
    await _dropRelay(p.id);
    await _savePeers();
    if (peers.isEmpty) Native.setBackground(false);
    notifyListeners();
  }

  // ---------------------------------------------------------------- iletiler

  /// Eşleşmiş cihaza ileti: kuantuma dayanıklı oturum anahtarıyla (gerekirse önce el sıkışır).
  Future<Map<String, dynamic>?> _send(Peer p, Map<String, dynamic> m, {Duration replyTimeout = const Duration(seconds: 15)}) async {
    final keepable = kKeepable.contains(m['t']);
    for (var attempt = 0; attempt < 2; attempt++) {
      final key = await _wireKey(p, queued: keepable);
      if (key == null) return null;
      final stale = <bool>[false];
      final r = await _sendWith(p, m, key, replyTimeout: replyTimeout, stale: stale);
      if (key is SessionKey && key.sid != b64u(utf8.encode('bekleyen')) && (stale.first || r?['error'] == 'oturum')) {
        _forgetSession(p, key); // karşı taraf bu oturumu bilmiyor: yenisini kur, bir kez daha dene
        continue;
      }
      if (r?['error'] == 'surum') {
        p.outdatedVersion = r?['v']?.toString();
        _setLinkProblem(p, 'surum');
      }
      return r;
    }
    return null;
  }

  /// [lanOnly]: yalnız aynı ağda, doğrudan (ör. McEliece'in ~1 MB'lık açık anahtarı sunucudan geçmez).
  Future<Map<String, dynamic>?> _sendWith(Peer p, Map<String, dynamic> m, PairKey key,
      {Duration replyTimeout = const Duration(seconds: 15), List<bool>? stale, bool lanOnly = false}) async {
    final wantsReply = _needsReply.contains(m['t']);
    final rid = wantsReply ? b64u(randomBytes(9)) : null;
    if (rid != null) m = {...m, 'rid': rid};
    final body = await key.sealJson(_stamp(m));
    final tried = <String>{};
    Future<Map<String, dynamic>?> tryAddr(String a, {int? toPort, Duration? timeout}) async {
      tried.add(a);
      try {
        final r = await http
            .post(Uri.http('$a:${toPort ?? p.port}', '/v1/msg'),
                headers: {'x-k-from': myId, 'x-k-port': '$port', 'content-type': 'application/octet-stream'},
                body: body)
            .timeout(timeout ?? (lanOnly ? replyTimeout : const Duration(seconds: 6)));
        if (r.statusCode == 403 && stale != null) stale[0] = true;
        if (r.statusCode != 200) return null;
        final out = await key.openJson(r.bodyBytes); // açılabiliyorsa karşıdaki gerçekten o cihaz
        _seen(p, a, toPort);
        return out;
      } catch (_) {
        return null;
      }
    }

    final link = _relays[p.id];
    final relayReady = relayOn && link != null && link.connected;
    if (p.lanOnline && p.addrs.isNotEmpty) {
      // Aynı ağda görülüyor: doğrudan
      final r = await tryAddr(p.addrs.first);
      if (r != null) return r;
    }
    // Keşif paketinden gelen, doğrulanmamış adresler: yanıt şifreyle açılırsa adres kabul edilir
    for (final c in p.candidates.entries.toList()) {
      if (tried.contains(c.key)) continue;
      final r = await tryAddr(c.key, toPort: c.value, timeout: const Duration(seconds: 2));
      if (r != null) return r;
      p.candidates.remove(c.key);
    }
    if (!(relayReady && p.relayOnline)) {
      // Sunucuda görünmüyor: bilinen yerel adresleri hızlıca (aynı anda) dene
      final a = await _firstReachable(p.addrs.where((x) => !tried.contains(x)).toList(), p.port,
          const Duration(milliseconds: 1500), expectId: p.id);
      if (a != null) {
        final r = await tryAddr(a);
        if (r != null) return r;
      }
    }
    if (lanOnly) return null;
    // Aynı ağda değil: sunucu üzerinden (şifreli). Metin gibi kalıcı şeyler karşı taraf çevrim dışıysa
    // sunucuda bekler; çaldırma, kumanda gibi anlık işler beklemez.
    if (relayReady) {
      final keepable = kKeepable.contains(m['t']);
      if (!p.relayOnline && !keepable) return null;
      if (rid != null) {
        final c = Completer<Map<String, dynamic>?>();
        _pendingReplies[rid] = c;
        if (!link.send(body)) {
          _pendingReplies.remove(rid);
          return null;
        }
        try {
          return await c.future.timeout(replyTimeout);
        } catch (_) {
          _pendingReplies.remove(rid);
          return null;
        }
      }
      if (link.send(body, keep: keepable)) {
        return {'ok': true, 'relay': true, if (!p.relayOnline) 'queued': true};
      }
    }
    return null;
  }

  Future<bool> sendText(Peer p, String text, {bool open = false}) async {
    final t = text.trim();
    if (t.isEmpty) return false;
    final ok = await _send(p, {'t': 'text', 'text': t, if (open) 'open': true}) != null;
    if (ok) {
      await _addHistory(HistoryItem(
          kind: looksLikeLink(t) ? 'link' : 'text', name: t, incoming: false, peerName: p.name, at: DateTime.now()));
    }
    return ok;
  }

  /// Bu cihazın panosunu karşıya gönderir.
  Future<bool?> sendClipboard(Peer p) async {
    final d = await Clipboard.getData(Clipboard.kTextPlain);
    final t = d?.text?.trim() ?? '';
    if (t.isEmpty) return null;
    final ok = await _send(p, {'t': 'clip', 'text': t.length > 100000 ? t.substring(0, 100000) : t}) != null;
    if (ok) {
      _addClip(t, L('Bu telefon'));
      await _addHistory(HistoryItem(
          kind: looksLikeLink(t) ? 'link' : 'text', name: t, incoming: false, peerName: p.name, at: DateTime.now()));
    }
    return ok;
  }

  Future<bool> ring(Peer p) async => await _send(p, {'t': 'ring'}) != null;
  Future<bool> stopRemoteRing(Peer p) async => await _send(p, {'t': 'ringStop'}) != null;
  Future<bool> lockComputer(Peer p) async => await _send(p, {'t': 'lock'}) != null;
  Future<bool> media(Peer p, String key) async => await _send(p, {'t': 'media', 'key': key}) != null;

  /// Bilgisayar: telefondaki bir bildirime yanıt.
  Future<bool> replyNotif(PhoneNotif n, String text) async {
    final p = peerById(n.peerId);
    if (p == null) return false;
    final r = await _send(p, {'t': 'notifReply', 'key': n.key, 'text': text});
    final ok = r?['ok'] == true;
    if (ok) {
      n.replied = text;
      notifyListeners();
    }
    return ok;
  }

  void dismissNotif(PhoneNotif n) {
    phoneNotifs.remove(n);
    notifyListeners();
  }

  /// Telefon: bildirimi bilgisayar(lar)a ilet.
  void _mirrorOut(Map<String, dynamic> m) {
    if (!mirror) return;
    for (final p in peers.where((p) => p.online && p.isComputer)) {
      _send(p, {'t': 'notif', ...m});
    }
  }

  /// Windows: telefondan dokunmatik yüzey ve klavye.
  Future<void> _input(Map<String, dynamic> m) async {
    int n(String k) => (m[k] as num?)?.round() ?? 0;
    switch (m['k']) {
      case 'move':
        WinInput.move(n('dx'), n('dy'));
      case 'click':
        WinInput.click(right: m['right'] == true, double: m['double'] == true);
      case 'drag':
        WinInput.leftButton(m['down'] == true);
      case 'scroll':
        WinInput.scroll(n('dx'), n('dy'));
      case 'key':
        WinInput.key(m['name']?.toString() ?? '', times: n('times').clamp(1, 20));
      case 'type':
        // Yazı: panoya koy, Ctrl+V, eski panoyu geri yükle
        final text = m['text']?.toString() ?? '';
        if (text.isEmpty) return;
        String? old;
        try {
          old = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
        } catch (_) {}
        _lastClipSeen = text;
        await Clipboard.setData(ClipboardData(text: text));
        await Future.delayed(const Duration(milliseconds: 60));
        WinInput.key('paste');
        await Future.delayed(const Duration(milliseconds: 250));
        if (old != null) {
          _lastClipSeen = old;
          await Clipboard.setData(ClipboardData(text: old));
        }
    }
  }

  Future<void> _power(String a) async {
    try {
      switch (a) {
        case 'lock':
          await Process.run('rundll32.exe', ['user32.dll,LockWorkStation']);
        case 'sleep':
          await Process.run('rundll32.exe', ['powrprof.dll,SetSuspendState', '0,1,0']);
        case 'restart':
          await Process.run('shutdown', ['/r', '/t', '5', '/c', 'Pusula Köprü: telefondan yeniden başlatıldı']);
        case 'shutdown':
          await Process.run('shutdown', ['/s', '/t', '5', '/c', 'Pusula Köprü: telefondan kapatıldı']);
      }
    } catch (_) {}
  }

  // Telefon tarafı: kumanda iletileri (hareketler toplanıp ~30 ms'de bir gönderilir)
  double _mx = 0, _my = 0;
  Timer? _moveTimer;
  void mouseMove(Peer p, double dx, double dy) {
    _mx += dx;
    _my += dy;
    _moveTimer ??= Timer(const Duration(milliseconds: 30), () {
      _moveTimer = null;
      final x = _mx.round(), y = _my.round();
      _mx -= x;
      _my -= y;
      if (x != 0 || y != 0) _send(p, {'t': 'input', 'k': 'move', 'dx': x, 'dy': y});
    });
  }

  double _sx = 0, _sy = 0;
  Timer? _scrollTimer;
  void mouseScroll(Peer p, double dx, double dy) {
    _sx += dx;
    _sy += dy;
    _scrollTimer ??= Timer(const Duration(milliseconds: 50), () {
      _scrollTimer = null;
      final x = _sx.round(), y = _sy.round();
      _sx -= x;
      _sy -= y;
      if (x != 0 || y != 0) _send(p, {'t': 'input', 'k': 'scroll', 'dx': x, 'dy': y});
    });
  }

  Future<bool> input(Peer p, Map<String, dynamic> m) async => await _send(p, {'t': 'input', ...m}) != null;
  Future<bool> power(Peer p, String a) async => await _send(p, {'t': 'power', 'a': a}) != null;

  /// Windows: medya ve ses tuşları (telefondan kumanda).
  Future<void> _mediaKey(String key) async {
    const codes = {'playpause': 179, 'next': 176, 'prev': 177, 'volup': 175, 'voldown': 174, 'mute': 173};
    final c = codes[key];
    if (c == null) return;
    final times = (key == 'volup' || key == 'voldown') ? 3 : 1;
    try {
      await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-WindowStyle',
        'Hidden',
        '-Command',
        '\$w = New-Object -ComObject WScript.Shell; 1..$times | ForEach-Object { \$w.SendKeys([char]$c) }',
      ]);
    } catch (_) {}
  }

  /// Telefon: son ekran görüntüsünü gönderir. null: gönderildi (toplu kimlik döner)
  Future<(String?, String?)> sendLatestScreenshot(Peer p) async {
    final r = await Native.latestScreenshot();
    if (r == null) return (null, L('Ekran görüntüsü okunamadı'));
    if (r['permission'] == true) return (null, L('Fotoğraflara erişim izni ver, sonra tekrar dene'));
    final path = r['path']?.toString();
    if (path == null) return (null, L('Ekran görüntüsü bulunamadı'));
    return (sendFiles(p, [path]), null);
  }

  Future<void> sendStatus({Peer? only}) async {
    final b = await Native.battery();
    final m = {
      't': 'status',
      ..._statusFields(),
      if (b != null && b.$1 >= 0) 'battery': b.$1,
      if (b != null) 'charging': b.$2,
      if (smsSupported && smsAllowed) 'sms': true,
    };
    for (final p in only != null ? [only] : peers.where((p) => p.online).toList()) {
      final r = await _send(p, m);
      if (r != null) {
        final macs = r['macs'];
        if (macs is Map && macs.isNotEmpty) {
          final mac = macs[p.addrs.isNotEmpty ? p.addrs.first : ''] ?? macs.values.first;
          if (mac != null) _prefs.setString('mac:${p.id}', mac.toString());
        }
        final n = r['name']?.toString();
        if (n != null && n.isNotEmpty && n != p.name) {
          p.name = n;
          _savePeers();
          notifyListeners();
        }
      }
    }
  }

  void dismissIncoming() {
    lastIncoming = null;
    notifyListeners();
  }

  Future<void> _pollClipboard() async {
    if (!Platform.isWindows) return;
    String? t;
    try {
      t = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    } catch (_) {
      return;
    }
    if (t == null || t.trim().isEmpty || t == _lastClipSeen) return;
    _lastClipSeen = t;
    if (!_clipPrimed) {
      // Açılıştaki pano gönderilmez; yalnız bundan sonra kopyalananlar
      _clipPrimed = true;
      return;
    }
    myClip = t;
    myClipAt = DateTime.now();
    _addClip(t, L('Bu bilgisayar'));
    notifyListeners();
    if (!clipShare) return;
    final text = t.length > 100000 ? t.substring(0, 100000) : t;
    for (final p in peers.where((p) => p.online && p.isPhone)) {
      _send(p, {'t': 'clip', 'text': text});
    }
  }

  // ---------------------------------------------------------------- dosyalar

  /// Dosyaları sırayla gönderir. Toplu gönderimin kimliğini döndürür (gönderim ekranı için).
  /// Klasörler içindeki dosyalarla birlikte gönderilir; karşıda aynı klasör yapısı kurulur.
  String sendFiles(Peer p, List<String> paths, {bool deleteAfter = false, bool print = false, bool kasa = false, bool emanet = false, String? batch}) {
    final b = batch ?? b64u(randomBytes(6));
    final items = <(ActiveTransfer, File)>[];
    void add(File f, String dir) {
      final t = ActiveTransfer(
        id: b64u(randomBytes(9)),
        name: f.path.split(RegExp(r'[\\/]')).last,
        size: f.lengthSync(),
        incoming: false,
        peerId: p.id,
        batch: b,
        dir: dir,
        print: print,
        kasa: kasa,
        emanet: emanet,
      );
      active.add(t);
      items.add((t, f));
    }

    for (final path in paths) {
      final type = FileSystemEntity.typeSync(path);
      if (type == FileSystemEntityType.file) {
        add(File(path), '');
      } else if (type == FileSystemEntityType.directory) {
        final root = Directory(path);
        final base = root.path.split(RegExp(r'[\\/]')).where((e) => e.isNotEmpty).last;
        try {
          for (final e in root.listSync(recursive: true, followLinks: false)) {
            if (e is! File) continue;
            final rel = e.parent.path.substring(root.path.length).replaceAll('\\', '/');
            add(e, '$base$rel'.replaceAll(RegExp(r'/+$'), ''));
            if (items.length >= 2000) break;
          }
        } catch (_) {}
      }
    }
    notifyListeners();
    () async {
      for (final (t, f) in items) {
        if (t.cancelRequested) {
          t.state = 'cancelled';
          continue;
        }
        await _sendFile(p, f, t);
        if (t.paused) continue; // sürünce geçmişe yazılır
        if (t.emanet) {
          // Emanet paketi geçmişe yazılmaz; gönderilince sahibindeki kopya silinir
          if (t.state == 'done') {
            try {
              f.deleteSync();
            } catch (_) {}
          }
          continue;
        }
        await _addHistory(HistoryItem(
          kind: 'file',
          name: t.name,
          incoming: false,
          peerName: p.name,
          at: DateTime.now(),
          size: t.size,
          location: kasa ? null : f.path,
          mime: mimeFor(t.name),
          ok: t.state == 'done',
        ));
        if (deleteAfter) {
          try {
            f.deleteSync();
            if (kasa) f.parent.deleteSync();
          } catch (_) {}
        }
      }
      _cleanupLater();
    }();
    return b;
  }

  // ---------------------------------------------------------------- otomatik eylemler

  Future<void> setAutoLock(bool v) async {
    autoLock = v;
    await _prefs.setBool('autoLock', v);
    notifyListeners();
  }

  Future<void> setAutoWake(bool v) async {
    autoWake = v;
    await _prefs.setBool('autoWake', v);
    notifyListeners();
  }

  Future<void> setBatteryAlerts(bool v) async {
    batteryAlerts = v;
    await _prefs.setBool('batteryAlerts', v);
    notifyListeners();
  }

  Future<void> _automations() async {
    final now = DateTime.now();
    if (Platform.isWindows && autoLock) {
      // Telefon (aynı Wi-Fi'de görülmüşken) 2 dakika görünmezse bilgisayarı kilitle
      for (final p in peers.where((p) => p.isPhone)) {
        if (p.lanOnline) {
          _wasNear[p.id] = now;
          _lockedFor.remove(p.id);
        } else {
          final last = _wasNear[p.id];
          if (last != null && now.difference(last) > const Duration(minutes: 2) && !_lockedFor.contains(p.id)) {
            _lockedFor.add(p.id);
            await Process.run('rundll32.exe', ['user32.dll,LockWorkStation']);
          }
        }
      }
    }
    if (isPhone && autoWake) {
      // Bilgisayarla aynı ağa gelince (ve bilgisayar görünmüyorsa) Wake-on-LAN
      for (final p in peers.where((p) => p.isComputer && !p.lanOnline && p.addrs.isNotEmpty)) {
        final mac = _prefs.getString('mac:${p.id}');
        if (mac == null) continue;
        if (_lastWake != null && now.difference(_lastWake!) < const Duration(minutes: 10)) continue;
        final mine = await localAddresses();
        String net(String a) => a.split('.').take(3).join('.');
        if (!mine.any((a) => net(a) == net(p.addrs.first))) continue;
        _lastWake = now;
        await wake(p);
      }
    }
  }

  /// Wake-on-LAN "sihirli paket" (bilgisayarın ağ kartında açık olmalı).
  Future<bool> wake(Peer p) async {
    final mac = _prefs.getString('mac:${p.id}');
    if (mac == null) return false;
    final bytes = mac.split(':').map((h) => int.parse(h, radix: 16)).toList();
    if (bytes.length != 6) return false;
    final packet = Uint8List.fromList([...List.filled(6, 0xFF), for (var i = 0; i < 16; i++) ...bytes]);
    try {
      final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      sock.broadcastEnabled = true;
      final targets = {'255.255.255.255', if (p.addrs.isNotEmpty) '${p.addrs.first.split('.').take(3).join('.')}.255'};
      for (final t in targets) {
        for (final port in [9, 7]) {
          sock.send(packet, InternetAddress(t), port);
        }
      }
      sock.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  bool canWake(Peer p) => _prefs.getString('mac:${p.id}') != null;

  void _batteryAlert(Peer p) {
    if (!isDesktopOS || !batteryAlerts || p.battery == null) return;
    final b = p.battery!;
    String? kind;
    if (!p.charging && b <= 15) kind = 'low';
    if (p.charging && b >= 100) kind = 'full';
    if (kind == null) {
      if (b > 20 && b < 95) _lastBatteryAlert.remove(p.id); // sonraki uyarıya hazır
      return;
    }
    if (_lastBatteryAlert[p.id] == kind) return;
    _lastBatteryAlert[p.id] = kind;
    PitiLink.send('say',
        text: kind == 'low' ? L('{0}: pil azaldı (%{1})', [p.name, b]) : L('{0}: pil doldu', [p.name]), source: 'Köprü');
    Notifier.show(
      kind == 'low' ? L('{0}: pil azaldı (%{1})', [p.name, b]) : L('{0}: pil doldu', [p.name]),
      kind == 'low' ? L('Telefonu şarja tak.') : L('Şarj aletinden çıkarabilirsin.'),
      always: true,
    );
  }

  // ---------------------------------------------------------------- telefonu bul

  Future<void> setLocateAllowed(bool v) async {
    locateAllowed = v;
    await _prefs.setBool('locateAllowed', v);
    notifyListeners();
  }

  /// Bilgisayar: telefonun konumu. (konum, hata) hata: izin | kapali | yok | baglanti
  Future<(Map<String, dynamic>?, String?)> locatePhone(Peer p) async {
    final r = await _send(p, {'t': 'locate'}, replyTimeout: const Duration(seconds: 25));
    if (r == null) return (null, 'baglanti');
    if (r['error'] != null) return (null, r['error'].toString());
    final loc = r['loc'];
    return loc is Map ? (Map<String, dynamic>.from(loc), null) : (null, 'yok');
  }

  // ---------------------------------------------------------------- yazdırma

  /// Telefon: dosyaları bilgisayarda varsayılan yazıcıdan yazdır.
  String printOnComputer(Peer p, List<String> paths) => sendFiles(p, paths, print: true);

  // ---------------------------------------------------------------- eşleştirmeden gönderme

  /// "Yakındakilerden al": 10 dakika boyunca aynı Wi-Fi'deki Pusula Köprü'ler bu cihazı görür.
  Future<void> setVisible(bool on) async {
    if (on) {
      _nearKeyPair = await PairCrypto.newKeyPair();
      _nearPub = await PairCrypto.publicBytes(_nearKeyPair);
      visibleUntil = DateTime.now().add(const Duration(minutes: 10));
      unawaited(bt.advertise(true));
    } else {
      unawaited(bt.advertise(false));
      visibleUntil = null;
      _nearKeyPair = null;
      _nearPub = null;
      _offers.clear();
    }
    _announce();
    notifyListeners();
  }

  static Future<String> _sas(PairKey key) async {
    final mac = await Hmac.sha256().calculateMac(utf8.encode('kopru-yakin-kod'), secretKey: SecretKey(List<int>.from(key.bytes)));
    final v = ((mac.bytes[0] << 16) | (mac.bytes[1] << 8) | mac.bytes[2]) % 1000000;
    final c = v.toString().padLeft(6, '0');
    return '${c.substring(0, 3)} ${c.substring(3)}';
  }

  Future<void> _handleOffer(HttpRequest req) async {
    final body = await _readAll(req, 256 * 1024);
    if (!isVisible || _nearKeyPair == null) return await _reply(req, 403);
    final j = jsonDecode(utf8.decode(body));
    if (j is! Map) return await _reply(req, 400);
    if (_offers.length > 20) return await _reply(req, 429);
    final senderPub = unb64u(j['pub']?.toString() ?? '');
    if (senderPub.length != 32) return await _reply(req, 400);
    final key = PairKey(await PairCrypto.derive(_nearKeyPair, senderPub, utf8.encode('kopru-yakin')));
    final offer = NearOffer(
      id: b64u(randomBytes(9)),
      name: _short((j['n']?.toString() ?? 'Cihaz').trim(), 40),
      platform: j['p']?.toString() ?? '',
      files: ((j['files'] as List?) ?? const []).map((e) => safeName(e.toString())).take(500).toList(),
      total: (j['total'] as num?)?.toInt() ?? 0,
      sas: await _sas(key),
      key: key,
      expires: DateTime.now().add(const Duration(minutes: 10)),
    );
    _offers[offer.id] = offer;
    final answer = Completer<bool>();
    _offerAnswers[offer.id] = answer;
    _emit(KopruEvent('nearOffer', offer: offer));
    PitiLink.send('say', text: L('{0} dosya göndermek istiyor', [offer.name]), source: 'Köprü');
    await Notifier.show(L('{0} dosya göndermek istiyor', [offer.name]),
        L('{0} öğe · {1}. Kabul etmek için Pusula Köprü\'yü aç.', [offer.files.length, formatSize(offer.total)]),
        always: true);
    bool ok;
    try {
      ok = await answer.future.timeout(const Duration(seconds: 90));
    } catch (_) {
      ok = false;
    }
    _offerAnswers.remove(offer.id);
    if (!ok) _offers.remove(offer.id);
    offer.accepted = ok;
    return await _replyJson(req, {'ok': ok, if (ok) 'offer': offer.id});
  }

  final _offerAnswers = <String, Completer<bool>>{};

  /// Ağdan gelen bir cihaz adını gösterilecek hale getirir: yön değiştiren/görünmez karakterler silinir.
  static String _short(String s, int n) {
    final c = cleanLabel(s);
    return c.length <= n ? c : c.substring(0, n);
  }

  /// Eşleşmemiş bir cihaz, eşleşmiş bir cihazın adını mı kullanıyor? (Ad herkesçe seçilebilir;
  /// yakındakiler listesinde ve teklif penceresinde uyarı gösterilir.)
  bool looksLikePaired(String name) {
    final n = cleanLabel(name).toLowerCase();
    return n.isNotEmpty && (peers.any((p) => p.name.toLowerCase() == n) || n == myName.toLowerCase());
  }

  void answerOffer(NearOffer o, bool accept) {
    if (o.btId != null) return bt.answer(o, accept);
    _offerAnswers[o.id]?.complete(accept);
  }

  Future<void> _handleNearFile(HttpRequest req) async {
    final o = _offers[req.headers.value('x-k-offer') ?? ''];
    if (o == null || o.key == null || !o.accepted || DateTime.now().isAfter(o.expires)) {
      await _readAll(req, 1 << 16).catchError((_) => Uint8List(0));
      return await _reply(req, 403);
    }
    final temp = Peer(id: 'yakin:${o.id}', name: o.name, platform: o.platform, key: o.key!, addrs: const [], port: 0);
    final Map<String, dynamic> meta;
    try {
      meta = await o.key!.openJson(unb64u(req.headers.value('x-k-meta') ?? ''));
    } catch (_) {
      return await _reply(req, 403);
    }
    if (!_fresh(meta)) return await _reply(req, 409);
    // Kullanıcının kabul ettiği kadar: bildirilen dosya sayısı ve toplam boyut
    final sz = (meta['size'] as num?)?.toInt() ?? -1;
    if (sz < 0 || o.usedFiles + 1 > o.files.length || o.usedBytes + sz > o.total) {
      await _readAll(req, 1 << 16).catchError((_) => Uint8List(0));
      return await _reply(req, 413);
    }
    o.usedFiles++;
    o.usedBytes += sz;
    final ok = await _receiveStream(req, temp, meta);
    await _reply(req, ok ? 200 : 400);
  }

  /// Eşleşmemiş yakındaki cihaza gönder. [onSas]: doğrulama kodu (karşı ekranla karşılaştırmak için).
  /// Dönüş: null başarılı (gönderim başladı, toplu kimlik [batch]'te), aksi hâlde hata iletisi.
  Future<String?> sendNearby(NearbyDevice d, List<String> paths,
      {void Function(String sas)? onSas, void Function(String batch)? onStart}) async {
    final pub = d.pub;
    if (pub == null) return L('Cihaz artık görünür değil');
    final files = <File>[];
    for (final path in paths) {
      final type = FileSystemEntity.typeSync(path);
      if (type == FileSystemEntityType.file) files.add(File(path));
    }
    if (files.isEmpty) return L('Gönderilecek dosya yok');
    final kp = await PairCrypto.newKeyPair();
    final myPub = await PairCrypto.publicBytes(kp);
    final key = PairKey(await PairCrypto.derive(kp, pub, utf8.encode('kopru-yakin')));
    onSas?.call(await _sas(key));
    final total = files.fold<int>(0, (a, f) => a + f.lengthSync());
    final http.Response r;
    try {
      r = await http
          .post(Uri.http('${d.address}:${d.port}', '/v1/near/offer'),
              headers: {'content-type': 'application/json'},
              body: jsonEncode({
                'n': myName,
                'p': platform,
                'pub': b64u(myPub),
                'files': files.map((f) => f.path.split(RegExp(r'[\\/]')).last).toList(),
                'total': total,
              }))
          .timeout(const Duration(seconds: 100));
    } catch (_) {
      return L('{0} yanıt vermedi', [d.name]);
    }
    if (r.statusCode != 200) return L('{0} şu an almıyor', [d.name]);
    final j = jsonDecode(utf8.decode(r.bodyBytes));
    if (j is! Map || j['ok'] != true) return L('{0} reddetti', [d.name]);
    final offer = j['offer'].toString();
    final temp = Peer(id: 'yakin:${d.id}', name: d.name, platform: d.platform, key: key, addrs: [d.address], port: d.port);
    final batch = b64u(randomBytes(6));
    final items = <(ActiveTransfer, File)>[];
    for (final f in files) {
      final t = ActiveTransfer(
          id: b64u(randomBytes(9)), name: f.path.split(RegExp(r'[\\/]')).last, size: f.lengthSync(), incoming: false, peerId: temp.id, batch: batch);
      active.add(t);
      items.add((t, f));
    }
    onStart?.call(batch);
    notifyListeners();
    for (final (t, f) in items) {
      if (t.cancelRequested) {
        t.state = 'cancelled';
        continue;
      }
      t.state = 'running';
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
      try {
        final req = await client.post(d.address, d.port, '/v1/near/file');
        t.abort = () {
          try {
            req.abort();
          } catch (_) {}
        };
        req.headers.set('x-k-offer', offer);
        req.headers.set('x-k-meta', b64u(await key.sealJson(await _fileMeta(t))));
        req.headers.contentType = ContentType.binary;
        req.bufferOutput = false;
        await _writeFrames(req, f, t, key);
        final res = await req.close().timeout(const Duration(minutes: 2));
        await res.drain<void>();
        t.state = res.statusCode == 200 ? 'done' : 'failed';
      } catch (_) {
        t.state = t.cancelRequested ? 'cancelled' : 'failed';
      } finally {
        client.close(force: true);
        t.abort = null;
        notifyListeners();
      }
      await _addHistory(HistoryItem(
          kind: 'file', name: t.name, incoming: false, peerName: d.name, at: DateTime.now(), size: t.size, location: f.path, mime: mimeFor(t.name), ok: t.state == 'done'));
    }
    _cleanupLater();
    return null;
  }

  // ---------------------------------------------------------------- fotoğraf yedekleme (telefon)

  Future<void> setBackup(bool on, {String? peerId, bool all = false}) async {
    backupOn = on;
    if (peerId != null) backupPeerId = peerId;
    if (on && (all || backupSince == 0)) {
      backupSince = all ? 0 : DateTime.now().millisecondsSinceEpoch ~/ 1000;
    }
    await _prefs.setBool('backupOn', on);
    await _prefs.setInt('backupSince', backupSince);
    if (backupPeerId != null) await _prefs.setString('backupPeer', backupPeerId!);
    notifyListeners();
    if (on) runBackup();
  }

  /// Yeni fotoğraf ve videoları, bilgisayar aynı Wi-Fi'deyken sırayla gönderir (mobil veri harcamaz).
  Future<void> runBackup() async {
    if (!isPhone || !backupOn || backupRunning) return;
    final p = peerById(backupPeerId) ?? peers.where((x) => x.isComputer).firstOrNull;
    if (p == null || !p.lanOnline) return;
    if (!await Native.mediaPermission()) return;
    backupRunning = true;
    notifyListeners();
    try {
      for (var round = 0; round < 40; round++) {
        final items = await Native.newMedia(backupSince, 20);
        if (items == null || items.isEmpty) break;
        for (final it in items) {
          if (!backupOn || !p.lanOnline) return;
          final name = it['name']?.toString() ?? 'dosya';
          final date = DateTime.fromMillisecondsSinceEpoch((it['date'] as num?)?.toInt() ?? 0);
          final path = await Native.copyMedia(it['id'].toString(), name);
          var ok = path == null; // okunamayan öğeyi atla
          if (path != null) {
            final f = File(path);
            final t = ActiveTransfer(
              id: b64u(randomBytes(9)),
              name: name,
              size: f.lengthSync(),
              incoming: false,
              peerId: p.id,
              batch: 'backup',
              dir: '${date.year}-${date.month.toString().padLeft(2, '0')}',
              backup: true,
            );
            active.add(t);
            await _sendFile(p, f, t);
            ok = t.state == 'done';
            try {
              f.deleteSync();
            } catch (_) {}
            active.remove(t);
          }
          if (!ok) return; // bağlantı koptu: sonra devam
          backupSince = date.millisecondsSinceEpoch ~/ 1000;
          if (path != null) backupCount++;
          backupLast = DateTime.now();
          await _prefs.setInt('backupSince', backupSince);
          await _prefs.setInt('backupCount', backupCount);
          await _prefs.setInt('backupLast', backupLast!.millisecondsSinceEpoch);
          notifyListeners();
        }
      }
    } finally {
      backupRunning = false;
      notifyListeners();
    }
  }

  Future<void> setSmsAllowed(bool v) async {
    smsAllowed = v;
    await _prefs.setBool('smsAllowed', v);
    if (v && !await Native.smsPermission()) await Native.smsRequest();
    notifyListeners();
    unawaited(sendStatus());
  }

  Future<void> setBrowseAllowed(bool v) async {
    browseAllowed = v;
    await _prefs.setBool('browseAllowed', v);
    notifyListeners();
  }

  /// Bilgisayar: yedeklerin klasörü (Resimler\Pusula Köprü\<telefon>).
  String backupFolder(Peer p) {
    final home = Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path;
    return '$home\\Pictures\\Pusula Köprü\\${_safeName(p.name)}';
  }

  // ---------------------------------------------------------------- telefonun dosyalarına göz atma (bilgisayar)

  /// (öğeler, hata): hata 'izin' | 'kapali' | 'baglanti'
  Future<(List<MediaItem>, String?)> phoneMedia(Peer p, String kind, int offset, {int limit = 60}) async {
    final r = await _send(p, {'t': 'mlist', 'kind': kind, 'offset': offset, 'limit': limit});
    if (r == null) return (<MediaItem>[], 'baglanti');
    if (r['error'] != null) return (<MediaItem>[], r['error'].toString());
    final items = ((r['items'] as List?) ?? const []).whereType<Map>().map((e) => MediaItem.fromJson(Map<String, dynamic>.from(e))).toList();
    return (items, null);
  }

  final _thumbs = <String, Uint8List>{};
  final _thumbWait = <String, Future<Uint8List?>>{};
  Uint8List? cachedThumb(Peer p, String id) => _thumbs['${p.id}/$id'];
  Future<Uint8List?> phoneThumb(Peer p, String id) {
    final key = '${p.id}/$id';
    final c = _thumbs[key];
    if (c != null) return Future.value(c);
    return _thumbWait[key] ??= () async {
      final r = await _send(p, {'t': 'mthumb', 'id': id, 'px': 220});
      _thumbWait.remove(key);
      final d = r?['data'];
      if (d is! String) return null;
      final b = base64Decode(d);
      if (_thumbs.length > 600) _thumbs.clear();
      _thumbs[key] = b;
      return b;
    }();
  }

  Future<bool> pullFromPhone(Peer p, List<MediaItem> items) async {
    final r = await _send(p, {
      't': 'mpull',
      'items': [for (final i in items) {'id': i.id, 'name': i.name}],
    });
    return r?['ok'] == true;
  }

  void cancelBatch(String batch) {
    for (final t in active.where((t) => t.batch == batch && !t.finished)) {
      t.cancelRequested = true;
      t.abort?.call();
      if (t.paused) {
        _paused.remove(t.id);
        t.state = 'cancelled';
        _savePaused();
      }
    }
    _cleanupLater();
    notifyListeners();
  }

  // ---------------------------------------------------------------- güven: güvenlik numarası, eşleşme geçmişi, sağlık

  void _logPair(PairEvent e) {
    pairLog.insert(0, e);
    if (pairLog.length > 60) pairLog.removeRange(60, pairLog.length);
    unawaited(_prefs.setString('pairLog', jsonEncode(pairLog.map((x) => x.toJson()).toList())));
    notifyListeners();
  }

  /// Yeni eşleşmeyi geçmişe yaz ve diğer eşleşmiş cihazlara bildir.
  void _onNewPairing(Peer peer, String how) {
    _logPair(PairEvent(kind: 'paired', name: peer.name, how: how, at: DateTime.now()));
    for (final o in peers.where((x) => x.id != peer.id).toList()) {
      unawaited(_send(o, {'t': 'newPair', 'name': peer.name, 'id': peer.id, 'h': how}).catchError((_) => null));
    }
  }

  /// "Ben değilim": bildiren cihazdan yeni eşleşmeyi kaldırmasını iste.
  Future<bool> dropRemotePairing(PairEvent e) async {
    final via = peers.where((x) => x.name == e.via).firstOrNull;
    if (via == null || e.peerId == null) return false;
    await _send(via, {'t': 'dropPeer', 'id': e.peerId});
    return true;
  }

  /// Güvenlik numarası: eşleşme anahtarından, iki cihazda aynı çıkan 30 rakam (6 öbek).
  /// Araya biri girdiyse iki tarafın anahtarı farklıdır ve numaralar tutmaz.
  Future<List<String>> safetyNumber(Peer p) async {
    final mac = await Hmac.sha256().calculateMac(utf8.encode('kopru-guvenlik-numarasi-1'), secretKey: SecretKey(p.key.bytes));
    final b = mac.bytes;
    return [
      for (var i = 0; i < 6; i++)
        ((((b[i * 5] << 32) | (b[i * 5 + 1] << 24) | (b[i * 5 + 2] << 16) | (b[i * 5 + 3] << 8) | b[i * 5 + 4])) % 100000)
            .toString()
            .padLeft(5, '0'),
    ];
  }

  Future<void> setVerified(Peer p, bool v) async {
    p.verifiedAt = v ? DateTime.now() : null;
    await _savePeers();
    notifyListeners();
  }

  /// Bağlantı sağlığı için: şifreli yoklamanın gidiş-dönüş süresi.
  Future<int?> measureRtt(Peer p) async {
    final sw = Stopwatch()..start();
    final r = await _send(p, {'t': 'ping'}, replyTimeout: const Duration(seconds: 5));
    if (r == null) return null;
    p.lastRttMs = sw.elapsedMilliseconds;
    notifyListeners();
    return p.lastRttMs;
  }

  /// Sorun bildirmek için bağlantı özeti (gizli bilgi içermez).
  String healthReport(Peer p) {
    final path = p.lanOnline ? 'doğrudan (${p.addrs.firstOrNull ?? '?'})' : (p.relayOnline ? 'sunucu üzerinden' : 'bağlı değil');
    final layers = ['X25519', if (p.pqOk) ...['ML-KEM-1024', 'FrodoKEM-1344', 'HQC-5'], if (p.mc) 'Classic McEliece'];
    return [
      'Pusula Köprü $appVersion · $platform',
      'Cihaz: ${p.name} (${p.platform})',
      'Yol: $path',
      if (p.lastRttMs != null) 'Gecikme: ${p.lastRttMs} ms',
      if (p.lastSpeed > 0) 'Son aktarım hızı: ${(p.lastSpeed / 1e6).toStringAsFixed(1)} MB/sn',
      'Katmanlar: ${layers.join(', ')}',
      'Doğrulandı: ${p.verifiedAt != null ? 'evet' : 'hayır'}',
    ].join('\n');
  }

  // ---------------------------------------------------------------- telefonun bütün dosyaları

  /// Telefonda: göreli yolu depolama kökü altında çözer; kökten çıkan (.., bağlantı) yollar reddedilir.
  Future<String?> _phonePath(String rel) async {
    final root = (await Native.storageRoot()) ?? '/storage/emulated/0';
    final parts = rel.split('/').where((e) => e.isNotEmpty).toList();
    if (parts.any((e) => e == '..' || e == '.')) return null;
    final full = parts.isEmpty ? root : '$root/${parts.join('/')}';
    try {
      final type = FileSystemEntity.typeSync(full, followLinks: false);
      if (type == FileSystemEntityType.link || type == FileSystemEntityType.notFound) return null;
      final real = File(full).resolveSymbolicLinksSync();
      final realRoot = Directory(root).resolveSymbolicLinksSync();
      if (real != realRoot && !real.startsWith('$realRoot/')) return null;
    } catch (_) {
      return null;
    }
    return full;
  }

  Future<Map<String, dynamic>> _phoneFiles(Peer peer, Map<String, dynamic> m) async {
    switch (m['t']) {
      case 'flist':
        final path = await _phonePath(m['path']?.toString() ?? '');
        if (path == null || !Directory(path).existsSync()) return {'error': 'yok'};
        final out = <PhoneEntry>[];
        try {
          for (final e in Directory(path).listSync(followLinks: false)) {
            final name = e.path.split('/').last;
            if (name.startsWith('.')) continue; // gizli dosyalar
            if (e is Directory) {
              out.add(PhoneEntry(name, true, 0, e.statSync().modified));
            } else if (e is File) {
              final st = e.statSync();
              out.add(PhoneEntry(name, false, st.size, st.modified));
            }
            if (out.length >= 3000) break;
          }
        } catch (_) {}
        out.sort((a, b) => a.dir != b.dir ? (a.dir ? -1 : 1) : a.name.toLowerCase().compareTo(b.name.toLowerCase()));
        return {'items': [for (final e in out) e.toJson()]};
      case 'fpull':
        final paths = <String>[];
        for (final r in ((m['paths'] as List?) ?? const []).take(500)) {
          final p = await _phonePath(r.toString());
          if (p != null) paths.add(p);
        }
        if (paths.isNotEmpty) sendFiles(peer, paths);
        return {'ok': true, 'n': paths.length};
      case 'fdel':
        var n = 0;
        for (final r in ((m['paths'] as List?) ?? const []).take(500)) {
          final p = await _phonePath(r.toString());
          if (p == null || !File(p).existsSync()) continue; // yalnız dosyalar, klasörler silinmez
          try {
            File(p).deleteSync();
            n++;
          } catch (_) {}
        }
        return {'ok': true, 'n': n};
    }
    return {'error': 'yok'};
  }

  /// Bilgisayarda: telefonun bir klasörünü listele. Dönüş: (öğeler, hata kodu)
  Future<(List<PhoneEntry>, String?)> phoneFiles(Peer p, String path) async {
    final r = await _send(p, {'t': 'flist', 'path': path});
    if (r == null) return (<PhoneEntry>[], 'baglanti');
    if (r['error'] != null) return (<PhoneEntry>[], r['error'].toString());
    return ([for (final j in (r['items'] as List? ?? const [])) PhoneEntry.fromJson(Map<String, dynamic>.from(j as Map))], null);
  }

  Future<bool> pullPhoneFiles(Peer p, List<String> paths) async =>
      (await _send(p, {'t': 'fpull', 'paths': paths}))?['ok'] == true;

  Future<int> deletePhoneFiles(Peer p, List<String> paths) async =>
      ((await _send(p, {'t': 'fdel', 'paths': paths}))?['n'] as num?)?.toInt() ?? 0;

  // ---------------------------------------------------------------- SMS (bilgisayardan)

  Future<(List<Map<String, dynamic>>, String?)> smsThreads(Peer p) async {
    final r = await _send(p, {'t': 'smsThreads', 'limit': 80});
    if (r == null) return (<Map<String, dynamic>>[], 'baglanti');
    if (r['error'] != null) return (<Map<String, dynamic>>[], r['error'].toString());
    return ([for (final j in (r['items'] as List? ?? const [])) Map<String, dynamic>.from(j as Map)], null);
  }

  Future<List<Map<String, dynamic>>> smsThread(Peer p, int thread) async {
    final r = await _send(p, {'t': 'smsThread', 'thread': thread, 'limit': 150});
    return [for (final j in (r?['items'] as List? ?? const [])) Map<String, dynamic>.from(j as Map)];
  }

  Future<bool> smsSend(Peer p, String to, String body) async =>
      (await _send(p, {'t': 'smsSend', 'to': to, 'body': body}))?['ok'] == true;

  // ---------------------------------------------------------------- kaybolma modu

  bool get lost => _prefs.getBool('lost') ?? false;
  String get lostMessage => _prefs.getString('lostMsg') ?? '';
  String get lostFrom => _prefs.getString('lostFrom') ?? '';

  Future<void> setLost(bool on, String msg, {String from = ''}) async {
    await _prefs.setBool('lost', on);
    await _prefs.setString('lostMsg', msg);
    await _prefs.setString('lostFrom', from);
    await Native.lostMode(on, msg);
    if (on) await Native.ring(from.isEmpty ? L('Bilgisayar') : from);
    _emit(KopruEvent(on ? 'lost' : 'found'));
    notifyListeners();
  }

  /// Telefonda "Buldum": kilit açılırsa kaybolma modu kapanır.
  Future<bool> endLost() async {
    if (!await Native.unlockToDismiss()) return false;
    await setLost(false, '');
    return true;
  }

  /// Bilgisayardan: telefonda kaybolma modunu aç/kapat. Telefon kapalıysa sunucuda bekler.
  Future<void> sendLost(Peer p, bool on, String msg) async {
    await _send(p, {'t': 'lost', 'on': on, 'msg': msg});
  }

  /// Bilgisayardan: telefondaki Köprü verilerini sil. Telefon kapalıysa sunucuda bekler.
  Future<void> sendWipe(Peer p) async {
    await _send(p, {'t': 'wipe'});
  }

  /// Bu cihazdaki bütün Köprü verilerini siler (eşleşmeler, anahtarlar, geçmiş, bekleyenler, önbellek).
  Future<void> wipeAll() async {
    for (final p in peers.toList()) {
      p.dropSessions();
      await _dropRelay(p.id);
    }
    peers.clear();
    _storeKeys.clear();
    history.clear();
    pairLog.clear();
    _paused.clear();
    active.clear();
    phoneNotifs.clear();
    try {
      if (await _secretAvailable()) await _secure.delete(key: 'peers');
      if (_peersFile.existsSync()) _peersFile.deleteSync();
    } catch (_) {}
    for (final key in ['history', 'pairLog', 'paused', 'nonces', 'selected', 'backupReceived']) {
      await _prefs.remove(key);
    }
    try {
      final tmp = await getTemporaryDirectory();
      for (final sub in ['gelen', 'gonderilecek']) {
        final d = Directory('${tmp.path}/$sub');
        if (d.existsSync()) d.deleteSync(recursive: true);
      }
    } catch (_) {}
    await Kasa.i.destroy();
    if (Platform.isAndroid) await Deprem.i.wipe();
    await Emanet.i.wipe();
    Native.setBackground(false);
    _emit(KopruEvent('error', text: L('Köprü verileri silindi.')));
    notifyListeners();
  }

  // ---------------------------------------------------------------- kaldığı yerden sürdürme

  /// Gönderirken bağlantısı kopan dosyalar (kimlik → (cihaz, dosya, aktarım)). 3 gün tutulur.
  final _paused = <String, (String, File, ActiveTransfer)>{};

  void _pause(Peer p, File f, ActiveTransfer t) {
    t.state = 'paused';
    t.pausedAt ??= DateTime.now();
    t.speed = 0;
    _paused[t.id] = (p.id, f, t);
    _savePaused();
    notifyListeners();
  }

  /// Sunucu üzerinden hemen gönderilecek en büyük dosya (ayar; üstü aynı Wi-Fi'yi bekler)
  int get relaySendLimit => _prefs.getInt('relaySendLimit') ?? kRelayMax;
  Future<void> setRelaySendLimit(int v) async {
    await _prefs.setInt('relaySendLimit', v);
    notifyListeners();
  }

  /// Bekleyen dosyalar: bir cihaza giden, sırası gelmemiş ya da yarıda kalmış aktarımlar
  List<ActiveTransfer> waitingFor(Peer p) =>
      [for (final e in _paused.values) if (e.$1 == p.id) e.$3];

  void _savePaused() {
    final list = [
      for (final e in _paused.values)
        {
          'peer': e.$1,
          'path': e.$2.path,
          'id': e.$3.id,
          'name': e.$3.name,
          'size': e.$3.size,
          'batch': e.$3.batch,
          if (e.$3.dir.isNotEmpty) 'dir': e.$3.dir,
          'at': (e.$3.pausedAt ?? DateTime.now()).millisecondsSinceEpoch,
        }
    ];
    unawaited(_prefs.setString('paused', jsonEncode(list)));
  }

  void _loadPaused() {
    try {
      final raw = _prefs.getString('paused');
      if (raw == null) return;
      for (final j in (jsonDecode(raw) as List).cast<Map>()) {
        final f = File(j['path'].toString());
        final at = DateTime.fromMillisecondsSinceEpoch((j['at'] as num).toInt());
        if (!f.existsSync() || DateTime.now().difference(at) > const Duration(days: 3)) continue;
        final t = ActiveTransfer(
          id: j['id'].toString(),
          name: j['name'].toString(),
          size: (j['size'] as num).toInt(),
          incoming: false,
          peerId: j['peer'].toString(),
          batch: j['batch']?.toString() ?? j['id'].toString(),
          dir: j['dir']?.toString() ?? '',
        )
          ..state = 'paused'
          ..pausedAt = at;
        active.add(t);
        _paused[t.id] = (t.peerId, f, t);
      }
    } catch (_) {}
  }

  /// Cihaz yeniden görülünce (aynı Wi-Fi) ya da kullanıcı "Şimdi dene" deyince.
  Future<void> resumeTransfers({String? peerId, String? only}) async {
    final now = DateTime.now();
    final sent = <ActiveTransfer>[];
    for (final e in _paused.entries.toList()) {
      final (pid, f, t) = e.value;
      if (only != null && t.id != only) continue;
      if (peerId != null && pid != peerId) continue;
      final p = peerById(pid);
      if (p == null || !f.existsSync() || now.difference(t.pausedAt ?? now) > const Duration(days: 3)) {
        _paused.remove(e.key);
        _savePaused();
        t.state = 'failed';
        continue;
      }
      if (t.state == 'running') continue;
      _paused.remove(e.key);
      _savePaused();
      t.retries++;
      await _sendFile(p, f, t);
      if (t.paused) continue;
      t.pausedAt = null;
      if (t.emanet) continue;
      await _addHistory(HistoryItem(
        kind: 'file',
        name: t.name,
        incoming: false,
        peerName: p.name,
        at: DateTime.now(),
        size: t.size,
        location: f.path,
        mime: mimeFor(t.name),
        ok: t.state == 'done',
      ));
      _cleanupLater();
      sent.add(t);
    }
    if (sent.isNotEmpty && sent.every((t) => t.state == 'done') && !_paused.values.any((e) => e.$1 == peerId)) {
      final p = peerById(peerId);
      unawaited(Notifier.show(L('Bekleyen dosyalar gitti'), L('{0} dosya {1} cihazına ulaştı', [sent.length, p?.name ?? '']), always: true));
    }
    notifyListeners();
  }

  /// Alıcı: bu aktarımın kaç tam parçası diskte (yalnız aynı cihazdan, aynı dosya için).
  int _partChunks(File side, File part, Peer peer, int size, String name) {
    try {
      if (!side.existsSync() || !part.existsSync()) return 0;
      final j = jsonDecode(side.readAsStringSync()) as Map;
      if (j['peer'] != peer.id || j['size'] != size || j['name'] != name) return 0;
      return part.lengthSync() ~/ kChunk;
    } catch (_) {
      return 0;
    }
  }

  Future<int> _haveChunks(Peer peer, String id, int size) async {
    if (!validTransferId(id)) return 0;
    final dir = await _incomingDir();
    final sep = Platform.pathSeparator;
    final side = File('${dir.path}$sep.$id.part.json');
    try {
      if (!side.existsSync()) return 0;
      final j = jsonDecode(side.readAsStringSync()) as Map;
      return _partChunks(side, File('${dir.path}$sep.$id.part'), peer, size, j['name']?.toString() ?? '');
    } catch (_) {
      return 0;
    }
  }

  /// Açılışta: 3 günden eski yarım dosyaları sil (çökme, elektrik kesintisi sonrası kalanlar).
  Future<void> _cleanOldParts() async {
    try {
      final dir = await _incomingDir();
      final limit = DateTime.now().subtract(const Duration(days: 3));
      for (final e in dir.listSync()) {
        if (e is! File) continue;
        final n = e.path.split(RegExp(r'[\\/]')).last;
        if (!n.startsWith('.') || !(n.endsWith('.part') || n.endsWith('.part.json'))) continue;
        if (e.lastModifiedSync().isBefore(limit)) e.deleteSync();
      }
    } catch (_) {}
  }

  void _cleanupLater() {
    Future.delayed(const Duration(minutes: 2), () {
      active.removeWhere((t) => t.finished || (t.incoming && t.paused));
      notifyListeners();
    });
  }

  static List<int> _aad(String id, int index, int flags) => <int>[
        ...utf8.encode(id),
        (index >> 24) & 0xff,
        (index >> 16) & 0xff,
        (index >> 8) & 0xff,
        index & 0xff,
        flags,
      ];

  /// Şifreli dosyanın tam boyutu (sunucu üzerinden gönderirken önceden bildirilir).
  static int sealedFileSize(int size, {PairKey? key}) {
    final n = size == 0 ? 1 : (size + kChunk - 1) ~/ kChunk;
    final extra = key is SessionKey ? kSessionOverhead - 28 : 0; // 'K3' + oturum kimliği + AES nonce ve etiketi
    return size + n * (5 + 12 + 16 + extra);
  }

  Future<Map<String, dynamic>> _fileMeta(ActiveTransfer t) async =>
      _stamp({'name': t.name, 'size': t.size, 'id': t.id, if (t.dir.isNotEmpty) 'dir': t.dir, if (t.backup) 'backup': true, if (t.print) 'print': true, if (t.kasa) 'kasa': true, if (t.emanet) 'emanet': true, if (t.startChunk > 0) 'start': t.startChunk});

  Future<void> _sendFile(Peer p, File f, ActiveTransfer t) async {
    t.state = 'running';
    notifyListeners();
    final addr = await _reachable(p);
    if (addr == null && t.backup) {
      t.state = 'failed'; // yedek yalnız aynı Wi-Fi'de (mobil veri harcamasın)
      return;
    }
    if (addr == null && t.startChunk > 0) {
      _pause(p, f, t); // yarısı gitmiş dosya: aynı Wi-Fi'ye dönünce kaldığı yerden
      return;
    }
    if (addr == null) {
      // Aynı ağda değil: küçük dosya sunucu üzerinden (şifreli) hemen; büyüğü ya da sunucu yoksa
      // "bekleyenler"e: iki cihaz aynı Wi-Fi'ye gelince kendiliğinden gider.
      final link = _relays[p.id];
      final viaRelay = relayOn && link != null && link.connected && t.size <= relaySendLimit;
      if (viaRelay) {
        await _sendFileRelay(p, f, t, link);
        if (t.state == 'failed' && !t.cancelRequested) _pause(p, f, t);
      } else {
        _pause(p, f, t);
      }
      notifyListeners();
      return;
    }
    final key = await _wireKey(p);
    if (key == null) {
      t.state = 'failed';
      notifyListeners();
      return;
    }
    // Karşıda bu dosyanın yarısı var mı? (1.2 öncesi sürüm yanıt vermez: baştan)
    if (!t.backup) {
      try {
        final r = await _send(p, {'t': 'fileHave', 'id': t.id, 'size': t.size});
        final n = (r?['chunks'] as num?)?.toInt() ?? 0;
        t.startChunk = (n > 0 && n * kChunk < t.size) ? n : 0;
      } catch (_) {
        t.startChunk = 0;
      }
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 6);
    try {
      final req = await client.post(addr, p.port, '/v1/file');
      t.abort = () {
        try {
          req.abort();
        } catch (_) {}
      };
      req.headers.set('x-k-from', myId);
      req.headers.set('x-k-port', '$port');
      req.headers.set('x-k-meta', b64u(await key.sealJson(await _fileMeta(t))));
      req.headers.contentType = ContentType.binary;
      req.bufferOutput = false;
      await _writeFrames(req, f, t, key);
      final res = await req.close().timeout(const Duration(minutes: 2));
      await res.drain<void>();
      if (res.statusCode == 403 && key is SessionKey) _forgetSession(p, key); // bir sonrakinde yeni oturum
      t.state = res.statusCode == 200 ? 'done' : 'failed';
      if (t.state == 'done' && t.speed > 0) p.lastSpeed = t.speed;
      if (t.state == 'failed' && t.done > t.startChunk * kChunk && !t.backup) _pause(p, f, t);
    } catch (_) {
      if (t.cancelRequested) {
        t.state = 'cancelled';
      } else if (!t.backup && t.done > 0) {
        _pause(p, f, t); // bağlantı koptu: kaldığı yerden sürecek
      } else {
        t.state = 'failed';
      }
    } finally {
      client.close(force: true);
      t.abort = null;
      notifyListeners();
    }
  }

  Future<void> _sendFileRelay(Peer p, File f, ActiveTransfer t, RelayLink link) async {
    if (t.size > kRelayMax) {
      t.state = 'failed';
      _emit(KopruEvent('error', peer: p, text: L('İnternet üzerinden en fazla 100 MB gönderilebilir. {0} ile aynı Wi-Fi\'ye bağlan.', [p.name])));
      return;
    }
    t.viaRelay = true;
    t.startChunk = 0;
    final key = await _wireKey(p, queued: true);
    if (key == null) {
      t.state = 'failed';
      return;
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.putUrl(Uri.parse('$kRelayBase/v1/kopru/file/${link.box}/${t.id}'));
      t.abort = () {
        try {
          req.abort();
        } catch (_) {}
      };
      req.headers.contentType = ContentType.binary;
      req.contentLength = sealedFileSize(t.size, key: key);
      req.bufferOutput = false;
      await _writeFrames(req, f, t, key);
      final res = await req.close().timeout(const Duration(minutes: 5));
      await res.drain<void>();
      if (res.statusCode != 200) {
        t.state = 'failed';
        return;
      }
      final meta = b64u(await key.sealJson(await _fileMeta(t)));
      final ok = link.send(await key.sealJson(_stamp({'t': 'rfile', 'id': t.id, 'meta': meta})), keep: true);
      t.state = ok ? 'done' : 'failed';
    } catch (_) {
      t.state = t.cancelRequested ? 'cancelled' : 'failed';
    } finally {
      client.close(force: true);
      t.abort = null;
    }
  }

  /// Dosyayı 256 KB'lık şifreli parçalar hâlinde yazar: [uzunluk(4)][bayrak(1)][şifreli parça]
  Future<void> _writeFrames(IOSink out, File f, ActiveTransfer t, PairKey key) async {
    final raf = await f.open();
    try {
      var index = t.startChunk;
      var sent = t.startChunk * kChunk;
      if (sent > 0) await raf.setPosition(sent);
      final sw = Stopwatch()..start();
      var lastTick = 0;
      var lastBytes = 0;
      // Hat: birkaç parça aynı anda şifrelenirken (ayrı çekirdeklerde) öncekiler ağa yazılır.
      // Sıra korunur; biçim aynı.
      final queue = <(Future<Uint8List>, int, bool)>[];
      var readPos = sent;
      var readIndex = index;
      var readDone = false;
      void fill() {
        while (!readDone && queue.length < _kPipeline) {
          final n = min(kChunk, t.size - readPos);
          final i = readIndex;
          final last = readPos + n >= t.size;
          final flags = last ? 1 : 0;
          // Okuma sırayla (aynı dosya tutamacında eşzamanlı okuma olmaz); şifreleme paralel
          final chunk = raf.readSync(n);
          final f = key.sealChunk(chunk, aad: _aad(t.id, i, flags));
          f.ignore(); // hata sırası gelince (await) yakalanır
          queue.add((f, n, last));
          readPos += n;
          readIndex++;
          if (last) readDone = true;
        }
      }
      fill();
      while (queue.isNotEmpty) {
        if (t.cancelRequested) throw const KopruError('İptal edildi');
        final (f, n, last) = queue.removeAt(0);
        final sealed = await f;
        fill();
        final header = ByteData(5)
          ..setUint32(0, sealed.length)
          ..setUint8(4, last ? 1 : 0);
        out.add(header.buffer.asUint8List());
        out.add(sealed);
        // Karşı taraf 30 saniye veri almıyorsa bağlantı kopmuştur: dur, kaldığı yerden sürecek
        await out.flush().timeout(const Duration(seconds: 30));
        sent += n;
        index++;
        t.done = sent;
        final ms = sw.elapsedMilliseconds;
        if (ms - lastTick >= 250 || last) {
          final dt = (ms - lastTick) / 1000;
          if (dt > 0) {
            final inst = (sent - lastBytes) / dt;
            t.speed = t.speed == 0 ? inst : t.speed * 0.7 + inst * 0.3;
          }
          lastTick = ms;
          lastBytes = sent;
          notifyListeners();
        }
        if (last) break;
      }
    } finally {
      await raf.close();
    }
  }

  /// Windows: gelen dosyayı "internetten indirildi" diye işaretler (Mark-of-the-Web).
  /// Böylece SmartScreen ve Office'in korumalı görünümü bu dosyalar için de devreye girer.
  void _markFromInternet(String path) {
    if (!Platform.isWindows) return;
    try {
      File('$path:Zone.Identifier').writeAsStringSync('[ZoneTransfer]\r\nZoneId=3\r\n', flush: true);
    } catch (_) {}
  }

  /// Kasaya gelen dosyaların geçici yeri: uygulamanın kendi klasörü (galeride/İndirilenler'de görünmez)
  Future<Directory> _kasaInbox() async {
    final base = Platform.environment['KOPRU_HOME'] != null ? await getTemporaryDirectory() : await getApplicationSupportDirectory();
    final d = Directory('${base.path}${Platform.pathSeparator}kasa-gelen');
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  Completer<bool>? _kasaAsk;

  /// Kasasını açmak isteyen bilgisayar (telefonda onay bekleniyor)
  Peer? kasaAskPeer;

  void answerKasaOnay(bool ok) {
    final c = _kasaAsk;
    _kasaAsk = null;
    kasaAskPeer = null;
    if (c != null && !c.isCompleted) c.complete(ok);
    notifyListeners();
  }

  /// Bilgisayar: kasayı "telefondan onayla" ile açılabilir yap
  Future<String?> enablePhoneUnlock(Peer p) async {
    if (!Kasa.i.isOpen) return L('Önce kasayı aç');
    final k = randomBytes(32);
    Map<String, dynamic>? r;
    try {
      r = await _send(p, {'t': 'kasaAnahtar', 'anahtar': b64u(k)});
    } catch (_) {}
    if (r?['ok'] != true) return L('{0} bağlı değil ya da eski sürüm', [p.name]);
    await Kasa.i.setPhoneKey(p.id, k);
    return null;
  }

  /// Bilgisayar: telefona sor, onaylanırsa kasayı aç
  Future<String?> unlockKasaWithPhone() async {
    final id = Kasa.i.phonePeerId;
    final p = id == null ? null : peerById(id);
    if (p == null) return L('Telefon bulunamadı');
    Map<String, dynamic>? r;
    try {
      r = await _send(p, {'t': 'kasaOnay'}, replyTimeout: const Duration(seconds: 90));
    } catch (_) {}
    if (r == null) return L('{0} bağlı değil', [p.name]);
    if (r['yok'] == true) return L('Telefonda anahtar yok; kasayı parolayla açıp telefonla açmayı yeniden kur');
    if (r['ok'] != true || r['anahtar'] is! String) return L('Telefonda onaylanmadı');
    final err = await Kasa.i.unlockWithPhoneKey(b64uDecode(r['anahtar'] as String));
    return err == null ? null : L(err);
  }

  /// Kasadaki dosyaları eşleşmiş cihazın kasasına gönderir (yalnız onda olmayanları).
  /// Dönen: (gönderilen sayısı, hata iletisi)
  Future<(int, String?)> sendKasa(Peer p, List<KasaItem> items) async {
    if (!Kasa.i.isOpen) return (0, L('Önce kasayı aç'));
    if (items.isEmpty) return (0, null);
    Map<String, dynamic>? r;
    try {
      r = await _send(p, {'t': 'kasaHave', 'items': [for (final x in items) [x.name, x.size]]});
    } catch (_) {}
    if (r == null) return (0, L('{0} bağlı değil ya da eski sürüm', [p.name]));
    if (r['locked'] == true) return (0, L('{0} cihazında kasa kilitli. Orada kasayı açıp tekrar dene.', [p.name]));
    if (r['ok'] != true) return (0, L('{0} kabul etmedi', [p.name]));
    final need = ((r['need'] as List?) ?? const []).whereType<num>().map((e) => e.toInt()).where((i) => i >= 0 && i < items.length).toList();
    if (need.isEmpty) return (0, null);
    // Açık kopyalar uygulamanın kendi klasöründe hazırlanır, gönderilince silinir
    final dir = await _kasaInbox();
    // Gönderilemeyip kalmış eski kopyalar (3 günden eski) silinir
    try {
      for (final e in dir.listSync()) {
        if (e is Directory && e.path.contains('cikan-') && DateTime.now().difference(e.statSync().modified).inDays >= 3) {
          e.deleteSync(recursive: true);
        }
      }
    } catch (_) {}
    final paths = <String>[];
    for (final i in need) {
      final it = items[i];
      final sub = Directory('${dir.path}${Platform.pathSeparator}cikan-${b64u(randomBytes(6))}')..createSync(recursive: true);
      final dest = '${sub.path}${Platform.pathSeparator}${_safeName(it.name)}';
      await Kasa.i.exportTo(it, dest);
      paths.add(dest);
    }
    sendFiles(p, paths, deleteAfter: true, kasa: true);
    return (paths.length, null);
  }

  Future<Directory> _incomingDir() async {
    if (Platform.isWindows) {
      final home = Platform.environment['USERPROFILE'] ?? Directory.systemTemp.path;
      final d = Directory('$home\\Downloads\\Pusula Köprü');
      if (!d.existsSync()) d.createSync(recursive: true);
      return d;
    }
    if ((Platform.isMacOS || Platform.isLinux) && Platform.environment['KOPRU_HOME'] == null) {
      final d = Directory('$homeDir/Downloads/Pusula Köprü');
      if (!d.existsSync()) d.createSync(recursive: true);
      return d;
    }
    final d = Directory('${(await getTemporaryDirectory()).path}/gelen');
    if (!d.existsSync()) d.createSync(recursive: true);
    return d;
  }

  /// Windows'ta gelen dosyaların klasörü.
  Future<String> downloadsFolder() async => (await _incomingDir()).path;

  String _safeName(String n) => safeName(n);

  /// Aktarım kimliği yalnız base64url karakterlerinden oluşabilir (bkz. guard.dart).
  static bool validTransferId(String id) => guardValidId(id);

  File _unique(Directory dir, String name) {
    var f = File('${dir.path}${Platform.pathSeparator}$name');
    var n = 1;
    while (f.existsSync()) {
      final dot = name.lastIndexOf('.');
      final alt = dot > 0 ? '${name.substring(0, dot)} ($n)${name.substring(dot)}' : '$name ($n)';
      f = File('${dir.path}${Platform.pathSeparator}$alt');
      n++;
    }
    return f;
  }

  Future<void> _receiveFile(HttpRequest req, Peer peer) async {
    final Map<String, dynamic> meta;
    try {
      final o = await _openMsg(peer, unb64u(req.headers.value('x-k-meta') ?? ''));
      if (_paired(peer) && !o.viaSession) {
        // 1.0 öncesi sürüm (oturumsuz dosya): alınmaz
        _setLinkProblem(peer, 'surum');
        throw const FormatException('Oturumsuz');
      }
      meta = o.m;
    } catch (_) {
      await _readAll(req, 1 << 16).catchError((_) => Uint8List(0));
      return _reply(req, 403);
    }
    if (!_fresh(meta)) return _reply(req, 409);
    _seen(peer, req.connectionInfo?.remoteAddress.address, int.tryParse(req.headers.value('x-k-port') ?? ''));
    final ok = await _receiveStream(req, peer, meta);
    await _reply(req, ok ? 200 : 400);
  }

  /// Sunucu üzerinden gelen dosya: indir, aç, sunucudan sil.
  Future<void> _receiveRelayed(Peer peer, Map<String, dynamic> m, PairKey key) async {
    final link = _relays[peer.id];
    final id = m['id']?.toString() ?? '';
    if (link == null || !validTransferId(id)) return;
    final Map<String, dynamic> meta;
    try {
      meta = await key.openJson(unb64u(m['meta']?.toString() ?? ''));
    } catch (_) {
      return;
    }
    if (meta['id']?.toString() != id) return;
    final url = Uri.parse('$kRelayBase/v1/kopru/file/${link.box}/$id');
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.getUrl(url);
      final res = await req.close();
      if (res.statusCode != 200) {
        await res.drain<void>();
        return;
      }
      final ok = await _receiveStream(res, peer, meta, relay: true);
      if (ok) {
        final del = await client.deleteUrl(url);
        await (await del.close()).drain<void>();
      }
    } catch (_) {
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> _receiveStream(Stream<List<int>> stream, Peer peer, Map<String, dynamic> meta, {bool relay = false}) async {
    final id = meta['id']?.toString() ?? '';
    if (!validTransferId(id)) {
      await stream.drain<void>().catchError((_) {});
      return false;
    }
    final name = _safeName(meta['name']?.toString() ?? 'dosya');
    // Klasör gönderimi: alt klasörler (güvenli adlarla, en fazla 8 düzey)
    final sub = (meta['dir']?.toString() ?? '')
        .split(RegExp(r'[\\/]'))
        .map((e) => _safeName(e))
        .where((e) => e.isNotEmpty && e != 'dosya' && !e.startsWith('.'))
        .take(8)
        .join('/');
    final size = (meta['size'] as num?)?.toInt() ?? 0;
    if (size < 0) {
      await stream.drain<void>().catchError((_) {});
      return false;
    }
    // Kaldığı yerden sürdürme: gönderen "şu parçadan başlıyorum" der; yalnız eşleşmiş cihazlarda ve doğrudan
    final resumable = _paired(peer) && !relay;
    var start = resumable ? ((meta['start'] as num?)?.toInt() ?? 0) : 0;
    active.removeWhere((x) => x.id == id && x.incoming && x.paused);
    final t = ActiveTransfer(id: id, name: name, size: size, incoming: true, peerId: peer.id, batch: id)
      ..state = 'running'
      ..viaRelay = relay;
    active.add(t);
    notifyListeners();

    // Kasaya gelen: yalnız eşleşmiş cihazdan ve kasa açıkken; uygulamanın kendi klasörüne yazılır
    final toKasa = meta['kasa'] == true;
    if (toKasa && (!_paired(peer) || !Kasa.i.isOpen)) {
      active.remove(t);
      notifyListeners();
      await stream.drain<void>().catchError((_) {});
      return false;
    }
    // Dijital emanet paketi: yalnız eşleşmiş cihazdan ve önce teklifi geldiyse; uygulamanın klasörüne
    final toEmanet = meta['emanet'] == true;
    final emanetId = toEmanet ? name.replaceAll(RegExp(r'\.kem$'), '') : '';
    if (toEmanet && (!_paired(peer) || !Emanet.i.ins.any((x) => x.id == emanetId && x.fromPeerId == peer.id))) {
      active.remove(t);
      notifyListeners();
      await stream.drain<void>().catchError((_) {});
      return false;
    }
    final dir = (toKasa || toEmanet) ? await _kasaInbox() : await _incomingDir();
    final part = File('${dir.path}${Platform.pathSeparator}.$id.part');
    final side = File('${dir.path}${Platform.pathSeparator}.$id.part.json');
    if (start > 0) {
      // Önceki yarım dosya bu cihazdan, bu boyutta mı? Değilse baştan.
      final have = _partChunks(side, part, peer, size, name);
      if (have < start) start = 0;
    }
    if (start > 0) {
      final raf = part.openSync(mode: FileMode.append);
      raf.truncateSync(start * kChunk);
      raf.closeSync();
    }
    final sink = part.openWrite(mode: start > 0 ? FileMode.append : FileMode.write);
    if (resumable) {
      try {
        side.writeAsStringSync(jsonEncode({'peer': peer.id, 'size': size, 'name': name, 'at': DateTime.now().millisecondsSinceEpoch}));
      } catch (_) {}
    }
    var buf = Uint8List(0);
    var index = start;
    var received = start * kChunk;
    t.done = received;
    var gotLast = false;
    var ok = false;
    final sw = Stopwatch()..start();
    var lastTick = 0;
    var lastBytes = 0;
    try {
      final opening = <Future<Uint8List>>[];
      Future<void> drainOne() async {
        final plain = await opening.removeAt(0);
        sink.add(plain);
        received += plain.length;
        if (received > size) throw const FormatException('Bildirilen boyut aşıldı');
      }

      // 30 saniye hiç veri gelmezse (Wi-Fi koptu, bağlantı kapanmadan) aktarım kesilir
      await for (final d in stream.timeout(const Duration(seconds: 30))) {
        if (gotLast) continue;
        final data = d is Uint8List ? d : Uint8List.fromList(d);
        if (buf.isEmpty) {
          buf = data;
        } else {
          final b = BytesBuilder(copy: false)
            ..add(buf)
            ..add(data);
          buf = b.takeBytes();
        }
        var off = 0;
        while (buf.length - off >= 5) {
          final bd = ByteData.sublistView(buf, off, off + 5);
          final len = bd.getUint32(0);
          final flags = bd.getUint8(4);
          if (len > kChunk + 128) throw const FormatException('Bozuk parça');
          if (buf.length - off - 5 < len) break;
          // Kopya: buf birazdan yeniden kullanılır, açma işi ise sürerken
          final sealed = Uint8List.fromList(Uint8List.sublistView(buf, off + 5, off + 5 + len));
          final f = _openData(peer, sealed, aad: _aad(id, index, flags));
          f.ignore(); // hata sırası gelince (await) yakalanır
          opening.add(f);
          index++;
          off += 5 + len;
          if (flags & 1 == 1) {
            gotLast = true;
            break;
          }
          // Birkaç parça aynı anda açılır (ayrı çekirdeklerde); diske sırayla yazılır
          while (opening.length >= _kPipeline) {
            await drainOne();
          }
        }
        buf = off == 0 ? buf : Uint8List.fromList(Uint8List.sublistView(buf, off));
        t.done = received;
        final ms = sw.elapsedMilliseconds;
        if (ms - lastTick >= 250) {
          final dt = (ms - lastTick) / 1000;
          final inst = (received - lastBytes) / dt;
          t.speed = t.speed == 0 ? inst : t.speed * 0.7 + inst * 0.3;
          lastTick = ms;
          lastBytes = received;
          notifyListeners();
        }
      }
      while (opening.isNotEmpty) {
        await drainOne();
      }
      t.done = received;
      await sink.close();
      ok = gotLast && received == size;
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      ok = false;
    }

    if (!ok) {
      // Eşleşmiş cihazdan yarım kalan dosya 3 gün saklanır; gönderen kaldığı yerden sürdürebilir
      final keep = resumable && received > 0 && received < size;
      if (!keep) {
        try {
          part.deleteSync();
        } catch (_) {}
        try {
          side.deleteSync();
        } catch (_) {}
      }
      t.state = keep ? 'paused' : 'failed';
      notifyListeners();
      _cleanupLater();
      return false;
    }
    try {
      side.deleteSync();
    } catch (_) {}

    if (toEmanet) {
      final ok = await Emanet.i.onBundle(emanetId, part.path);
      t.state = ok ? 'done' : 'failed';
      t.done = size;
      active.remove(t);
      notifyListeners();
      return ok;
    }
    if (toKasa) {
      var ok = false;
      try {
        await Kasa.i.addFile(part.path, name: name, mime: mimeFor(name), origin: L('{0} cihazından', [peer.name]));
        ok = true;
      } catch (_) {}
      try {
        part.deleteSync();
      } catch (_) {}
      t.state = ok ? 'done' : 'failed';
      t.done = size;
      active.remove(t);
      if (ok) _emit(KopruEvent('received', peer: peer, text: L('{0} (kasaya)', [name])));
      notifyListeners();
      return ok;
    }

    final backup = meta['backup'] == true && Platform.isWindows;
    if (backup) {
      // Fotoğraf yedeği: Resimler\Pusula Köprü\<telefon>\<yıl-ay>; aynısı varsa yenisini atla
      String? loc;
      try {
        final target = Directory('${backupFolder(peer)}${sub.isEmpty ? '' : '\\$sub'}');
        if (!target.existsSync()) target.createSync(recursive: true);
        final same = File('${target.path}\\$name');
        if (same.existsSync() && same.lengthSync() == size) {
          part.deleteSync();
          loc = same.path;
        } else {
          final dest = _unique(target, name);
          await part.rename(dest.path);
          _markFromInternet(dest.path);
          loc = dest.path;
          backupReceived[peer.id] = (backupReceived[peer.id] ?? 0) + 1;
          await _prefs.setString('backupReceived', jsonEncode(backupReceived));
        }
      } catch (_) {}
      t.state = loc != null ? 'done' : 'failed';
      t.done = size;
      active.remove(t);
      notifyListeners();
      return loc != null;
    }

    String? location;
    try {
      if (Platform.isAndroid) {
        location = await Native.saveToDownloads(part.path, name, mimeFor(name), sub: sub);
      } else {
        final sep = Platform.pathSeparator;
        final target = sub.isEmpty ? dir : Directory('${dir.path}$sep${sub.replaceAll('/', sep)}');
        if (!target.existsSync()) target.createSync(recursive: true);
        final dest = _unique(target, name);
        await part.rename(dest.path);
        _markFromInternet(dest.path);
        location = dest.path;
      }
    } catch (_) {
      location = null;
    }
    t.state = location != null ? 'done' : 'failed';
    t.done = size;
    t.location = location;
    await _addHistory(HistoryItem(
      kind: 'file',
      name: name,
      incoming: true,
      peerName: peer.name,
      at: DateTime.now(),
      size: size,
      location: location,
      mime: mimeFor(name),
      ok: location != null,
    ));
    // Yazdırma yalnız eşleşmiş ve bilgisayarı yönetme izni olan cihazdan
    final mayPrint = peer.control && peers.any((x) => x.id == peer.id);
    if (location != null && meta['print'] == true && Platform.isWindows && mayPrint && canPrint(name)) {
      // Telefondan "Bilgisayarda yazdır": varsayılan uygulamanın yazdır komutu
      final ok = await _printFile(location);
      await Notifier.show(ok ? L('Yazdırılıyor') : L('Yazdırılamadı'), name, always: true);
    } else if (location != null) {
      _emit(KopruEvent('received', peer: peer, text: name));
      _notifyReceived(peer, sub.isEmpty ? name : '${sub.split('/').first}/', location, name);
    }
    notifyListeners();
    _cleanupLater();
    return location != null;
  }

  // Arka arkaya gelen dosyalar için tek bildirim
  Timer? _recvTimer;
  final _recvNames = <String>[];
  String? _recvLoc;
  String? _recvMime;
  void _notifyReceived(Peer peer, String label, String location, String name) {
    if (!_recvNames.contains(label)) _recvNames.add(label);
    _recvLoc = location;
    _recvMime = mimeFor(name);
    _recvTimer?.cancel();
    _recvTimer = Timer(const Duration(milliseconds: 1500), () {
      final n = _recvNames.length;
      final title = n == 1 ? L('{0} gönderdi', [peer.name]) : L('{0}: {1} öğe geldi', [peer.name, n]);
      final body = n == 1 ? _recvNames.first : _recvNames.take(3).join(', ') + (n > 3 ? '…' : '');
      final loc = _recvLoc;
      final single = n == 1 && !_recvNames.first.endsWith('/');
      Notifier.show(title, body,
          uri: Platform.isAndroid && single ? loc : null,
          mime: _recvMime,
          onClick: loc == null
              ? null
              : Platform.isWindows
                  ? () => Process.run('explorer.exe', ['/select,', loc])
                  : Platform.isMacOS
                      ? () => Process.run('open', ['-R', loc])
                      : Platform.isLinux
                          ? () => Process.run('xdg-open', [File(loc).parent.path])
                          : null);
      _recvNames.clear();
    });
  }

  static bool canPrint(String name) => guardCanPrint(name);

  Future<bool> _printFile(String path) async {
    if (!canPrint(path)) return false;
    try {
      final esc = path.replaceAll("'", "''");
      final r = await Process.run('powershell', [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        "Start-Process -FilePath '$esc' -Verb Print",
      ]);
      return r.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  /// Gelen dosyayı aç. Telefonda dosyanın kendisini uygun uygulamada açar (APK'da kurulum ekranı).
  /// Dönüş: null (açıldı) ya da kullanıcıya gösterilecek açıklama.
  Future<String?> openHistoryItem(HistoryItem h) => openReceived(h.location, h.mime ?? mimeFor(h.name));

  Future<String?> openReceived(String? loc, String? mime) async {
    if (loc == null) return L('Dosya bulunamadı.');
    if (Platform.isAndroid) {
      return switch (await Native.openUri(loc, mime)) {
        'ok' => null,
        'izin' => L('APK kurmak için Pusula Köprü\'ye "Bu kaynaktan yüklemeye izin ver"i aç, sonra dosyaya tekrar dokun.'),
        _ => L('Dosya açılamadı. Silinmiş ya da taşınmış olabilir.'),
      };
    } else if (Platform.isWindows) {
      if (File(loc).existsSync()) {
        await Process.run('explorer.exe', ['/select,', loc]);
      }
    } else if (Platform.isMacOS) {
      if (File(loc).existsSync()) await Process.run('open', ['-R', loc]);
    } else if (Platform.isLinux) {
      if (File(loc).existsSync()) await Process.run('xdg-open', [File(loc).parent.path]);
    }
    return null;
  }

  @override
  void dispose() {
    _announceTimer?.cancel();
    _statusTimer?.cancel();
    _clipTimer?.cancel();
    _probeTimer?.cancel();
    _server?.close(force: true);
    _udp?.close();
    super.dispose();
  }
}

class KopruError implements Exception {
  const KopruError(this.message);
  final String message;
  @override
  String toString() => message;
}
