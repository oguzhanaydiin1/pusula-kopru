import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../core/emanet.dart';
import '../core/kasa.dart';
import '../core/models.dart';
import '../core/node.dart';
import '../l10n.dart';
import '../theme.dart';
import 'kasa_ui.dart' show openKasa;
import 'widgets.dart';

// ============================================================================ Dijital emanet ekranları

Future<void> openEmanet(BuildContext context) =>
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => const EmanetScreen()));

/// Bu oturumda "Orada mısın?" ekranı gösterildi mi
bool _askShown = false;

/// Uygulama öne gelince: sorulmuş ama cevaplanmamış bir emanet varsa "Orada mısın?" ekranını aç
Future<void> maybeAskEmanet(BuildContext context) async {
  if (_askShown) return;
  final o = Emanet.i.outs.where((x) => x.askedAt.isNotEmpty).firstOrNull;
  if (o == null) return;
  _askShown = true;
  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => EmanetAskScreen(out: o), fullscreenDialog: true));
}

/// Ayarlardaki satırın alt yazısı
String emanetStatus() {
  final e = Emanet.i;
  final open = e.ins.where((x) => x.state == 'acik' || x.state == 'bekliyor').length;
  if (open > 0) return L('{0} emanet açılmayı bekliyor', [open]);
  if (e.outs.isNotEmpty) return L('{0} emanet bıraktın', [e.outs.length]);
  if (e.ins.where((x) => x.state == 'aktif').isNotEmpty) return L('Sana bırakılan {0} emanet var', [e.ins.where((x) => x.state == 'aktif').length]);
  return L('Uzun süre ortada olmazsan güvendiğin kişiye');
}

String _days(int d) => d == 365 ? L('1 yıl') : L('{0} gün', [d]);

class EmanetScreen extends StatelessWidget {
  const EmanetScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final e = Emanet.i;
    return ListenableBuilder(
      listenable: e,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: Text(L('Dijital emanet'))),
        body: SafeArea(
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: 560),
              child: ListView(padding: EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
                Text(L('Uzun süre ortada olmazsan, kasandan seçtiğin dosyalar güvendiğin kişiye açılır. O güne kadar o da göremez.'),
                    style: oaBody(14, color: OA.text2, height: 1.5)),
                SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () => _new(context),
                  style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
                  icon: Icon(Icons.add),
                  label: Text(L('Yeni emanet')),
                ),
                if (e.outs.isNotEmpty) ...[
                  SizedBox(height: 22),
                  Text(L('Bıraktıklarım'), style: oaBody(13, color: OA.muted, weight: FontWeight.w600)),
                  SizedBox(height: 8),
                  for (final o in e.outs) _OutCard(o: o),
                ],
                if (e.ins.where((x) => x.state != 'acildi').isNotEmpty) ...[
                  SizedBox(height: 22),
                  Text(L('Bana bırakılanlar'), style: oaBody(13, color: OA.muted, weight: FontWeight.w600)),
                  SizedBox(height: 8),
                  for (final x in e.ins.where((x) => x.state != 'acildi')) _InCard(e: x),
                ],
                SizedBox(height: 20),
                Text(
                    L('Kasanı her açtığında sayaç sıfırlanır. Süre dolmadan üç kez "Orada mısın?" diye sorulur; cevap gelmezse kişiye haber gider ve emanet 48 saat sonra açılır. Bu sürede iptal edebilirsin.'),
                    style: oaBody(12.5, color: OA.muted, height: 1.5)),
                SizedBox(height: 8),
                Text(L('Anahtarın yarısı kişinin cihazında, yarısı OA Labs sunucusunda durur; ikisi de tek başına bir şey açamaz. Sunucu kapanırsa emanet açılmaz.'),
                    style: oaBody(12.5, color: OA.muted, height: 1.5)),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _new(BuildContext context) async {
    final kasa = Kasa.i;
    if (!kasa.exists) {
      showSnack(context, L('Önce kasayı kur; emanete kasadaki dosyalar konur'));
      await openKasa(context);
      return;
    }
    if (!kasa.isOpen) {
      await openKasa(context);
      if (!kasa.isOpen || !context.mounted) return;
    }
    if (kasa.items.isEmpty) {
      showSnack(context, L('Kasada dosya yok. Önce emanete koyacağın dosyaları kasaya ekle.'));
      return;
    }
    if (Kopru.i.peers.isEmpty) {
      showSnack(context, L('Emanet bırakacağın kişinin cihazıyla önce eşleş'));
      return;
    }
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const EmanetSetupScreen()));
  }
}

class _OutCard extends StatelessWidget {
  const _OutCard({required this.o});
  final EmanetOut o;

  @override
  Widget build(BuildContext context) {
    final left = o.days - o.daysSincePing;
    return Padding(
      padding: EdgeInsets.only(bottom: 10),
      child: OACard(
        padding: EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            IconBox(Icons.card_giftcard_outlined, color: OA.amber),
            SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(L('{0} için · {1} dosya', [o.peerName, o.count]), style: oaBody(15, weight: FontWeight.w600)),
                Text(formatSize(o.size), style: oaBody(12.5, color: OA.muted)),
              ]),
            ),
          ]),
          SizedBox(height: 10),
          Text(
            o.delivered
                ? L('Son onay {0}. Kasanı {1} daha açmazsan açılmaya başlar.', [
                    o.daysSincePing == 0 ? L('bugün') : L('{0} gün önce', [o.daysSincePing]),
                    left <= 0 ? L('hemen') : L('{0} gün', [left]),
                  ])
                : L('{0} cihazına teslim edilemedi. İptal edip cihaz bağlıyken yeniden kur.', [o.peerName]),
            style: oaBody(13, color: o.delivered ? OA.text2 : Color(0xFFF0A49E), height: 1.45),
          ),
          SizedBox(height: 4),
          Text(L('Süre: {0}', [_days(o.days)]), style: oaBody(12.5, color: OA.muted)),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: () async {
                final ok = await showDialog<bool>(
                  context: context,
                  builder: (c) => AlertDialog(
                    title: Text(L('Emanet iptal edilsin mi?')),
                    content: Text(L('Anahtarın sunucudaki yarısı silinir; {0} cihazındaki kopya bir daha açılamaz.', [o.peerName])),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(c, false), child: Text(L('Vazgeç'))),
                      FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(L('İptal et'))),
                    ],
                  ),
                );
                if (ok != true) return;
                final done = await Emanet.i.cancel(o);
                if (context.mounted) showSnack(context, done ? L('Emanet iptal edildi') : L('Sunucuya ulaşılamadı. İnternet bağlantını kontrol et.'));
              },
              child: Text(L('İptal et'), style: TextStyle(color: Color(0xFFF0A49E))),
            ),
          ),
        ]),
      ),
    );
  }
}

class _InCard extends StatefulWidget {
  const _InCard({required this.e});
  final EmanetIn e;

  @override
  State<_InCard> createState() => _InCardState();
}

class _InCardState extends State<_InCard> {
  bool _busy = false;

  Future<void> _open() async {
    final kasa = Kasa.i;
    if (!kasa.isOpen) {
      if (!kasa.exists) showSnack(context, L('Emanettekiler kasana konacak; önce kasanı kur'));
      await openKasa(context);
      if (!kasa.isOpen || !mounted) return;
    }
    setState(() => _busy = true);
    final tmp = Directory('${(await getTemporaryDirectory()).path}${Platform.pathSeparator}emanet-${widget.e.id}');
    try {
      tmp.createSync(recursive: true);
      final files = await Emanet.i.openIncoming(widget.e, tmp);
      for (final f in files) {
        await kasa.addFile(f.$3, name: f.$1, mime: f.$2, origin: L('{0} emaneti', [widget.e.fromName]));
      }
      await Emanet.i.markOpened(widget.e);
      if (mounted) showSnack(context, L('{0} dosya kasana kondu', [files.length]));
    } on EmanetError catch (err) {
      if (mounted) showSnack(context, L(err.message));
    } catch (_) {
      if (mounted) showSnack(context, L('Emanet açılamadı'));
    } finally {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final e = widget.e;
    final ra = e.releaseAt;
    String two(int v) => v.toString().padLeft(2, '0');
    final (text, color) = switch (e.state) {
      'bekliyor' when ra != null => (
          L('{0} uzun süredir ortada değil. Açılmasına {1} kaldı; bu sürede iptal edebilir.', [
            e.fromName,
            '${two(ra.difference(DateTime.now()).inHours.clamp(0, 99))}:${two(ra.difference(DateTime.now()).inMinutes.remainder(60).clamp(0, 59))}'
          ]),
          OA.amber
        ),
      'acik' => (L('Emanet açılabilir.'), OA.green),
      'iptal' => (L('{0} emaneti iptal etti.', [e.fromName]), OA.muted),
      _ => (L('{0} ortada. Kasasını {1} açmazsa sana açılır; o güne kadar içini göremezsin.', [e.fromName, _days(e.days)]), OA.text2),
    };
    return Padding(
      padding: EdgeInsets.only(bottom: 10),
      child: OACard(
        padding: EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            IconBox(Icons.lock_clock_outlined, color: OA.amber),
            SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(L('{0} emaneti', [e.fromName]), style: oaBody(15, weight: FontWeight.w600)),
                Text(L('{0} öğe · {1} · adları açılınca görünür', [e.count, formatSize(e.size)]), style: oaBody(12.5, color: OA.muted)),
              ]),
            ),
          ]),
          SizedBox(height: 10),
          Text(text, style: oaBody(13, color: color, height: 1.45)),
          if (e.bundle == null && e.state != 'iptal')
            Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text(L('Paket henüz bu cihaza gelmedi.'), style: oaBody(12.5, color: Color(0xFFF0A49E))),
            ),
          if (e.state == 'acik') ...[
            SizedBox(height: 10),
            FilledButton(
              onPressed: _busy || e.bundle == null ? null : _open,
              style: FilledButton.styleFrom(minimumSize: Size(0, 48)),
              child: Text(L('Aç ve kasama koy')),
            ),
          ],
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------- kurulum

class EmanetSetupScreen extends StatefulWidget {
  const EmanetSetupScreen({super.key});

  @override
  State<EmanetSetupScreen> createState() => _EmanetSetupScreenState();
}

class _EmanetSetupScreenState extends State<EmanetSetupScreen> {
  final kasa = Kasa.i;
  String? _peer;
  final _sel = <String>{};
  int _days = 180;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final others = Kopru.i.peers;
    if (others.length == 1) _peer = others.first.id;
  }

  Future<void> _create() async {
    final p = Kopru.i.peerById(_peer);
    if (p == null || _sel.isEmpty) return;
    setState(() => _busy = true);
    try {
      final items = kasa.items.where((x) => _sel.contains(x.id)).toList();
      final o = await Emanet.i.create(peerId: p.id, peerName: p.name, items: items, days: _days);
      if (!mounted) return;
      showSnack(context, o.delivered ? L('Emanet kuruldu; {0} cihazına gidiyor', [p.name]) : L('Emanet kuruldu ama {0} cihazına ulaşılamadı', [p.name]));
      Navigator.of(context).pop();
    } on EmanetError catch (e) {
      if (mounted) showSnack(context, L(e.message));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final peers = Kopru.i.peers;
    return Scaffold(
      appBar: AppBar(title: Text(L('Dijital emanet'))),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 560),
            child: ListView(padding: EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
              Text(L('Kime'), style: oaBody(13, color: OA.muted, weight: FontWeight.w600)),
              SizedBox(height: 6),
              OACard(
                padding: EdgeInsets.symmetric(vertical: 4),
                child: Column(children: [
                  for (final p in peers)
                    RadioListTile<String>(
                      value: p.id,
                      groupValue: _peer,
                      onChanged: (v) => setState(() => _peer = v),
                      title: Text(p.name, style: oaBody(15, weight: FontWeight.w600)),
                      subtitle: Text(L('Köprü\'de eşleşmiş'), style: oaBody(12.5, color: OA.muted)),
                    ),
                ]),
              ),
              SizedBox(height: 6),
              Text(L('Listede olmayan biri için önce onun cihazıyla eşleş.'), style: oaBody(12, color: OA.muted)),
              SizedBox(height: 18),
              Text(L('Ne bırakıyorsun · kasadan'), style: oaBody(13, color: OA.muted, weight: FontWeight.w600)),
              SizedBox(height: 6),
              OACard(
                padding: EdgeInsets.symmetric(vertical: 4),
                child: Column(children: [
                  for (final it in kasa.items)
                    CheckboxListTile(
                      value: _sel.contains(it.id),
                      onChanged: (v) => setState(() => v == true ? _sel.add(it.id) : _sel.remove(it.id)),
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(it.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: oaBody(14)),
                      subtitle: Text(formatSize(it.size), style: oaBody(12, color: OA.muted)),
                    ),
                ]),
              ),
              SizedBox(height: 18),
              Text(L('Ne kadar ortada olmazsan'), style: oaBody(13, color: OA.muted, weight: FontWeight.w600)),
              SizedBox(height: 6),
              SegmentedButton<int>(
                segments: [
                  ButtonSegment(value: 90, label: Text(L('90 gün'))),
                  ButtonSegment(value: 180, label: Text(L('180 gün'))),
                  ButtonSegment(value: 365, label: Text(L('1 yıl'))),
                ],
                selected: {_days},
                onSelectionChanged: (v) => setState(() => _days = v.first),
              ),
              SizedBox(height: 10),
              Text(
                  L('{0}., {1}. ve {2}. günde "Orada mısın?" diye sorarız. Hiçbirine cevap vermezsen kişiye haber gider; 48 saat sonra açılır. Bu sürede tek dokunuşla iptal edersin.',
                      [_days - 30, _days - 15, _days - 1]),
                  style: oaBody(12.5, color: OA.muted, height: 1.5)),
              SizedBox(height: 22),
              FilledButton(
                onPressed: _busy || _peer == null || _sel.isEmpty ? null : _create,
                style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
                child: _busy
                    ? SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                    : Text(L('Emaneti kur'), style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------- Orada mısın?

class EmanetAskScreen extends StatefulWidget {
  const EmanetAskScreen({super.key, required this.out});
  final EmanetOut out;

  @override
  State<EmanetAskScreen> createState() => _EmanetAskScreenState();
}

class _EmanetAskScreenState extends State<EmanetAskScreen> {
  bool _busy = false;

  Future<void> _here() async {
    // Kanıt: kasayı aç (parola ya da parmak izi). Telefonu bulan biri "Buradayım" diyemez.
    final kasa = Kasa.i;
    if (!kasa.isOpen || kasa.isDecoy) {
      await openKasa(context);
      if (!kasa.isOpen || kasa.isDecoy || !mounted) return;
    }
    setState(() => _busy = true);
    final ok = await Emanet.i.ping(force: true);
    if (!mounted) return;
    setState(() => _busy = false);
    if (ok) {
      showSnack(context, L('Teşekkürler; sayaç sıfırlandı'));
      Navigator.of(context).pop();
    } else {
      showSnack(context, L('Sunucuya ulaşılamadı. İnternet bağlantını kontrol et.'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final o = widget.out;
    final d = o.daysSincePing;
    final left = (o.days - d).clamp(0, o.days);
    return Scaffold(
      appBar: AppBar(),
      body: SafeArea(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 480),
            child: ListView(padding: EdgeInsets.fromLTRB(20, 8, 20, 24), children: [
              Text(L('Dijital emanet'), style: oaBody(13, color: OA.amber, weight: FontWeight.w600)),
              SizedBox(height: 16),
              Text(L('Orada mısın?'), style: oaDisplay(36)),
              SizedBox(height: 10),
              Text(L('Kasanı {0} gündür açmadın. {1} gün içinde cevap vermezsen emanetin {2} kişisine açılmaya başlayacak.', [d, left, o.peerName]),
                  style: oaBody(15, color: OA.text2, height: 1.5)),
              SizedBox(height: 26),
              FilledButton.icon(
                onPressed: _busy ? null : _here,
                style: FilledButton.styleFrom(minimumSize: Size(0, 80), backgroundColor: OA.green, foregroundColor: Color(0xFF0D2414)),
                icon: Icon(Icons.lock_open, size: 24),
                label: Text(L('Buradayım'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
              ),
              SizedBox(height: 10),
              Text(L('Kasa parolan ya da parmak izinle onaylarsın; telefonu bulan biri "Buradayım" diyemez.'),
                  textAlign: TextAlign.center, style: oaBody(12.5, color: OA.muted, height: 1.5)),
              SizedBox(height: 24),
              OutlinedButton(
                onPressed: () => Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => const EmanetScreen())),
                style: OutlinedButton.styleFrom(minimumSize: Size(0, 48)),
                child: Text(L('Emanet ayarlarını aç')),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
