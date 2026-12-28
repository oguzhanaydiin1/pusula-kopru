import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../core/deprem.dart';
import '../core/deprem_android.dart';
import '../core/models.dart';
import '../core/native.dart';
import '../l10n.dart';
import '../theme.dart';
import 'widgets.dart';

// ============================================================================ Deprem modu ekranları

const _red = Color(0xFFC2413B);
const _green = Color(0xFF7FD19B);

Future<void> openDeprem(BuildContext context) =>
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremScreen()));

Future<void> openDepremAsk(BuildContext context) =>
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremAskScreen(), fullscreenDialog: true));

String _ago(DateTime t) => timeAgo(t);

String _statusText(String? s) => switch (s) {
      'iyi' => L('İyiyim'),
      'yardim' => L('Yardım lazım'),
      'cevapsiz' => L('Cevap vermedi'),
      'zor' => L('Zor durumda'),
      'test' => L('Tatbikat'),
      _ => L('Haber yok'),
    };

Color _statusColor(String? s) => switch (s) {
      'iyi' => _green,
      'yardim' => _red,
      'cevapsiz' => OA.amber,
      'zor' => _red,
      'test' => OA.text2,
      _ => OA.faint,
    };

Future<Map<String, dynamic>?> _location() async {
  if (!await Native.locationPermission()) await Native.requestLocation();
  final l = await Native.locate();
  if (l == null || l['lat'] == null) return null;
  return {'konum': [(l['lat'] as num).toDouble(), (l['lon'] as num).toDouble()], if (l['acc'] != null) 'dogruluk': (l['acc'] as num).round()};
}

// ---------------------------------------------------------------------------- Ana ekran

class DepremScreen extends StatefulWidget {
  const DepremScreen({super.key});

  @override
  State<DepremScreen> createState() => _DepremScreenState();
}

class _DepremScreenState extends State<DepremScreen> {
  final d = Deprem.i;
  final ctl = DepremCtl.i;
  bool _busy = false;
  StreamSubscription? _ask;

  @override
  void initState() {
    super.initState();
    _ask = ctl.askUpdates.listen((_) => mounted ? setState(() {}) : null);
  }

  @override
  void dispose() {
    _ask?.cancel();
    super.dispose();
  }

  Future<void> _toggle(bool on) async {
    if (on) {
      if (!await Native.btPermission()) {
        await Native.btRequest();
        if (!await Native.btPermission()) {
          if (mounted) showSnack(context, L('Bluetooth ve yakındaki cihazlar izni gerekli'));
          return;
        }
      }
      final ok = await ctl.start();
      if (!ok && mounted) showSnack(context, L('Ağ başlatılamadı. Bluetooth ve konum açık mı? Google Play hizmetleri gerekli.'));
    } else {
      await ctl.stop();
    }
    if (mounted) setState(() {});
  }

  Future<void> _ok() async {
    setState(() => _busy = true);
    try {
      if (!d.active) await _toggle(true);
      final loc = await _location();
      await d.report('iyi', detail: loc);
      ctl.answered();
      if (mounted) {
        showSnack(context, d.contacts.isEmpty ? L('Önce acil durum kişisi ekle') : L('"İyiyim" acil durum kişilerine yola çıktı'));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: d,
      builder: (context, _) => Scaffold(
        backgroundColor: OA.bg,
        appBar: AppBar(
          backgroundColor: OA.bg,
          title: Text(L('Deprem modu'), style: oaDisplay(20)),
          actions: [
            IconButton(
              tooltip: L('Hazırlık ve ayarlar'),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremPrepScreen())),
              icon: Icon(Icons.tune),
            ),
          ],
        ),
        body: SafeArea(
          child: ListView(padding: EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
            if (ctl.askUntil != null) ...[
              OACard(
                padding: EdgeInsets.all(16),
                onTap: () => openDepremAsk(context),
                child: Row(children: [
                  Icon(Icons.vibration, color: OA.amber),
                  SizedBox(width: 12),
                  Expanded(child: Text(L('Sarsıntı algılandı. Durumunu bildir.'), style: oaBody(15, weight: FontWeight.w600))),
                  Icon(Icons.chevron_right, color: OA.muted),
                ]),
              ),
              SizedBox(height: 12),
            ],
            _banner(),
            SizedBox(height: 16),
            Text(L('Durumunu bildir'), style: oaDisplay(22)),
            SizedBox(height: 10),
            Row(children: [
              Expanded(child: _bigButton(L('İyiyim'), Icons.check, _green, Color(0xFF0D2414), _busy ? null : _ok)),
              SizedBox(width: 10),
              Expanded(
                child: _bigButton(L('Yardım lazım'), Icons.priority_high, _red, Colors.white,
                    _busy ? null : () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremHelpScreen()))),
              ),
            ]),
            if (d.myStatusAt != null) ...[
              SizedBox(height: 8),
              Text(L('Son bildirimin: "{0}" · {1}', [_statusText(d.myStatus), _ago(d.myStatusAt!)]), style: oaBody(13, color: OA.muted)),
            ],
            SizedBox(height: 20),
            Row(children: [
              Expanded(child: Text(L('Acil durum kişilerin'), style: oaBody(16, weight: FontWeight.w700))),
              TextButton.icon(
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremContactsScreen())),
                icon: Icon(Icons.qr_code, size: 18),
                label: Text(L('Kişi ekle')),
              ),
            ]),
            if (d.contacts.isEmpty)
              OACard(
                padding: EdgeInsets.all(16),
                child: Text(
                  L('Henüz acil durum kişin yok. Ailenden biriyle telefonlarınızı yan yana getirip QR kodlarınızı okutun; internetsiz mesajlar yalnız böyle önceden tanışan telefonlar arasında şifreli gider.'),
                  style: oaBody(14, color: OA.text2, height: 1.5),
                ),
              )
            else
              OACard(
                padding: EdgeInsets.symmetric(horizontal: 16, vertical: 2),
                child: Column(children: [
                  for (var i = 0; i < d.contacts.length; i++) ...[
                    if (i > 0) Divider(height: 1, color: OA.line),
                    _contact(d.contacts[i]),
                  ],
                ]),
              ),
            SizedBox(height: 16),
            GridView.count(
              crossAxisCount: 2,
              shrinkWrap: true,
              physics: NeverScrollableScrollPhysics(),
              mainAxisSpacing: 10,
              crossAxisSpacing: 10,
              childAspectRatio: 2.1,
              children: [
                _tile(Icons.radar, L('Yakındakiler'), d.calls.isEmpty ? L('Yardım çağrısı yok') : L('{0} yardım çağrısı', [d.calls.values.where((c) => !c.rescued).length]),
                    () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremNearbyScreen()))),
                _tile(Icons.sensors, L('Enkaz altı modu'), L('Kurtarıcılar seni bulsun'),
                    () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremRubbleScreen()))),
                _tile(Icons.medical_information_outlined, L('Sağlık kartı'), d.health.isEmpty ? L('Doldurulmadı') : L('Hazır'),
                    () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremHealthScreen()))),
                _tile(Icons.sms_outlined, L('SMS ve paylaş'), d.smsPeople.isEmpty ? L('Köprü\'süz aile için') : L('{0} numara', [d.smsPeople.length]),
                    () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremShareScreen()))),
              ],
            ),
            SizedBox(height: 16),
            const DepremOfficialCard(),
            SizedBox(height: 16),
            OACard(
              padding: EdgeInsets.all(14),
              child: Row(children: [
                Icon(Icons.hub_outlined, color: OA.amber, size: 20),
                SizedBox(width: 10),
                Expanded(
                  child: Text(
                    d.active
                        ? L('Bu telefon {0} mesaj taşıyor. Yanına gelen Köprü\'lü telefonlarla kendiliğinden takas edilir.', [d.carried])
                        : L('Deprem modu kapalı. Açınca bu telefon yakındaki Köprü\'lü telefonlarla internetsiz bağlanır.'),
                    style: oaBody(13, color: OA.text2, height: 1.45),
                  ),
                ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _banner() {
    final on = d.active;
    return Container(
      padding: EdgeInsets.fromLTRB(16, 12, 8, 12),
      decoration: BoxDecoration(
        color: on ? _red.withValues(alpha: 0.12) : OA.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: on ? _red.withValues(alpha: 0.45) : OA.border),
      ),
      child: Row(children: [
        Icon(Icons.monitor_heart_outlined, color: on ? Color(0xFFF0A49E) : OA.muted),
        SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(on ? L('Deprem modu açık') : L('Deprem modu kapalı'), style: oaBody(15, weight: FontWeight.w700)),
            Text(
              on ? L('Yakında {0} Köprü\'lü telefon bağlı', [d.nearby]) : L('İnternet yokken telefondan telefona haberleşme'),
              style: oaBody(12.5, color: OA.text2),
            ),
          ]),
        ),
        Switch(value: on, onChanged: _toggle),
      ]),
    );
  }

  Widget _bigButton(String label, IconData icon, Color bg, Color fg, VoidCallback? onTap) => SizedBox(
        height: 96,
        child: FilledButton(
          onPressed: onTap,
          style: FilledButton.styleFrom(backgroundColor: bg, foregroundColor: fg, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18))),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 26),
            SizedBox(height: 4),
            Text(label, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          ]),
        ),
      );

  Widget _contact(DepremContact c) {
    final meta = <String>[
      if (c.statusAt != null) _ago(c.statusAt!),
      if (c.hops != null && c.hops! > 0) L('{0} telefon üzerinden geldi', [c.hops]),
      if (c.detail?['adres'] != null) '${c.detail!['adres']}',
      if (c.lastSentId != null) c.delivered ? L('senin mesajın ulaştı ✓') : L('senin mesajın yolda'),
    ];
    return InkWell(
      onLongPress: () async {
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(L('{0} kaldırılsın mı?', [c.name]), style: oaDisplay(22)),
            actions: [
              TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(L('Vazgeç'))),
              FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(L('Kaldır'))),
            ],
          ),
        );
        if (ok == true) await d.removeContact(c);
      },
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(width: 10, height: 10, margin: EdgeInsets.only(top: 6), decoration: BoxDecoration(color: _statusColor(c.status), shape: BoxShape.circle)),
          SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Flexible(child: Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: oaBody(15, weight: FontWeight.w600))),
                SizedBox(width: 8),
                Text(_statusText(c.status), style: oaBody(13.5, color: _statusColor(c.status), weight: FontWeight.w600)),
              ]),
              if (meta.isNotEmpty) ...[
                SizedBox(height: 2),
                Text(meta.join(' · '), style: oaBody(12.5, color: OA.muted, height: 1.4)),
              ],
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _tile(IconData icon, String title, String sub, VoidCallback onTap) => OACard(
        padding: EdgeInsets.all(14),
        onTap: onTap,
        child: Row(children: [
          Icon(icon, color: OA.amber, size: 22),
          SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: oaBody(14, weight: FontWeight.w600)),
              Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: oaBody(12, color: OA.muted)),
            ]),
          ),
        ]),
      );
}

// ---------------------------------------------------------------------------- Yardım lazım

class DepremHelpScreen extends StatefulWidget {
  const DepremHelpScreen({super.key});

  @override
  State<DepremHelpScreen> createState() => _DepremHelpScreenState();
}

class _DepremHelpScreenState extends State<DepremHelpScreen> {
  final _sel = <String>{};
  int _people = 1;
  final _addr = TextEditingController();
  Map<String, dynamic>? _loc;
  bool _sending = false;
  bool _public = true;

  static List<(String, String)> get _opts => [
        ('enkaz', L('Enkaz altındayım')),
        ('yarali', L('Yaralıyım')),
        ('su', L('Su / ilaç lazım')),
        ('bebek', L('Bebek ya da yaşlı var')),
      ];

  @override
  void initState() {
    super.initState();
    _location().then((l) {
      if (mounted) setState(() => _loc = l);
    });
  }

  @override
  void dispose() {
    _addr.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    setState(() => _sending = true);
    final d = Deprem.i;
    if (!d.active) await DepremCtl.i.start();
    await d.report('yardim', detail: {
      'durum': _sel.toList(),
      'kisi': _people,
      if (_addr.text.trim().isNotEmpty) 'adres': _addr.text.trim(),
      ...?_loc,
      'bid': DepremCtl.i.beaconIdStr,
    }, publicCall: _public);
    DepremCtl.i.answered();
    if (!mounted) return;
    setState(() => _sending = false);
    showSnack(context, L('Yardım çağrın yola çıktı. Şebeke gelince 112\'yi de ara.'));
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: OA.bg,
      appBar: AppBar(backgroundColor: OA.bg, title: Text(L('Yardım lazım'), style: oaDisplay(20))),
      body: SafeArea(
        child: ListView(padding: EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
          Text(L('Dokunman yeter; yazı yazmak zorunda değilsin.'), style: oaBody(14, color: OA.text2)),
          SizedBox(height: 12),
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: NeverScrollableScrollPhysics(),
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 2.8,
            children: [
              for (final (k, label) in _opts)
                FilledButton(
                  onPressed: () => setState(() => _sel.contains(k) ? _sel.remove(k) : _sel.add(k)),
                  style: FilledButton.styleFrom(
                    backgroundColor: _sel.contains(k) ? OA.amber : OA.surface,
                    foregroundColor: _sel.contains(k) ? OA.amberInk : OA.text,
                    side: BorderSide(color: _sel.contains(k) ? OA.amber : OA.border2),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  child: Text(label, textAlign: TextAlign.center, style: TextStyle(fontWeight: FontWeight.w600)),
                ),
            ],
          ),
          SizedBox(height: 12),
          OACard(
            padding: EdgeInsets.fromLTRB(16, 8, 8, 8),
            child: Row(children: [
              Expanded(child: Text(L('Kaç kişisiniz?'), style: oaBody(15, weight: FontWeight.w600))),
              IconButton(tooltip: L('Azalt'), onPressed: _people > 1 ? () => setState(() => _people--) : null, icon: Icon(Icons.remove)),
              Text('$_people', style: oaBody(18, weight: FontWeight.w700)),
              IconButton(tooltip: L('Artır'), onPressed: () => setState(() => _people++), icon: Icon(Icons.add)),
            ]),
          ),
          SizedBox(height: 12),
          OACard(
            padding: EdgeInsets.all(14),
            child: Row(children: [
              Icon(Icons.location_on_outlined, color: _loc != null ? _green : OA.muted),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  _loc != null
                      ? L('Konumun eklendi (±{0} m). GPS internetsiz de çalışır.', [_loc!['dogruluk'] ?? '?'])
                      : L('Konum alınıyor… (açık havada daha hızlı)'),
                  style: oaBody(13.5, color: OA.text2, height: 1.4),
                ),
              ),
            ]),
          ),
          SizedBox(height: 12),
          TextField(
            controller: _addr,
            decoration: InputDecoration(labelText: L('Adres, kat, daire (isteğe bağlı)'), hintText: L('Örn. Moda Cd. 41, 3. kat')),
          ),
          SizedBox(height: 8),
          SwitchListTile(
            value: _public,
            onChanged: (v) => setState(() => _public = v),
            contentPadding: EdgeInsets.zero,
            title: Text(L('Yakındakiler de görsün'), style: oaBody(15, weight: FontWeight.w600)),
            subtitle: Text(L('Kurtarma ekipleri ve çevredeki Köprü\'lüler seni bulabilsin'), style: oaBody(12.5, color: OA.muted)),
          ),
          SizedBox(height: 8),
          Row(children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremRubbleScreen())),
                style: OutlinedButton.styleFrom(minimumSize: Size(0, 52)),
                icon: Icon(Icons.sensors),
                label: Text(L('Enkaz altı modu')),
              ),
            ),
          ]),
          SizedBox(height: 16),
          FilledButton(
            onPressed: _sending ? null : _send,
            style: FilledButton.styleFrom(backgroundColor: _red, foregroundColor: Colors.white, minimumSize: Size(0, 56)),
            child: Text(_sending ? L('Gönderiliyor…') : L('Yardım çağrısını gönder'), style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
          ),
          SizedBox(height: 8),
          Text(L('Acil durum kişilerine ve yakındakilere gider. Şebeke gelince 112\'yi de ara.'),
              textAlign: TextAlign.center, style: oaBody(12.5, color: OA.muted)),
          SizedBox(height: 16),
          const DepremOfficialCard(),
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------- İyi misin?

class DepremAskScreen extends StatefulWidget {
  const DepremAskScreen({super.key});

  @override
  State<DepremAskScreen> createState() => _DepremAskScreenState();
}

class _DepremAskScreenState extends State<DepremAskScreen> {
  Timer? _t;

  @override
  void initState() {
    super.initState();
    if (DepremCtl.i.askUntil == null) DepremCtl.i.onShake();
    _t = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (DepremCtl.i.askUntil == null) {
        Navigator.of(context).maybePop();
      } else {
        setState(() {});
      }
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final until = DepremCtl.i.askUntil;
    final left = until == null ? Duration.zero : until.difference(DateTime.now());
    final frac = left.inSeconds / DepremCtl.askWindow.inSeconds;
    final mm = left.inMinutes, ss = left.inSeconds % 60;
    return Scaffold(
      backgroundColor: Color(0xFF140F0F),
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(20, 24, 20, 16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(L('Güçlü sarsıntı algılandı'), style: oaBody(14, color: Color(0xFFF0A49E), weight: FontWeight.w600)),
            SizedBox(height: 20),
            Text(L('İyi misin?'), style: oaDisplay(40)),
            SizedBox(height: 10),
            Text(L('Cevap vermezsen acil durum kişilerine "cevap vermedi" bilgisi ve son konumun gönderilecek.'),
                style: oaBody(15, color: OA.text2, height: 1.5)),
            Spacer(),
            Center(
              child: SizedBox(
                width: 150,
                height: 150,
                child: Stack(alignment: Alignment.center, children: [
                  SizedBox.expand(child: CircularProgressIndicator(value: frac.clamp(0, 1), strokeWidth: 10, color: OA.amber, backgroundColor: OA.surface2)),
                  Text('$mm:${ss.toString().padLeft(2, '0')}', style: oaDisplay(28)),
                ]),
              ),
            ),
            SizedBox(height: 6),
            Text(L('sonra kendiliğinden gönderilir'), textAlign: TextAlign.center, style: oaBody(12.5, color: OA.muted)),
            Spacer(),
            SizedBox(
              height: 84,
              child: FilledButton(
                onPressed: () async {
                  DepremCtl.i.answered();
                  final nav = Navigator.of(context);
                  if (!Deprem.i.active) await DepremCtl.i.start();
                  await Deprem.i.report('iyi', detail: await _location());
                  nav.maybePop();
                },
                style: FilledButton.styleFrom(backgroundColor: _green, foregroundColor: Color(0xFF0D2414), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
                child: Text(L('İyiyim'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
              ),
            ),
            SizedBox(height: 12),
            SizedBox(
              height: 84,
              child: FilledButton(
                onPressed: () {
                  DepremCtl.i.answered();
                  Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => const DepremHelpScreen()));
                },
                style: FilledButton.styleFrom(backgroundColor: _red, foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
                child: Text(L('Yardım lazım'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
              ),
            ),
            SizedBox(height: 8),
            TextButton(
              onPressed: () {
                DepremCtl.i.answered();
                Navigator.of(context).maybePop();
              },
              child: Text(L('Yanlış alarm, kapat'), style: oaBody(14, color: OA.muted)),
            ),
          ]),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------- Enkaz altı

class DepremRubbleScreen extends StatefulWidget {
  const DepremRubbleScreen({super.key});

  @override
  State<DepremRubbleScreen> createState() => _DepremRubbleScreenState();
}

class _DepremRubbleScreenState extends State<DepremRubbleScreen> {
  bool _on = false;
  bool _dim = false;
  Timer? _whistle;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    if (!await Native.btPermission()) await Native.btRequest();
    if (!Deprem.i.active) await DepremCtl.i.start();
    final ok = await DepremCtl.i.setBeacon(true);
    if (!mounted) return;
    setState(() => _on = ok);
    if (!ok) showSnack(context, L('İşaret başlatılamadı. Bluetooth açık mı?'));
    // Her 2 dakikada bir düdük
    _whistle = Timer.periodic(const Duration(minutes: 2), (_) => _blow());
    Future.delayed(const Duration(seconds: 20), () {
      if (mounted) setState(() => _dim = true);
    });
  }

  Future<void> _blow() async {
    // Telefonu çaldırmanın sesini kullan (sessizdeyken de en yüksek ses), 6 sn
    await Native.ring(L('Düdük'));
    await Future.delayed(const Duration(seconds: 6));
    await Native.stopRing();
  }

  @override
  void dispose() {
    _whistle?.cancel();
    DepremCtl.i.setBeacon(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final d = Deprem.i;
    return GestureDetector(
      onDoubleTap: () => setState(() => _dim = !_dim),
      child: Scaffold(
        backgroundColor: Color(0xFF08090B),
        appBar: AppBar(backgroundColor: Color(0xFF08090B), title: Text(L('Enkaz altı modu'), style: oaDisplay(18))),
        body: SafeArea(
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 400),
            opacity: _dim ? 0.35 : 1,
            child: Padding(
              padding: EdgeInsets.all(20),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                SizedBox(height: 30),
                Icon(Icons.sensors, size: 96, color: _on ? OA.amber : OA.faint),
                SizedBox(height: 18),
                Text(_on ? L('Yerin bildiriliyor') : L('İşaret kapalı'), textAlign: TextAlign.center, style: oaDisplay(24)),
                SizedBox(height: 10),
                Text(
                  L('Telefon sürekli zayıf bir Bluetooth sinyali yayıyor. Yakındaki kurtarma ekipleri seni bulabilir. Pili korumak için ekranı kapatabilirsin; işaret sürer.'),
                  textAlign: TextAlign.center,
                  style: oaBody(14, color: OA.muted, height: 1.55),
                ),
                SizedBox(height: 20),
                OACard(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Column(children: [
                    _kv(L('Son yardım çağrın'), d.myStatus == 'yardim' && d.myStatusAt != null ? _ago(d.myStatusAt!) : L('gönderilmedi')),
                    Divider(height: 1, color: OA.line),
                    _kv(L('Yakında bağlı telefon'), '${d.nearby}'),
                    Divider(height: 1, color: OA.line),
                    _kv(L('Düdük sesi'), L('her 2 dakikada')),
                  ]),
                ),
                Spacer(),
                Row(children: [
                  Expanded(child: OutlinedButton(onPressed: _blow, style: OutlinedButton.styleFrom(minimumSize: Size(0, 64)), child: Text(L('Şimdi düdük çal')))),
                  SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton(
                      onPressed: d.myStatus == 'yardim'
                          ? null
                          : () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremHelpScreen())),
                      style: OutlinedButton.styleFrom(minimumSize: Size(0, 64)),
                      child: Text(L('Yardım çağrısı')),
                    ),
                  ),
                ]),
                SizedBox(height: 10),
                Text(L('Ekranı aydınlatmak için iki kez dokun'), textAlign: TextAlign.center, style: oaBody(12, color: OA.faint)),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  Widget _kv(String k, String v) => Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Row(children: [
          Expanded(child: Text(k, style: oaBody(13.5, color: OA.muted))),
          Text(v, style: oaBody(13.5, color: OA.text2, weight: FontWeight.w600)),
        ]),
      );
}

// ---------------------------------------------------------------------------- Yakındakiler

class DepremNearbyScreen extends StatelessWidget {
  const DepremNearbyScreen({super.key});

  static String _labels(List? l) => (l ?? const [])
      .map((e) => switch (e) {
            'enkaz' => L('Enkaz altında'),
            'yarali' => L('Yaralı'),
            'su' => L('Su / ilaç lazım'),
            'bebek' => L('Bebek ya da yaşlı var'),
            _ => '$e',
          })
      .join(' · ');

  @override
  Widget build(BuildContext context) {
    final d = Deprem.i;
    return ListenableBuilder(
      listenable: d,
      builder: (context, _) {
        final calls = d.calls.values.toList()
          ..sort((a, b) => (a.rescued ? 1 : 0).compareTo(b.rescued ? 1 : 0) == 0 ? b.at.compareTo(a.at) : (a.rescued ? 1 : 0).compareTo(b.rescued ? 1 : 0));
        return Scaffold(
          backgroundColor: OA.bg,
          appBar: AppBar(backgroundColor: OA.bg, title: Text(L('Yakındakiler'), style: oaDisplay(20))),
          body: SafeArea(
            child: ListView(padding: EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
              Text(L('Yardım isteyip görünür olmayı seçenler. Ad ve numara görünmez.'), style: oaBody(13.5, color: OA.muted)),
              SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremRescuerScreen())),
                style: OutlinedButton.styleFrom(minimumSize: Size(0, 52)),
                icon: Icon(Icons.sensors),
                label: Text(L('Enkaz altındaki sinyalleri ara')),
              ),
              SizedBox(height: 14),
              if (calls.isEmpty)
                OACard(padding: EdgeInsets.all(16), child: Text(L('Şu an yardım çağrısı yok.'), style: oaBody(14, color: OA.text2)))
              else
                for (final c in calls) ...[
                  _call(context, c),
                  SizedBox(height: 10),
                ],
            ]),
          ),
        );
      },
    );
  }

  Widget _call(BuildContext context, DepremCall c) {
    final b = c.body;
    final health = (b['saglik'] as Map?)?.cast<String, dynamic>();
    return Container(
      padding: EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.rescued ? OA.surface : _red.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.rescued ? OA.border : _red.withValues(alpha: 0.45)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Text(
              [if (_labels(b['durum'] as List?).isNotEmpty) _labels(b['durum'] as List?), if (b['kisi'] != null) L('{0} kişi', [b['kisi']])].join(' · '),
              style: oaBody(14.5, weight: FontWeight.w700),
            ),
          ),
          if (c.rescued) Text(L('Kurtarıldı'), style: oaBody(13, color: _green, weight: FontWeight.w600)),
        ]),
        SizedBox(height: 4),
        Text(
          [if (b['adres'] != null) '${b['adres']}', _ago(c.at), if (c.hops > 0) L('{0} telefon üzerinden', [c.hops])].join(' · '),
          style: oaBody(12.5, color: OA.text2, height: 1.4),
        ),
        if (health != null && health.isNotEmpty) ...[
          SizedBox(height: 4),
          Text(health.values.where((v) => '$v'.isNotEmpty).join(' · '), style: oaBody(12.5, color: Color(0xFFF0D2CF))),
        ],
        if (!c.rescued) ...[
          SizedBox(height: 10),
          Row(children: [
            if (b['bid'] != null)
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => DepremRescuerScreen(target: b['bid'] as String, call: c))),
                  child: Text(L('Sinyalini ara')),
                ),
              ),
            if (b['bid'] != null) SizedBox(width: 8),
            Expanded(
              child: FilledButton(
                onPressed: () => Deprem.i.markCall(c.id, 'geliyorum').then((_) {
                  if (context.mounted) showSnack(context, L('"Geliyorum" yayıldı'));
                }),
                style: FilledButton.styleFrom(backgroundColor: _red, foregroundColor: Colors.white),
                child: Text(L('Geliyorum de')),
              ),
            ),
          ]),
        ],
      ]),
    );
  }
}

// ---------------------------------------------------------------------------- Kurtarıcı: sıcak-soğuk

class DepremRescuerScreen extends StatefulWidget {
  const DepremRescuerScreen({super.key, this.target, this.call});
  final String? target; // işaret kimliği (yardım çağrısından); null: en güçlüsü
  final DepremCall? call;

  @override
  State<DepremRescuerScreen> createState() => _DepremRescuerScreenState();
}

class _DepremRescuerScreenState extends State<DepremRescuerScreen> {
  StreamSubscription? _sub;
  bool _on = false;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    if (!await Native.btPermission()) await Native.btRequest();
    final ok = await DepremCtl.i.setScan(true);
    if (!mounted) return;
    setState(() => _on = ok);
    _sub = DepremCtl.i.beaconUpdates.listen((_) => mounted ? setState(() {}) : null);
  }

  @override
  void dispose() {
    _sub?.cancel();
    DepremCtl.i.setScan(false);
    super.dispose();
  }

  String? get _id {
    final b = DepremCtl.i.beacons;
    if (widget.target != null) return b.containsKey(widget.target) ? widget.target : null;
    if (b.isEmpty) return null;
    return b.entries.reduce((x, y) => (x.value.last > y.value.last) ? x : y).key;
  }

  @override
  Widget build(BuildContext context) {
    final id = _id;
    final rssi = id == null ? const <int>[] : DepremCtl.i.beacons[id]!;
    final dist = DepremCtl.distance(rssi);
    final heat = rssi.isEmpty ? 0.0 : ((rssi.last + 100) / 55).clamp(0.0, 1.0); // -100 dBm soğuk, -45 sıcak
    final word = rssi.isEmpty
        ? L('Sinyal yok')
        : heat > 0.75
            ? L('Çok sıcak')
            : heat > 0.5
                ? L('Sıcak')
                : heat > 0.25
                    ? L('Ilık')
                    : L('Soğuk');
    final col = Color.lerp(Color(0xFF3A5A8C), _red, heat)!;
    return Scaffold(
      backgroundColor: OA.bg,
      appBar: AppBar(backgroundColor: OA.bg, title: Text(L('Sinyal arıyor'), style: oaDisplay(20))),
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (widget.call != null)
              Container(
                padding: EdgeInsets.all(12),
                decoration: BoxDecoration(color: _red.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(14), border: Border.all(color: _red.withValues(alpha: 0.45))),
                child: Text(
                  [DepremNearbyScreen._labels(widget.call!.body['durum'] as List?), if (widget.call!.body['adres'] != null) '${widget.call!.body['adres']}'].where((e) => e.isNotEmpty).join(' · '),
                  style: oaBody(14, weight: FontWeight.w600),
                ),
              ),
            SizedBox(height: 16),
            Expanded(
              child: Center(
                child: AspectRatio(
                  aspectRatio: 1,
                  child: Stack(alignment: Alignment.center, children: [
                    for (var i = 4; i >= 1; i--)
                      FractionallySizedBox(
                        widthFactor: i / 4,
                        heightFactor: i / 4,
                        child: Container(decoration: BoxDecoration(shape: BoxShape.circle, color: col.withValues(alpha: (heat * 0.9 + 0.1) * (1.2 - i / 4)))),
                      ),
                    Text(rssi.isEmpty ? '—' : (dist < 1.5 ? L('< 2 m') : L('~{0} m', [dist.round()])), style: oaDisplay(26)),
                  ]),
                ),
              ),
            ),
            Text(word, textAlign: TextAlign.center, style: oaDisplay(28)),
            SizedBox(height: 6),
            Text(
              !_on
                  ? L('Bluetooth taraması başlatılamadı')
                  : L('Yavaşça hareket et; sinyal güçlendikçe halka kızarır. Beton ve demir sinyali zayıflatır, uzaklık yalnız yön bulmak içindir.'),
              textAlign: TextAlign.center,
              style: oaBody(13, color: OA.muted, height: 1.5),
            ),
            SizedBox(height: 12),
            SizedBox(
              height: 40,
              child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                for (final r in rssi.length > 20 ? rssi.sublist(rssi.length - 20) : rssi)
                  Expanded(
                    child: Container(
                      margin: EdgeInsets.symmetric(horizontal: 1.5),
                      height: 4 + 36 * ((r + 100) / 55).clamp(0.0, 1.0),
                      decoration: BoxDecoration(color: Color.lerp(Color(0xFF3A5A8C), _red, ((r + 100) / 55).clamp(0.0, 1.0)), borderRadius: BorderRadius.circular(2)),
                    ),
                  ),
              ]),
            ),
            SizedBox(height: 14),
            if (widget.call != null)
              FilledButton(
                onPressed: () async {
                  await Deprem.i.markCall(widget.call!.id, 'kurtarildi');
                  if (context.mounted) Navigator.pop(context);
                },
                style: FilledButton.styleFrom(backgroundColor: _green, foregroundColor: Color(0xFF0D2414), minimumSize: Size(0, 52)),
                child: Text(L('Kurtarıldı')),
              ),
          ]),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------- Sağlık kartı

class DepremHealthScreen extends StatefulWidget {
  const DepremHealthScreen({super.key});

  @override
  State<DepremHealthScreen> createState() => _DepremHealthScreenState();
}

class _DepremHealthScreenState extends State<DepremHealthScreen> {
  late final Map<String, TextEditingController> _c;
  late bool _public;

  static List<(String, String, String)> get _fields => [
        ('ad', L('Ad'), ''),
        ('kan', L('Kan grubu'), L('Örn. 0 Rh+')),
        ('hastalik', L('Kronik hastalık'), L('Örn. astım, şeker')),
        ('ilac', L('Kullandığı ilaç'), ''),
        ('alerji', L('Alerji'), L('Örn. penisilin')),
        ('aranacak', L('Acil durumda aranacak'), L('Ad ve numara')),
      ];

  @override
  void initState() {
    super.initState();
    final h = Deprem.i.health;
    _c = {for (final f in _fields) f.$1: TextEditingController(text: '${h[f.$1] ?? ''}')};
    _public = Deprem.i.healthPublic;
  }

  @override
  void dispose() {
    for (final c in _c.values) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: OA.bg,
      appBar: AppBar(backgroundColor: OA.bg, title: Text(L('Sağlık kartı'), style: oaDisplay(20))),
      body: SafeArea(
        child: ListView(padding: EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
          Text(L('Yardım çağrına eklenir. Seni bulan kurtarma ekibi ilk bunu görür.'), style: oaBody(14, color: OA.text2, height: 1.5)),
          SizedBox(height: 14),
          for (final f in _fields) ...[
            TextField(controller: _c[f.$1], decoration: InputDecoration(labelText: f.$2, hintText: f.$3.isEmpty ? null : f.$3)),
            SizedBox(height: 10),
          ],
          SwitchListTile(
            value: _public,
            onChanged: (v) => setState(() => _public = v),
            contentPadding: EdgeInsets.zero,
            title: Text(L('Yakındakiler görebilsin'), style: oaBody(15, weight: FontWeight.w600)),
            subtitle: Text(L('Kapalıysa yalnız acil durum kişilerin görür'), style: oaBody(12.5, color: OA.muted)),
          ),
          SizedBox(height: 6),
          Text(L('Bilgiler yalnız bu telefonda saklanır. Sunucuya gitmez.'), style: oaBody(12.5, color: OA.muted)),
          SizedBox(height: 16),
          FilledButton(
            onPressed: () async {
              final h = <String, dynamic>{for (final e in _c.entries) if (e.value.text.trim().isNotEmpty) e.key: e.value.text.trim()};
              await Deprem.i.setHealth(h, public: _public);
              if (context.mounted) Navigator.pop(context);
            },
            style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
            child: Text(L('Kaydet')),
          ),
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------- Kişiler (QR)

class DepremContactsScreen extends StatefulWidget {
  const DepremContactsScreen({super.key});

  @override
  State<DepremContactsScreen> createState() => _DepremContactsScreenState();
}

class _DepremContactsScreenState extends State<DepremContactsScreen> {
  final _scanner = MobileScannerController(formats: [BarcodeFormat.qrCode]);
  bool _busy = false;
  bool _scan = false;

  @override
  void dispose() {
    _scanner.dispose();
    super.dispose();
  }

  Future<void> _onDetect(BarcodeCapture c) async {
    if (_busy) return;
    final v = c.barcodes.map((b) => b.rawValue).whereType<String>().where((s) => s.startsWith('KDEP1:')).firstOrNull;
    if (v == null) return;
    _busy = true;
    HapticFeedback.mediumImpact();
    final contact = await Deprem.i.addContactFromCard(v);
    if (!mounted) return;
    if (contact == null) {
      showSnack(context, L('Bu kod okunamadı'));
      _busy = false;
      return;
    }
    final name = TextEditingController(text: contact.name);
    final n = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L('Acil durum kişisi eklendi'), style: oaDisplay(22)),
        content: TextField(controller: name, decoration: InputDecoration(labelText: L('Adı (ör. Annem)'))),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx, name.text), child: Text(L('Kaydet')))],
      ),
    );
    if (n != null && n.trim().isNotEmpty) await Deprem.i.addContactFromCard(v, name: n.trim());
    if (mounted) {
      showSnack(context, L('Unutma: o da senin kodunu okutmalı'));
      setState(() {
        _busy = false;
        _scan = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final d = Deprem.i;
    return Scaffold(
      backgroundColor: OA.bg,
      appBar: AppBar(backgroundColor: OA.bg, title: Text(L('Acil durum kişisi ekle'), style: oaDisplay(20))),
      body: SafeArea(
        child: ListView(padding: EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
          Text(L('İki telefonu yan yana getirin: biri kodunu göstersin, öbürü okutsun; sonra tersini yapın.'),
              style: oaBody(14, color: OA.text2, height: 1.5)),
          SizedBox(height: 16),
          if (!_scan) ...[
            Center(
              child: Container(
                padding: EdgeInsets.all(14),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)),
                child: QrImageView(data: d.myCard, size: 220, backgroundColor: Colors.white, padding: EdgeInsets.zero),
              ),
            ),
            SizedBox(height: 8),
            Text(L('Senin kodun: {0}', [d.myName]), textAlign: TextAlign.center, style: oaBody(13, color: OA.muted)),
            SizedBox(height: 16),
            FilledButton.icon(
              onPressed: () => setState(() => _scan = true),
              style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
              icon: Icon(Icons.qr_code_scanner),
              label: Text(L('Onun kodunu okut')),
            ),
          ] else ...[
            ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: SizedBox(height: 320, child: MobileScanner(controller: _scanner, onDetect: _onDetect)),
            ),
            SizedBox(height: 12),
            OutlinedButton(onPressed: () => setState(() => _scan = false), child: Text(L('Benim kodumu göster'))),
          ],
          SizedBox(height: 20),
          Text(L('Bu kod gizli bir şey içermez: yalnız seni tanıyan açık anahtarlar. Mesajların içini yalnız eklediğin kişiler açabilir.'),
              style: oaBody(12.5, color: OA.faint, height: 1.5)),
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------- Hazırlık, tatbikat, ayarlar

class DepremPrepScreen extends StatefulWidget {
  const DepremPrepScreen({super.key});

  @override
  State<DepremPrepScreen> createState() => _DepremPrepScreenState();
}

class _DepremPrepScreenState extends State<DepremPrepScreen> {
  DateTime? _drillAt;

  Future<void> _drill() async {
    final d = Deprem.i;
    if (d.contacts.isEmpty) {
      showSnack(context, L('Önce acil durum kişisi ekle'));
      return;
    }
    if (!d.active) await DepremCtl.i.start();
    await d.report('iyi', test: true);
    setState(() => _drillAt = DateTime.now());
    if (mounted) showSnack(context, L('Deneme mesajı yola çıktı. Kişilerin telefonları yakına gelince "ulaştı" görünecek.'));
  }

  @override
  Widget build(BuildContext context) {
    final d = Deprem.i;
    return ListenableBuilder(
      listenable: d,
      builder: (context, _) {
        final ready = d.contacts.where((c) => c.delivered).length;
        return Scaffold(
          backgroundColor: OA.bg,
          appBar: AppBar(backgroundColor: OA.bg, title: Text(L('Şimdiden hazırlan'), style: oaDisplay(20))),
          body: SafeArea(
            child: ListView(padding: EdgeInsets.fromLTRB(16, 4, 16, 32), children: [
              Text(L('Deprem anında kurulum yapılamaz; bunlar önceden ayarlanır.'), style: oaBody(14, color: OA.text2)),
              SizedBox(height: 14),
              OACard(
                padding: EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: Column(children: [
                  ListTile(
                    leading: Icon(Icons.people_outline),
                    title: Text(L('Acil durum kişileri'), style: oaBody(15, weight: FontWeight.w600)),
                    subtitle: Text(d.contacts.isEmpty ? L('Henüz yok') : d.contacts.map((c) => c.name).join(', '), style: oaBody(12.5, color: OA.muted)),
                    trailing: Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremContactsScreen())),
                  ),
                  Divider(height: 1, color: OA.line),
                  ListTile(
                    leading: Icon(Icons.medical_information_outlined),
                    title: Text(L('Sağlık kartı'), style: oaBody(15, weight: FontWeight.w600)),
                    subtitle: Text(d.health.isEmpty ? L('Doldurulmadı') : L('Hazır'), style: oaBody(12.5, color: OA.muted)),
                    trailing: Icon(Icons.chevron_right),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const DepremHealthScreen())),
                  ),
                  Divider(height: 1, color: OA.line),
                  SwitchListTile(
                    secondary: Icon(Icons.vibration),
                    value: d.autoOnShake,
                    onChanged: (v) => DepremCtl.i.setAutoShake(v),
                    title: Text(L('Sarsıntı olunca sor'), style: oaBody(15, weight: FontWeight.w600)),
                    subtitle: Text(L('Telefon masadayken güçlü sarsıntı algılarsa "İyi misin?" diye sorar. Arka planda çalış açık olmalı.'),
                        style: oaBody(12.5, color: OA.muted)),
                  ),
                  Divider(height: 1, color: OA.line),
                  SwitchListTile(
                    secondary: Icon(Icons.hub_outlined),
                    value: d.carryOthers,
                    onChanged: (v) => d.setOptions(carry: v),
                    title: Text(L('Başkalarının mesajlarını taşı'), style: oaBody(15, weight: FontWeight.w600)),
                    subtitle: Text(L('Şifreli, okuyamazsın. Mesajların daha uzağa gitmesini sağlar.'), style: oaBody(12.5, color: OA.muted)),
                  ),
                ]),
              ),
              SizedBox(height: 20),
              Text(L('Tatbikat'), style: oaDisplay(20)),
              SizedBox(height: 6),
              Text(L('Ailene internetsiz bir deneme mesajı gönder; kimin telefonu hazır, görürsün. Ayda bir yapmanı öneririz.'),
                  style: oaBody(14, color: OA.text2, height: 1.5)),
              SizedBox(height: 12),
              if (_drillAt != null || d.contacts.any((c) => c.lastSentId != null))
                OACard(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  child: Column(children: [
                    Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Row(children: [
                        Text('$ready/${d.contacts.length}', style: oaDisplay(26, color: ready == d.contacts.length ? _green : OA.amber)),
                        SizedBox(width: 12),
                        Expanded(child: Text(L('kişiye ulaştı'), style: oaBody(14, color: OA.text2))),
                      ]),
                    ),
                    for (final c in d.contacts) ...[
                      Divider(height: 1, color: OA.line),
                      Padding(
                        padding: EdgeInsets.symmetric(vertical: 10),
                        child: Row(children: [
                          Expanded(child: Text(c.name, style: oaBody(14.5, weight: FontWeight.w600))),
                          Text(c.delivered ? L('Ulaştı ✓') : L('Bekleniyor'), style: oaBody(13, color: c.delivered ? _green : OA.amber, weight: FontWeight.w600)),
                        ]),
                      ),
                    ],
                  ]),
                ),
              SizedBox(height: 12),
              FilledButton(onPressed: _drill, style: FilledButton.styleFrom(minimumSize: Size(0, 52)), child: Text(L('Tatbikat başlat'))),
              SizedBox(height: 24),
              Text(
                L('Nasıl çalışır: Köprü\'lü telefonlar birbirini Wi-Fi Direct ve Bluetooth ile bulur; mesaj her telefonda saklanıp yanındakine aktarılır (her adımda yaklaşık 50–150 m). Kişiye özel mesajlar uçtan uca şifrelidir; aradaki telefonlar yalnız taşır. ') +
                    L('Yalnız Köprü yüklü Android telefonlarda çalışır; yakında Köprü\'lü kimse yoksa mesaj telefonunda bekler.'),
                style: oaBody(12.5, color: OA.faint, height: 1.55),
              ),
            ]),
          ),
        );
      },
    );
  }
}

/// Ana sayfadaki giriş kartının alt satırı
String depremStatus() {
  final d = Deprem.i;
  if (d.active) return L('Açık · {0} telefon yakında', [d.nearby]);
  if (d.contacts.isEmpty) return L('Hazırlan');
  return L('Hazır · {0} kişi', [d.contacts.length]);
}


// ---------------------------------------------------------------------------- 112 / AFAD

/// Resmi kanallar: 112'yi ara, AFAD Acil Çağrı'yı aç
class DepremOfficialCard extends StatelessWidget {
  const DepremOfficialCard({super.key});

  @override
  Widget build(BuildContext context) {
    return OACard(
      padding: EdgeInsets.all(14),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(L('Resmi yardım'), style: oaBody(15, weight: FontWeight.w700)),
        SizedBox(height: 4),
        Text(L('Köprü ailene ve yakındakilere ulaşır; kurtarma ekiplerine ulaşmak için 112\'yi de ara.'),
            style: oaBody(12.5, color: OA.muted, height: 1.45)),
        SizedBox(height: 12),
        Row(children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: () async {
                final ok = await Native.dial('112');
                if (!ok && context.mounted) showSnack(context, L('Arama ekranı açılamadı'));
              },
              style: FilledButton.styleFrom(backgroundColor: _red, foregroundColor: Colors.white, minimumSize: Size(0, 50)),
              icon: Icon(Icons.call),
              label: Text(L('112\'yi ara'), style: TextStyle(fontWeight: FontWeight.w700)),
            ),
          ),
          SizedBox(width: 10),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: () async {
                final r = await Native.openApp(const [], 'AFAD Acil Çağrı');
                if (r.isEmpty && context.mounted) showSnack(context, L('Mağaza açılamadı'));
              },
              style: OutlinedButton.styleFrom(minimumSize: Size(0, 50)),
              icon: Icon(Icons.shield_outlined),
              label: Text(L('AFAD uygulaması'), maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ),
        ]),
      ]),
    );
  }
}

// ---------------------------------------------------------------------------- SMS ve paylaş

class DepremShareScreen extends StatefulWidget {
  const DepremShareScreen({super.key});

  @override
  State<DepremShareScreen> createState() => _DepremShareScreenState();
}

class _DepremShareScreenState extends State<DepremShareScreen> {
  final d = Deprem.i;
  String? _status; // null = son bildirdiğim
  bool _locating = false;

  @override
  void initState() {
    super.initState();
    d.addListener(_up);
    _status = d.myStatus == 'yardim' || d.myStatus == 'iyi' ? d.myStatus : 'iyi';
    // Konum eskiyse tazele (GPS internetsiz de çalışır)
    if (d.myLocAt == null || DateTime.now().difference(d.myLocAt!).inMinutes > 10) _refreshLoc();
  }

  @override
  void dispose() {
    d.removeListener(_up);
    super.dispose();
  }

  void _up() {
    if (mounted) setState(() {});
  }

  Future<void> _refreshLoc() async {
    setState(() => _locating = true);
    final l = await _location();
    if (l != null) d.rememberLocation(l);
    if (mounted) setState(() => _locating = false);
  }

  Future<void> _add() async {
    final n = TextEditingController(), t = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(L('Numara ekle')),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: n, textCapitalization: TextCapitalization.words, decoration: InputDecoration(labelText: L('Ad'), hintText: L('Örn. Annem'))),
          SizedBox(height: 8),
          TextField(controller: t, keyboardType: TextInputType.phone, decoration: InputDecoration(labelText: L('Telefon numarası'), hintText: '05xx xxx xx xx')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(L('Vazgeç'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(L('Ekle'))),
        ],
      ),
    );
    if (ok == true) {
      final digits = t.text.replaceAll(RegExp(r'[^0-9+]'), '');
      if (digits.length < 7) {
        if (mounted) showSnack(context, L('Geçerli bir numara yaz'));
        return;
      }
      await d.addSmsPerson(n.text, t.text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final text = d.smsText(status: _status);
    final acc = d.myLocAcc;
    return Scaffold(
      appBar: AppBar(title: Text(L('SMS ve paylaş'))),
      body: SafeArea(
        child: ListView(padding: EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
          Text(L('Köprü\'sü olmayan yakınlarına da haber ver. SMS çoğu zaman internet yokken de gider; mesajı sen gönderirsin.'),
              style: oaBody(13.5, color: OA.text2, height: 1.5)),
          SizedBox(height: 14),
          SegmentedButton<String>(
            segments: [
              ButtonSegment(value: 'iyi', label: Text(L('İyiyim')), icon: Icon(Icons.check_circle_outline)),
              ButtonSegment(value: 'yardim', label: Text(L('Yardım')), icon: Icon(Icons.sos)),
              ButtonSegment(value: 'konum', label: Text(L('Konumum')), icon: Icon(Icons.location_on_outlined)),
            ],
            selected: {_status ?? 'iyi'},
            onSelectionChanged: (v) => setState(() => _status = v.first),
          ),
          SizedBox(height: 12),
          OACard(
            padding: EdgeInsets.all(14),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(L('Gidecek mesaj'), style: oaBody(12.5, color: OA.muted, weight: FontWeight.w600)),
              SizedBox(height: 6),
              SelectableText(text, style: oaBody(14.5, height: 1.45)),
              SizedBox(height: 10),
              Row(children: [
                Icon(Icons.my_location, size: 18, color: d.myLoc != null ? _green : OA.muted),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _locating
                        ? L('Konum alınıyor… (açık havada daha hızlı)')
                        : d.myLoc == null
                            ? L('Konum yok; mesaj konumsuz gider')
                            : L('Konum eklendi{0}', [acc != null ? ' (±$acc m)' : '']),
                    style: oaBody(12.5, color: OA.text2),
                  ),
                ),
                TextButton(onPressed: _locating ? null : _refreshLoc, child: Text(L('Yenile'))),
              ]),
            ]),
          ),
          SizedBox(height: 18),
          Row(children: [
            Expanded(child: Text(L('SMS ile haber verilecekler'), style: oaBody(16, weight: FontWeight.w700))),
            TextButton.icon(onPressed: _add, icon: Icon(Icons.add, size: 18), label: Text(L('Numara ekle'))),
          ]),
          if (d.smsPeople.isEmpty)
            OACard(
              padding: EdgeInsets.all(14),
              child: Text(L('Numara eklersen tek dokunuşla hepsine aynı mesaj hazırlanır. Eklemezsen alıcıyı mesaj uygulamasında seçersin.'),
                  style: oaBody(13, color: OA.text2, height: 1.45)),
            )
          else
            OACard(
              padding: EdgeInsets.symmetric(horizontal: 14, vertical: 2),
              child: Column(children: [
                for (var i = 0; i < d.smsPeople.length; i++) ...[
                  if (i > 0) Divider(height: 1, color: OA.line),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.person_outline, color: OA.text2),
                    title: Text(d.smsPeople[i]['n'] ?? '', style: oaBody(15, weight: FontWeight.w600)),
                    subtitle: Text(d.smsPeople[i]['tel'] ?? '', style: oaBody(12.5, color: OA.muted)),
                    trailing: IconButton(
                      tooltip: L('Kaldır'),
                      icon: Icon(Icons.close, color: OA.muted),
                      onPressed: () => d.removeSmsPerson(d.smsPeople[i]['tel']!),
                    ),
                  ),
                ],
              ]),
            ),
          SizedBox(height: 18),
          FilledButton.icon(
            onPressed: () async {
              final ok = await Native.smsCompose(d.smsNumbers.join(';'), text);
              if (!ok && context.mounted) showSnack(context, L('Mesaj uygulaması açılamadı'));
            },
            style: FilledButton.styleFrom(minimumSize: Size(0, 54)),
            icon: Icon(Icons.sms_outlined),
            label: Text(d.smsPeople.isEmpty ? L('SMS hazırla') : L('{0} kişiye SMS hazırla', [d.smsPeople.length]),
                style: TextStyle(fontWeight: FontWeight.w700)),
          ),
          SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: () async {
              final ok = await Native.shareText(text, L('Durumunu paylaş'));
              if (!ok && context.mounted) showSnack(context, L('Paylaşım açılamadı'));
            },
            style: OutlinedButton.styleFrom(minimumSize: Size(0, 50)),
            icon: Icon(Icons.share_outlined),
            label: Text(L('Başka uygulamayla paylaş')),
          ),
          SizedBox(height: 8),
          Text(L('WhatsApp, Telegram gibi uygulamalar için internet gerekir. Konum bağlantısı, internet gelince haritada açılır; koordinatlar mesajda da yazar.'),
              textAlign: TextAlign.center, style: oaBody(12, color: OA.muted, height: 1.45)),
        ]),
      ),
    );
  }
}
