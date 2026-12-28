import 'dart:io';

import 'package:flutter/material.dart';

import '../core/models.dart';
import '../core/node.dart';
import '../l10n.dart';
import '../theme.dart';
import 'widgets.dart';

/// Büyük dosya internet üzerinden gidecekse ve cihaz yakındaysa: "Doğrudan bağlan" öner.
/// Kullanıcı seçtikten sonra döner; gönderim her durumda ardından başlar.
Future<void> offerDirect(BuildContext context, Peer p, List<String> paths) async {
  final k = Kopru.i;
  if (k.allMode || !k.canDirect(p)) return;
  var size = 0;
  for (final path in paths) {
    try {
      final t = FileSystemEntity.typeSync(path);
      if (t == FileSystemEntityType.file) {
        size += File(path).lengthSync();
      } else if (t == FileSystemEntityType.directory) {
        for (final e in Directory(path).listSync(recursive: true)) {
          if (e is File) size += e.lengthSync();
        }
      }
    } catch (_) {}
    if (size > 1 << 40) break;
  }
  if (size < 50 * 1024 * 1024) return;
  final go = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    builder: (c) => DirectSheet(peerName: p.name, size: size),
  );
  if (go != true || !context.mounted) return;
  showSnack(context, L('Doğrudan bağlanılıyor…'));
  final err = await k.startDirect(p);
  if (!context.mounted) return;
  showSnack(context, err == null ? L('Doğrudan bağlandı · tam hızda gidiyor') : '${L(err)}. ${L('İnternet üzerinden gönderiliyor.')}');
}

String _mins(double seconds) {
  if (seconds < 90) return L('~1 dk');
  return L('~{0} dk', [(seconds / 60).round()]);
}

class DirectSheet extends StatelessWidget {
  const DirectSheet({super.key, required this.peerName, required this.size});
  final String peerName;
  final int size;

  @override
  Widget build(BuildContext context) {
    final mb = size / (1024 * 1024);
    Widget box(String title, String time, String note, Color noteColor, {bool on = false}) => Expanded(
          child: Container(
            padding: EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: OA.surface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: on ? OA.amber : OA.border, width: on ? 2 : 1),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: oaBody(12.5, color: OA.muted)),
              SizedBox(height: 4),
              Text(time, style: oaBody(20, weight: FontWeight.w700)),
              SizedBox(height: 2),
              Text(note, style: oaBody(12.5, color: noteColor)),
            ]),
          ),
        );
    final sizeText = formatSize(size);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(18, 8, 18, 18),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(L('Aynı Wi-Fi\'de değilsiniz'), style: oaDisplay(20)),
          SizedBox(height: 8),
          Text(L('{0} internet üzerinden gider ama yavaş olur ve verini harcar. {1} yakındaysa aradaki ağı atlayıp doğrudan bağlanabiliriz.', [sizeText, peerName]),
              style: oaBody(14, color: OA.text2, height: 1.5)),
          SizedBox(height: 14),
          Row(children: [
            box(L('İnternet üzerinden'), _mins(mb / 2), L('{0} veri', [sizeText]), Color(0xFFF0A49E)),
            SizedBox(width: 10),
            box(L('Doğrudan'), _mins(mb / 25), L('Veri harcamaz'), OA.green, on: true),
          ]),
          SizedBox(height: 14),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: FilledButton.styleFrom(minimumSize: Size(0, 52)),
            child: Text(L('Doğrudan bağlan'), style: TextStyle(fontWeight: FontWeight.w700)),
          ),
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(L('İnternet üzerinden gönder'))),
          SizedBox(height: 6),
          Text(
            Platform.isAndroid
                ? L('Telefon yalnız bilgisayarın bağlanabileceği şifreli bir Wi-Fi açar; bitince kapanır. Bilgisayarın interneti bu sırada birkaç dakika kesilebilir.')
                : L('Telefon şifreli bir Wi-Fi açar, bilgisayar ona bağlanır; bitince eski Wi-Fi\'ne döner. Bu sırada bilgisayarın interneti birkaç dakika kesilebilir.'),
            textAlign: TextAlign.center,
            style: oaBody(12, color: OA.muted, height: 1.45),
          ),
        ]),
      ),
    );
  }
}
