import AppIntents
import CryptoKit
import Flutter
import LocalAuthentication
import Security
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var clipboardChannel: FlutterMethodChannel?
  private var screenChannel: FlutterMethodChannel?
  private var unlockChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "OmniDropClipboard")
    else { return }
    let channel = FlutterMethodChannel(
      name: "omnidrop/clipboard", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { call, result in
      guard call.method == "filePaths" else {
        result(FlutterMethodNotImplemented)
        return
      }
      Self.copyPasteboardFiles { result($0) }
    }
    clipboardChannel = channel

    // Used as an extra screen: it must not lock by itself.
    let screen = FlutterMethodChannel(
      name: "omnidrop/screen", binaryMessenger: registrar.messenger())
    screen.setMethodCallHandler { call, result in
      guard call.method == "keepScreenOn" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let on = (call.arguments as? [String: Any])?["on"] as? Bool ?? false
      UIApplication.shared.isIdleTimerDisabled = on
      result(nil)
    }
    screenChannel = screen

    // Unlocking a computer's sign-in screen with Face ID.
    let unlock = FlutterMethodChannel(
      name: "omnidrop/unlock", binaryMessenger: registrar.messenger())
    unlock.setMethodCallHandler { call, result in
      let a = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "store":
        PhoneUnlock.store(
          pc: a["pc"] as? String ?? "", name: a["name"] as? String ?? "datorn",
          k: a["k"] as? String ?? "", rk: a["rk"] as? String ?? "", done: result)
      case "answer":
        PhoneUnlock.answer(a["request"] as? String ?? "", done: result)
      case "list":
        result(PhoneUnlock.list())
      case "wake":
        result(PhoneUnlock.wake(pc: a["pc"] as? String ?? ""))
      case "takeWake":
        result(PhoneUnlock.takeWake())
      case "lockShare":
        // Only the lock keys (they can lock, nothing else) for iOS Tweaks,
        // which locks from its own gestures without opening this app.
        if let dir = FileManager.default.containerURL(
          forSecurityApplicationGroupIdentifier: "group.se.omnidrop.lockshare"),
          let text = a["json"] as? String
        {
          let f = dir.appendingPathComponent("lock-share.json")
          do {
            try Data(text.utf8).write(
              to: f, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            result(true)
          } catch {
            result("\(error)")
          }
        } else {
          result("ingen delad mapp")
        }
      case "leave":
        PhoneUnlock.leave()
        result(true)
      case "takeLock":
        result(PhoneUnlock.take("omnidrop-lock-request"))
      case "remove":
        PhoneUnlock.remove(pc: a["pc"] as? String ?? "")
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    unlockChannel = unlock
    NotificationCenter.default.addObserver(forName: .omniDropWake, object: nil, queue: .main) {
      [weak self] _ in self?.unlockChannel?.invokeMethod("wakeRequested", arguments: nil)
    }
  }

  /// Copies every file on the pasteboard (e.g. "Kopiera" in the Files app or
  /// Photos) into tmp and returns the local paths.
  static func copyPasteboardFiles(completion: @escaping ([String]) -> Void) {
    let providers = UIPasteboard.general.itemProviders
    if providers.isEmpty {
      completion([])
      return
    }
    let base = FileManager.default.temporaryDirectory
      .appendingPathComponent("paste/\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

    let group = DispatchGroup()
    let lock = NSLock()
    var paths: [(Int, String)] = []

    for (index, provider) in providers.enumerated() {
      // Prefer the most specific file-backed type the provider offers.
      guard let type = provider.registeredTypeIdentifiers.first(where: { id in
        guard let ut = UTType(id) else { return false }
        return ut.conforms(to: .data) || ut.conforms(to: .package)
      }) else { continue }
      group.enter()
      provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
        defer { group.leave() }
        guard let url = url else { return }
        var name = provider.suggestedName ?? url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.isEmpty
          ? (UTType(type)?.preferredFilenameExtension ?? "") : url.pathExtension
        if !ext.isEmpty && !name.lowercased().hasSuffix(".\(ext.lowercased())") {
          name += ".\(ext)"
        }
        let dir = base.appendingPathComponent("\(index)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(name.replacingOccurrences(of: "/", with: "_"))
        do {
          try FileManager.default.copyItem(at: url, to: dest)
          lock.lock()
          paths.append((index, dest.path))
          lock.unlock()
        } catch {}
      }
    }
    group.notify(queue: .main) {
      completion(paths.sorted { $0.0 < $1.0 }.map { $0.1 })
    }
  }
}

/// "Lås upp med telefonen" (protocol: windows/runner/unlock_crypto.h). Each
/// computer's key K is kept in the keychain, readable only right after Face
/// ID (or the iPhone's code) and never leaving this iPhone; it answers that
/// computer's sign-in screen with K, encrypted for that one request.
enum PhoneUnlock {
  /// To the Home Screen, as the Home button would (there's no public way
  /// back to the app that was open before): after a gesture or link did
  /// its work.
  static func leave() {
    DispatchQueue.main.async {
      guard UIApplication.shared.applicationState == .active else { return }
      UIControl().sendAction(
        NSSelectorFromString("suspend"), to: UIApplication.shared, for: nil)
    }
  }

  private static let service = "se.omnidrop.unlock"
  private static let defaults = UserDefaults.standard
  private static func metaKey(_ pc: String) -> String { "omnidrop-unlock.\(pc)" }

  /// [name, rk] of each computer set up here.
  private static func meta(_ pc: String) -> [String: String]? {
    defaults.dictionary(forKey: metaKey(pc)) as? [String: String]
  }

  static func list() -> [[String: String]] {
    defaults.dictionaryRepresentation().keys
      .filter { $0.hasPrefix("omnidrop-unlock.") }
      .map { key in
        let pc = String(key.dropFirst("omnidrop-unlock.".count))
        return ["pc": pc, "name": meta(pc)?["name"] ?? ""]
      }
  }

  static func remove(pc: String) {
    SecItemDelete(
      [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: pc]
        as CFDictionary)
    defaults.removeObject(forKey: metaKey(pc))
  }

  /// Setup from computer [pc]: the owner confirms, then K is kept.
  static func store(
    pc: String, name: String, k: String, rk: String, done: @escaping (Any?) -> Void
  ) {
    guard !pc.isEmpty, let key = Data(base64Encoded: k), Data(base64Encoded: rk) != nil,
      let access = SecAccessControlCreateWithFlags(
        nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .userPresence, nil)
    else { return done(false) }
    LAContext().evaluatePolicy(
      .deviceOwnerAuthentication, localizedReason: "Låsa upp \(name) med iPhonen"
    ) { ok, _ in
      var saved = false
      if ok {
        remove(pc: pc)
        saved =
          SecItemAdd(
            [
              kSecClass: kSecClassGenericPassword, kSecAttrService: service,
              kSecAttrAccount: pc, kSecValueData: key, kSecAttrAccessControl: access,
            ] as CFDictionary, nil) == errSecSuccess
        if saved { defaults.set(["name": name, "rk": rk], forKey: metaKey(pc)) }
      }
      DispatchQueue.main.async { done(saved) }
    }
  }

  /// "Ask me now" for computer [pc] (unlock_crypto.h): signed with its rk.
  static func wake(pc: String) -> String? {
    guard let rk = meta(pc)?["rk"].flatMap({ Data(base64Encoded: $0) }) else { return nil }
    return UnlockCore.wake(pc: pc, rk: rk, now: Date())
  }

  /// "Lås upp dator" was run (button, Back Tap, Shortcuts) since last asked.
  static func takeWake() -> Bool {
    guard let at = defaults.object(forKey: "omnidrop-unlock-wake") as? Date else { return false }
    defaults.removeObject(forKey: "omnidrop-unlock-wake")
    return Date().timeIntervalSince(at) < 60
  }

  static func requestWake() { defaults.set(Date(), forKey: "omnidrop-unlock-wake") }

  /// A request made in the last minute, now handled.
  static func take(_ key: String) -> Bool {
    guard let at = defaults.object(forKey: key) as? Date else { return false }
    defaults.removeObject(forKey: key)
    return Date().timeIntervalSince(at) < 60
  }

  /// A sign-in screen asks: the answer to send back (nil: not for us).
  static func answer(_ request: String, done: @escaping (Any?) -> Void) {
    guard let r = (try? JSONSerialization.jsonObject(with: Data(request.utf8))) as? [String: Any],
      let pc = r["pc"] as? String, let n64 = r["n"] as? String,
      let m = meta(pc), let rk = m["rk"].flatMap({ Data(base64Encoded: $0) }),
      UnlockCore.genuine(request: r, rk: rk)
    else { return done(nil) }
    let name = m["name"] ?? "datorn"
    let declined = UnlockCore.declined(n64)
    let context = LAContext()
    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Låsa upp \(name)") {
      ok, _ in
      var reply = declined
      if ok {
        var out: CFTypeRef?
        let st = SecItemCopyMatching(
          [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: pc, kSecReturnData: true,
            kSecUseAuthenticationContext: context,
          ] as CFDictionary, &out)
        if st == errSecSuccess, var k = out as? Data {
          reply = UnlockCore.seal(request: r, k: k) ?? declined
          k.resetBytes(in: 0..<k.count)
        }
      }
      DispatchQueue.main.async { done(reply) }
    }
  }
}

// MARK: unlock-core begin (also tested on the Mac against its sign-in side)
enum UnlockCore {
  /// Only a computer holding rk (given at setup) can ask.
  static func genuine(request r: [String: Any], rk: Data) -> Bool {
    guard r["t"] as? String == "unlock?", let pc = r["pc"] as? String,
      let n = r["n"] as? String, let e = r["e"] as? String,
      let m = (r["m"] as? String).flatMap({ Data(base64Encoded: $0) })
    else { return false }
    return HMAC<SHA256>.isValidAuthenticationCode(
      m, authenticating: Data("unlock?|\(pc)|\(n)|\(e)".utf8), using: SymmetricKey(data: rk))
  }

  static func wake(pc: String, rk: Data, now: Date) -> String {
    let ts = String(Int(now.timeIntervalSince1970))
    let n = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
    let m = HMAC<SHA256>.authenticationCode(
      for: Data("unlock!|\(pc)|\(ts)|\(n)".utf8), using: SymmetricKey(data: rk))
    return json([
      "t": "unlock!", "v": 1, "pc": pc, "ts": ts, "n": n,
      "m": Data(m).base64EncodedString(),
    ])
  }

  static func declined(_ n64: String) -> String {
    json(["t": "unlock", "v": 1, "n": n64, "ok": false])
  }

  /// K for that one request: ECDH with its one-time key, AES-256-GCM.
  static func seal(request r: [String: Any], k: Data) -> String? {
    guard let pc = r["pc"] as? String, let n64 = r["n"] as? String,
      let nonce = Data(base64Encoded: n64),
      let pe = (r["e"] as? String).flatMap({ Data(base64Encoded: $0) }),
      let peer = try? P256.KeyAgreement.PublicKey(x963Representation: pe)
    else { return nil }
    let mine = P256.KeyAgreement.PrivateKey()
    guard let secret = try? mine.sharedSecretFromKeyAgreement(with: peer) else { return nil }
    var material = secret.withUnsafeBytes { Data($0) }
    material.append(nonce)
    let key = SymmetricKey(data: Data(SHA256.hash(data: material)))
    material.resetBytes(in: 0..<material.count)
    guard
      let box = try? AES.GCM.seal(
        k, using: key, authenticating: Data("omnidrop-unlock|\(pc)|\(n64)".utf8)),
      let c = box.combined
    else { return nil }
    return json([
      "t": "unlock", "v": 1, "n": n64,
      "e": mine.publicKey.x963Representation.base64EncodedString(),
      "c": c.base64EncodedString(),
    ])
  }

  private static func json(_ o: [String: Any]) -> String {
    (try? JSONSerialization.data(withJSONObject: o, options: .withoutEscapingSlashes)).flatMap { String(data: $0, encoding: .utf8) }
      ?? "{}"
  }
}
// MARK: unlock-core end

/// "Lås upp dator": from the Action button, Back Tap (via Shortcuts), the
/// lock screen or Control Center. Opens OmniDrop, which asks the computers
/// to ask; nothing opens before Face ID.
@available(iOS 16.0, *)
struct UnlockComputerIntent: AppIntent {
  static var title: LocalizedStringResource = "Lås upp dator"
  static var description = IntentDescription("Låser upp datorn med OmniDrop och Face ID.")
  static var openAppWhenRun = true

  @MainActor
  func perform() async throws -> some IntentResult {
    PhoneUnlock.requestWake()
    NotificationCenter.default.post(name: .omniDropWake, object: nil)
    return .result()
  }
}

/// "Lås dator": locks the linked computers (nothing to confirm: locking
/// opens nothing).
@available(iOS 16.0, *)
struct LockComputerIntent: AppIntent {
  static var title: LocalizedStringResource = "Lås dator"
  static var description = IntentDescription("Låser datorerna som är parkopplade med OmniDrop.")
  static var openAppWhenRun = false

  func perform() async throws -> some IntentResult & ProvidesDialog {
    let names = BackgroundLock.lockAll()
    if names.isEmpty {
      return .result(
        dialog: "Hittade ingen dator att låsa. Öppna OmniDrop en gång medan datorn är på.")
    }
    return .result(dialog: "Låser \(names.joined(separator: ", "))")
  }
}

/// Sends the signed "lock!" (lib/core/kvm.dart, kLockPort) to each paired
/// computer at its last known addresses, without the app or a link: the
/// keys from kvm.json, the addresses from lock-targets.json.
enum BackgroundLock {
  static func lockAll() -> [String] {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    func read(_ name: String) -> [String: Any]? {
      (try? Data(contentsOf: dir.appendingPathComponent(name)))
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    guard let kvm = read("kvm.json"), let targets = read("lock-targets.json"),
      let me = targets["me"] as? String
    else { return [] }
    var keys: [String: Data] = [:]
    for p in kvm["pairs"] as? [[String: Any]] ?? [] {
      if let id = p["id"] as? String, let k = (p["key"] as? String).flatMap({ Data(base64Encoded: $0) }) {
        keys[id] = k
      }
    }
    let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard s >= 0 else { return [] }
    defer { close(s) }
    var names: [String] = []
    for t in targets["targets"] as? [[String: Any]] ?? [] {
      guard let id = t["id"] as? String, let key = keys[id],
        let addrs = t["addrs"] as? [String], !addrs.isEmpty
      else { continue }
      let lk = Data(HMAC<SHA256>.authenticationCode(
        for: Data("omnidrop-lock-v1".utf8), using: SymmetricKey(data: key)))
      let ts = String(Int(Date().timeIntervalSince1970))
      let n = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
      let m = HMAC<SHA256>.authenticationCode(
        for: Data("lock!|\(me)|\(id)|\(ts)|\(n)".utf8), using: SymmetricKey(data: lk))
      guard
        let msg = try? JSONSerialization.data(
          withJSONObject: [
            "t": "lock!", "from": me, "to": id, "ts": ts, "n": n,
            "m": Data(m).base64EncodedString(),
          ], options: .withoutEscapingSlashes)
      else { continue }
      // A few times: one may be lost while the Wi-Fi wakes.
      for _ in 0..<3 {
        for ip in addrs { send(s, msg, ip) }
        usleep(150_000)
      }
      names.append(t["name"] as? String ?? "datorn")
    }
    return names
  }

  private static func send(_ s: Int32, _ data: Data, _ ip: String) {
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = UInt16(47825).bigEndian
    guard inet_pton(AF_INET, ip, &a.sin_addr) == 1 else { return }
    _ = data.withUnsafeBytes { b in
      withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          sendto(s, b.baseAddress, data.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
    }
  }
}

@available(iOS 16.0, *)
struct OmniDropShortcuts: AppShortcutsProvider {
  @AppShortcutsBuilder
  static var appShortcuts: [AppShortcut] {
    AppShortcut(
      intent: UnlockComputerIntent(),
      phrases: ["Lås upp datorn med \(.applicationName)", "Unlock computer with \(.applicationName)"],
      shortTitle: "Lås upp dator",
      systemImageName: "lock.open.laptopcomputer")
    AppShortcut(
      intent: LockComputerIntent(),
      phrases: ["Lås datorn med \(.applicationName)", "Lock computer with \(.applicationName)"],
      shortTitle: "Lås dator",
      systemImageName: "lock.laptopcomputer")
  }
}

extension Notification.Name {
  static let omniDropWake = Notification.Name("omnidrop.wake")
}
