import 'package:flutter/material.dart';

import '../l10n.dart';
import '../theme.dart';
import '../core/models.dart';
import '../core/node.dart';
import 'widgets.dart';

/// Bilgisayarda: telefonun bütün dosyalarını klasör klasör gezme, seçip alma ya da silme.
class PhoneBrowser extends StatefulWidget {
  const PhoneBrowser({super.key, required this.peer});
  final Peer peer;

  @override
  State<PhoneBrowser> createState() => _PhoneBrowserState();
}

class _PhoneBrowserState extends State<PhoneBrowser> {
  final k = Kopru.i;
  final _path = <String>[];
  var _items = <PhoneEntry>[];
  final _selected = <String>{};
  String _filter = '';
  bool _loading = false;
  String? _error;

  static const _shortcuts = [
    ('İndirilenler', 'Download'),
    ('Belgeler', 'Documents'),
    ('Kamera', 'DCIM/Camera'),
    ('Ekran görüntüleri', 'Pictures/Screenshots'),
    ('WhatsApp', 'Android/media/com.whatsapp/WhatsApp/Media'),
    ('Müzik', 'Music'),
  ];

  String get _rel => _path.join('/');

  @override
  void initState() {
    super.initState();
    _open(const []);
  }

  Future<void> _open(List<String> path) async {
    setState(() {
      _loading = true;
      _error = null;
      _selected.clear();
      _path
        ..clear()
        ..addAll(path);
    });
    final (items, err) = await k.phoneFiles(widget.peer, _rel);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _items = items;
      _error = err;
    });
  }

  String? get _errorText => switch (_error) {
        null => null,
        'kapali' => L('Telefonda "Bilgisayar fotoğraflarıma göz atabilsin" kapalı. Telefondaki Pusula Köprü Ayarlar\'ından aç.'),
        'izin' => L('Telefonda "Tüm dosyalara erişim" izni verilmedi. Telefona bir bildirim gitti; ona dokunup izni ver.'),
        'baglanti' => L('Telefona ulaşılamadı.'),
        _ => L('Bu klasör açılamadı.'),
      };

  Future<void> _pull() async {
    final paths = [for (final n in _selected) [..._path, n].join('/')];
    if (paths.isEmpty) return;
    final ok = await k.pullPhoneFiles(widget.peer, paths);
    if (!mounted) return;
    showSnack(context, ok ? L('{0} öğe geliyor · İndirilenler\\Pusula Köprü', [paths.length]) : L('Telefona ulaşılamadı.'));
    if (ok) setState(_selected.clear);
  }

  Future<void> _delete() async {
    final files = [for (final e in _items) if (_selected.contains(e.name) && !e.dir) e.name];
    if (files.isEmpty) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        backgroundColor: OA.surface,
        title: Text(L('{0} dosya telefondan silinsin mi?', [files.length]), style: oaDisplay(20)),
        content: Text(L('Telefondan kalıcı olarak silinir. Klasörler silinmez.'), style: oaBody(14, color: OA.text2)),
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
    final n = await k.deletePhoneFiles(widget.peer, [for (final f in files) [..._path, f].join('/')]);
    if (!mounted) return;
    showSnack(context, L('{0} dosya silindi', [n]));
    _open(List.of(_path));
  }

  @override
  Widget build(BuildContext context) {
    final shown = _filter.isEmpty ? _items : _items.where((e) => e.name.toLowerCase().contains(_filter.toLowerCase())).toList();
    final selSize = _items.where((e) => _selected.contains(e.name)).fold<int>(0, (a, e) => a + e.size);
    return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      SizedBox(
        width: 190,
        child: ListView(children: [
          for (final (label, rel) in [('Dahili depolama', ''), ..._shortcuts])
            ListTile(
              dense: true,
              selected: _rel == rel,
              leading: Icon(Icons.folder_outlined, size: 18, color: _rel == rel ? OA.amber : OA.muted),
              title: Text(L(label), style: oaBody(14)),
              onTap: () => _open(rel.isEmpty ? const [] : rel.split('/')),
            ),
        ]),
      ),
      SizedBox(width: 12),
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            IconButton(
              tooltip: L('Üst klasör'),
              onPressed: _path.isEmpty ? null : () => _open(_path.sublist(0, _path.length - 1)),
              icon: Icon(Icons.arrow_upward),
            ),
            Expanded(
              child: Text([L('Dahili depolama'), ..._path].join(' › '),
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: oaBody(13, color: OA.text2)),
            ),
            SizedBox(
              width: 200,
              child: TextField(
                decoration: InputDecoration(isDense: true, hintText: L('Bu klasörde ara'), prefixIcon: Icon(Icons.search, size: 18)),
                onChanged: (v) => setState(() => _filter = v),
              ),
            ),
          ]),
          SizedBox(height: 8),
          Expanded(
            child: _loading
                ? Center(child: CircularProgressIndicator())
                : _errorText != null
                    ? Center(child: Text(_errorText!, textAlign: TextAlign.center, style: oaBody(15, color: OA.text2, height: 1.5)))
                    : shown.isEmpty
                        ? Center(child: Text(L('Burada bir şey yok.'), style: oaBody(15, color: OA.muted)))
                        : ListView.builder(
                            itemCount: shown.length,
                            itemBuilder: (_, i) {
                              final e = shown[i];
                              final on = _selected.contains(e.name);
                              return ListTile(
                                dense: true,
                                leading: Checkbox(
                                  value: on,
                                  onChanged: (_) => setState(() => on ? _selected.remove(e.name) : _selected.add(e.name)),
                                ),
                                title: Row(children: [
                                  Icon(e.dir ? Icons.folder_outlined : fileIcon(e.name), size: 18, color: e.dir ? OA.amber : OA.text2),
                                  SizedBox(width: 8),
                                  Expanded(child: Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: oaBody(14))),
                                ]),
                                subtitle: Text(e.dir ? timeAgo(e.date) : '${formatSize(e.size)} · ${timeAgo(e.date)}',
                                    style: oaBody(12, color: OA.muted)),
                                onTap: e.dir ? () => _open([..._path, e.name]) : () => setState(() => on ? _selected.remove(e.name) : _selected.add(e.name)),
                              );
                            },
                          ),
          ),
          Divider(color: OA.line),
          Row(children: [
            Expanded(
              child: Text(
                _selected.isEmpty ? L('Seçmek için kutulara dokun') : L('{0} öğe seçili · {1}', [_selected.length, formatSize(selSize)]),
                style: oaBody(13, color: OA.muted),
              ),
            ),
            TextButton(
              onPressed: _selected.isEmpty ? null : _delete,
              child: Text(L('Telefonda sil'), style: oaBody(14, color: _selected.isEmpty ? OA.faint : OA.danger)),
            ),
            SizedBox(width: 8),
            FilledButton(
              onPressed: _selected.isEmpty ? null : _pull,
              child: Text(L('Bilgisayara al'), style: oaBody(14, color: OA.amberInk, weight: FontWeight.w600)),
            ),
          ]),
        ]),
      ),
    ]);
  }
}
