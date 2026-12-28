import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show pow;
import 'dart:typed_data';

import 'crypto.dart';
import 'deprem.dart';
import 'kasa.dart';
import 'native.dart';

/// Deprem modunun Android tarafı: Nearby ağı, enkaz altı işareti, sarsıntı ve "İyi misin?" sayacı.
class DepremCtl implements DepremLink {
  DepremCtl._();
  static final DepremCtl i = DepremCtl._();

  Deprem get d => Deprem.i;
  bool _hooked = false;
  bool beaconOn = false;
  bool scanning = false;

  /// Kurtarıcı: işaret kimliği → son RSSI'ler
  final beacons = <String, List<int>>{};
  final _beaconCtl = StreamController<String>.broadcast();
  Stream<String> get beaconUpdates => _beaconCtl.stream;

  /// Sarsıntı sonrası cevap bekleniyor: ne zamana kadar
  DateTime? askUntil;
  Timer? _askTimer;
  final _askCtl = StreamController<void>.broadcast();
  Stream<void> get askUpdates => _askCtl.stream;
  static const askWindow = Duration(minutes: 10);

  /// Enkaz altındaki işaretin kimliği (yardım çağrısında da yazar; kurtarıcı eşleştirir)
  Uint8List get beaconId {
    if (d.myKeyId.length < 11) return Uint8List(8);
    return Uint8List.fromList(base64Url.decode('${d.myKeyId}${'=' * ((4 - d.myKeyId.length % 4) % 4)}').sublist(0, 8));
  }
  String get beaconIdStr => base64Url.encode(beaconId);

  Future<void> init(String name) async {
    if (!Platform.isAndroid) return;
    await d.load(name: name);
    d.link = this;
    if (!_hooked) {
      _hooked = true;
      Native.onMesh = _onMesh;
      Kasa.i.onDuress = () => unawaited(duressAlert());
    }
    if (d.autoOnShake) await Native.shakeWatch(true);
    if (d.active) await start();
    // İnternet varsa taşınanları sunucudaki kutulara bırak, kendi kutunu al (dakikada bir, gerekince)
    // Deprem modu açıkken dakikada bir, kapalıyken (kişi varsa) 15 dakikada bir
    _net ??= Timer.periodic(const Duration(minutes: 1), (_) {
      _tick++;
      if (d.active || (d.contacts.isNotEmpty && _tick % 15 == 0)) d.syncInternet();
    });
    unawaited(d.syncInternet());
  }

  Timer? _net;
  int _tick = 0;

  /// Kasa zorlama parolasıyla açıldı: acil kişilere sessizce "zor durumdayım" ve konum.
  /// Ekranda hiçbir iz bırakmaz (kendi durumun değişmez); internet varsa hemen, yoksa ağ üzerinden gider.
  Future<void> duressAlert() async {
    if (d.contacts.isEmpty) return;
    Map<String, dynamic>? loc;
    try {
      if (await Native.locationPermission()) {
        final l = await Native.locate().timeout(const Duration(seconds: 20));
        if (l != null && l['lat'] != null) {
          loc = {'konum': [(l['lat'] as num).toDouble(), (l['lon'] as num).toDouble()], if (l['acc'] != null) 'dogruluk': (l['acc'] as num).round()};
        }
      }
    } catch (_) {}
    await d.report('zor', detail: loc, publicCall: false, silent: true);
    await d.syncInternet();
  }

  void _onMesh(Map<String, dynamic> m) {
    final id = m['id']?.toString() ?? '';
    switch (m['e']) {
      case 'connected':
        d.peerConnected(id);
      case 'disconnected':
        d.peerDisconnected(id);
      case 'data':
        try {
          d.onData(id, base64.decode(m['b'] as String));
        } catch (_) {}
      case 'beacon':
        final rssi = (m['rssi'] as num?)?.toInt();
        if (rssi == null) return;
        final l = beacons.putIfAbsent(id, () => <int>[]);
        l.add(rssi);
        if (l.length > 30) l.removeAt(0);
        _beaconCtl.add(id);
      case 'shake':
        onShake();
    }
  }

  @override
  Future<void> send(String endpoint, Uint8List data) async {
    await Native.meshSend(endpoint, data);
  }

  /// Ağı aç (deprem modu). Ad rastgele: kim olduğumuz yayılmaz.
  Future<bool> start() async {
    final ok = await Native.meshStart('K${b64u(randomBytes(6))}');
    await d.setActive(true);
    return ok;
  }

  Future<void> stop() async {
    await Native.meshStop();
    await setBeacon(false);
    await setScan(false);
    await d.setActive(false);
  }

  Future<bool> setBeacon(bool on) async {
    beaconOn = on && await Native.meshBeacon(true, beaconId);
    if (!on) await Native.meshBeacon(false, beaconId);
    return beaconOn;
  }

  Future<bool> setScan(bool on) async {
    scanning = on && await Native.meshScan(true);
    if (!on) {
      await Native.meshScan(false);
      beacons.clear();
    }
    return scanning;
  }

  Future<void> setAutoShake(bool on) async {
    await d.setOptions(auto: on);
    await Native.shakeWatch(on);
  }

  /// Güçlü sarsıntı: "İyi misin?" sor; 10 dk cevap yoksa ailene "cevap vermedi" + konum.
  void onShake() {
    if (askUntil != null) return;
    askUntil = DateTime.now().add(askWindow);
    _askTimer?.cancel();
    _askTimer = Timer(askWindow, () async {
      askUntil = null;
      _askCtl.add(null);
      await start();
      await d.report('cevapsiz');
    });
    _askCtl.add(null);
  }

  /// Kullanıcı cevap verdi ya da yanlış alarm dedi
  void answered() {
    _askTimer?.cancel();
    askUntil = null;
    _askCtl.add(null);
  }

  /// Sinyal gücünden kaba uzaklık (metre). Duvar, beton ve gövde çok değiştirir: yalnız yön bulmak için.
  static double distance(List<int> rssi) {
    if (rssi.isEmpty) return double.infinity;
    final recent = rssi.length > 5 ? rssi.sublist(rssi.length - 5) : rssi;
    final avg = recent.reduce((a, b) => a + b) / recent.length;
    const txAt1m = -59.0; // 1 metrede beklenen
    const n = 2.7; // ortam (bina içi)
    return pow(10, (txAt1m - avg) / (10 * n)).toDouble();
  }
}
