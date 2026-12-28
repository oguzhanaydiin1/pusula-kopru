import 'dart:io';
import 'dart:typed_data';

import '../l10n.dart';
import 'crypto.dart';

/// Eşleşmiş bir cihaz.
class Peer {
  Peer({
    required this.id,
    required this.name,
    required this.platform,
    required this.key,
    required this.addrs,
    required this.port,
  });

  final String id;
  String name;
  String platform; // windows | android
  final PairKey key;

  /// Kuantuma dayanıklı kalıcı sır: ilk hibrit oturumdan (X25519 + ML-KEM-1024 + HQC-5) türetilir ve
  /// sonraki her oturumun anahtarına katılır. Karşı taraf da kullandığında [pqOk] olur; ondan sonra
  /// bu sır olmadan oturum kurulmaz (eski, zayıf yola düşürme saldırısına karşı).
  Uint8List? pq;
  bool pqOk = false;

  /// Kalıcı sır Classic McEliece ile güçlendirildi mi (1.1: eşleşmede bir kez, aynı Wi-Fi'de).
  bool mc = false;

  /// McEliece'ten önceki kalıcı sır: karşı taraf yenisini onaylayana kadar geri dönüş için ve sunucuda
  /// bekleyen eski iletileri açmak için kısa süre tutulur ([pqOldUntil]'e kadar).
  Uint8List? pqOld;
  DateTime? pqOldUntil;

  /// Süresi geçmemişse eski kalıcı sır.
  Uint8List? get pqOldValid {
    final u = pqOldUntil;
    if (pqOld == null || u == null || DateTime.now().isAfter(u)) return null;
    return pqOld;
  }

  List<String> addrs; // son çalışan önde
  int port;

  // Kuantuma dayanıklı oturumlar: yalnız bellekte; uygulama kapanınca ya da süresi dolunca silinir.
  final sessions = <String, SessionKey>{};
  SessionKey? sendSession;

  /// Bağlantı kurulamıyorsa nedeni: 'surum' (karşı cihazda 1.1 öncesi Pusula Köprü var, güncellenmeli),
  /// 'eslesme' (kalıcı sır tutmuyor, yeniden eşleştirilmeli), 'kutuphane' (şifreleme kütüphanesi yüklenemedi).
  String? linkProblem;
  String? outdatedVersion;
  DateTime? hsFailedAt;

  /// Oturum anahtarlarını bellekten siler.
  void dropSessions() {
    for (final s in sessions.values) {
      s.wipe();
    }
    sessions.clear();
    sendSession = null;
  }

  // Çalışırken
  DateTime? lastSeen;

  /// Keşif paketinden öğrenilen ama henüz doğrulanmamış adresler (adres → kapı). Bu paketler
  /// şifresiz olduğu için aynı ağdaki herkes gönderebilir; bir adres ancak oradaki cihaz
  /// oturum anahtarıyla yanıt verince [addrs]'a geçer.
  final Map<String, int> candidates = {};
  DateTime? lastVerify;
  int? battery;
  bool charging = false;

  /// Kullanıcı iki ekrandaki güvenlik numarasını karşılaştırıp doğruladı mı (ne zaman)
  DateTime? verifiedAt;
  DateTime? pairedAt;

  /// Bağlantı sağlığı: son aktarım hızı (bayt/sn) ve son yoklama gecikmesi (ms)
  double lastSpeed = 0;
  int? lastRttMs;

  /// Telefon SMS okuma/gönderme açık mı (telefonun durum iletisinden)
  bool smsOk = false;

  /// Bu cihaz bilgisayarı yönetebilir mi (fare/klavye, medya tuşları, kilitle/uyut/kapat).
  /// Kullanıcı Windows'taki cihaz menüsünden kapatabilir.
  bool control = true;
  String? clip; // bu cihazın panosundan gelen son metin
  DateTime? clipAt;

  bool get isPhone => platform == 'android';
  bool get isComputer => platform == 'windows' || platform == 'macos' || platform == 'linux';

  /// Fare/klavye, kilitleme, kapatma ve yazdırma şimdilik yalnız Windows'ta
  bool get canControl => platform == 'windows';

  /// Aynı ağda, doğrudan bağlı
  bool get lanOnline => lastSeen != null && DateTime.now().difference(lastSeen!) < const Duration(seconds: 20);

  /// Sunucu üzerinden bağlı (farklı ağda)
  bool relayOnline = false;

  bool get online => lanOnline || relayOnline;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'platform': platform,
        'key': b64u(key.bytes),
        if (pq != null) 'pq': b64u(pq!),
        if (pqOk) 'pqOk': true,
        if (mc) 'mc': true,
        if (pqOldValid != null) 'pqOld': b64u(pqOld!),
        if (pqOldValid != null) 'pqOldUntil': pqOldUntil!.millisecondsSinceEpoch,
        'addrs': addrs,
        'port': port,
        if (!control) 'control': false,
        if (verifiedAt != null) 'verified': verifiedAt!.millisecondsSinceEpoch,
        if (pairedAt != null) 'paired': pairedAt!.millisecondsSinceEpoch,
        if (lastSeen != null) 'seen': lastSeen!.millisecondsSinceEpoch,
      };

  static Peer fromJson(Map<String, dynamic> j) {
    final p = Peer(
      id: j['id'] as String,
      name: (j['name'] ?? 'Cihaz') as String,
      platform: (j['platform'] ?? '') as String,
      key: PairKey(unb64u(j['key'] as String)),
      addrs: ((j['addrs'] as List?) ?? const []).map((e) => e.toString()).toList(),
      port: (j['port'] as num?)?.toInt() ?? 47821,
    );
    final seen = (j['seen'] as num?)?.toInt();
    if (seen != null) p.lastSeen = DateTime.fromMillisecondsSinceEpoch(seen);
    p.control = j['control'] != false;
    final ver = (j['verified'] as num?)?.toInt(), pa = (j['paired'] as num?)?.toInt();
    if (ver != null) p.verifiedAt = DateTime.fromMillisecondsSinceEpoch(ver);
    if (pa != null) p.pairedAt = DateTime.fromMillisecondsSinceEpoch(pa);
    final pq = j['pq']?.toString();
    if (pq != null && pq.isNotEmpty) {
      p.pq = unb64u(pq);
      p.pqOk = j['pqOk'] == true;
      p.mc = j['mc'] == true;
      final old = j['pqOld']?.toString(), until = (j['pqOldUntil'] as num?)?.toInt();
      if (old != null && old.isNotEmpty && until != null) {
        p.pqOld = unb64u(old);
        p.pqOldUntil = DateTime.fromMillisecondsSinceEpoch(until);
      }
    }
    return p;
  }

  /// Bağlı değilken "Son görülme" yazısı için.
  DateTime? get lastSeenStored => lastSeen;
}

/// Geçmişteki bir aktarım.
class HistoryItem {
  HistoryItem({
    required this.kind,
    required this.name,
    required this.incoming,
    required this.peerName,
    required this.at,
    this.size = 0,
    this.location,
    this.mime,
    this.ok = true,
  });

  final String kind; // file | text | link
  final String name; // dosya adı ya da metin
  final bool incoming;
  final String peerName;
  final DateTime at;
  final int size;
  final String? location; // Windows: dosya yolu, Android: content:// adresi
  final String? mime;
  final bool ok;

  Map<String, dynamic> toJson() => {
        'kind': kind,
        'name': name,
        'in': incoming,
        'peer': peerName,
        'at': at.millisecondsSinceEpoch,
        'size': size,
        if (location != null) 'loc': location,
        if (mime != null) 'mime': mime,
        'ok': ok,
      };

  static HistoryItem fromJson(Map<String, dynamic> j) => HistoryItem(
        kind: (j['kind'] ?? 'file') as String,
        name: (j['name'] ?? '') as String,
        incoming: j['in'] == true,
        peerName: (j['peer'] ?? '') as String,
        at: DateTime.fromMillisecondsSinceEpoch((j['at'] as num?)?.toInt() ?? 0),
        size: (j['size'] as num?)?.toInt() ?? 0,
        location: j['loc'] as String?,
        mime: j['mime'] as String?,
        ok: j['ok'] != false,
      );
}

/// Süren bir dosya aktarımı.
class ActiveTransfer {
  ActiveTransfer({
    required this.id,
    required this.name,
    required this.size,
    required this.incoming,
    required this.peerId,
    required this.batch,
    this.dir = '',
    this.backup = false,
    this.print = false,
    this.kasa = false,
    this.emanet = false,
  });
  final bool emanet; // dijital emanet paketi (uygulamanın klasörüne)
  final bool print; // bilgisayarda yazdırılsın
  final bool kasa; // karşının kasasına (açık halde diske yazılmaz)
  final String dir; // klasör gönderiminde alt klasör (ör. "Tatil/2024")
  final bool backup; // fotoğraf yedeği (geçmişe yazılmaz)

  final String id;
  final String name;
  final int size;
  final bool incoming;
  final String peerId;
  final String batch; // aynı anda gönderilen dosyalar
  int done = 0;
  bool viaRelay = false; // sunucu üzerinden
  String state = 'waiting'; // waiting | running | paused | done | failed | cancelled
  double speed = 0; // bayt/sn
  void Function()? abort;
  bool cancelRequested = false;

  double get fraction => size <= 0 ? (state == 'done' ? 1 : 0) : (done / size).clamp(0, 1).toDouble();
  bool get finished => state == 'done' || state == 'failed' || state == 'cancelled';
  bool get paused => state == 'paused';

  /// Kaldığı yerden sürdürme: kaç kez yeniden denendi, son hata ne zaman
  int retries = 0;
  DateTime? pausedAt;
  int startChunk = 0; // gönderen: bu parçadan başla
  String? location; // alıcı: kaydedildiği yer (dokununca açmak için)
}

/// Başka cihazdan gelen son metin ya da bağlantı.
class IncomingText {
  IncomingText(this.peerName, this.text, this.at, {this.fromClipboard = false});
  final String peerName;
  final String text;
  final DateTime at;
  final bool fromClipboard;
  bool get isLink => looksLikeLink(text);
}

bool looksLikeLink(String s) {
  final t = s.trim();
  if (t.contains(RegExp(r'\s'))) return false;
  return RegExp(r'^(https?://|www\.)[^\s]+$', caseSensitive: false).hasMatch(t);
}

String linkUrl(String s) {
  final t = s.trim();
  return t.toLowerCase().startsWith('www.') ? 'https://$t' : t;
}

/// Ekrandaki olaylar (arayüz bunlara bakıp bilgi gösterir).
class KopruEvent {
  KopruEvent(this.type, {this.peer, this.text, this.offer});
  final String type; // paired | ring | ringStop | received | text | clipCopied | unpaired | error | nearOffer | backup
  final Peer? peer;
  final String? text;
  final NearOffer? offer;
}

/// Pano geçmişindeki bir öğe.
class ClipItem {
  ClipItem(this.text, this.from, this.at);
  final String text;
  final String from; // "Bu bilgisayar", "Telefonum"…
  final DateTime at;
}

/// Şifre gibi görünen metinler pano geçmişine yazılmaz.
bool looksSecret(String t) {
  final s = t.trim();
  if (s.length < 8 || s.length > 64 || s.contains(RegExp(r'\s'))) return false;
  if (looksLikeLink(s)) return false;
  final kinds = [RegExp(r'[a-z]'), RegExp(r'[A-Z]'), RegExp(r'[0-9]'), RegExp(r'[^A-Za-z0-9]')].where((r) => r.hasMatch(s)).length;
  return kinds >= 3;
}

/// Eşleşmemiş yakındaki bir cihazdan gelen gönderim teklifi.
class NearOffer {
  NearOffer({
    required this.id,
    required this.name,
    required this.platform,
    required this.files,
    required this.total,
    required this.sas,
    required this.key,
    required this.expires,
    this.btId,
  });
  final String id;
  final String name;
  final String platform;
  final List<String> files;
  final int total;
  final String sas; // iki ekranda aynı görünmesi gereken doğrulama kodu
  final PairKey? key; // Bluetooth tekliflerinde yok (bağlantıyı Nearby Connections şifreler)
  final DateTime expires;
  final String? btId; // Bluetooth ile geldiyse uç kimliği
  bool accepted = false;

  /// Kabul edilen teklifte şimdiye kadar başlatılan dosya sayısı ve bildirilen boyutları:
  /// gönderen, kullanıcının gördüğünden fazlasını gönderemesin.
  int usedFiles = 0;
  int usedBytes = 0;
}

/// Telefonun medya kütüphanesindeki bir öğe (bilgisayardan göz atarken).
class MediaItem {
  MediaItem(this.id, this.name, this.size, this.date, this.mime);
  final String id;
  final String name;
  final int size;
  final DateTime date;
  final String? mime;
  static MediaItem fromJson(Map<String, dynamic> j) => MediaItem(
        j['id'].toString(),
        j['name']?.toString() ?? 'dosya',
        (j['size'] as num?)?.toInt() ?? 0,
        DateTime.fromMillisecondsSinceEpoch((j['date'] as num?)?.toInt() ?? 0),
        j['mime']?.toString(),
      );
}

String formatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  double v = bytes / 1024;
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  final s = v >= 100 ? v.toStringAsFixed(0) : v.toStringAsFixed(1);
  return '${s.replaceAll('.', ',')} ${units[i]}';
}

String timeAgo(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inSeconds < 45) return L('az önce');
  if (d.inMinutes < 60) return L('{0} dk önce', [d.inMinutes < 1 ? 1 : d.inMinutes]);
  if (d.inHours < 24) return L('{0} sa önce', [d.inHours]);
  if (d.inDays == 1) return L('dün');
  if (d.inDays < 7) return L('{0} gün önce', [d.inDays]);
  return '${t.day.toString().padLeft(2, '0')}.${t.month.toString().padLeft(2, '0')}.${t.year}';
}

String mimeFor(String name) {
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  const m = {
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'png': 'image/png',
    'gif': 'image/gif',
    'webp': 'image/webp',
    'heic': 'image/heic',
    'mp4': 'video/mp4',
    'mov': 'video/quicktime',
    'mkv': 'video/x-matroska',
    'mp3': 'audio/mpeg',
    'm4a': 'audio/mp4',
    'wav': 'audio/wav',
    'pdf': 'application/pdf',
    'txt': 'text/plain',
    'zip': 'application/zip',
    'rar': 'application/vnd.rar',
    '7z': 'application/x-7z-compressed',
    'apk': 'application/vnd.android.package-archive',
    'doc': 'application/msword',
    'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xls': 'application/vnd.ms-excel',
    'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'ppt': 'application/vnd.ms-powerpoint',
    'pptx': 'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  };
  return m[ext] ?? 'application/octet-stream';
}

bool isImageName(String name) => mimeFor(name).startsWith('image/');
bool isVideoName(String name) => mimeFor(name).startsWith('video/');

/// Telefondan bilgisayara yansıyan bir bildirim.
class PhoneNotif {
  PhoneNotif({
    required this.key,
    required this.app,
    required this.title,
    required this.text,
    required this.at,
    required this.canReply,
    required this.peerId,
  });
  final String key;
  final String app;
  final String title;
  final String text;
  final DateTime at;
  final bool canReply;
  final String peerId;
  String? replied; // gönderilen yanıt

  static PhoneNotif fromMsg(Map<String, dynamic> m, String peerId) => PhoneNotif(
        key: m['key']?.toString() ?? '',
        app: m['app']?.toString() ?? '',
        title: m['title']?.toString() ?? '',
        text: m['text']?.toString() ?? '',
        at: DateTime.fromMillisecondsSinceEpoch((m['time'] as num?)?.toInt() ?? DateTime.now().millisecondsSinceEpoch),
        canReply: m['canReply'] == true,
        peerId: peerId,
      );
}


/// Eşleşme geçmişindeki bir olay.
class PairEvent {
  PairEvent({required this.kind, required this.name, required this.how, required this.at, this.via, this.peerId});
  final String kind; // paired | removed | remote (eşleşmiş bir cihaz başka bir cihazla eşleşti)
  final String name; // eşleşen ya da kaldırılan cihaz
  final String how; // qr | kod | ''
  final DateTime at;
  final String? via; // remote: hangi cihaz bildirdi
  final String? peerId; // remote: yeni cihazın kimliği (kaldırmak için)

  Map<String, dynamic> toJson() => {
        'k': kind,
        'n': name,
        'h': how,
        'at': at.millisecondsSinceEpoch,
        if (via != null) 'v': via,
        if (peerId != null) 'id': peerId,
      };

  static PairEvent fromJson(Map<String, dynamic> j) => PairEvent(
        kind: j['k']?.toString() ?? 'paired',
        name: j['n']?.toString() ?? '',
        how: j['h']?.toString() ?? '',
        at: DateTime.fromMillisecondsSinceEpoch((j['at'] as num?)?.toInt() ?? 0),
        via: j['v']?.toString(),
        peerId: j['id']?.toString(),
      );
}


/// Telefonun dosya sistemindeki bir öğe (bilgisayardan gezerken).
class PhoneEntry {
  PhoneEntry(this.name, this.dir, this.size, this.date);
  final String name;
  final bool dir;
  final int size;
  final DateTime date;

  Map<String, dynamic> toJson() => {'n': name, if (dir) 'd': true, 's': size, 'm': date.millisecondsSinceEpoch};
  static PhoneEntry fromJson(Map<String, dynamic> j) => PhoneEntry(
        j['n']?.toString() ?? '',
        j['d'] == true,
        (j['s'] as num?)?.toInt() ?? 0,
        DateTime.fromMillisecondsSinceEpoch((j['m'] as num?)?.toInt() ?? 0),
      );
}


/// Masaüstü (Windows, macOS, Linux)
bool get isDesktopOS => Platform.isWindows || Platform.isMacOS || Platform.isLinux;

/// Kullanıcının ev klasörü (masaüstünde)
String get homeDir => Platform.environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'] ?? Directory.systemTemp.path;
