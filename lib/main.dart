import 'dart:io';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/native.dart';
import 'core/node.dart';
import 'core/notifier.dart';
import 'desktop_host.dart';
import 'l10n.dart';
import 'theme.dart';
import 'ui/desktop.dart';
import 'ui/mobile.dart';
import 'ui/settings_ui.dart';
import 'ui/kasa_ui.dart';
import 'ui/deprem_ui.dart';
import 'ui/direct_ui.dart' show DirectSheet;
import 'ui/emanet_ui.dart' show EmanetScreen, EmanetAskScreen;
import 'ui/scan_ui.dart' show ScanResultScreen;
import 'core/emanet.dart' show EmanetOut;
import 'core/lisanslar.dart';
import 'package:window_manager/window_manager.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await SharedPreferences.getInstance();
  Lang.apply(prefs.getString('lang') ?? 'auto');
  ThemePref.apply(prefs.getString('theme') ?? 'dark', WidgetsBinding.instance.platformDispatcher.platformBrightness);
  Native.init();
  Native.setLang(Lang.en ? 'en' : 'tr');
  await Notifier.init();
  await DesktopHost.i.init(args);
  // Gezgin sağ tık menüsü: pusula_kopru.exe --send "dosya"
  // Alt menüden: --send-to <cihaz|*|kasa:cihaz> --send "dosya"
  final ti = args.indexOf('--send-to');
  if (ti >= 0 && ti + 1 < args.length) Kopru.i.pendingTo = args[ti + 1];
  final si = args.indexOf('--send');
  if (si >= 0) Kopru.i.pendingSend = args.sublist(si + 1);
  registerNativeLicenses();
  await Kopru.i.start();
  runApp(const KopruApp());
  // CI ekran görüntüsü: KOPRU_EKRAN=<bölüm|liste> ayarları açar; KOPRU_EKRAN_TEL=1 telefon boyutu
  final shot = Platform.environment['KOPRU_EKRAN'];
  if (shot != null && !Platform.isAndroid) {
    if (Platform.environment['KOPRU_EKRAN_TEL'] == '1') {
      await windowManager.setMinimumSize(const Size(360, 600));
      await windowManager.setSize(const Size(412, 860));
    } else {
      await windowManager.setSize(const Size(1180, 780));
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final nav = KopruApp.navKey.currentState;
      if (nav == null) return;
      final dep = <String, Widget Function()>{
        'deprem': () => const DepremScreen(),
        'deprem-yardim': () => const DepremHelpScreen(),
        'deprem-soru': () => const DepremAskScreen(),
        'deprem-enkaz': () => const DepremRubbleScreen(),
        'deprem-kurtarici': () => const DepremRescuerScreen(),
        'deprem-hazirlik': () => const DepremPrepScreen(),
        'deprem-sms': () => const DepremShareScreen(),
        'emanet': () => const EmanetScreen(),
        'emanet-soru': () => EmanetAskScreen(
            out: EmanetOut(id: 'ornek', peerId: 'x', peerName: 'Ayşe', count: 3, size: 4300000, days: 180,
                created: DateTime.now().subtract(const Duration(days: 165)), lastPing: DateTime.now().subtract(const Duration(days: 165)))),
        'tara-sonuc': () => const ScanResultScreen(path: '/tmp/ornek.pdf', pages: 2),
        'dogrudan': () => const Scaffold(body: Align(alignment: Alignment.bottomCenter, child: Material(child: DirectSheet(peerName: 'OFIS-PC', size: 3800 * 1024 * 1024)))),
      };
      if (dep.containsKey(shot)) {
        nav.push(MaterialPageRoute(builder: (_) => dep[shot]!()));
      } else if (shot == 'kasa') {
        nav.push(MaterialPageRoute(builder: (_) => const KasaScreen()));
      } else if (shot.startsWith('ayar-')) {
        nav.push(MaterialPageRoute(builder: (_) => SettingsView(initial: shot.substring(5))));
      } else if (shot == 'lisans') {
        showLicensePage(context: nav.context, applicationName: 'Pusula Köprü');
      } else {
        nav.push(MaterialPageRoute(builder: (_) => SettingsView(initial: shot == 'liste' ? null : shot)));
      }
    });
  }
}

class KopruApp extends StatefulWidget {
  const KopruApp({super.key});

  static final navKey = GlobalKey<NavigatorState>();

  /// Dil değişince bütün arayüzü yeniden çiz.
  static void setLang(BuildContext context, String v) async {
    Lang.apply(v);
    (await SharedPreferences.getInstance()).setString('lang', v);
    Native.setLang(Lang.en ? 'en' : 'tr');
    if (context.mounted) context.findAncestorStateOfType<_KopruAppState>()?.rebuild();
  }

  /// Tema değişince ('dark' | 'light' | 'system') bütün arayüzü yeniden çiz.
  static void setTheme(BuildContext context, String v) async {
    ThemePref.apply(v, WidgetsBinding.instance.platformDispatcher.platformBrightness);
    (await SharedPreferences.getInstance()).setString('theme', v);
    if (context.mounted) context.findAncestorStateOfType<_KopruAppState>()?.rebuild();
  }

  @override
  State<KopruApp> createState() => _KopruAppState();
}

class _KopruAppState extends State<KopruApp> with WidgetsBindingObserver {
  int _gen = 0;
  void rebuild() => setState(() => _gen++);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    if (ThemePref.mode != 'system') return;
    final was = OA.koyu;
    ThemePref.apply('system', WidgetsBinding.instance.platformDispatcher.platformBrightness);
    if (was != OA.koyu) rebuild();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      key: ValueKey(_gen),
      navigatorKey: Platform.environment['KOPRU_EKRAN'] != null ? KopruApp.navKey : null,
      title: 'Pusula Köprü',
      debugShowCheckedModeBanner: false,
      theme: buildTheme(),
      darkTheme: buildTheme(),
      themeMode: OA.koyu ? ThemeMode.dark : ThemeMode.light,
      home: Platform.isAndroid ? MobileShell() : DesktopHome(),
    );
  }
}
