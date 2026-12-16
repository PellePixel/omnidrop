import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'wire.dart';

/// Port for the shared mouse/keyboard link.
const int kLinkPort = 47822;

final _x25519 = X25519();
final _aead = Chacha20.poly1305Aead();
final _sha256 = Sha256();
final _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);

Uint8List randomBytes(int n) {
  final r = Random.secure();
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}

Future<List<int>> _derive(List<int> secret, List<int> salt, String info) async {
  final k = await _hkdf.deriveKey(
    secretKey: SecretKey(secret),
    nonce: salt,
    info: utf8.encode(info),
  );
  return k.extractBytes();
}

/// Result of the unauthenticated part of a pairing handshake. Both users must
/// see the same [code] for the pairing to be safe against a man in the middle.
class PairingOffer {
  PairingOffer(
    this.code,
    this.key,
    this.peerId,
    this.peerName,
    this.peerOs, {
    this.address = '',
  });
  final String code;

  /// Started by the other device (not by the user here): the user must
  /// type [code] as shown over there, not just confirm it.
  bool incoming = false;
  final List<int> key; // long-term secret to store if confirmed
  final String peerId;
  final String peerName;
  final String peerOs;

  /// Where it connects from (the name is only what it claims).
  final String address;
}

/// Asks the local user to compare [PairingOffer.code]. Return true to accept.
typedef ConfirmPairing = Future<bool> Function(PairingOffer offer);

/// Looks up the stored long-term key for a peer, or null if not paired.
typedef KeyLookup = List<int>? Function(String peerId);

/// An authenticated, encrypted, ordered message channel over TCP.
///
/// Handshake (plaintext JSON frames):
///   → hello {id, name, os, nonce, [pub]}     (pub present = pairing)
///   ← hello {id, name, os, nonce, [pub]}
///   pairing only: both users compare a 6-digit code, then
///   → pair {ok}  ← pair {ok}
/// After that every frame is ChaCha20-Poly1305 with per-direction keys
/// derived from the long-term key and both nonces, and a counter nonce, so
/// frames cannot be forged, replayed or reordered.
class SecureLink {
  SecureLink._(
    this._sock,
    this._reader,
    this.peerId,
    this.peerName,
    this.peerOs,
    this._txKey,
    this._rxKey,
  ) {
    remoteAddress;
  }

  final Socket _sock;
  final SocketReader _reader;
  final String peerId;
  final String peerName;
  final String peerOs;
  final SecretKey _txKey;
  final SecretKey _rxKey;
  int _txCounter = 0;
  int _rxCounter = 0;
  Future<void> _sendChain = Future.value();
  bool _closed = false;

  /// Set when the link was created by pairing: the key to persist.
  List<int>? newPairKey;

  /// Kept from when it connected: a closed socket no longer knows it.
  late final InternetAddress remoteAddress = _addressOf(_sock);
  static InternetAddress _addressOf(Socket s) {
    try {
      return s.remoteAddress;
    } on Object {
      return InternetAddress.anyIPv4; // gone already
    }
  }


  static List<int> _nonce(int dir, int counter) {
    final b = ByteData(12)
      ..setUint32(0, dir)
      ..setUint64(4, counter);
    return b.buffer.asUint8List();
  }

  // Encrypting a big picture takes ~20 ms in Dart: on the main isolate that
  // stalls the UI and the mouse. Big messages are sealed and opened in a
  // short-lived isolate instead; small ones (mouse moves) stay here.
  static const _offload = 48 * 1024;

  static Future<SecretBox> _seal(
    List<int> plain,
    SecretKey key,
    List<int> nonce,
  ) async {
    if (plain.length < _offload) {
      return _aead.encrypt(plain, secretKey: key, nonce: nonce);
    }
    final k = await key.extractBytes();
    return Isolate.run(
      () => Chacha20.poly1305Aead().encrypt(
        plain,
        secretKey: SecretKey(k),
        nonce: nonce,
      ),
    );
  }

  static Future<List<int>> _open(SecretBox box, SecretKey key) async {
    if (box.cipherText.length < _offload) {
      return _aead.decrypt(box, secretKey: key);
    }
    final k = await key.extractBytes();
    return Isolate.run(
      () => Chacha20.poly1305Aead().decrypt(box, secretKey: SecretKey(k)),
    );
  }

  /// Sends [msg]; frames are encrypted and written strictly in call order.
  ///
  /// [bin] (pictures) travels as raw bytes after the JSON instead of base64
  /// inside it: a third smaller and much less work. Only send it to peers
  /// that said they understand it; it arrives as msg['bin'].
  Future<void> send(Map<String, dynamic> msg, {Uint8List? bin}) {
    final f = _sendChain.then((_) async {
      if (_closed) return;
      final json = utf8.encode(jsonEncode(msg));
      final Uint8List plain;
      if (bin == null) {
        plain = json; // starts with '{'
      } else {
        plain = Uint8List(5 + json.length + bin.length);
        plain[0] = 1; // header: JSON length, JSON, bytes
        ByteData.sublistView(plain).setUint32(1, json.length);
        plain
          ..setRange(5, 5 + json.length, json)
          ..setRange(5 + json.length, plain.length, bin);
      }
      final box = await _seal(plain, _txKey, _nonce(1, _txCounter++));
      final head = ByteData(4)
        ..setUint32(0, box.cipherText.length + box.mac.bytes.length);
      _sock
        ..add(head.buffer.asUint8List())
        ..add(box.cipherText)
        ..add(box.mac.bytes);
    });
    _sendChain = f.catchError((_) {});
    return f;
  }

  /// Next decrypted message, or null when the peer closed the link.
  Future<Map<String, dynamic>?> receive() async {
    if (_reader.isDone) return null;
    final Uint8List head;
    try {
      head = await _reader.takeExact(4);
    } on Object {
      return null;
    }
    final len = ByteData.sublistView(head).getUint32(0);
    if (len < 16 || len > 16 * 1024 * 1024) {
      throw const FormatException('Ogiltig ram');
    }
    final body = await _reader.takeExact(len);
    final plain = await _open(
      SecretBox(
        body.sublist(0, len - 16),
        nonce: _nonce(1, _rxCounter++),
        mac: Mac(body.sublist(len - 16)),
      ),
      _rxKey,
    );
    if (plain.isNotEmpty && plain[0] == 1 && plain.length >= 5) {
      final bytes = plain is Uint8List ? plain : Uint8List.fromList(plain);
      final n = ByteData.sublistView(bytes).getUint32(1);
      final m = jsonDecode(
        utf8.decode(Uint8List.sublistView(bytes, 5, 5 + n)),
      ) as Map<String, dynamic>;
      m['bin'] = Uint8List.sublistView(bytes, 5 + n);
      return m;
    }
    return jsonDecode(utf8.decode(plain)) as Map<String, dynamic>;
  }

  void close() {
    _closed = true;
    _sock.destroy();
  }

  // ------------------------------------------------------------- handshake

  /// Connects to a peer. If [lookup] has no key for the peer, pairing runs
  /// and [confirm] is asked.
  static Future<SecureLink> connect({
    required InternetAddress host,
    int port = kLinkPort,
    required String myId,
    required String myName,
    required String myOs,
    required String expectPeerId,
    required KeyLookup lookup,
    required ConfirmPairing confirm,
  }) async {
    final s = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 5),
    );
    s.setOption(SocketOption.tcpNoDelay, true);
    try {
      return await _handshake(
        s,
        true,
        myId,
        myName,
        myOs,
        lookup,
        confirm,
        expectPeerId: expectPeerId,
      );
    } on Object {
      s.destroy();
      rethrow;
    }
  }

  /// Runs the responder side of the handshake on an accepted socket.
  static Future<SecureLink> accept(
    Socket s, {
    required String myId,
    required String myName,
    required String myOs,
    required KeyLookup lookup,
    required ConfirmPairing confirm,
  }) async {
    s.setOption(SocketOption.tcpNoDelay, true);
    try {
      return await _handshake(s, false, myId, myName, myOs, lookup, confirm);
    } on Object {
      s.destroy();
      rethrow;
    }
  }

  static Future<SecureLink> _handshake(
    Socket s,
    bool initiator,
    String myId,
    String myName,
    String myOs,
    KeyLookup lookup,
    ConfirmPairing confirm, {
    String? expectPeerId,
  }) async {
    final r = SocketReader(s);
    final myNonce = randomBytes(16);
    SimpleKeyPair? kp;
    List<int>? myPub;
    Map<String, dynamic> hello({List<int>? pub, List<int>? commit}) => {
      't': 'hello',
      'v': kProtocolVersion,
      'lv': 2, // link version: 2 = names and systems bound to the keys
      'id': myId,
      'name': myName,
      'os': myOs,
      'nonce': base64Encode(myNonce),
      if (pub != null) 'pub': base64Encode(pub),
      if (commit != null) 'commit': base64Encode(commit),
    };

    // Pairing is committed: the side that starts sends only a hash of its
    // key first and shows the key after the other side has shown its own.
    // Nobody in the middle can then try keys until both codes match.
    Map<String, dynamic> theirs;
    List<int>? key;
    List<int>? theirPub;
    if (initiator) {
      key = lookup(expectPeerId!);
      if (key == null) {
        kp = await _x25519.newKeyPair();
        myPub = (await kp.extractPublicKey()).bytes;
        writeFrame(s, hello(commit: (await _sha256.hash(myPub)).bytes));
      } else {
        writeFrame(s, hello());
      }
      try {
        theirs = await _readHello(r);
      } on SocketException catch (e) {
        if (kp != null && '$e'.contains('känner inte igen')) {
          throw const SocketException(
            'Den andra enheten behöver uppdateras för att kunna kopplas ihop',
          );
        }
        rethrow;
      }
      if (theirs['id'] != expectPeerId) {
        throw const SocketException('Fel enhet svarade');
      }
      if (kp != null) {
        // Only now show our key.
        final tp = theirs['pub'];
        if (tp is! String) throw const SocketException('Parkoppling avbröts');
        theirPub = base64Decode(tp);
        writeFrame(s, {'t': 'reveal', 'pub': base64Encode(myPub!)});
      }
    } else {
      theirs = await _readHello(r);
      if (theirs['pub'] != null) {
        // An older version pairing without commitment: not accepted.
        writeFrame(s, {'t': 'error', 'error': 'update'});
        await s.flush();
        throw const SocketException('Äldre version försökte koppla ihop');
      }
      final commit = theirs['commit'];
      if (commit is String) {
        // Never silently replace an existing pairing (someone using a known
        // device's id): it must be forgotten first.
        if (lookup(theirs['id'] as String) != null) {
          writeFrame(s, {'t': 'error', 'error': 'already-paired'});
          await s.flush();
          throw const SocketException(
            'Redan ihopkopplad enhet ville koppla om',
          );
        }
        kp = await _x25519.newKeyPair();
        myPub = (await kp.extractPublicKey()).bytes;
        writeFrame(s, hello(pub: myPub));
        final reveal = await r
            .readFrame(maxLen: 4096)
            .timeout(const Duration(seconds: 10));
        final rp = reveal?['pub'];
        if (reveal?['t'] != 'reveal' || rp is! String) {
          throw const SocketException('Parkoppling avbröts');
        }
        theirPub = base64Decode(rp);
        final h = (await _sha256.hash(theirPub)).bytes;
        if (base64Encode(h) != commit) {
          throw const SocketException('Parkopplingen stämde inte');
        }
      } else {
        key = lookup(theirs['id'] as String);
        if (key == null) {
          writeFrame(s, {'t': 'error', 'error': 'not-paired'});
          await s.flush();
          throw const SocketException('Okänd enhet försökte ansluta');
        }
        writeFrame(s, hello());
      }
    }

    final peerId = theirs['id'] as String;
    final peerName = theirs['name'] as String? ?? 'Okänd';
    final peerOs = theirs['os'] as String? ?? '';
    final theirNonce = base64Decode(theirs['nonce'] as String);
    final nI = initiator ? myNonce : theirNonce;
    final nR = initiator ? theirNonce : myNonce;

    List<int>? newKey;
    if (kp != null) {
      // Pairing: X25519, then both users compare a short code.
      if (theirPub == null || theirPub.length != 32) {
        throw const SocketException('Parkoppling avbröts');
      }
      final shared = await _x25519.sharedSecretKey(
        keyPair: kp,
        remotePublicKey: SimplePublicKey(theirPub, type: KeyPairType.x25519),
      );
      final sharedBytes = await shared.extractBytes();
      if (sharedBytes.every((b) => b == 0)) {
        throw const SocketException('Ogiltig nyckel'); // low-order point
      }
      final pubI = initiator ? myPub! : theirPub;
      final pubR = initiator ? theirPub : myPub!;
      // The code covers both keys and both nonces.
      final salt = [...nI, ...nR, ...pubI, ...pubR];
      final sas = await _derive(sharedBytes, salt, 'omnidrop-sas');
      final code =
          (ByteData.sublistView(Uint8List.fromList(sas)).getUint32(0) % 1000000)
              .toString()
              .padLeft(6, '0');
      newKey = await _derive(sharedBytes, salt, 'omnidrop-pair-key');

      // Listen for the peer's verdict while our user decides.
      final theirVerdict = _readPair(r);
      final ok = await confirm(
        PairingOffer(
          code,
          newKey,
          peerId,
          peerName,
          peerOs,
          address: s.remoteAddress.address,
        ),
      );
      writeFrame(s, {'t': 'pair', 'ok': ok});
      await s.flush();
      if (!ok || !await theirVerdict) {
        throw const SocketException('Parkopplingen godkändes inte');
      }
      key = newKey;
    }

    // Both on link version 2: what each side said about itself (id, name,
    // system) is part of the session keys, so nobody in between can change
    // it (e.g. claim another system to swap ⌘ and Ctrl). Older peers: as
    // before.
    var salt = [...nI, ...nR];
    if ((theirs['lv'] as num? ?? 1) >= 2) {
      String who(String id, String name, String os) =>
          '$id\u0000$name\u0000$os';
      final me = who(myId, myName, myOs);
      final them = who(peerId, peerName, peerOs);
      final transcript = utf8.encode(
        initiator ? '$me\u0001$them' : '$them\u0001$me',
      );
      salt = [...salt, ...(await _sha256.hash(transcript)).bytes];
    }
    final kI2R = await _derive(key!, salt, 'omnidrop-i2r');
    final kR2I = await _derive(key, salt, 'omnidrop-r2i');
    final link = SecureLink._(
      s,
      r,
      peerId,
      peerName,
      peerOs,
      SecretKey(initiator ? kI2R : kR2I),
      SecretKey(initiator ? kR2I : kI2R),
    )..newPairKey = newKey;

    // Prove both sides hold the key before anything else is accepted.
    await link.send({'t': 'auth'});
    final a = await link
        .receive()
        .timeout(const Duration(seconds: 10))
        .catchError((Object _) => null);
    if (a == null || a['t'] != 'auth') {
      link.close();
      throw const SocketException('Fel nyckel – parkoppla igen');
    }
    return link;
  }

  static Future<Map<String, dynamic>> _readHello(SocketReader r) async {
    // Before anyone is known: small frames only.
    final m = await r
        .readFrame(maxLen: 4096)
        .timeout(const Duration(seconds: 10));
    if (m == null) throw const SocketException('Anslutningen stängdes');
    if (m['t'] == 'error') {
      throw SocketException(switch (m['error']) {
        'not-paired' =>
          'Den andra enheten känner inte igen oss – parkoppla igen',
        'update' => 'Uppdatera OmniDrop på båda enheterna och försök igen',
        'already-paired' =>
          'Redan ihopkopplad – välj Glöm på den andra enheten först',
        _ => '${m['error']}',
      });
    }
    if (m['t'] != 'hello') throw const FormatException('Oväntat svar');
    return m;
  }

  static Future<bool> _readPair(SocketReader r) async {
    try {
      final m = await r
          .readFrame(maxLen: 4096)
          .timeout(const Duration(minutes: 3));
      return m != null && m['t'] == 'pair' && m['ok'] == true;
    } on Object {
      return false;
    }
  }
}
