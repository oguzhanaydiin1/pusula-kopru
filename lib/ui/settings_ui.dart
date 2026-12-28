import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n.dart';
import '../core/models.dart';
import '../core/native.dart';
import '../core/node.dart';
import '../theme.dart';
import '../updater.dart';
import '../main.dart' show KopruApp;
import 'about.dart';
import 'deprem_ui.dart' show openDeprem, depremStatus;
import 'desktop.dart' show confirmUnpair;
import 'emanet_ui.dart' show openEmanet, emanetStatus;
import 'kasa_ui.dart' show openKasa, kasaStatus;
import 'extras.dart' show openFolder;
import 'mobile.dart' show PairScreen;
import 'trust_ui.dart';
import 'widgets.dart';

// Ayarlar, Pusula Browser'daki gibi: bilgisayarda solda başlıklar, sağda ayarlar; telefonda önce
// başlık listesi, dokununca başlığın ekranı. Üstte "Ayarlarda ara".

class _Section {
  const _Section(this.id, this.name, this.icon, this.sub);
  final String id;
  final String name;
  final IconData icon;
  final String sub;
}

/// Ayarlardaki tek satır; arama için başlığı ve açıklaması tutulur.
class _Item {
  _Item(this.title, this.sub, this.build);
  final String title;
  final String sub;
  final Widget Function() build;
}

/// Telefon ayarları mı? (KOPRU_EKRAN_TEL: CI'da bilgisayarda telefon ayarlarının ekran görüntüsü için)
final bool _phone = Platform.isAndroid || Platform.environment['KOPRU_EKRAN_TEL'] == '1';

List<_Section> get _sections => [
      _Section('genel', L('Genel'), Icons.tune, L('Dil, tema ve bu cihazın adı')),
      _Section('cihazlar', L('Eşleşmiş cihazlar'), Icons.devices_outlined, L('Cihazların, güvenlik numarası ve Hepsine gönder')),
      _Section('kasa', _phone ? L('Kasa ve deprem modu') : L('Şifreli kasa'), Icons.lock_outline, _phone ? L('Şifreli dosyalar, emanet ve internetsiz haberleşme') : L('Şifreli dosyalar ve dijital emanet')),
      _Section('baglanti', Lang.en ? 'Connection' : 'Bağlantı', Icons.wifi, _phone ? L('Arka planda çalışma ve farklı ağdan bağlanma') : L('Açılışta başlama, pano ve farklı ağdan bağlanma')),
      if (_phone) _Section('izinler', L('Bilgisayarın erişimi'), Icons.shield_outlined, L('Bilgisayar telefonunda neleri görebilir?')),
      if (_phone) _Section('yedek', L('Fotoğraf yedeği'), Icons.backup_outlined, L('Fotoğraf ve videolar bilgisayara')),
      if (!_phone) _Section('uyarilar', L('Uyarılar ve kilit'), Icons.notifications_none, L('Pil uyarıları ve otomatik kilit')),
      if (_phone) _Section('kisayollar', L('Kısayollar'), Icons.widgets_outlined, L('Hızlı ayarlar kutucuğu ve ana ekran widget\'ı')),
      _Section('dosyalar', L('Gelen dosyalar'), Icons.folder_outlined, L('Gelenler nereye kaydedilir?')),
      _Section('hakkinda', L('Hakkında'), Icons.info_outline, L('Sürüm ve güncellemeler')),
    ];

/// Büyük harf; Türkçede i → İ, ı → I.
String _upper(String s) => Lang.en ? s.toUpperCase() : s.replaceAll('i', 'İ').replaceAll('ı', 'I').toUpperCase();

/// Ayarlar. Telefonda alt menünün "Ayarlar" sekmesinde gömülü ([embedded]); bilgisayarda tam ekran açılır.
class SettingsView extends StatefulWidget {
  const SettingsView({super.key, this.embedded = false, this.initial});
  final bool embedded;
  final String? initial;

  @override
  State<SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<SettingsView> with WidgetsBindingObserver {
  final k = Kopru.i;
  String? _sel; // dar ekranda null: başlık listesi
  String _q = '';
  final _qCtl = TextEditingController();
  late final _name = TextEditingController(text: k.myName);
  String? _folder;
  String? _updateText;
  bool? _access;
  bool _mirrorAvailable = false;
  bool? _allFiles;

  UpdateInfo? get _update => updateAvailable.value;

  @override
  void initState() {
    super.initState();
    _sel = widget.initial;
    WidgetsBinding.instance.addObserver(this);
    k.downloadsFolder().then((f) {
      if (mounted) setState(() => _folder = f);
    });
    _checkAccess();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _qCtl.dispose();
    if (_name.text.trim().isNotEmpty && _name.text.trim() != k.myName) k.setMyName(_name.text);
    _name.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _checkAccess();
  }

  Future<void> _checkAccess() async {
    if (!_phone) return;
    final a = await Native.notificationAccess();
    final m = await Native.mirrorAvailable();
    final f = await Native.allFilesGranted();
    if (mounted) {
      setState(() {
        _access = a;
        _mirrorAvailable = m;
        _allFiles = f;
      });
    }
  }

  // ------------------------------------------------------------- Satır yapıları (Pusula Browser ile aynı)

  Widget _row(IconData icon, String title, {String? sub, Widget? trailing, VoidCallback? onTap, Color? iconColor, Color? subColor}) {
    return ListTile(
      contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 2),
      leading: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(color: OA.surface2, borderRadius: BorderRadius.circular(10)),
        child: Icon(icon, size: 19, color: iconColor ?? OA.text2),
      ),
      title: Text(title, style: oaBody(15, weight: FontWeight.w600)),
      subtitle: sub == null ? null : Padding(
        padding: EdgeInsets.only(top: 2),
        child: Text(sub, style: oaBody(13, color: subColor ?? OA.muted, height: 1.4)),
      ),
      trailing: trailing ?? (onTap != null ? Icon(Icons.chevron_right, color: OA.faint) : null),
      onTap: onTap,
    );
  }

  Widget _switch(IconData icon, String title, bool value, ValueChanged<bool> onChanged, {String? sub, Color? subColor}) {
    return _row(icon, title,
        sub: sub,
        subColor: subColor,
        onTap: () => onChanged(!value),
        trailing: Switch(
          value: value,
          activeThumbColor: OA.amberInk,
          activeTrackColor: OA.amber,
          onChanged: onChanged,
        ));
  }

  Widget _value(String v) => Row(mainAxisSize: MainAxisSize.min, children: [
        Text(v, style: oaBody(13.5, color: OA.text2)),
        SizedBox(width: 4),
        Icon(Icons.chevron_right, color: OA.faint),
      ]);

  /// Kartsız grup (kendi kartı olan öğeler, ör. "Uygulama hakkında").
  static const _bare = '\u0000';

  Widget _card(String? head, List<Widget> rows) {
    if (head == _bare) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (final r in rows) Padding(padding: EdgeInsets.only(bottom: 16), child: r),
      ]);
    }
    return Container(
      margin: EdgeInsets.only(bottom: 16),
      decoration: BoxDecoration(
        color: OA.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: OA.border),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (head != null)
          Padding(
            padding: EdgeInsets.fromLTRB(18, 12, 18, 2),
            child: Text(_upper(head),
                style: oaBody(12, color: OA.faint, weight: FontWeight.w600).copyWith(letterSpacing: 0.8)),
          ),
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) Divider(height: 1, color: OA.line),
          rows[i],
        ],
      ]),
    );
  }

  // ------------------------------------------------------------- Eylemler

  Future<void> _pickLang() async {
    final v = await _choose(L('Dil'), Lang.setting, [
      ('auto', Lang.en ? 'System language' : 'Sistem dili'),
      ('tr', 'Türkçe'),
      ('en', 'English'),
    ]);
    if (v != null && mounted) KopruApp.setLang(context, v);
  }

  Future<void> _pickTheme() async {
    final v = await _choose(L('Tema'), ThemePref.mode, [
      ('dark', L('Koyu')),
      ('light', Lang.en ? 'Light' : 'Açık'),
      ('system', Platform.isWindows ? L('Windows\'a uy') : L('Sistem')),
    ]);
    if (v != null && mounted) KopruApp.setTheme(context, v);
  }

  Future<String?> _choose(String title, String current, List<(String, String)> options) {
    return showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text(title, style: oaDisplay(22)),
        children: [
          for (final (v, label) in options)
            ListTile(
              title: Text(label, style: oaBody(15)),
              trailing: v == current ? Icon(Icons.check, color: OA.amber) : null,
              onTap: () => Navigator.pop(ctx, v),
            ),
        ],
      ),
    );
  }

  String get _langLabel => switch (Lang.setting) {
        'tr' => 'Türkçe',
        'en' => 'English',
        _ => Lang.en ? 'System language' : 'Sistem dili',
      };

  String get _themeLabel => switch (ThemePref.mode) {
        'light' => Lang.en ? 'Light' : 'Açık',
        'system' => Platform.isWindows ? L('Windows\'a uy') : L('Sistem'),
        _ => L('Koyu'),
      };

  Future<void> _rename() async {
    final c = TextEditingController(text: k.myName);
    final v = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(_phone ? L('Bu telefonun adı') : L('Bu bilgisayarın adı'), style: oaDisplay(22)),
        content: TextField(
          controller: c,
          autofocus: true,
          style: oaBody(15),
          decoration: InputDecoration(hintText: _phone ? L('Örn. Oğuzhan\'ın telefonu') : L('Örn. Ev bilgisayarı')),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(L('Vazgeç'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: Text(L('Kaydet'))),
        ],
      ),
    );
    c.dispose();
    if (v != null && v.trim().isNotEmpty) {
      _name.text = v.trim();
      await k.setMyName(v.trim());
    }
  }

  Future<void> _toggleBackup(bool on) async {
    if (!on) {
      await k.setBackup(false);
      return;
    }
    final pcs = k.peers.where((p) => p.isComputer).toList();
    if (pcs.isEmpty) {
      showSnack(context, L('Önce bir bilgisayarla eşleş'));
      return;
    }
    if (!await Native.mediaPermission()) {
      await Native.requestMedia();
      if (mounted) showSnack(context, L('Fotoğraf ve video izni verdikten sonra tekrar aç'));
      return;
    }
    if (!mounted) return;
    final all = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L('Hangi fotoğraflar?'), style: oaDisplay(22)),
        content: Text(
          L('Yedek {0} bilgisayarına, aynı Wi-Fi\'deyken gider. Telefondaki bütün fotoğraf ve videolar mı, ', [pcs.first.name]) +
              L('yoksa yalnız bundan sonra çektiklerin mi?'),
          style: oaBody(15, color: OA.text2, height: 1.5),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(L('Bundan sonrakiler'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(L('Hepsi'))),
        ],
      ),
    );
    if (all == null) return;
    await k.setBackup(true, peerId: (k.selected?.isComputer == true ? k.selected! : pcs.first).id, all: all);
  }

  Future<void> _toggleMirror(bool on) async {
    await k.setMirror(on);
    if (on && !(await Native.notificationAccess())) await _explainAccess();
  }

  Future<void> _explainAccess() async {
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(L('Bildirim erişimi'), style: oaDisplay(22)),
        content: Text(
          L('Açılan ekranda Pusula Köprü\'yü bul ve izni aç.\n\n') +
              L('İzin gri ve açılmıyorsa: Ayarlar → Uygulamalar → Pusula Köprü → sağ üstteki ⋮ → ') +
              L('"Kısıtlanmış ayarlara izin ver", sonra tekrar dene. (Android bunu Google Play dışından kurulan uygulamalarda ister.)'),
          style: oaBody(15, color: OA.text2, height: 1.5),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(L('Vazgeç'))),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              Native.openNotificationAccess();
            },
            child: Text(L('Ayarları aç')),
          ),
        ],
      ),
    );
  }

  Future<void> _addTile() async {
    final r = await Native.addTile();
    if (!mounted) return;
    if (r == 'ok') {
      showSnack(context, L('Kutucuk eklendi: bildirim çubuğunu aşağı çek'));
    } else if (r == 'eski') {
      await _howTo(L('Hızlı ayarlar kutucuğu'), L(
          'Bildirim çubuğunu iki kez aşağı çek, kalem (Düzenle) simgesine dokun ve "Panoyu gönder" kutucuğunu üst bölüme sürükle.'));
    }
  }

  Future<void> _pinWidget() async {
    final ok = await Native.pinWidget();
    if (!mounted || ok) return;
    await _howTo(L('Ana ekran widget\'ı'), L(
        'Ana ekranda boş bir yere basılı tut → Widget\'lar → Pusula Köprü\'yü bul ve ana ekrana sürükle.'));
  }

  Future<void> _howTo(String title, String text) => showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title, style: oaDisplay(22)),
          content: Text(text, style: oaBody(15, color: OA.text2, height: 1.5)),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: Text(L('Tamam')))],
        ),
      );

  Future<void> _checkUpdate() async {
    setState(() => _updateText = L('Denetleniyor…'));
    final u = await Updater.check();
    if (!mounted) return;
    updateAvailable.value = u;
    setState(() => _updateText = u == null ? L('Güncel') : null);
    if (u != null && !_phone) {
      showSnack(context, L('Yeni sürüm {0} hazır: üst çubuktaki "Güncelle"ye bas', [u.version]));
    }
  }

  // ------------------------------------------------------------- Başlıkların içeriği

  List<(String?, List<_Item>)> _content(String id) {
    switch (id) {
      case 'genel':
        return [
          (
            null,
            [
              _Item(L('Dil'), 'language türkçe english', () => _row(Icons.translate, Lang.en ? 'Language' : 'Dil', trailing: _value(_langLabel), onTap: _pickLang)),
              _Item(L('Tema'), 'koyu açık dark light theme', () => _row(Icons.light_mode_outlined, L('Tema'), trailing: _value(_themeLabel), onTap: _pickTheme)),
              _Item(_phone ? L('Bu telefonun adı') : L('Bu bilgisayarın adı'), 'isim ad name',
                  () => _row(_phone ? Icons.smartphone : Icons.computer, _phone ? L('Bu telefonun adı') : L('Bu bilgisayarın adı'),
                      sub: L('Öbür cihazlarda böyle görünür'), trailing: _value(k.myName), onTap: _rename)),
            ]
          ),
        ];
      case 'cihazlar':
        return [
          (
            null,
            [
              if (k.peers.isEmpty)
                _Item(L('Henüz eşleşmiş cihaz yok'), '', () => _row(Icons.link_off, L('Henüz eşleşmiş cihaz yok'), sub: L('Ana sayfadaki + ile eşleştir'))),
              for (final p in k.peers)
                _Item(p.name, 'cihaz eşleşme device pair', () => _row(peerIcon(p), p.name,
                    sub: peerStatus(p) + (p.verifiedAt != null ? L(' · doğrulandı ✓') : ''),
                    subColor: peerStatusColor(p),
                    trailing: _peerMenu(p))),
              if (_phone)
                _Item(L('Yeni cihaz eşleştir'), 'qr kod ekle pair add', () => _row(Icons.add, L('Yeni cihaz eşleştir'),
                    iconColor: OA.amber, onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => PairScreen())))),
            ]
          ),
          if (k.peers.length > 1)
            (
              L('Gönderme'),
              [
                _Item(L('Hepsine gönder'), 'bütün cihazlar birden all devices', () => _switch(Icons.devices_outlined, L('Hepsine gönder'), k.sendToAll, k.setSendToAll,
                    sub: L('Gönderdiğin her şey {0} cihaza birden gider; bağlı olmayanlara bağlanınca iletilir.', [k.peers.length]))),
              ]
            ),
          (
            L('Güvenlik'),
            [
              _Item(L('Eşleşme geçmişi'), 'kim ne zaman eşleşti pairing history', () => _row(Icons.history, L('Eşleşme geçmişi'),
                  sub: L('Hangi cihaz ne zaman eşleşti ya da kaldırıldı'), onTap: () => showPairHistory(context))),
            ]
          ),
        ];
      case 'baglanti':
        return [
          (
            null,
            [
              if (_phone)
                _Item(L('Arka planda çalış'), 'bildirim kapalıyken background', () => _switch(Icons.play_circle_outline, L('Arka planda çalış'), k.background, k.setBackground,
                    sub: L('Uygulama kapalıyken de bilgisayardan gelenleri alır ve "Telefonu çaldır" çalışır. Bildirim çubuğunda sessiz bir bildirim durur.'))),
              if (!_phone)
                _Item(Platform.isWindows ? L('Windows açılınca başlat') : L('Oturum açılınca başlat'), 'açılış başlangıç startup autostart',
                    () => _switch(Icons.power_settings_new, Platform.isWindows ? L('Windows açılınca başlat') : L('Oturum açılınca başlat'), k.autostart, k.setAutostart,
                        sub: Platform.isMacOS
                            ? L('Pencereyi kapatınca menü çubuğuna iner, gelenleri almaya devam eder.')
                            : L('Pencereyi kapatınca saat yanındaki simgeye iner, gelenleri almaya devam eder.'))),
              _Item(L('Farklı ağdayken de bağlan'), 'mobil veri sunucu internet relay mobile data', () => _switch(Icons.public, L('Farklı ağdayken de bağlan'), k.relayOn, k.setRelay,
                  sub: L('Aynı Wi-Fi\'de değilken OA sunucusu üzerinden, uçtan uca şifreli. Dosya başına en fazla 100 MB.'))),
              if (!_phone)
                _Item(L('Panoyu telefonla paylaş'), 'kopyala yapıştır clipboard copy paste', () => _switch(Icons.content_paste, L('Panoyu telefonla paylaş'), k.clipShare, k.setClipShare,
                    sub: L('Bilgisayarda kopyaladığın metin telefonda da yapıştırılabilir.'))),
              if (_phone)
                _Item(L('Eve gelince bilgisayarı uyandır'), 'uyandır wake on lan', () => _switch(Icons.bolt_outlined, L('Eve gelince bilgisayarı uyandır'), k.autoWake, k.setAutoWake,
                    sub: L('Aynı Wi-Fi\'ye girince uyuyan bilgisayara uyandırma sinyali (Wake-on-LAN) gönderir. Bilgisayarın ağ kartında bu özellik açık olmalı.'))),
            ]
          ),
        ];
      case 'izinler':
        return [
          (
            null,
            [
              if (_mirrorAvailable)
                _Item(L('Bildirimleri bilgisayara ilet'), 'bildirim mesaj yanıt notifications reply', () {
                  final warn = _access == false && k.mirror;
                  return _row(Icons.notifications_active_outlined, L('Bildirimleri bilgisayara ilet'),
                      sub: warn ? L('Bildirim erişimi kapalı. Açmak için dokun.') : L('Telefona gelen bildirimler bilgisayarda görünür; mesajlara bilgisayardan yanıt verebilirsin.'),
                      subColor: warn ? OA.danger : null,
                      onTap: warn ? _explainAccess : () => _toggleMirror(!k.mirror),
                      trailing: Switch(value: k.mirror, activeThumbColor: OA.amberInk, activeTrackColor: OA.amber, onChanged: _toggleMirror));
                }),
              _Item(L('Bilgisayar dosyalarıma göz atabilsin'), 'fotoğraf video indirilenler photos files browse', () => _switch(Icons.photo_library_outlined, L('Bilgisayar dosyalarıma göz atabilsin'), k.browseAllowed, (v) async {
                    await k.setBrowseAllowed(v);
                    if (v && !await Native.mediaPermission()) await Native.requestMedia();
                  }, sub: L('Eşleşmiş bilgisayardan telefonun fotoğraf, video ve dosyalarına bakıp seçtiklerini alabilirsin.'))),
              if (k.browseAllowed && _allFiles == false)
                _Item(L('Tüm dosyalara erişim'), 'izin permission all files', () => _row(Icons.folder_open_outlined, L('Tüm dosyalara erişim'),
                    sub: L('Yalnız fotoğraflar değil bütün klasörler için bu izni ver.'),
                    iconColor: OA.amber,
                    onTap: () async {
                      await Native.requestAllFiles();
                      _checkAccess();
                    })),
              if (k.smsSupported)
                _Item(L('Bilgisayar SMS\'lerimi okuyup gönderebilsin'), 'sms mesaj messages', () => _switch(Icons.sms_outlined, L('Bilgisayar SMS\'lerimi okuyup gönderebilsin'), k.smsAllowed, (v) => k.setSmsAllowed(v),
                    sub: L('Eşleşmiş bilgisayardan SMS\'lerini okuyup yanıtlayabilirsin. Mesajlar bilgisayarda saklanmaz.'))),
              _Item(L('Telefonu bul'), 'konum harita location find phone', () => _switch(Icons.location_on_outlined, L('Telefonu bul: konumumu görebilsin'), k.locateAllowed, (v) async {
                    await k.setLocateAllowed(v);
                    if (v) {
                      if (!await Native.locationPermission()) {
                        await Native.requestLocation();
                      } else {
                        await Native.requestLocation(background: true);
                      }
                    }
                  }, sub: L('Bilgisayardan "Telefonu bul" deyince konum haritada görünür. Uygulama kapalıyken de çalışması için konum iznine "Her zaman izin ver" de.'))),
            ]
          ),
        ];
      case 'yedek':
        return [
          (
            null,
            [
              _Item(L('Fotoğrafları bilgisayara yedekle'), 'yedek fotoğraf video backup photos', () => _switch(Icons.backup_outlined, L('Fotoğrafları bilgisayara yedekle'), k.backupOn, _toggleBackup,
                  sub: k.backupOn
                      ? (k.backupRunning
                          ? L('Yedekleniyor…')
                          : L('{0} · {1} öğe', [k.peerById(k.backupPeerId)?.name ?? L('Bilgisayar'), k.backupCount]) +
                              L('{0}. Yalnız aynı Wi-Fi\'de, mobil veri harcamaz.', [k.backupLast != null ? L(' · son: {0}', [timeAgo(k.backupLast!)]) : '']))
                      : L('Yeni fotoğraf ve videolar, bilgisayarla aynı Wi-Fi\'deyken bilgisayarın Resimler klasörüne kopyalanır.'))),
            ]
          ),
        ];
      case 'uyarilar':
        return [
          (
            null,
            [
              _Item(L('Telefonun pili azalınca ya da dolunca haber ver'), 'pil şarj battery', () => _switch(Icons.battery_alert_outlined, L('Pil uyarıları'), k.batteryAlerts, k.setBatteryAlerts,
                  sub: L('Telefonun pili %15\'in altına inince ve şarj dolunca bildirim.'))),
              if (Platform.isWindows)
                _Item(L('Telefon uzaklaşınca bilgisayarı kilitle'), 'kilit uzaklaş lock away', () => _switch(Icons.lock_clock_outlined, L('Telefon uzaklaşınca bilgisayarı kilitle'), k.autoLock, k.setAutoLock,
                    sub: L('Telefon 2 dakika boyunca aynı Wi-Fi\'de görünmezse bilgisayar kilitlenir.'))),
            ]
          ),
        ];
      case 'kasa':
        return [
          (
            null,
            [
              _Item(L('Kasa'), 'kasa şifreli dosya parola vault', () => _row(Icons.lock_outline, L('Kasa'),
                  sub: kasaStatus(), onTap: () => openKasa(context).then((_) { if (mounted) setState(() {}); }))),
              _Item(L('Dijital emanet'), 'emanet miras vasiyet ölüm inheritance', () => _row(Icons.card_giftcard_outlined, L('Dijital emanet'),
                  sub: emanetStatus(), onTap: () => openEmanet(context).then((_) { if (mounted) setState(() {}); }))),
              if (_phone)
                _Item(L('Deprem modu'), 'deprem acil internetsiz earthquake emergency', () => _row(Icons.monitor_heart_outlined, L('Deprem modu'),
                    sub: depremStatus(), onTap: () => openDeprem(context).then((_) { if (mounted) setState(() {}); }))),
            ]
          ),
        ];
      case 'kisayollar':
        return [
          (
            null,
            [
              _Item(L('Hızlı ayarlar kutucuğu'), 'panoyu gönder tek dokunuş quick settings tile clipboard', () => _row(Icons.grid_view, L('Hızlı ayarlar kutucuğu'),
                  sub: L('Bildirim çubuğundan tek dokunuşla panoyu bilgisayara gönder.'), trailing: _value(L('Ekle')), onTap: _addTile)),
              _Item(L('Ana ekran widget\'ı'), 'widget ana ekran home screen', () => _row(Icons.widgets_outlined, L('Ana ekran widget\'ı'),
                  sub: L('Bağlantı durumu, Panoyu gönder ve Dosya gönder düğmeleri ana ekranında.'), trailing: _value(L('Ekle')), onTap: _pinWidget)),
            ]
          ),
        ];
      case 'dosyalar':
        return [
          (
            null,
            [
              _Item(L('Gelen dosyalar'), 'klasör indirilenler folder downloads', () => _row(Icons.folder_outlined, L('Kayıt yeri'),
                  sub: _phone ? L('İndirilenler / Pusula Köprü') : (_folder ?? ''),
                  trailing: _phone ? null : _value(L('Klasörü aç')),
                  onTap: _phone || _folder == null ? null : () => openFolder(_folder!))),
              if (Platform.isWindows)
                _Item(L('Sağ tıkla gönder'), 'gezgin gönder explorer right click', () => _row(Icons.mouse_outlined, L('Sağ tıkla gönder'),
                    sub: L('Gezgin\'de bir dosyaya sağ tıkla → "Pusula Köprü ile telefona gönder" (Windows 11\'de önce "Diğer seçenekleri göster").'))),
            ]
          ),
        ];
      case 'hakkinda':
        return [
          (
            null,
            [
              _Item(L('Sürüm'), 'güncelleme update version', () {
                final u = _update;
                return _row(Icons.system_update_alt, L('Sürüm {0}', [appVersion == '0.0.0' ? L('geliştirme') : appVersion]),
                    sub: u != null ? L('Yeni sürüm hazır: {0}', [u.version]) : null,
                    trailing: u != null && _phone
                        ? FilledButton(
                            onPressed: () => launchUrl(Uri.parse(u.assetUrl), mode: LaunchMode.externalApplication),
                            child: Text(L('{0} indir', [u.version])))
                        : TextButton(onPressed: _checkUpdate, child: Text(_updateText ?? L('Güncellemeleri denetle'))));
              }),
              _Item(L('Açık kaynak lisansları'), 'açık kaynak lisans open source licenses liboqs', () => _row(Icons.description_outlined, L('Açık kaynak lisansları'),
                  sub: L('Pusula Köprü\'nün kullandığı açık kaynak kütüphaneler ve lisansları'),
                  onTap: () => showLicensePage(
                        context: context,
                        applicationName: 'Pusula Köprü',
                        applicationVersion: appVersion == '0.0.0' ? null : appVersion,
                      ))),
            ]
          ),
          (_bare, [_Item(L('Uygulama hakkında'), 'oa labs about', () => const AboutCard())]),
        ];
    }
    return const [];
  }

  Widget _peerMenu(Peer p) => PopupMenuButton<String>(
        tooltip: L('Seçenekler'),
        icon: Icon(Icons.more_horiz, color: OA.muted),
        color: OA.surface2,
        onSelected: (v) async {
          if (v == 'safety') await showSafetyNumber(context, p);
          if (v == 'health' && mounted) await showHealth(context, p);
          if (v == 'remove' && mounted && await confirmUnpair(context, p)) await k.unpair(p);
        },
        itemBuilder: (_) => [
          PopupMenuItem(value: 'safety', child: Text(p.verifiedAt != null ? L('Güvenlik numarası ✓') : L('Güvenlik numarası'), style: oaBody(15))),
          PopupMenuItem(value: 'health', child: Text(L('Bağlantı durumu'), style: oaBody(15))),
          PopupMenuItem(value: 'remove', child: Text(L('Eşleşmeyi kaldır'), style: oaBody(15, color: OA.danger))),
        ],
      );

  // ------------------------------------------------------------- Ekran

  List<Widget> _sectionBody(String id) => [
        for (final (head, items) in _content(id))
          if (items.isNotEmpty) _card(head, [for (final it in items) it.build()]),
      ];

  List<Widget> _searchBody() {
    final q = _q.toLowerCase();
    final out = <Widget>[];
    for (final s in _sections) {
      final hits = <_Item>[];
      for (final (_, items) in _content(s.id)) {
        hits.addAll(items.where((it) => '${it.title} ${it.sub} ${s.name}'.toLowerCase().contains(q)));
      }
      if (hits.isNotEmpty) out.add(_card(s.name, [for (final it in hits) it.build()]));
    }
    if (out.isEmpty) {
      out.add(Padding(
        padding: EdgeInsets.all(24),
        child: Text(L('"{0}" için ayar bulunamadı', [_q]), textAlign: TextAlign.center, style: oaBody(15, color: OA.muted)),
      ));
    }
    return out;
  }

  Widget _searchField({double? width}) => SizedBox(
        width: width,
        height: 44,
        child: TextField(
          controller: _qCtl,
          onChanged: (v) => setState(() => _q = v.trim()),
          style: oaBody(14),
          decoration: InputDecoration(
            hintText: L('Ayarlarda ara'),
            prefixIcon: Icon(Icons.search, size: 18, color: OA.muted),
            suffixIcon: _q.isEmpty
                ? null
                : IconButton(
                    icon: Icon(Icons.close, size: 16),
                    onPressed: () {
                      _qCtl.clear();
                      setState(() => _q = '');
                    }),
            contentPadding: EdgeInsets.zero,
            filled: true,
            fillColor: OA.surface,
          ),
        ),
      );

  bool _wide(BuildContext context) => MediaQuery.sizeOf(context).width >= 760;

  void _back() {
    if (_q.isNotEmpty) {
      _qCtl.clear();
      setState(() => _q = '');
    } else if (_sel != null && !_wide(context)) {
      setState(() => _sel = null);
    } else if (!widget.embedded) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final wide = _wide(context);
    final sel = _sel ?? (wide ? 'genel' : null);
    final section = _sections.where((s) => s.id == sel).firstOrNull;
    final canPopInside = _q.isNotEmpty || (!wide && _sel != null);
    final showBack = canPopInside || !widget.embedded;
    final body = ListenableBuilder(
      listenable: Listenable.merge([k, updateAvailable]),
      builder: (context, _) => Column(children: [
        // Üst çubuk
        Container(
          height: 60,
          padding: EdgeInsets.symmetric(horizontal: showBack ? 6 : 16),
          decoration: BoxDecoration(color: OA.bg2, border: Border(bottom: BorderSide(color: OA.line))),
          child: Row(children: [
            if (showBack) ...[
              IconButton(tooltip: L('Geri'), icon: Icon(Icons.arrow_back), onPressed: _back),
              SizedBox(width: 4),
            ],
            Expanded(
              child: Text(
                !wide && section != null && _q.isEmpty ? section.name : L('Ayarlar'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: oaDisplay(22),
              ),
            ),
            if (wide) _searchField(width: 280),
            if (wide && !widget.embedded) ...[
              SizedBox(width: 8),
              IconButton(tooltip: L('Kapat (Esc)'), icon: Icon(Icons.close), onPressed: () => Navigator.pop(context)),
            ],
          ]),
        ),
        Expanded(child: wide ? _wideBody(section!) : _narrowBody(section)),
      ]),
    );
    return PopScope(
      canPop: !canPopInside && !widget.embedded,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && canPopInside) _back();
      },
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _back},
        child: Focus(
          autofocus: !widget.embedded,
          child: widget.embedded ? body : Scaffold(backgroundColor: OA.bg, body: SafeArea(child: body)),
        ),
      ),
    );
  }

  Widget _wideBody(_Section section) {
    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Container(
        width: 250,
        decoration: BoxDecoration(color: OA.bg2, border: Border(right: BorderSide(color: OA.line))),
        child: ListView(padding: EdgeInsets.all(10), children: [
          for (final s in _sections)
            Padding(
              padding: EdgeInsets.only(bottom: 2),
              child: Material(
                color: s.id == section.id && _q.isEmpty ? OA.amber.withValues(alpha: 0.14) : Colors.transparent,
                borderRadius: BorderRadius.circular(10),
                child: InkWell(
                  borderRadius: BorderRadius.circular(10),
                  onTap: () {
                    _qCtl.clear();
                    setState(() {
                      _q = '';
                      _sel = s.id;
                    });
                  },
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    child: Row(children: [
                      Icon(s.icon, size: 19, color: s.id == section.id && _q.isEmpty ? OA.amberHi : OA.text2),
                      SizedBox(width: 12),
                      Expanded(
                        child: Text(s.name,
                            style: oaBody(14.5,
                                color: s.id == section.id && _q.isEmpty ? OA.amberHi : OA.text2,
                                weight: s.id == section.id && _q.isEmpty ? FontWeight.w600 : FontWeight.w400)),
                      ),
                    ]),
                  ),
                ),
              ),
            ),
        ]),
      ),
      Expanded(
        child: Align(
          alignment: Alignment.topLeft,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: 820),
            child: ListView(padding: EdgeInsets.fromLTRB(32, 24, 32, 40), children: [
              if (_q.isEmpty) ...[
                Text(section.name, style: oaDisplay(28)),
                SizedBox(height: 4),
                Text(section.sub, style: oaBody(15, color: OA.muted)),
                SizedBox(height: 18),
                ..._sectionBody(section.id),
              ] else
                ..._searchBody(),
            ]),
          ),
        ),
      ),
    ]);
  }

  Widget _narrowBody(_Section? section) {
    if (_q.isNotEmpty || section == null) {
      return ListView(padding: EdgeInsets.fromLTRB(14, 14, 14, 32), children: [
        _searchField(),
        SizedBox(height: 14),
        if (_q.isNotEmpty)
          ..._searchBody()
        else
          _card(null, [
            for (final s in _sections) _row(s.icon, s.name, sub: s.sub, onTap: () => setState(() => _sel = s.id)),
          ]),
      ]);
    }
    return ListView(padding: EdgeInsets.fromLTRB(14, 14, 14, 32), children: [
      Text(section.sub, style: oaBody(15, color: OA.muted)),
      SizedBox(height: 12),
      ..._sectionBody(section.id),
    ]);
  }
}

/// Bilgisayar: ayarları tam ekran aç.
Future<void> openSettings(BuildContext context, {String? section}) =>
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => SettingsView(initial: section)));
