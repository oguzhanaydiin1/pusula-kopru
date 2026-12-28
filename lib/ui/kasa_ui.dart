import 'dart:async';
import 'dart:io';
import 'dart:ui' show FontFeature;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../core/deprem.dart';
import '../core/kasa.dart';
import '../core/models.dart';
import '../core/native.dart';
import '../core/node.dart';
import '../l10n.dart';
import '../theme.dart';
import 'emanet_ui.dart' show openEmanet;
import 'scan_ui.dart' show openScan;
import 'widgets.dart';

// ============================================================================ Şifreli kasa ekranları
// Kurulum (parola + kurtarma kodu) → kilitli (parola) → açık (liste). Telefon ve bilgisayar aynı ekranı kullanır.

Future<void> openKasa(BuildContext context) =>
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => const KasaScreen()));

class KasaScreen extends StatefulWidget {
  const KasaScreen({super.key});

  @override
  State<KasaScreen> createState() => _KasaScreenState();
}

class _KasaScreenState extends State<KasaScreen> {
  final kasa = Kasa.i;
  Timer? _tick;
  bool _setup = false; // kurulum (kurtarma kodu gösterilene kadar) sürüyor

  @override
  void initState() {
    super.initState();
    kasa.load().then((_) {
      if (mounted && !kasa.exists) setState(() => _setup = true);
    });
    // Kilit sayacını göstermek için
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && kasa.isOpen) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: kasa,
      builder: (context, _) {
        final Widget body;
        if (_setup || !kasa.exists) {
          body = _KasaSetup(onDone: () => setState(() => _setup = false));
        } else if (!kasa.isOpen) {
          body = const _KasaUnlock();
        } else {
          body = const _KasaList();
        }
        return Listener(
          onPointerDown: (_) => kasa.touch(),
          child: Scaffold(
            backgroundColor: OA.bg,
            appBar: AppBar(
              backgroundColor: OA.bg,
              title: Text(L('Kasa'), style: oaDisplay(20)),
              actions: [
                if (kasa.isOpen && !_setup) ...[
                  if (kasa.lockAt != null)
                    Padding(
                      padding: EdgeInsets.only(right: 4),
                      child: Center(child: OAChip(label: L('{0} sonra kilitlenir', [_left(kasa.lockAt!)]), dot: OA.green)),
                    ),
                  IconButton(tooltip: L('Kasayı kilitle'), onPressed: kasa.lock, icon: Icon(Icons.lock_outline)),
                  PopupMenuButton<String>(
                    tooltip: L('Seçenekler'),
                    color: OA.surface2,
                    onSelected: (v) async {
                      if (v == 'pw') await _changePassword(context);
                      if (v == 'auto') await _autoLock(context);
                      if (v == 'send' && context.mounted) await sendKasaTo(context, kasa.items);
                      if (v == 'phone' && context.mounted) await _phoneUnlock(context);
                      if (v == 'emanet' && context.mounted) await openEmanet(context);
                      if (v == 'zor' && context.mounted) {
                        await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const KasaDuressScreen()));
                      }
                      if (v == 'bio') {
                        if (kasa.bioOn) {
                          await kasa.disableBio();
                          if (context.mounted) showSnack(context, L('Parmak iziyle açma kapandı'));
                        } else {
                          final err = await kasa.enableBio();
                          if (context.mounted) showSnack(context, err != null ? L(err) : (kasa.bioOn ? L('Artık parmak izinle açabilirsin') : L('Vazgeçildi')));
                        }
                      }
                    },
                    itemBuilder: (_) => [
                      if (!kasa.isDecoy && Kopru.i.peers.isNotEmpty && kasa.items.isNotEmpty)
                        PopupMenuItem(
                          value: 'send',
                          child: Text(Platform.isAndroid ? L('Bilgisayarın kasasıyla eşitle') : L('Telefonun kasasıyla eşitle'), style: oaBody(15)),
                        ),
                      if (!kasa.isDecoy && !Platform.isAndroid && Kopru.i.peers.any((p) => p.isPhone))
                        PopupMenuItem(
                          value: 'phone',
                          child: Text(kasa.phonePeerId != null ? L('Telefondan onaylamayı kapat') : L('Telefondan onaylayarak aç'), style: oaBody(15)),
                        ),
                      if (!kasa.isDecoy && Platform.isAndroid)
                        PopupMenuItem(value: 'bio', child: Text(kasa.bioOn ? L('Parmak iziyle açmayı kapat') : L('Parmak iziyle aç'), style: oaBody(15))),
                      PopupMenuItem(value: 'pw', child: Text(L('Parolayı değiştir'), style: oaBody(15))),
                      if (!kasa.isDecoy) PopupMenuItem(value: 'emanet', child: Text(L('Dijital emanet'), style: oaBody(15))),
                      if (!kasa.isDecoy) PopupMenuItem(value: 'zor', child: Text(L('Zorlama parolası'), style: oaBody(15))),
                      PopupMenuItem(value: 'auto', child: Text(L('Otomatik kilit: {0} dk', [kasa.autoLockMinutes]), style: oaBody(15))),
                    ],
                  ),
                ],
              ],
            ),
            body: SafeArea(child: body),
          ),
        );
      },
    );
  }

  static String _left(DateTime at) {
    final s = at.difference(DateTime.now()).inSeconds.clamp(0, 99999);
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  Future<void> _changePassword(BuildContext context) async {
    final old = TextEditingController();
    final nw = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L('Parolayı değiştir'), style: oaDisplay(22)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: old, obscureText: true, decoration: InputDecoration(labelText: L('Eski parola'))),
          SizedBox(height: 12),
          TextField(controller: nw, obscureText: true, decoration: InputDecoration(labelText: L('Yeni parola (en az 8 karakter)'))),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(L('Vazgeç'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(L('Değiştir'))),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    try {
      await kasa.changePassword(old.text, nw.text);
      if (context.mounted) showSnack(context, L('Parola değişti'));
    } on KasaError catch (e) {
      if (context.mounted) showSnack(context, L(e.message));
    }
  }

  Future<void> _phoneUnlock(BuildContext context) async {
    if (kasa.phonePeerId != null) {
      await kasa.disablePhone();
      if (context.mounted) showSnack(context, L('Telefondan onaylama kapandı'));
      return;
    }
    final phones = Kopru.i.peers.where((p) => p.isPhone).toList();
    Peer? p = phones.length == 1 ? phones.first : null;
    if (p == null) {
      p = await showDialog<Peer>(
        context: context,
        builder: (ctx) => SimpleDialog(
          title: Text(L('Hangi telefon?'), style: oaDisplay(22)),
          children: [for (final x in phones) ListTile(title: Text(x.name, style: oaBody(15)), onTap: () => Navigator.pop(ctx, x))],
        ),
      );
      if (p == null) return;
    }
    final err = await Kopru.i.enablePhoneUnlock(p);
    if (context.mounted) {
      showSnack(context, err ?? L('Artık kasayı {0} telefonundan onaylayarak açabilirsin', [p.name]));
    }
  }

  Future<void> _autoLock(BuildContext context) async {
    final v = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(L('Otomatik kilit'), style: oaDisplay(22)),
        children: [
          for (final m in [1, 5, 15, 60])
            ListTile(
              title: Text(L('{0} dakika boşta kalınca', [m]), style: oaBody(15)),
              trailing: m == kasa.autoLockMinutes ? Icon(Icons.check, color: OA.amber) : null,
              onTap: () => Navigator.pop(ctx, m),
            ),
        ],
      ),
    );
    if (v != null) await Kopru.i.setKasaAutoLock(v);
  }
}

// ---------------------------------------------------------------------------- Kurulum

class _KasaSetup extends StatefulWidget {
  const _KasaSetup({required this.onDone});
  final VoidCallback onDone;

  @override
  State<_KasaSetup> createState() => _KasaSetupState();
}

class _KasaSetupState extends State<_KasaSetup> {
  final _p1 = TextEditingController();
  final _p2 = TextEditingController();
  bool _busy = false;
  String? _err;
  String? _code; // kurulumdan sonra gösterilen kurtarma kodu
  bool _wrote = false;
  bool _bio = true;

  @override
  void dispose() {
    _p1.dispose();
    _p2.dispose();
    super.dispose();
  }

  /// 0–4 arası kaba güç puanı
  int get _strength {
    final p = _p1.text;
    var s = 0;
    if (p.length >= 8) s++;
    if (p.length >= 12) s++;
    if (RegExp(r'[0-9]').hasMatch(p) && RegExp(r'[A-Za-zçğıöşüÇĞİÖŞÜ]').hasMatch(p)) s++;
    if (RegExp(r'[^A-Za-z0-9çğıöşüÇĞİÖŞÜ]').hasMatch(p) || p.length >= 16) s++;
    return s;
  }

  Future<void> _create() async {
    setState(() => _err = null);
    if (_p1.text.length < 8) {
      setState(() => _err = L('Parola en az 8 karakter olmalı'));
      return;
    }
    if (_p1.text != _p2.text) {
      setState(() => _err = L('Parolalar aynı değil'));
      return;
    }
    setState(() => _busy = true);
    try {
      // Kasa hemen açık oluşur; kurtarma kodunu göstermek için listeye geçmeden önce kilitli tutmuyoruz.
      final code = await Kasa.i.create(_p1.text);
      if (mounted) setState(() => _code = code);
    } on KasaError catch (e) {
      if (mounted) setState(() => _err = L(e.message));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final code = _code;
    if (code != null) return _recovery(code);
    final st = _strength;
    final stColor = st >= 3 ? OA.green : (st == 2 ? OA.amber : OA.danger);
    return _narrow(ListView(padding: EdgeInsets.fromLTRB(20, 12, 20, 32), children: [
      Align(alignment: Alignment.centerLeft, child: IconBox(Icons.lock_outline, size: 64, color: OA.amber, radius: 18)),
      SizedBox(height: 18),
      Text(L('Kasa için bir parola belirle'), style: oaDisplay(26)),
      SizedBox(height: 8),
      Text(L('Kasadaki dosyalar bu parolayla şifrelenir. Galeride ve dosya yöneticisinde görünmezler.'),
          style: oaBody(15, color: OA.text2, height: 1.5)),
      SizedBox(height: 22),
      TextField(
        controller: _p1,
        obscureText: true,
        autofocus: true,
        onChanged: (_) => setState(() {}),
        decoration: InputDecoration(labelText: L('Parola')),
      ),
      SizedBox(height: 8),
      Row(children: [
        for (var i = 0; i < 4; i++) ...[
          Expanded(child: Container(height: 4, decoration: BoxDecoration(color: i < st ? stColor : OA.surface2, borderRadius: BorderRadius.circular(2)))),
          if (i < 3) SizedBox(width: 4),
        ],
      ]),
      SizedBox(height: 4),
      Text(
        _p1.text.isEmpty ? L('En az 8 karakter; uzun bir cümle en iyisi') : [L('Çok zayıf'), L('Zayıf'), L('Orta'), L('Güçlü'), L('Çok güçlü')][st],
        style: oaBody(13, color: _p1.text.isEmpty ? OA.muted : stColor),
      ),
      SizedBox(height: 14),
      TextField(controller: _p2, obscureText: true, onSubmitted: (_) => _create(), decoration: InputDecoration(labelText: L('Parola (tekrar)'))),
      SizedBox(height: 18),
      _warning(L('Parolayı unutursan kasadaki dosyalar kurtarılamaz. Bir sonraki adımda bir kurtarma kodu göstereceğiz; onu kâğıda yaz.')),
      if (_err != null) ...[
        SizedBox(height: 12),
        Text(_err!, style: oaBody(14, color: OA.danger)),
      ],
      SizedBox(height: 22),
      FilledButton(
        onPressed: _busy ? null : _create,
        style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
        child: _busy
            ? Row(mainAxisSize: MainAxisSize.min, children: [
                SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: OA.amberInk)),
                SizedBox(width: 12),
                Text(L('Kasa hazırlanıyor…')),
              ])
            : Text(L('Devam')),
      ),
    ]));
  }

  Widget _recovery(String code) {
    return _narrow(ListView(padding: EdgeInsets.fromLTRB(20, 12, 20, 32), children: [
      Text(L('Kurtarma kodun'), style: oaDisplay(26)),
      SizedBox(height: 8),
      Text(L('Parolanı unutursan kasayı yalnız bu kodla açabilirsin. Bir kâğıda yaz ve güvenli bir yerde sakla. Bu kod bir daha gösterilmeyecek.'),
          style: oaBody(15, color: OA.text2, height: 1.5)),
      SizedBox(height: 20),
      Container(
        padding: EdgeInsets.symmetric(vertical: 22, horizontal: 16),
        decoration: BoxDecoration(color: OA.surface, borderRadius: BorderRadius.circular(16), border: Border.all(color: OA.amber.withValues(alpha: 0.5))),
        child: SelectableText(
          code.replaceAll('-', ' '),
          textAlign: TextAlign.center,
          style: oaBody(22, weight: FontWeight.w700, height: 1.6).copyWith(letterSpacing: 2, fontFeatures: [FontFeature.tabularFigures()]),
        ),
      ),
      SizedBox(height: 12),
      _warning(L('Ekran görüntüsü alma ve kimseyle paylaşma: kodu bilen kasayı açabilir.')),
      SizedBox(height: 12),
      CheckboxListTile(
        value: _wrote,
        onChanged: (v) => setState(() => _wrote = v == true),
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: Text(L('Kodu bir yere yazdım'), style: oaBody(15, weight: FontWeight.w600)),
      ),
      SizedBox(height: 12),
      if (Platform.isAndroid)
        SwitchListTile(
          value: _bio,
          onChanged: (v) => setState(() => _bio = v),
          contentPadding: EdgeInsets.zero,
          title: Text(L('Parmak iziyle de aç'), style: oaBody(15, weight: FontWeight.w600)),
          subtitle: Text(L('Parola her zaman geçerli kalır'), style: oaBody(12.5, color: OA.muted)),
        ),
      FilledButton(
        onPressed: _wrote
            ? () async {
                if (_bio) {
                  final err = await Kasa.i.enableBio();
                  if (err != null && mounted) showSnack(context, L(err));
                }
                widget.onDone();
              }
            : null,
        style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
        child: Text(L('Kasayı aç')),
      ),
    ]));
  }
}

/// Geniş ekranda (bilgisayar) ortada, okunur genişlikte
Widget _narrow(Widget child) => Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(constraints: BoxConstraints(maxWidth: 560), child: child),
    );

Widget _warning(String text) => Container(
      padding: EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: OA.danger.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: OA.danger.withValues(alpha: 0.35)),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(Icons.warning_amber_rounded, color: OA.danger, size: 20),
        SizedBox(width: 10),
        Expanded(child: Text(text, style: oaBody(14, color: OA.text, height: 1.5))),
      ]),
    );

// ---------------------------------------------------------------------------- Kilitli

class _KasaUnlock extends StatefulWidget {
  const _KasaUnlock();

  @override
  State<_KasaUnlock> createState() => _KasaUnlockState();
}

class _KasaUnlockState extends State<_KasaUnlock> {
  final _pw = TextEditingController();
  bool _busy = false;
  String? _err;
  int _fails = 0;

  @override
  void initState() {
    super.initState();
    // Parmak izi açıksa hemen sor
    if (Platform.isAndroid && Kasa.i.bioOn) WidgetsBinding.instance.addPostFrameCallback((_) => _bio());
  }

  bool _asking = false;

  Future<void> _phone() async {
    setState(() {
      _busy = true;
      _asking = true;
    });
    final err = await Kopru.i.unlockKasaWithPhone();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _asking = false;
    });
    if (err != null) showSnack(context, err);
  }

  Future<void> _bio() async {
    if (_busy) return;
    setState(() => _busy = true);
    final err = await Kasa.i.unlockBio();
    if (!mounted) return;
    setState(() => _busy = false);
    if (err != null) showSnack(context, L(err));
  }

  @override
  void dispose() {
    _pw.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_pw.text.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _err = null;
    });
    try {
      await Kasa.i.unlock(_pw.text);
    } on KasaError catch (e) {
      _fails++;
      if (mounted) setState(() => _err = L(e.message));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _recover() async {
    final code = TextEditingController();
    final nw = TextEditingController();
    final go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L('Kurtarma koduyla aç'), style: oaDisplay(22)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(L('Kurulumda yazdığın 24 harfli kodu gir ve yeni bir parola belirle.'), style: oaBody(14, color: OA.text2, height: 1.5)),
          SizedBox(height: 12),
          TextField(
            controller: code,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(labelText: L('Kurtarma kodu'), hintText: 'ABCD EFGH …'),
          ),
          SizedBox(height: 12),
          TextField(controller: nw, obscureText: true, decoration: InputDecoration(labelText: L('Yeni parola (en az 8 karakter)'))),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(L('Vazgeç'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(L('Aç'))),
        ],
      ),
    );
    if (go != true) return;
    setState(() => _busy = true);
    try {
      await Kasa.i.recover(code.text, nw.text);
      if (mounted) showSnack(context, L('Kasa açıldı, yeni parolan geçerli'));
    } on KasaError catch (e) {
      if (mounted) showSnack(context, L(e.message));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: 420),
        child: ListView(shrinkWrap: true, padding: EdgeInsets.all(24), children: [
          Center(child: IconBox(Icons.lock_outline, size: 72, color: OA.amber, radius: 20)),
          SizedBox(height: 18),
          Text(L('Kasa kilitli'), textAlign: TextAlign.center, style: oaDisplay(26)),
          SizedBox(height: 8),
          Text(L('Açmak için kasa parolanı gir.'), textAlign: TextAlign.center, style: oaBody(15, color: OA.text2)),
          SizedBox(height: 22),
          TextField(
            controller: _pw,
            obscureText: true,
            autofocus: true,
            onSubmitted: (_) => _open(),
            decoration: InputDecoration(labelText: L('Kasa parolası'), errorText: _err),
          ),
          SizedBox(height: 16),
          FilledButton(
            onPressed: _busy ? null : _open,
            style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
            child: _busy
                ? SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: OA.amberInk))
                : Text(L('Kasayı aç')),
          ),
          if (!Platform.isAndroid && Kasa.i.phonePeerId != null) ...[
            SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _busy ? null : _phone,
              style: OutlinedButton.styleFrom(minimumSize: Size(0, 52)),
              icon: Icon(Icons.phonelink_lock_outlined),
              label: Text(_asking
                  ? L('Telefonundaki bildirime bak…')
                  : L('{0} telefonundan onayla', [Kopru.i.peerById(Kasa.i.phonePeerId!)?.name ?? L('Telefon')])),
            ),
          ],
          if (Platform.isAndroid && Kasa.i.bioOn) ...[
            SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: _busy ? null : _bio,
              style: OutlinedButton.styleFrom(minimumSize: Size(0, 52)),
              icon: Icon(Icons.fingerprint),
              label: Text(L('Parmak iziyle aç')),
            ),
          ],
          SizedBox(height: 8),
          TextButton(onPressed: _busy ? null : _recover, child: Text(_fails >= 2 ? L('Parolanı mı unuttun? Kurtarma koduyla aç') : L('Kurtarma koduyla aç'))),
          SizedBox(height: 18),
          Text(
            L('Açılış birkaç saniye sürebilir: parola Argon2id ile anahtara dönüşür. Bu, tahmin denemelerini çok yavaşlatır.'),
            textAlign: TextAlign.center,
            style: oaBody(13, color: OA.faint, height: 1.5),
          ),
        ]),
      ),
    );
  }
}

// ---------------------------------------------------------------------------- Açık: liste

class _KasaList extends StatefulWidget {
  const _KasaList();

  @override
  State<_KasaList> createState() => _KasaListState();
}

class _KasaListState extends State<_KasaList> {
  bool _busy = false;

  Future<void> _add() async {
    final r = await FilePicker.platform.pickFiles(allowMultiple: true);
    final files = r?.files.where((f) => f.path != null).toList() ?? const [];
    if (files.isEmpty || !mounted) return;
    // Asılları silinsin mi?
    final move = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L('Asılları silinsin mi?'), style: oaDisplay(22)),
        content: Text(
          Platform.isAndroid
              ? L('Kasaya şifreli kopya eklenir. Seçtiğin dosyalar telefonda açık halde kalırsa galeride görünmeye devam eder.')
              : L('Kasaya şifreli kopya eklenir. Asıllar silinmezse bilgisayarda açık halde kalır.'),
          style: oaBody(15, color: OA.text2, height: 1.5),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(L('Kopyala, asıllar kalsın'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(L('Taşı'))),
        ],
      ),
    );
    if (move == null) return;
    setState(() => _busy = true);
    var n = 0;
    try {
      for (final f in files) {
        await Kasa.i.addFile(f.path!, name: f.name, mime: mimeFor(f.name));
        n++;
        if (move) {
          try {
            File(f.path!).deleteSync();
          } catch (_) {}
        }
      }
    } catch (e) {
      if (mounted) showSnack(context, '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted && n > 0) {
      showSnack(context, move && Platform.isAndroid
          ? L('{0} dosya kasaya eklendi. Galerideki asılları ayrıca silmen gerekebilir.', [n])
          : L('{0} dosya kasaya eklendi', [n]));
    }
  }

  Future<void> _open(KasaItem it) async {
    setState(() => _busy = true);
    try {
      final path = await Kasa.i.openCopy(it);
      final err = await Kopru.i.openReceived(path, it.mime ?? mimeFor(it.name));
      if (err != null && mounted) showSnack(context, err);
    } on KasaError catch (e) {
      if (mounted) showSnack(context, L(e.message));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _export(KasaItem it) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L('Kasadan çıkar'), style: oaDisplay(22)),
        content: Text(
          Platform.isAndroid
              ? L('"{0}" İndirilenler / Pusula Köprü klasörüne açık halde kaydedilir. Kasadaki şifreli kopya kalır.', [it.name])
              : L('"{0}" seçtiğin yere açık halde kaydedilir. Kasadaki şifreli kopya kalır.', [it.name]),
          style: oaBody(15, color: OA.text2, height: 1.5),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(L('Vazgeç'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(L('Kaydet'))),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      if (Platform.isAndroid) {
        final tmp = await Kasa.i.openCopy(it);
        await Native.saveToDownloads(tmp, it.name, it.mime ?? mimeFor(it.name));
        if (mounted) showSnack(context, L('İndirilenler / Pusula Köprü klasörüne kaydedildi'));
      } else {
        final dest = await FilePicker.platform.saveFile(fileName: it.name);
        if (dest == null) return;
        await Kasa.i.exportTo(it, dest);
        if (mounted) showSnack(context, L('Kaydedildi'));
      }
    } on KasaError catch (e) {
      if (mounted) showSnack(context, L(e.message));
    }
  }

  Future<void> _rename(KasaItem it) async {
    final c = TextEditingController(text: it.name);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L('Yeniden adlandır'), style: oaDisplay(22)),
        content: TextField(controller: c, autofocus: true, onSubmitted: (v) => Navigator.pop(ctx, v)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(L('Vazgeç'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: Text(L('Kaydet'))),
        ],
      ),
    );
    if (v != null && v.trim().isNotEmpty) await Kasa.i.rename(it, v.trim());
  }

  Future<void> _delete(KasaItem it) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L('Kasadan silinsin mi?'), style: oaDisplay(22)),
        content: Text(L('"{0}" kalıcı olarak silinir. Geri alınamaz.', [it.name]), style: oaBody(15, color: OA.text2, height: 1.5)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(L('Vazgeç'))),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: OA.danger),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(L('Sil')),
          ),
        ],
      ),
    );
    if (ok == true) await Kasa.i.remove(it);
  }

  @override
  Widget build(BuildContext context) {
    final kasa = Kasa.i;
    final items = kasa.items;
    return _narrow(Stack(children: [
      ListView(padding: EdgeInsets.fromLTRB(16, 8, 16, 100), children: [
        Text(
          items.isEmpty ? L('Kasa boş') : L('{0} dosya · {1}', [items.length, formatSize(kasa.totalBytes)]),
          style: oaBody(14, color: OA.muted),
        ),
        SizedBox(height: 12),
        if (items.isEmpty)
          OACard(
            padding: EdgeInsets.all(20),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(L('Kasaya ne koyabilirsin?'), style: oaBody(16, weight: FontWeight.w600)),
              SizedBox(height: 8),
              Text(
                L('Kimlik ve pasaport fotoğrafları, sözleşmeler, banka belgeleri, özel fotoğraflar. ') +
                    L('Aşağıdaki "Kasaya ekle" ile ekle ya da Geçmiş\'te gelen bir dosyaya uzun basıp "Kasaya taşı"yı seç.'),
                style: oaBody(14, color: OA.text2, height: 1.5),
              ),
            ]),
          )
        else
          OACard(
            padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Column(children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) Divider(height: 1, color: OA.line),
                _row(items[i]),
              ],
            ]),
          ),
      ]),
      Positioned(
        left: 16,
        right: 16,
        bottom: 16,
        child: Row(children: [
          Expanded(
            child: FilledButton.icon(
              onPressed: _busy ? null : _add,
              style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
              icon: _busy
                  ? SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: OA.amberInk))
                  : Icon(Icons.add),
              label: Text(L('Kasaya ekle')),
            ),
          ),
          if (Platform.isAndroid) ...[
            SizedBox(width: 10),
            IconButton.filledTonal(
              tooltip: L('Belge tara'),
              onPressed: _busy ? null : () => openScan(context),
              style: IconButton.styleFrom(minimumSize: Size(52, 52)),
              icon: Icon(Icons.document_scanner_outlined),
            ),
          ],
        ]),
      ),
    ]));
  }

  Widget _row(KasaItem it) {
    return InkWell(
      onTap: _busy ? null : () => _open(it),
      onLongPress: () => _menu(it),
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Row(children: [
          IconBox(fileIcon(it.name), size: 40, color: OA.text2, radius: 12),
          SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(it.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: oaBody(15, weight: FontWeight.w600)),
              SizedBox(height: 2),
              Text(
                [formatSize(it.size), timeAgo(it.added), if (it.origin != null) it.origin!].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: oaBody(13, color: OA.muted),
              ),
            ]),
          ),
          IconButton(tooltip: L('Seçenekler'), onPressed: () => _menu(it), icon: Icon(Icons.more_horiz, color: OA.muted)),
        ]),
      ),
    );
  }

  Future<void> _menu(KasaItem it) async {
    final v = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: OA.surface,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(it.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: oaBody(14, color: OA.muted))),
          ListTile(leading: Icon(Icons.open_in_new), title: Text(L('Aç')), onTap: () => Navigator.pop(ctx, 'open')),
          ListTile(leading: Icon(Icons.file_download_outlined), title: Text(L('Kasadan çıkar (açık kopya kaydet)')), onTap: () => Navigator.pop(ctx, 'export')),
          ListTile(leading: Icon(Icons.edit_outlined), title: Text(L('Yeniden adlandır')), onTap: () => Navigator.pop(ctx, 'rename')),
          if (Kopru.i.peers.isNotEmpty)
            ListTile(
              leading: Icon(Icons.send_outlined),
              title: Text(L('Diğer cihazın kasasına gönder')),
              onTap: () => Navigator.pop(ctx, 'send'),
            ),
          ListTile(
            leading: Icon(Icons.delete_outline, color: OA.danger),
            title: Text(L('Sil'), style: TextStyle(color: OA.danger)),
            onTap: () => Navigator.pop(ctx, 'delete'),
          ),
        ]),
      ),
    );
    switch (v) {
      case 'open':
        await _open(it);
      case 'export':
        await _export(it);
      case 'rename':
        await _rename(it);
      case 'send':
        if (mounted) await sendKasaTo(context, [it]);
      case 'delete':
        await _delete(it);
    }
  }
}

/// Kasadakileri eşleşmiş cihazın kasasına gönder (onda olmayanları). Uçtan uca şifreli yoldan gider;
/// karşıda doğrudan kasaya yazılır, İndirilenler'e düşmez.
Future<void> sendKasaTo(BuildContext context, List<KasaItem> items) async {
  final k = Kopru.i;
  var peers = k.peers.toList();
  if (peers.isEmpty) return;
  Peer? p = peers.length == 1 ? peers.first : null;
  if (p == null) {
    p = await showDialog<Peer>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(L('Hangi cihaz?'), style: oaDisplay(22)),
        children: [for (final x in peers) ListTile(title: Text(x.name, style: oaBody(15)), onTap: () => Navigator.pop(ctx, x))],
      ),
    );
    if (p == null) return;
  }
  if (context.mounted) showSnack(context, L('{0} ile karşılaştırılıyor…', [p.name]));
  final (n, err) = await k.sendKasa(p, items);
  if (!context.mounted) return;
  showSnack(context, err ?? (n == 0 ? L('{0} cihazının kasasında hepsi zaten var', [p.name]) : L('{0} dosya {1} cihazının kasasına gidiyor', [n, p.name])));
}

/// Geçmiş'te gelen bir dosyanın menüsünden: kasaya taşı (gerekirse önce kasayı aç).
Future<void> moveHistoryToKasa(BuildContext context, HistoryItem h) async {
  final kasa = Kasa.i;
  await kasa.load();
  if (!context.mounted) return;
  if (!kasa.isOpen) {
    // Kasa yoksa kur, kilitliyse aç: kasa ekranına git, açılınca geri dön
    showSnack(context, kasa.exists ? L('Önce kasayı aç') : L('Önce bir kasa kur'));
    await openKasa(context);
    if (!kasa.isOpen || !context.mounted) return;
  }
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(L('Kasaya taşınsın mı?'), style: oaDisplay(22)),
      content: Text(L('"{0}" şifrelenip kasaya konur, asıl dosya silinir.', [h.name]), style: oaBody(15, color: OA.text2, height: 1.5)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(L('Vazgeç'))),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(L('Taşı'))),
      ],
    ),
  );
  if (ok != true) return;
  final err = await Kopru.i.moveToKasa(h);
  if (context.mounted) showSnack(context, err ?? L('Kasaya taşındı'));
}

/// Ana sayfadaki küçük giriş kartı için durum metni
String kasaStatus() {
  final k = Kasa.i;
  if (!k.exists) return L('Kurulmadı');
  if (!k.isOpen) return L('Kilitli');
  return L('Açık · {0} dosya', [k.items.length]);
}


// ---------------------------------------------------------------------------- zorlama parolası

/// Biri seni kasayı açmaya zorlarsa: ikinci parola sahte kasayı açar ya da gerçek kasayı siler.
/// Yalnız gerçek kasa açıkken görünür.
class KasaDuressScreen extends StatefulWidget {
  const KasaDuressScreen({super.key});

  @override
  State<KasaDuressScreen> createState() => _KasaDuressScreenState();
}

class _KasaDuressScreenState extends State<KasaDuressScreen> {
  final kasa = Kasa.i;
  final _pw = TextEditingController();
  late String _mode = kasa.duressMode;
  late bool _alert = kasa.duressOn ? kasa.duressAlert : Deprem.i.contacts.isNotEmpty;
  bool _busy = false;
  bool _show = false;

  @override
  void dispose() {
    _pw.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_mode == 'sil') {
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(L('Gerçek kasa silinsin mi?')),
          content: Text(L('Zorlama parolası girildiği an gerçek kasadaki bütün dosyalar kalıcı olarak silinir. Kurtarma kodu da işe yaramaz. Bu geri alınamaz.')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: Text(L('Vazgeç'))),
            FilledButton(style: FilledButton.styleFrom(backgroundColor: Color(0xFFC2413B)), onPressed: () => Navigator.pop(c, true), child: Text(L('Anladım, böyle olsun'))),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => _busy = true);
    try {
      await kasa.setDuress(_pw.text, mode: _mode, alert: _alert);
      _pw.clear();
      if (mounted) showSnack(context, L('Zorlama parolası kaydedildi'));
    } on KasaError catch (e) {
      if (mounted) showSnack(context, L(e.message));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addDecoy() async {
    final r = await FilePicker.platform.pickFiles(allowMultiple: true);
    final paths = r?.files.map((f) => f.path).whereType<String>().toList() ?? const <String>[];
    if (paths.isEmpty) return;
    setState(() => _busy = true);
    try {
      await kasa.addDecoyFiles(paths);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(L('Zorlama parolası kaldırılsın mı?')),
        content: Text(L('Sahte kasadaki dosyalar da silinir. Gerçek kasana dokunulmaz.')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(L('Vazgeç'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(L('Kaldır'))),
        ],
      ),
    );
    if (ok == true) await kasa.disableDuress();
    if (mounted) setState(() {});
  }

  Widget _radio(String v, String title, String sub, {Color? subColor}) => InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => setState(() => _mode = v),
        child: Padding(
          padding: EdgeInsets.symmetric(vertical: 10),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Radio<String>(value: v, groupValue: _mode, onChanged: (x) => setState(() => _mode = x!)),
            SizedBox(width: 4),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(title, style: oaBody(15, weight: FontWeight.w600)),
                SizedBox(height: 2),
                Text(sub, style: oaBody(13, color: subColor ?? OA.muted, height: 1.45)),
              ]),
            ),
          ]),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: kasa,
      builder: (context, _) {
        if (!kasa.isOpen || kasa.isDecoy) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) Navigator.of(context).maybePop();
          });
          return const Scaffold();
        }
        final on = kasa.duressOn;
        return Scaffold(
          appBar: AppBar(title: Text(L('Zorlama parolası'))),
          body: SafeArea(
            child: Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: 560),
                child: ListView(padding: EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
                  Text(L('Biri seni kasayı açmaya zorlarsa gerçek parolan yerine bunu gir. Kasa açılmış gibi görünür; kimse farkı anlamaz.'),
                      style: oaBody(14, color: OA.text2, height: 1.5)),
                  if (on) ...[
                    SizedBox(height: 12),
                    OAChip(label: L('Kurulu · {0}', [kasa.duressMode == 'sil' ? L('gerçek kasayı siler') : L('sahte kasa açar')]), dot: OA.green),
                  ],
                  SizedBox(height: 16),
                  TextField(
                    controller: _pw,
                    obscureText: !_show,
                    decoration: InputDecoration(
                      labelText: on ? L('Yeni zorlama parolası') : L('Zorlama parolası'),
                      helperText: L('Gerçek parolandan farklı olmalı; kolay hatırlanır bir şey seç.'),
                      suffixIcon: IconButton(
                        tooltip: _show ? L('Gizle') : L('Göster'),
                        onPressed: () => setState(() => _show = !_show),
                        icon: Icon(_show ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                      ),
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  SizedBox(height: 18),
                  Text(L('Girince ne olsun?'), style: oaBody(13, color: OA.muted, weight: FontWeight.w600)),
                  SizedBox(height: 6),
                  OACard(
                    padding: EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                    child: Column(children: [
                      _radio('sahte', L('Sahte kasayı göster'), L('Önceden seçtiğin zararsız dosyalar görünür. Gerçek kasa yerinde, kilitli kalır.')),
                      Divider(height: 1, color: OA.line),
                      _radio('sil', L('Gerçek kasayı kalıcı olarak sil'), L('Geri alınamaz; kurtarma kodu da işe yaramaz. Ekranda boş bir kasa açılır.'),
                          subColor: Color(0xFFF0A49E)),
                    ]),
                  ),
                  if (Platform.isAndroid || Platform.environment['KOPRU_EKRAN_TEL'] == '1') ...[
                  SizedBox(height: 12),
                  OACard(
                    padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: CheckboxListTile(
                      value: _alert,
                      onChanged: Deprem.i.contacts.isEmpty ? null : (v) => setState(() => _alert = v == true),
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(L('Acil durum kişilerime sessizce "zor durumdayım" ve konumumu gönder'), style: oaBody(14, height: 1.4)),
                      subtitle: Deprem.i.contacts.isEmpty
                          ? Text(L('Önce Deprem modunda acil durum kişisi ekle'), style: oaBody(12.5, color: OA.muted))
                          : null,
                    ),
                  ),
                  ],
                  if (on && _mode == 'sahte') ...[
                    SizedBox(height: 12),
                    OACard(
                      padding: EdgeInsets.all(4),
                      child: ListTile(
                        leading: Icon(Icons.folder_copy_outlined, color: OA.text2),
                        title: Text(L('Sahte kasanın içeriği'), style: oaBody(15, weight: FontWeight.w600)),
                        subtitle: Text(L('{0} dosya · zararsız şeyler koy: tarif, fatura, tatil fotoğrafı', [kasa.decoyCount]), style: oaBody(13, color: OA.muted)),
                        trailing: TextButton(onPressed: _busy ? null : _addDecoy, child: Text(L('Ekle'))),
                      ),
                    ),
                  ],
                  SizedBox(height: 10),
                  Text(L('Sahte kasadayken ayarlarda zorlama parolası hiç görünmez; telefonu inceleyen biri böyle bir ayar olduğunu anlayamaz.'),
                      style: oaBody(12.5, color: OA.muted, height: 1.5)),
                  SizedBox(height: 18),
                  FilledButton(
                    onPressed: _busy || _pw.text.length < 4 ? null : _save,
                    style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
                    child: _busy
                        ? SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                        : Text(on ? L('Kaydet') : L('Zorlama parolasını kur'), style: TextStyle(fontWeight: FontWeight.w700)),
                  ),
                  if (on) ...[
                    SizedBox(height: 8),
                    TextButton(onPressed: _busy ? null : _remove, child: Text(L('Zorlama parolasını kaldır'), style: TextStyle(color: Color(0xFFF0A49E)))),
                  ],
                ]),
              ),
            ),
          ),
        );
      },
    );
  }
}
