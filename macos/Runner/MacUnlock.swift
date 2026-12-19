import Cocoa
import CryptoKit
import IOKit.pwr_mgt
import OpenDirectory

/// "Lås upp med telefonen" on the Mac: while the screen is locked it asks
/// the phone (protocol: windows/runner/unlock_crypto.h). The phone gives the
/// key to the stored, encrypted password only after the owner's fingerprint;
/// the password is then typed into the lock screen, which is the only way in
/// that macOS has for other programs. (After a restart FileVault wants the
/// password itself: no program runs then.)
final class MacUnlock {
  static let shared = MacUnlock()

  private struct Config: Codable {
    var pc: String
    var name: String
    var rk: String
    var pw: String
    var phones: [String]
  }

  private let file: URL = FileManager.default
    .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("se.omnidrop.omnidrop/unlock.json")
  private let lock = NSLock()
  private var config: Config?
  private var running = false
  /// Phones that asked to be asked ("unlock!"), and whether one just did.
  private var woke: [String] = []
  private var wakeNow = false

  /// Whether the screen is locked right now (asked of the system itself).
  static var screenLocked: Bool {
    let d = CGSessionCopyCurrentDictionary() as? [String: Any]
    return d?["CGSSessionScreenIsLocked"] as? Bool ?? false
  }

  func start() {
    load()
    DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
    ) { [weak self] _ in self?.begin() }
    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.begin() }
    begin()
    let t = Thread { [weak self] in self?.listenForWake() }
    t.name = "omnidrop.unlock.wake"
    t.start()
  }

  /// "unlock!" from the phone (windows/runner/unlock_crypto.h): ask it now.
  private func listenForWake() {
    let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard s >= 0 else { return }
    var yes: Int32 = 1
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var me = sockaddr_in()
    me.sin_family = sa_family_t(AF_INET)
    me.sin_port = UInt16(47824).bigEndian
    let bound = withUnsafePointer(to: &me) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bound == 0 else {
      close(s)
      return
    }
    var guardian = WakeGuard()
    var buf = [UInt8](repeating: 0, count: 2048)
    while true {
      var from = sockaddr_in()
      var len = socklen_t(MemoryLayout<sockaddr_in>.size)
      let got = withUnsafeMutablePointer(to: &from) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          recvfrom(s, &buf, buf.count, 0, $0, &len)
        }
      }
      guard got > 0, let c = current(), MacUnlock.screenLocked,
        let rk = Data(base64Encoded: c.rk)
      else { continue }
      let ip = UInt32(bigEndian: from.sin_addr.s_addr)
      guard
        guardian.accept(
          Data(buf[0..<got]), pc: c.pc, rk: rk, ip: ip,
          mono: ProcessInfo.processInfo.systemUptime, now: Date().timeIntervalSince1970)
      else { continue }
      let text = "\(ip >> 24).\((ip >> 16) & 255).\((ip >> 8) & 255).\(ip & 255)"
      lock.lock()
      if !woke.contains(text) { woke.append(text) }
      wakeNow = true
      lock.unlock()
      // Light the screen: someone is on the way.
      var id: IOPMAssertionID = 0
      IOPMAssertionDeclareUserActivity(
        "OmniDrop: upplåsning från telefonen" as CFString, kIOPMUserActiveLocal, &id)
      begin()
    }
  }

  private func takeWake() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    let w = wakeNow
    wakeNow = false
    return w
  }

  private func peekWake() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return wakeNow
  }

  private func wokePhones() -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return woke
  }

  private func load() {
    let c = (try? Data(contentsOf: file)).flatMap {
      try? JSONDecoder().decode(Config.self, from: $0)
    }
    lock.lock()
    config = c
    lock.unlock()
  }

  private func current() -> Config? {
    lock.lock()
    defer { lock.unlock() }
    return config
  }

  /// [json]: {pc, name, rk, pw, phones}. Readable by this user only.
  func configure(_ json: String) -> Bool {
    let data = Data(json.utf8)
    guard (try? JSONDecoder().decode(Config.self, from: data)) != nil else { return false }
    try? FileManager.default.removeItem(at: file)
    guard
      FileManager.default.createFile(
        atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
    else { return false }
    load()
    return true
  }

  /// Where the phone is now (it may have a new address since setup).
  func setPhones(_ phones: [String]) {
    guard var c = current(), c.phones != phones,
      let data = try? JSONEncoder().encode({ c.phones = phones; return c }())
    else { return }
    try? data.write(to: file, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    load()
  }

  func remove() {
    try? FileManager.default.removeItem(at: file)
    load()
  }

  /// The login password of this user? (Asked of macOS, kept nowhere.)
  static func check(password: String) -> Bool {
    guard let node = try? ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeLocalNodes)),
      let user = try? node.record(
        withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
    else { return false }
    return (try? user.verifyPassword(password)) != nil
  }

  private func begin() {
    lock.lock()
    let go = config != nil && !running
    if go { running = true }
    lock.unlock()
    guard go else { return }
    let t = Thread { [weak self] in
      self?.run()
      self?.lock.lock()
      self?.running = false
      self?.lock.unlock()
    }
    t.name = "omnidrop.unlock"
    t.start()
  }

  private static var idle: Double {
    CGEventSource.secondsSinceLastEventType(
      .hidSystemState, eventType: CGEventType(rawValue: ~0)!)
  }

  private enum Answer {
    case password(String)
    case no
    case gone
  }

  private func run() {
    // The notification can be a moment ahead of the session's own state.
    var tries = 0
    while !MacUnlock.screenLocked {
      tries += 1
      if tries > 10 { return }
      usleep(200_000)
    }
    while MacUnlock.screenLocked, let c = current() {
      // Nobody is at a dark screen: ask when it wakes.
      if CGDisplayIsAsleep(CGMainDisplayID()) != 0, !peekWake() {
        usleep(300_000)
        continue
      }
      _ = takeWake()
      switch ask(c) {
      case .password(let p):
        type(p)
        for _ in 0..<15 where MacUnlock.screenLocked { usleep(200_000) }
        if !MacUnlock.screenLocked { return }
      case .gone: continue
      case .no: break
      }
      // Declined, no answer, or it didn't open: again when someone comes
      // back to the Mac.
      let ended = Date()
      var wasIdle = false
      while MacUnlock.screenLocked {
        usleep(250_000)
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { break }
        if MacUnlock.idle > 5 { wasIdle = true }
        if wasIdle, MacUnlock.idle < 1, Date().timeIntervalSince(ended) > 5 { break }
        if peekWake() { break }
      }
    }
  }

  private func ask(_ c: Config) -> Answer {
    guard let rk = Data(base64Encoded: c.rk), let blob = Data(base64Encoded: c.pw) else {
      return .no
    }
    let s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard s >= 0 else { return .no }
    defer { close(s) }
    var yes: Int32 = 1
    setsockopt(s, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 0, tv_usec: 100_000)
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    let mine = P256.KeyAgreement.PrivateKey()
    let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    let n64 = nonce.base64EncodedString()
    let e64 = mine.publicKey.x963Representation.base64EncodedString()
    let mac = HMAC<SHA256>.authenticationCode(
      for: Data("unlock?|\(c.pc)|\(n64)|\(e64)".utf8), using: SymmetricKey(data: rk))
    guard
      let req = try? JSONSerialization.data(withJSONObject: [
        "t": "unlock?", "v": 1, "pc": c.pc, "name": c.name, "n": n64, "e": e64,
        "m": Data(mac).base64EncodedString(),
      ])
    else { return .no }

    let began = Date()
    var sentAt = Date.distantPast
    while Date().timeIntervalSince(began) < 90 {
      if !MacUnlock.screenLocked || CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return .gone }
      // Often at first: a phone waking from sleep may miss the first ones.
      if Date().timeIntervalSince(sentAt) > (Date().timeIntervalSince(began) < 15 ? 0.6 : 2.5) {
        sentAt = Date()
        for ip in c.phones + wokePhones() + ["255.255.255.255"] { send(s, req, ip) }
      }
      var buf = [UInt8](repeating: 0, count: 4096)
      let got = recv(s, &buf, buf.count, 0)
      guard got > 0,
        let a = (try? JSONSerialization.jsonObject(with: Data(buf[0..<got]))) as? [String: Any],
        a["t"] as? String == "unlock", a["n"] as? String == n64
      else { continue }
      if a["ok"] as? Bool == false { return .no }
      guard let pe = (a["e"] as? String).flatMap({ Data(base64Encoded: $0) }),
        let sealed = (a["c"] as? String).flatMap({ Data(base64Encoded: $0) }),
        let peer = try? P256.KeyAgreement.PublicKey(x963Representation: pe),
        let secret = try? mine.sharedSecretFromKeyAgreement(with: peer)
      else { continue }
      var material = secret.withUnsafeBytes { Data($0) }
      material.append(nonce)
      let key = SymmetricKey(data: Data(SHA256.hash(data: material)))
      guard let box = try? AES.GCM.SealedBox(combined: sealed),
        let k = try? AES.GCM.open(
          box, using: key, authenticating: Data("omnidrop-unlock|\(c.pc)|\(n64)".utf8))
      else { continue }  // not from the phone that holds the key
      guard let pwBox = try? AES.GCM.SealedBox(combined: blob),
        let pw = try? AES.GCM.open(
          pwBox, using: SymmetricKey(data: k), authenticating: Data("omnidrop-pw".utf8)),
        let text = String(data: pw, encoding: .utf8)
      else { return .no }
      return .password(text)
    }
    return .no
  }

  private func send(_ s: Int32, _ data: Data, _ ip: String) {
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = UInt16(47823).bigEndian
    guard inet_pton(AF_INET, ip, &a.sin_addr) == 1 else { return }
    data.withUnsafeBytes { b in
      withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          _ = sendto(
            s, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
      }
    }
  }

  /// Types [password] and Return into the lock screen. Never anywhere else:
  /// checked again before every event.
  private func type(_ password: String) {
    let src = CGEventSource(stateID: .hidSystemState)
    func press(_ code: CGKeyCode, _ chars: [UniChar]) -> Bool {
      for down in [true, false] {
        guard MacUnlock.screenLocked,
          let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
        else { return false }
        e.flags = []
        // Ours: OmniDrop's own key listener lets it pass, and never sends
        // it on to a computer this Mac happens to be controlling.
        e.setIntegerValueField(.eventSourceUserData, value: InputController.magic)
        if !chars.isEmpty {
          e.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars)
        }
        e.post(tap: .cghidEventTap)
        usleep(8_000)
      }
      return true
    }
    // Brings the password field up. (Not Escape: that turns the display off.)
    _ = press(51, [])  // Backspace
    usleep(600_000)
    for ch in password {
      if !press(0, Array(String(ch).utf16)) { return }
    }
    usleep(60_000)
    _ = press(36, [])  // Return
  }
}

/// Checks "unlock!" from a phone, as windows/runner/unlock_crypto.cpp
/// WakeGuard does: home network or Tailscale, within 30 s, each once, a few
/// times a minute, signed with rk.
struct WakeGuard {
  private var seen: [String] = []
  private var tries: [Double] = []
  private var accepted: [Double] = []

  static func allowed(_ ip: UInt32) -> Bool {
    func inNet(_ net: UInt32, _ bits: UInt32) -> Bool { ip >> (32 - bits) == net >> (32 - bits) }
    return inNet(0x0A00_0000, 8) || inNet(0xAC10_0000, 12) || inNet(0xC0A8_0000, 16)
      || inNet(0xA9FE_0000, 16) || inNet(0x6440_0000, 10)
  }

  mutating func accept(
    _ data: Data, pc: String, rk: Data, ip: UInt32, mono: Double, now: Double
  ) -> Bool {
    tries.removeAll { mono - $0 > 60 }
    accepted.removeAll { mono - $0 > 60 }
    guard WakeGuard.allowed(ip), tries.count < 30, accepted.count < 6 else { return false }
    tries.append(mono)
    guard data.count <= 1024,
      let m = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      m["t"] as? String == "unlock!", m["pc"] as? String == pc,
      let ts = m["ts"] as? String, ts.count <= 12, ts.allSatisfy(\.isNumber),
      let t = Double(ts), abs(t - now) <= 30,
      let n = m["n"] as? String, Data(base64Encoded: n)?.count == 16,
      !seen.contains(n),
      let mac = (m["m"] as? String).flatMap({ Data(base64Encoded: $0) }),
      HMAC<SHA256>.isValidAuthenticationCode(
        mac, authenticating: Data("unlock!|\(pc)|\(ts)|\(n)".utf8), using: SymmetricKey(data: rk))
    else { return false }
    seen.append(n)
    if seen.count > 64 { seen.removeFirst() }
    accepted.append(mono)
    return true
  }
}
