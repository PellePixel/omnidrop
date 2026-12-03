import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'app_state.dart';
import 'core/messages.dart';

/// Text messages with one device.
class ChatPage extends StatefulWidget {
  const ChatPage({
    super.key,
    required this.app,
    required this.peerId,
    required this.name,
  });
  final AppState app;
  final String peerId;
  final String name;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  Messenger get m => widget.app.messenger;
  final _text = TextEditingController();
  final _focus = FocusNode();
  StreamSubscription<void>? _sub;

  @override
  void initState() {
    super.initState();
    m
      ..open = widget.peerId
      ..markRead(widget.peerId);
    _sub = m.changes.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    if (m.open == widget.peerId) m.open = null;
    unawaited(_sub?.cancel());
    _text.dispose();
    _focus.dispose();
    super.dispose();
  }

  /// Where the device is right now (it may have moved on the network).
  (InternetAddress?, int) _where() {
    final p = widget.app.discovery.peers[widget.peerId];
    return (p?.address, p?.port ?? 47821);
  }

  Future<void> _send() async {
    final t = _text.text.trim();
    if (t.isEmpty) return;
    _text.clear();
    _focus.requestFocus();
    final (addr, port) = _where();
    await m.send(
      peer: widget.peerId,
      peerName: widget.name,
      address: addr,
      port: port,
      text: t,
    );
  }

  static String _time(DateTime t) {
    final now = DateTime.now();
    final hm =
        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    if (t.year == now.year && t.month == now.month && t.day == now.day) {
      return hm;
    }
    return '${t.day}/${t.month} $hm';
  }

  Widget _bubble(Message msg, ColorScheme cs) {
    final bg = msg.mine ? cs.primaryContainer : cs.surfaceContainerHighest;
    final fg = msg.mine ? cs.onPrimaryContainer : cs.onSurface;
    return Align(
      alignment: msg.mine ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              SelectableText(
                msg.text,
                style: TextStyle(color: fg, fontSize: 15),
              ),
              const SizedBox(height: 2),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    _time(msg.time),
                    style: TextStyle(
                      color: fg.withValues(alpha: 0.6),
                      fontSize: 11,
                    ),
                  ),
                  if (msg.mine) ...[
                    const SizedBox(width: 4),
                    Icon(
                      msg.failed
                          ? Icons.error_outline
                          : msg.delivered
                          ? Icons.done
                          : Icons.schedule,
                      size: 13,
                      color: msg.failed ? cs.error : fg.withValues(alpha: 0.6),
                    ),
                  ],
                ],
              ),
              if (msg.failed)
                TextButton(
                  onPressed: () {
                    final (addr, port) = _where();
                    unawaited(m.retry(msg, addr, port));
                  },
                  child: const Text('Inte levererat – försök igen'),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final list = m.withPeer(widget.peerId).reversed.toList();
    final desktop = Platform.isMacOS || Platform.isWindows || Platform.isLinux;
    return Scaffold(
      appBar: AppBar(title: Text(widget.name)),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: list.isEmpty
                  ? Center(
                      child: Text(
                        'Skriv ett meddelande till ${widget.name}. Det går '
                        'direkt mellan enheterna.',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    )
                  : ListView.builder(
                      reverse: true,
                      padding: const EdgeInsets.all(12),
                      itemCount: list.length,
                      itemBuilder: (_, i) => _bubble(list[i], cs),
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 8, 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Focus(
                      // Enter sends on computers; Shift+Enter is a new line.
                      onKeyEvent: (node, e) {
                        if (desktop &&
                            e is KeyDownEvent &&
                            e.logicalKey == LogicalKeyboardKey.enter &&
                            !HardwareKeyboard.instance.isShiftPressed) {
                          unawaited(_send());
                          return KeyEventResult.handled;
                        }
                        return KeyEventResult.ignored;
                      },
                      child: TextField(
                        controller: _text,
                        focusNode: _focus,
                        autofocus: desktop,
                        minLines: 1,
                        maxLines: 6,
                        textInputAction: desktop
                            ? TextInputAction.newline
                            : TextInputAction.send,
                        onSubmitted: (_) => _send(),
                        decoration: const InputDecoration(
                          hintText: 'Meddelande',
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.all(Radius.circular(20)),
                          ),
                          isDense: true,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton.filled(
                    tooltip: 'Skicka',
                    icon: const Icon(Icons.send),
                    onPressed: _send,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
