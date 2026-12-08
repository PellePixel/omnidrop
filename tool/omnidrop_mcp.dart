// omnidrop-mcp: an MCP server (stdio) that lets Claude Code see and use the
// screen of a computer paired with OmniDrop: screenshot, click, type, keys.
//
// Needs OmniDrop running on this computer with Settings → "Låt program
// styra andra datorer" on. Build and register:
//   dart compile exe tool/omnidrop_mcp.dart -o ~/.local/bin/omnidrop-mcp
//   claude mcp add omnidrop -- ~/.local/bin/omnidrop-mcp
import 'dart:async';
import 'dart:convert';
import 'dart:io';

const _proto = '2024-11-05';

Future<void> main() async {
  final lines = stdin.transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in lines) {
    if (line.trim().isEmpty) continue;
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(line) as Map<String, dynamic>;
    } on Object {
      continue;
    }
    final id = msg['id'];
    final method = msg['method'] as String? ?? '';
    if (id == null) continue; // notifications need no answer
    Object? result;
    Map<String, dynamic>? error;
    try {
      result = await _handle(method, msg['params'] as Map<String, dynamic>?);
    } on Object catch (e) {
      error = {'code': -32603, 'message': '$e'};
    }
    stdout.writeln(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        if (error != null) 'error': error else 'result': result,
      }),
    );
  }
}

Future<Object?> _handle(String method, Map<String, dynamic>? p) async {
  switch (method) {
    case 'initialize':
      return {
        'protocolVersion': _proto,
        'capabilities': {'tools': {}},
        'serverInfo': {'name': 'omnidrop', 'version': '1.0.0'},
        'instructions':
            'Controls computers paired with OmniDrop (e.g. a Windows PC from '
            'this Mac). Take omnidrop_screenshot first: x/y for clicks are '
            'pixels in the latest screenshot of that device. Keys are named '
            'as on the target computer (ctrl, win, alt, shift, enter, f5…).',
      };
    case 'tools/list':
      return {'tools': _tools};
    case 'tools/call':
      final name = p?['name'] as String? ?? '';
      final args = (p?['arguments'] as Map?)?.cast<String, dynamic>() ?? {};
      return _call(name, args);
    case 'ping':
      return {};
  }
  throw StateError('okänd metod $method');
}

final _device = {
  'type': 'string',
  'description':
      'Name or id of the paired computer (omnidrop_devices). Optional when '
      'only one is connected.',
};

final _tools = [
  {
    'name': 'omnidrop_devices',
    'description': 'Lists the computers paired with OmniDrop on this machine.',
    'inputSchema': {'type': 'object', 'properties': {}},
  },
  {
    'name': 'omnidrop_screenshot',
    'description':
        'Screenshot of a paired computer (all its screens). Later x/y are '
        'pixels in this image.',
    'inputSchema': {
      'type': 'object',
      'properties': {'device': _device},
    },
  },
  {
    'name': 'omnidrop_click',
    'description': 'Clicks at x,y (pixels in the latest screenshot).',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'device': _device,
        'x': {'type': 'number'},
        'y': {'type': 'number'},
        'button': {
          'type': 'string',
          'enum': ['left', 'right', 'middle'],
        },
        'count': {'type': 'integer', 'description': '2 for a double-click'},
      },
      'required': ['x', 'y'],
    },
  },
  {
    'name': 'omnidrop_move',
    'description':
        'Moves the pointer to x,y (pixels in the latest screenshot).',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'device': _device,
        'x': {'type': 'number'},
        'y': {'type': 'number'},
      },
      'required': ['x', 'y'],
    },
  },
  {
    'name': 'omnidrop_drag',
    'description': 'Drags with the left button from x,y to toX,toY.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'device': _device,
        'x': {'type': 'number'},
        'y': {'type': 'number'},
        'toX': {'type': 'number'},
        'toY': {'type': 'number'},
      },
      'required': ['x', 'y', 'toX', 'toY'],
    },
  },
  {
    'name': 'omnidrop_scroll',
    'description':
        'Scrolls (dy > 0 down, in pixels; about 40 per wheel notch), '
        'optionally at x,y.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'device': _device,
        'x': {'type': 'number'},
        'y': {'type': 'number'},
        'dx': {'type': 'number'},
        'dy': {'type': 'number'},
      },
    },
  },
  {
    'name': 'omnidrop_type',
    'description': 'Types text where the keyboard focus is (any characters).',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'device': _device,
        'text': {'type': 'string'},
      },
      'required': ['text'],
    },
  },
  {
    'name': 'omnidrop_key',
    'description':
        'Presses a key or combination, e.g. "enter", "ctrl+s", '
        '"ctrl+shift+b", "win+r", "alt+f4", "f5".',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'device': _device,
        'keys': {'type': 'string'},
      },
      'required': ['keys'],
    },
  },
];

Future<Object?> _call(String name, Map<String, dynamic> a) async {
  try {
    switch (name) {
      case 'omnidrop_devices':
        return _text(
          const JsonEncoder.withIndent('  ')
              .convert(await _api('/devices', null)),
        );
      case 'omnidrop_screenshot':
        final r = await _api('/screenshot', a) as Map<String, dynamic>;
        return {
          'content': [
            {'type': 'image', 'data': r['jpeg'], 'mimeType': 'image/jpeg'},
            {
              'type': 'text',
              'text':
                  '${r['width']}×${r['height']} px (desktop ${r['desktop']})',
            },
          ],
        };
      case 'omnidrop_click':
        await _api('/click', a);
      case 'omnidrop_move':
        await _api('/move', a);
      case 'omnidrop_drag':
        await _api('/drag', a);
      case 'omnidrop_scroll':
        await _api('/scroll', a);
      case 'omnidrop_type':
        await _api('/type', a);
      case 'omnidrop_key':
        await _api('/key', a);
      default:
        return _text('okänt verktyg $name', error: true);
    }
    return _text('ok');
  } on Object catch (e) {
    return _text('$e', error: true);
  }
}

Map<String, Object?> _text(String t, {bool error = false}) => {
  'content': [
    {'type': 'text', 'text': t},
  ],
  if (error) 'isError': true,
};

/// Calls OmniDrop's local API (port and secret from automation.json).
Future<Object?> _api(String path, Map<String, dynamic>? body) async {
  final f = File(_configPath());
  if (!f.existsSync()) {
    throw StateError(
      'OmniDrop kör inte, eller "Låt program styra andra datorer" är av '
      '(Inställningar i OmniDrop).',
    );
  }
  final cfg = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
  final client = HttpClient();
  try {
    final req = body == null
        ? await client.get('127.0.0.1', cfg['port'] as int, path)
        : await client.post('127.0.0.1', cfg['port'] as int, path);
    req.headers.set('authorization', 'Bearer ${cfg['token']}');
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final res = await req.close().timeout(const Duration(seconds: 20));
    final text = await utf8.decodeStream(res);
    final out = jsonDecode(text);
    if (res.statusCode != 200) {
      throw StateError(out is Map ? '${out['error']}' : text);
    }
    return out;
  } finally {
    client.close(force: true);
  }
}

String _configPath() {
  final env = Platform.environment;
  if (Platform.isMacOS) {
    return '${env['HOME']}/Library/Application Support/se.omnidrop.omnidrop/automation.json';
  }
  if (Platform.isWindows) {
    return '${env['APPDATA']}\\se.omnidrop\\omnidrop\\automation.json';
  }
  return '${env['HOME']}/.local/share/se.omnidrop.omnidrop/automation.json';
}
