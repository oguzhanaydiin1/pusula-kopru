import 'dart:io';

import 'package:flutter/material.dart';

import '../core/kasa.dart';
import '../core/native.dart';
import '../core/node.dart';
import '../l10n.dart';
import '../theme.dart';
import 'direct_ui.dart' show offerDirect;
import 'kasa_ui.dart' show openKasa;
import 'mobile.dart' show SendingScreen;
import 'widgets.dart';

/// Belge tara: Play hizmetlerinin tarayıcısı açılır (kenar bulma, otomatik çekim, kırpma, filtre),
/// çıkan PDF'e ad verilir, sonra bilgisayara gönderilir ya da kasaya konur.
Future<void> openScan(BuildContext context) async {
  final r = await Native.docScan();
  if (!context.mounted) return;
  final path = r['path'] as String?;
  if (path == null) {
    final err = r['err'];
    if (err != 'iptal') {
      showSnack(context, err == 'yok'
          ? L('Belge tarayıcı açılamadı. Google Play hizmetlerini güncelleyip tekrar dene.')
          : L('Tarama tamamlanamadı'));
    }
    return;
  }
  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ScanResultScreen(path: path, pages: (r['pages'] as num?)?.toInt() ?? 1)));
}

class ScanResultScreen extends StatefulWidget {
  const ScanResultScreen({super.key, required this.path, required this.pages});
  final String path;
  final int pages;

  @override
  State<ScanResultScreen> createState() => _ScanResultScreenState();
}

class _ScanResultScreenState extends State<ScanResultScreen> {
  late final _name = TextEditingController(text: _defaultName());
  bool _busy = false;

  static String _defaultName() {
    final n = DateTime.now();
    final ay = Lang.en
        ? const ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec']
        : const ['Oca', 'Şub', 'Mar', 'Nis', 'May', 'Haz', 'Tem', 'Ağu', 'Eyl', 'Eki', 'Kas', 'Ara'];
    String two(int v) => v.toString().padLeft(2, '0');
    return '${L('Tarama')} ${n.day} ${ay[n.month - 1]} ${n.year} ${two(n.hour)}.${two(n.minute)}';
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// Adı verilmiş kopya (gönderilen dosyanın adı bu olur)
  Future<String> _named() async {
    var n = _name.text.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    if (n.isEmpty) n = _defaultName();
    if (!n.toLowerCase().endsWith('.pdf')) n = '$n.pdf';
    final src = File(widget.path);
    final dest = File('${src.parent.path}${Platform.pathSeparator}$n');
    if (dest.path != src.path) {
      if (dest.existsSync()) dest.deleteSync();
      await src.copy(dest.path);
    }
    return dest.path;
  }

  Future<void> _send() async {
    final k = Kopru.i;
    final p = k.selected;
    if (p == null && !k.allMode) {
      showSnack(context, L('Önce bir bilgisayarla eşleş'));
      return;
    }
    setState(() => _busy = true);
    final path = await _named();
    if (!mounted) return;
    if (!k.allMode) await offerDirect(context, p!, [path]);
    if (!mounted) return;
    final batch = k.allMode ? k.sendFilesAll([path]) : k.sendFiles(p!, [path]);
    Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => SendingScreen(batch: batch)));
  }

  Future<void> _toKasa() async {
    final kasa = Kasa.i;
    if (!kasa.isOpen) {
      await openKasa(context); // kur ya da aç
      if (!kasa.isOpen || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      final path = await _named();
      await kasa.addFile(path, mime: 'application/pdf', origin: L('Tarama'));
      try {
        File(path).deleteSync();
        File(widget.path).deleteSync();
      } catch (_) {}
      if (!mounted) return;
      showSnack(context, L('Kasaya kondu'));
      Navigator.of(context).pop();
    } on KasaError catch (e) {
      if (mounted) showSnack(context, L(e.message));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final k = Kopru.i;
    final target = k.allMode ? L('Hepsine gönder') : (k.selected?.name ?? L('Bilgisayar'));
    return Scaffold(
      appBar: AppBar(title: Text(widget.pages == 1 ? L('1 sayfa tarandı') : L('{0} sayfa tarandı', [widget.pages]))),
      body: SafeArea(
        child: ListView(padding: EdgeInsets.fromLTRB(16, 8, 16, 24), children: [
          OACard(
            padding: EdgeInsets.all(16),
            onTap: () => Kopru.i.openReceived(widget.path, 'application/pdf'),
            child: Row(children: [
              IconBox(Icons.picture_as_pdf_outlined, color: Color(0xFFF0A49E)),
              SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(L('PDF hazır'), style: oaBody(15, weight: FontWeight.w600)),
                  Text(L('Bakmak için dokun'), style: oaBody(13, color: OA.muted)),
                ]),
              ),
              Icon(Icons.open_in_new, color: OA.faint, size: 20),
            ]),
          ),
          SizedBox(height: 18),
          TextField(
            controller: _name,
            textCapitalization: TextCapitalization.sentences,
            decoration: InputDecoration(labelText: L('Dosya adı'), suffixText: '.pdf'),
          ),
          SizedBox(height: 8),
          Text(L('Kırpma ve renk ayarı tarayıcıda yapılır; yeniden taramak için geri dön.'), style: oaBody(12.5, color: OA.muted, height: 1.45)),
          SizedBox(height: 24),
          FilledButton.icon(
            onPressed: _busy ? null : _send,
            style: FilledButton.styleFrom(minimumSize: Size(0, 54)),
            icon: Icon(Icons.computer),
            label: Text(L('{0} · PDF gönder', [target]), maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontWeight: FontWeight.w700)),
          ),
          SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: _busy ? null : _toKasa,
            style: OutlinedButton.styleFrom(minimumSize: Size(0, 50)),
            icon: Icon(Icons.lock_outline),
            label: Text(L('Kasaya koy')),
          ),
        ]),
      ),
    );
  }
}
