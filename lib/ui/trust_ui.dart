import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../l10n.dart';
import '../theme.dart';
import '../core/models.dart';
import '../core/node.dart';
import 'widgets.dart';

// Güven ekranları: güvenlik numarası, bağlantı sağlığı, eşleşme geçmişi, yeni eşleşme uyarısı.

String _ago(DateTime t) {
  final d = DateTime.now().difference(t);
  if (d.inMinutes < 1) return L('az önce');
  if (d.inHours < 1) return L('{0} dk önce', [d.inMinutes]);
  if (d.inDays < 1) return '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
  return '${t.day}.${t.month}.${t.year}';
}

/// İki ekranda aynı görünmesi gereken 30 rakam. Aynıysa eşleşmenin arasına kimse girmemiştir.
Future<void> showSafetyNumber(BuildContext context, Peer p) async {
  final k = Kopru.i;
  final groups = await k.safetyNumber(p);
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (ctx) => ListenableBuilder(
      listenable: k,
      builder: (ctx, _) => AlertDialog(
        backgroundColor: OA.surface,
        title: Row(children: [
          Expanded(child: Text(L('Güvenlik numarası'), style: oaDisplay(20))),
          if (p.verifiedAt != null) OAChip(label: L('Doğrulandı'), dot: OA.green),
        ]),
        content: SizedBox(
          width: 440,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(
              L('Bu cihazla {0} arasındaki eşleşmenin parmak izi. {0} ekranında da aynı 30 rakamı aç: hepsi aynıysa araya kimse girmemiş demektir.', [p.name]),
              style: oaBody(14, color: OA.text2, height: 1.45),
            ),
            SizedBox(height: 18),
            Wrap(
              spacing: 18,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                for (final g in groups)
                  Text(g, style: oaBody(24, weight: FontWeight.w600).copyWith(letterSpacing: 2, fontFeatures: const [FontFeature.tabularFigures()])),
              ],
            ),
            SizedBox(height: 18),
            Center(
              child: Container(
                padding: EdgeInsets.all(8),
                decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(10)),
                child: QrImageView(data: 'kopru-gn:${groups.join()}', size: 132, padding: EdgeInsets.zero),
              ),
            ),
            SizedBox(height: 8),
            Text(L('Rakamları tek tek karşılaştırmak yerine iki ekranı yan yana koyabilirsin.'),
                textAlign: TextAlign.center, style: oaBody(12, color: OA.muted)),
          ]),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await k.setVerified(p, false);
              if (ctx.mounted) Navigator.pop(ctx);
              if (context.mounted) {
                await showDialog<void>(
                  context: context,
                  builder: (c) => AlertDialog(
                    backgroundColor: OA.surface,
                    title: Text(L('Numaralar tutmuyor'), style: oaDisplay(20)),
                    content: Text(
                      L('Eşleşme sırasında araya biri girmiş olabilir. Eşleşmeyi iki cihazdan da kaldırıp QR koduyla yeniden eşleştir.'),
                      style: oaBody(14, color: OA.text2, height: 1.45),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(c), child: Text(L('Sonra'))),
                      FilledButton(
                        onPressed: () async {
                          Navigator.pop(c);
                          await k.unpair(p);
                        },
                        child: Text(L('Eşleşmeyi kaldır'), style: oaBody(14, color: OA.amberInk, weight: FontWeight.w600)),
                      ),
                    ],
                  ),
                );
              }
            },
            child: Text(L('Tutmuyor'), style: oaBody(14, color: OA.danger, weight: FontWeight.w600)),
          ),
          FilledButton(
            onPressed: () async {
              await k.setVerified(p, true);
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: Text(L('Aynı, doğrulandı say'), style: oaBody(14, color: OA.amberInk, weight: FontWeight.w600)),
          ),
        ],
      ),
    ),
  );
}

/// Bağlantı sağlığı: yol, gecikme, hız ve açık şifreleme katmanları.
Future<void> showHealth(BuildContext context, Peer p) async {
  final k = Kopru.i;
  k.measureRtt(p);
  await showDialog<void>(
    context: context,
    builder: (ctx) => ListenableBuilder(
      listenable: k,
      builder: (ctx, _) {
        final path = p.lanOnline
            ? L('Doğrudan · aynı Wi-Fi')
            : p.relayOnline
                ? L('Sunucu üzerinden')
                : L('Bağlı değil');
        final pathColor = p.lanOnline ? OA.green : (p.relayOnline ? OA.blue : OA.muted);
        Widget stat(String label, String value, [String? sub]) => Expanded(
              child: OACard(
                padding: EdgeInsets.all(12),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(label, style: oaBody(12, color: OA.muted)),
                  SizedBox(height: 4),
                  Text(value, style: oaDisplay(18)),
                  if (sub != null) Text(sub, style: oaBody(12, color: OA.faint)),
                ]),
              ),
            );
        Widget layer(String name, bool on) => Padding(
              padding: EdgeInsets.symmetric(vertical: 4),
              child: Row(children: [
                Icon(on ? Icons.check : Icons.remove, size: 16, color: on ? OA.green : OA.muted),
                SizedBox(width: 8),
                Expanded(child: Text(name, style: oaBody(14))),
                Text(on ? L('açık') : L('bekliyor'), style: oaBody(12, color: on ? OA.green : OA.muted)),
              ]),
            );
        return AlertDialog(
          backgroundColor: OA.surface,
          title: Row(children: [
            Expanded(child: Text(L('Bağlantı · {0}', [p.name]), style: oaDisplay(20))),
            OAChip(label: path, dot: pathColor),
          ]),
          content: SizedBox(
            width: 520,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(children: [
                stat(L('Gecikme'), p.lastRttMs == null ? '…' : '${p.lastRttMs} ms'),
                SizedBox(width: 8),
                stat(L('Son hız'), p.lastSpeed > 0 ? '${(p.lastSpeed / 1e6).toStringAsFixed(1)} MB/sn' : '—', L('son aktarım')),
                SizedBox(width: 8),
                stat(L('Son görülme'), p.online ? L('şimdi') : (p.lastSeen == null ? '—' : _ago(p.lastSeen!)),
                    p.battery == null ? null : L('pil %{0}', [p.battery])),
              ]),
              SizedBox(height: 12),
              OACard(
                padding: EdgeInsets.fromLTRB(14, 10, 14, 10),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Text(L('Şifreleme katmanları'), style: oaBody(14, weight: FontWeight.w600)),
                  SizedBox(height: 4),
                  layer('X25519', true),
                  layer('ML-KEM-1024', p.pqOk),
                  layer('FrodoKEM-1344', p.pqOk),
                  layer('HQC-5', p.pqOk),
                  layer('Classic McEliece', p.mc),
                  SizedBox(height: 4),
                  Text(L('İki kat: ChaCha20-Poly1305 + AES-256-GCM'), style: oaBody(12, color: OA.muted)),
                ]),
              ),
              SizedBox(height: 10),
              Row(children: [
                Icon(p.verifiedAt != null ? Icons.verified_user_outlined : Icons.shield_outlined, size: 16,
                    color: p.verifiedAt != null ? OA.green : OA.muted),
                SizedBox(width: 6),
                Expanded(
                  child: Text(
                    p.verifiedAt != null ? L('Güvenlik numarası doğrulandı') : L('Güvenlik numarası henüz doğrulanmadı'),
                    style: oaBody(13, color: OA.text2),
                  ),
                ),
              ]),
            ]),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: k.healthReport(p)));
                if (ctx.mounted) showSnack(ctx, L('Bağlantı özeti kopyalandı'));
              },
              child: Text(L('Sorun bildirimi için kopyala')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(L('Tamam'), style: oaBody(14, color: OA.amberInk, weight: FontWeight.w600)),
            ),
          ],
        );
      },
    ),
  );
}

/// Eşleşme geçmişi listesi.
Future<void> showPairHistory(BuildContext context) async {
  final k = Kopru.i;
  await showDialog<void>(
    context: context,
    builder: (ctx) => ListenableBuilder(
      listenable: k,
      builder: (ctx, _) => AlertDialog(
        backgroundColor: OA.surface,
        title: Text(L('Eşleşme geçmişi'), style: oaDisplay(20)),
        content: SizedBox(
          width: 460,
          child: k.pairLog.isEmpty
              ? Text(L('Henüz kayıt yok.'), style: oaBody(14, color: OA.muted))
              : ListView(shrinkWrap: true, children: [
                  for (final e in k.pairLog)
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        e.kind == 'removed' ? Icons.link_off : (e.kind == 'remote' ? Icons.campaign_outlined : Icons.link),
                        color: e.kind == 'remote' ? OA.amber : (e.kind == 'removed' ? OA.muted : OA.green),
                      ),
                      title: Text(e.name, style: oaBody(15, weight: FontWeight.w600)),
                      subtitle: Text(
                        switch (e.kind) {
                          'removed' => L('Eşleşme kaldırıldı'),
                          'remote' => L('{0} ile eşleşti · {1}', [e.via ?? '?', e.how == 'qr' ? 'QR' : L('kodla')]),
                          _ => L('Bu cihazla eşleşti · {0}', [e.how == 'qr' ? 'QR' : L('kodla')]),
                        },
                        style: oaBody(13, color: OA.muted),
                      ),
                      trailing: Text(_ago(e.at), style: oaBody(12, color: OA.faint)),
                    ),
                ]),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(L('Kapat'), style: oaBody(14, color: OA.amberInk, weight: FontWeight.w600)),
          ),
        ],
      ),
    ),
  );
}

/// Eşleşmiş bir cihaz başka bir cihazla eşleşti: "Bendim" ya da "Ben değilim, kaldır".
Future<void> showNewPairAlert(BuildContext context, KopruEvent e) async {
  final k = Kopru.i;
  final ev = k.pairLog.where((x) => x.kind == 'remote' && x.name == e.text).firstOrNull;
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: OA.surface,
      title: Row(children: [
        Icon(Icons.shield_outlined, color: OA.amber),
        SizedBox(width: 10),
        Expanded(child: Text(L('Yeni cihaz eşleşti'), style: oaDisplay(20))),
      ]),
      content: Text(
        L('{0}, {1} ile eşleşti. Bu sen değilsen hemen kaldır.', [e.peer?.name ?? '?', e.text ?? '?']),
        style: oaBody(15, color: OA.text2, height: 1.45),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(L('Bendim'))),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: OA.danger),
          onPressed: () async {
            Navigator.pop(ctx);
            if (ev != null && await k.dropRemotePairing(ev) && context.mounted) {
              showSnack(context, L('{0} eşleşmesi kaldırılması için gönderildi', [e.text ?? '']));
            }
          },
          child: Text(L('Ben değilim, kaldır'), style: oaBody(14, color: Colors.white, weight: FontWeight.w600)),
        ),
      ],
    ),
  );
}

/// Telefonda kaybolma modu ekranı: sahibinin mesajı. Kapatmak için telefonun kilidi açılmalı.
class LostScreen extends StatelessWidget {
  const LostScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final k = Kopru.i;
    return Scaffold(
      backgroundColor: OA.bg,
      body: SafeArea(
        child: Padding(
          padding: EdgeInsets.fromLTRB(24, 48, 24, 24),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Icon(Icons.shield_outlined, size: 48, color: OA.amber),
            SizedBox(height: 20),
            Text(L('Bu telefon kayıp'), style: oaDisplay(34)),
            SizedBox(height: 16),
            Text(k.lostMessage.isEmpty ? L('Bulduysanız lütfen sahibine ulaştırın.') : k.lostMessage,
                style: oaBody(19, height: 1.45)),
            Spacer(),
            Text(L('Sahibi bu modu {0} üzerinden açtı.', [k.lostFrom.isEmpty ? L('bilgisayarı') : k.lostFrom]),
                style: oaBody(13, color: OA.muted)),
            SizedBox(height: 12),
            OutlinedButton(
              style: OutlinedButton.styleFrom(minimumSize: Size(0, 54)),
              onPressed: () async {
                final ok = await k.endLost();
                if (!ok && context.mounted) showSnack(context, L('Kapatmak için telefonun kilidini aç'));
              },
              child: Text(L('Telefonun sahibiyim, kapat'), style: oaBody(16, weight: FontWeight.w600)),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Bilgisayarda: telefon kayıp mı? Çaldır, konum, kaybolma modu, Köprü verilerini sil.
Future<void> showLostDialog(BuildContext context, Peer p, {VoidCallback? onRing, VoidCallback? onLocate}) async {
  final k = Kopru.i;
  final msg = TextEditingController(text: L('Bu telefon kayıp. Bulursanız lütfen sahibine ulaştırın.'));
  await showDialog<void>(
    context: context,
    builder: (ctx) {
      Widget action(IconData icon, String title, String sub, VoidCallback onTap, {bool danger = false}) => InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onTap,
            child: OACard(
              padding: EdgeInsets.all(14),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                IconBox(icon, size: 40, color: danger ? OA.danger : OA.text2),
                SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(title, style: oaBody(15, weight: FontWeight.w600, color: danger ? OA.danger : OA.text)),
                    SizedBox(height: 2),
                    Text(sub, style: oaBody(13, color: OA.muted, height: 1.4)),
                  ]),
                ),
              ]),
            ),
          );
      return AlertDialog(
        backgroundColor: OA.surface,
        title: Text(L('{0} kayıp mı?', [p.name]), style: oaDisplay(20)),
        content: SizedBox(
          width: 520,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (onRing != null) ...[
              action(Icons.notifications_active_outlined, L('Telefonu çaldır'), L('Sessizdeyken de en yüksek sesle çalar'), () {
                Navigator.pop(ctx);
                onRing();
              }),
              SizedBox(height: 8),
            ],
            if (onLocate != null) ...[
              action(Icons.place_outlined, L('Haritada göster'), L('Telefonun son konumu'), () {
                Navigator.pop(ctx);
                onLocate();
              }),
              SizedBox(height: 8),
            ],
            action(Icons.lock_outline, L('Kaybolma modunu aç'),
                L('Kilit ekranında aşağıdaki mesaj görünür ve telefon çalar. Kapatmak için telefonun kilidini açmak gerekir.'), () async {
              Navigator.pop(ctx);
              await k.sendLost(p, true, msg.text.trim());
              if (context.mounted) showSnack(context, L('Kaybolma modu gönderildi. Telefon kapalıysa açılınca uygulanır.'));
            }),
            SizedBox(height: 8),
            TextField(
              controller: msg,
              maxLength: 300,
              decoration: InputDecoration(labelText: L('Kilit ekranında görünecek mesaj')),
            ),
            SizedBox(height: 8),
            action(Icons.delete_outline, L('Köprü verilerini sil'),
                L('Telefondaki eşleşmeler, geçmiş ve bekleyen dosyalar silinir. Telefonun kendi fotoğraf ve dosyalarına dokunulmaz. Geri alınamaz.'),
                () async {
              final yes = await showDialog<bool>(
                context: ctx,
                builder: (c) => AlertDialog(
                  backgroundColor: OA.surface,
                  title: Text(L('Köprü verileri silinsin mi?'), style: oaDisplay(20)),
                  content: Text(L('{0} bu bilgisayarla bağlantısını kaybeder ve yeniden eşleştirmek gerekir.', [p.name]),
                      style: oaBody(14, color: OA.text2, height: 1.45)),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(c, false), child: Text(L('Vazgeç'))),
                    FilledButton(
                      style: FilledButton.styleFrom(backgroundColor: OA.danger),
                      onPressed: () => Navigator.pop(c, true),
                      child: Text(L('Sil'), style: oaBody(14, color: Colors.white, weight: FontWeight.w600)),
                    ),
                  ],
                ),
              );
              if (yes != true) return;
              if (ctx.mounted) Navigator.pop(ctx);
              await k.sendWipe(p);
              if (context.mounted) showSnack(context, L('Silme komutu gönderildi. Telefon kapalıysa açılınca uygulanır.'));
            }, danger: true),
          ]),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await k.sendLost(p, false, '');
              if (ctx.mounted) Navigator.pop(ctx);
            },
            child: Text(L('Kaybolma modunu kapat')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(L('Kapat'), style: oaBody(14, color: OA.amberInk, weight: FontWeight.w600)),
          ),
        ],
      );
    },
  );
  msg.dispose();
}
