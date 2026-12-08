import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationWillFinishLaunching(_ notification: Notification) {
    Integration.shared.install()
  }

  override func applicationWillTerminate(_ notification: Notification) {
    Integration.shared.terminating()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}

/// Lets other apps on this Mac use OmniDrop: omnidrop:// links (with the
/// calling app's identity, so OmniDrop can ask the user once per app), the
/// Services menu "Skicka med OmniDrop", and distributed notifications about
/// devices and transfers (metadata only). The decisions are made in Dart
/// (lib/integration.dart); this only carries events both ways.
final class Integration: NSObject {
  static let shared = Integration()

  private var channel: FlutterMethodChannel?
  private var ready = false
  private var pending: [[String: Any]] = []

  /// Called once the Flutter engine exists.
  func attach(_ messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "omnidrop/integration", binaryMessenger: messenger)
    channel = ch
    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "ready":
        // Events that came before Dart listened (launched through a link).
        self.ready = true
        let queued = self.pending
        self.pending = []
        result(queued)
      case "allowed":
        // Some app may get notices: then "terminating" is posted at quit.
        self.postAllowed = args["on"] as? Bool ?? false
        result(true)
      case "post":
        guard let name = args["name"] as? String else { return result(false) }
        DistributedNotificationCenter.default().postNotificationName(
          NSNotification.Name(name), object: "se.omnidrop.omnidrop",
          userInfo: args["info"] as? [AnyHashable: Any], deliverImmediately: true)
        result(true)
      case "show":
        NSApp.activate(ignoringOtherApps: true)
        for w in NSApp.windows where w is MainFlutterWindow {
          if w.isMiniaturized { w.deminiaturize(nil) }
          w.makeKeyAndOrderFront(nil)
        }
        result(true)
      case "reveal":
        guard let p = args["path"] as? String, FileManager.default.fileExists(atPath: p) else {
          return result(false)
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
        result(true)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(devicesRequested(_:)),
      name: NSNotification.Name("se.omnidrop.devices.request"), object: nil,
      suspensionBehavior: .deliverImmediately)
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(stateRequested(_:)),
      name: NSNotification.Name("se.omnidrop.state.request"), object: nil,
      suspensionBehavior: .deliverImmediately)
  }

  /// Whether an app may get OmniDrop's notices (set from Dart).
  var postAllowed = false

  @objc private func devicesRequested(_ n: Notification) {
    if ready { channel?.invokeMethod("devicesRequest", arguments: nil) }
  }

  @objc private func stateRequested(_ n: Notification) {
    if ready { channel?.invokeMethod("stateRequest", arguments: nil) }
  }

  /// Quitting: apps showing OmniDrop's state can empty it right away.
  func terminating() {
    guard postAllowed else { return }
    DistributedNotificationCenter.default().postNotificationName(
      NSNotification.Name("se.omnidrop.terminating"), object: "se.omnidrop.omnidrop",
      userInfo: nil, deliverImmediately: true)
  }

  private func deliver(_ event: [String: Any]) {
    if ready, let ch = channel {
      ch.invokeMethod("event", arguments: event)
    } else if pending.count < 50 {
      pending.append(event)
    }
  }

  /// Registered before launch finishes, so a link that starts the app
  /// isn't lost.
  func install() {
    NSAppleEventManager.shared().setEventHandler(
      self, andSelector: #selector(handleURL(_:reply:)),
      forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    NSApp.servicesProvider = self
  }

  @objc private func handleURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
    guard let url = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue
    else { return }
    var e: [String: Any] = ["url": url]
    // Who sent it: the app's bundle id is what the user approves.
    if let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value,
      pid != ProcessInfo.processInfo.processIdentifier,
      let app = NSRunningApplication(processIdentifier: pid)
    {
      if let b = app.bundleIdentifier { e["bundleId"] = b }
      e["appName"] = app.localizedName ?? app.executableURL?.lastPathComponent ?? "pid \(pid)"
      if let p = app.bundleURL?.path ?? app.executableURL?.path { e["appPath"] = p }
    }
    deliver(e)
  }

  /// Services menu: "Skicka med OmniDrop" on files in Finder (the user
  /// chose it, so no approval; they pick the device in OmniDrop).
  @objc func sendWithOmniDrop(
    _ pboard: NSPasteboard, userData: String?,
    error: AutoreleasingUnsafeMutablePointer<NSString?>
  ) {
    let urls =
      pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
      as? [URL] ?? []
    if urls.isEmpty {
      error.pointee = "Inga filer att skicka." as NSString
      return
    }
    deliver(["service": urls.map { $0.path }])
  }
}
