import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n.dart';
import '../theme.dart';
import '../core/models.dart';
import '../core/node.dart';
import 'widgets.dart';

/// Bilgisayarda: telefonun SMS'leri. Mesajlar bilgisayarda saklanmaz; her açılışta telefondan okunur.
class SmsDialog extends StatefulWidget {
  const SmsDialog({super.key, required this.peer});
  final Peer peer;

  @override
  State<SmsDialog> createState() => _SmsDialogState();
}

class _SmsDialogState extends State<SmsDialog> {
  final k = Kopru.i;
  var _threads = <Map<String, dynamic>>[];
  var _messages = <Map<String, dynamic>>[];
  Map<String, dynamic>? _open;
  String? _error;
  bool _loading = true;
  bool _sending = false;
  final _text = TextEditingController();
  final _to = TextEditingController();
  final _scroll = ScrollController();
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    _loadThreads();
    _poll = Timer.periodic(const Duration(seconds: 15), (_) {
      _loadThreads(quiet: true);
      if (_open != null) _loadMessages(quiet: true);
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    _text.dispose();
    _to.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _loadThreads({bool quiet = false}) async {
    if (!quiet) setState(() => _loading = true);
    final (items, err) = await k.smsThreads(widget.peer);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _threads = items;
      _error = err;
    });
  }

  Future<void> _loadMessages({bool quiet = false}) async {
    final t = _open;
    if (t == null || t['thread'] == null) return;
    final items = await k.smsThread(widget.peer, (t['thread'] as num).toInt());
    if (!mounted) return;
    setState(() => _messages = items);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  Future<void> _send() async {
    final body = _text.text.trim();
    final to = (_open?['address'] ?? _to.text).toString().trim();
    if (body.isEmpty || to.isEmpty) return;
    setState(() => _sending = true);
    final ok = await k.smsSend(widget.peer, to, body);
    if (!mounted) return;
    setState(() => _sending = false);
    if (ok) {
      _text.clear();
      await Future.delayed(const Duration(milliseconds: 800));
      if (_open == null) {
        await _loadThreads();
      } else {
        await _loadMessages();
      }
    } else {
      showSnack(context, L('Gönderilemedi. Telefonun bağlı ve SMS izninin açık olduğundan emin ol.'));
    }
  }

  String? get _errorText => switch (_error) {
        null => null,
        'kapali' => L('Telefonda "Bilgisayar SMS\'lerimi okuyup gönderebilsin" kapalı. Telefondaki Pusula Köprü Ayarlar\'ından aç.'),
        'izin' => L('Telefonda SMS izni verilmedi. Telefona bir bildirim gitti; ona dokunup izni ver.'),
        'baglanti' => L('Telefona ulaşılamadı.'),
        _ => L('Mesajlar okunamadı.'),
      };

  String _title(Map<String, dynamic> t) => (t['name']?.toString().isNotEmpty == true ? t['name'] : t['address'])?.toString() ?? '?';

  String _time(Object? ms) => ms is num ? timeAgo(DateTime.fromMillisecondsSinceEpoch(ms.toInt())) : '';

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: OA.surface,
      titlePadding: EdgeInsets.fromLTRB(24, 20, 16, 0),
      title: Row(children: [
        Expanded(child: Text(L('{0}: mesajlar', [widget.peer.name]), style: oaDisplay(22))),
        IconButton(onPressed: () => Navigator.pop(context), icon: Icon(Icons.close)),
      ]),
      content: SizedBox(
        width: 900,
        height: 560,
        child: _errorText != null
            ? Center(child: Text(_errorText!, textAlign: TextAlign.center, style: oaBody(15, color: OA.text2, height: 1.5)))
            : Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                SizedBox(
                  width: 300,
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    OutlinedButton.icon(
                      onPressed: () => setState(() {
                        _open = null;
                        _messages = [];
                      }),
                      icon: Icon(Icons.edit_outlined, size: 18),
                      label: Text(L('Yeni mesaj')),
                    ),
                    SizedBox(height: 8),
                    Expanded(
                      child: _loading
                          ? Center(child: CircularProgressIndicator())
                          : ListView.builder(
                              itemCount: _threads.length,
                              itemBuilder: (_, i) {
                                final t = _threads[i];
                                final sel = _open?['thread'] == t['thread'];
                                return ListTile(
                                  selected: sel,
                                  selectedTileColor: OA.surface2,
                                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                  leading: CircleAvatar(
                                    backgroundColor: OA.surface2,
                                    child: Text(_title(t).characters.first.toUpperCase(), style: oaBody(14, weight: FontWeight.w600)),
                                  ),
                                  title: Text(_title(t), maxLines: 1, overflow: TextOverflow.ellipsis,
                                      style: oaBody(14, weight: t['read'] == false ? FontWeight.w700 : FontWeight.w600)),
                                  subtitle: Text(t['body']?.toString() ?? '', maxLines: 1, overflow: TextOverflow.ellipsis,
                                      style: oaBody(12, color: OA.muted)),
                                  trailing: Text(_time(t['date']), style: oaBody(11, color: OA.faint)),
                                  onTap: () {
                                    setState(() {
                                      _open = t;
                                      _messages = [];
                                    });
                                    _loadMessages();
                                  },
                                );
                              },
                            ),
                    ),
                    Text(L('Telefon üzerinden gönderilir. Mesajlar bilgisayarda saklanmaz.'), style: oaBody(11, color: OA.faint)),
                  ]),
                ),
                SizedBox(width: 16),
                Expanded(
                  child: OACard(
                    padding: EdgeInsets.zero,
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      Padding(
                        padding: EdgeInsets.fromLTRB(16, 12, 16, 12),
                        child: _open == null
                            ? TextField(
                                controller: _to,
                                keyboardType: TextInputType.phone,
                                decoration: InputDecoration(isDense: true, labelText: L('Alıcı (telefon numarası)')),
                              )
                            : Text(_title(_open!), style: oaBody(15, weight: FontWeight.w600)),
                      ),
                      Divider(height: 1, color: OA.line),
                      Expanded(
                        child: ListView.builder(
                          controller: _scroll,
                          padding: EdgeInsets.all(16),
                          itemCount: _messages.length,
                          itemBuilder: (_, i) {
                            final m = _messages[i];
                            final out = m['out'] == true;
                            return Align(
                              alignment: out ? Alignment.centerRight : Alignment.centerLeft,
                              child: Container(
                                constraints: BoxConstraints(maxWidth: 380),
                                margin: EdgeInsets.symmetric(vertical: 4),
                                padding: EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                                decoration: BoxDecoration(
                                  color: out ? OA.amber : OA.surface2,
                                  borderRadius: BorderRadius.circular(16),
                                ),
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  SelectableText(m['body']?.toString() ?? '',
                                      style: oaBody(14, color: out ? OA.amberInk : OA.text, height: 1.4)),
                                  SizedBox(height: 4),
                                  Text(_time(m['date']), style: oaBody(11, color: out ? OA.amberInk.withValues(alpha: 0.7) : OA.faint)),
                                ]),
                              ),
                            );
                          },
                        ),
                      ),
                      Divider(height: 1, color: OA.line),
                      Padding(
                        padding: EdgeInsets.all(12),
                        child: Row(children: [
                          Expanded(
                            child: TextField(
                              controller: _text,
                              minLines: 1,
                              maxLines: 4,
                              maxLength: 2000,
                              decoration: InputDecoration(isDense: true, hintText: L('Mesaj yaz…'), counterText: ''),
                              onSubmitted: (_) => _send(),
                            ),
                          ),
                          SizedBox(width: 10),
                          FilledButton(
                            onPressed: _sending ? null : _send,
                            child: Text(L('Gönder'), style: oaBody(14, color: OA.amberInk, weight: FontWeight.w600)),
                          ),
                        ]),
                      ),
                    ]),
                  ),
                ),
              ]),
      ),
    );
  }
}
