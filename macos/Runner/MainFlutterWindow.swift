import ApplicationServices
import Cocoa
import FlutterMacOS
import ScreenCaptureKit
import ServiceManagement
import VideoToolbox

class MainFlutterWindow: NSWindow {
  private var input: InputController?
  private var windowChannel: FlutterMethodChannel?
  private var framBeforePip: NSRect?

  /// Picture-in-picture: a small always-on-top window in the corner.
  private func setPip(_ on: Bool) {
    if on {
      if framBeforePip == nil { framBeforePip = frame }
      level = .floating
      collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
      let vf = (screen ?? NSScreen.main)?.visibleFrame ?? frame
      let w: CGFloat = 480, h: CGFloat = 300
      setFrame(NSRect(x: vf.maxX - w - 16, y: vf.minY + 16, width: w, height: h), display: true, animate: true)
    } else {
      level = .normal
      collectionBehavior.remove(.canJoinAllSpaces)
      if let f = framBeforePip { setFrame(f, display: true, animate: true) }
      framBeforePip = nil
    }
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let messenger = flutterViewController.engine.binaryMessenger
    Integration.shared.attach(messenger)

    // Gives Dart the file paths copied in Finder (⌘C). Flutter's own
    // Clipboard API only exposes text, which for Finder is just the names.
    let channel = FlutterMethodChannel(
      name: "omnidrop/clipboard",
      binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "filePaths" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let urls =
        NSPasteboard.general.readObjects(
          forClasses: [NSURL.self],
          options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
      result(urls.map { $0.path })
    }

    let win = FlutterMethodChannel(name: "omnidrop/window", binaryMessenger: messenger)
    win.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      let on = (call.arguments as? [String: Any])?["on"] as? Bool ?? false
      switch call.method {
      case "pip":
        self.setPip(on)
        result(nil)
      case "fullscreen":
        if on != self.styleMask.contains(.fullScreen) { self.toggleFullScreen(nil) }
        result(nil)
      case "loginItem":
        if #available(macOS 13.0, *) {
          result(SMAppService.mainApp.status == .enabled)
        } else {
          result(false)
        }
      case "setLoginItem":
        if #available(macOS 13.0, *) {
          do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            result(nil)
          } catch {
            result(error.localizedDescription)
          }
        } else {
          result("Kräver macOS 13")
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    windowChannel = win

    input = InputController(
      channel: FlutterMethodChannel(name: "omnidrop/input", binaryMessenger: messenger))

    super.awakeFromNib()
  }
}

// Private but long-stable CoreGraphics call that lets a background app hide
// the cursor (used by every Mac "share mouse" tool).
typealias CGSConnectionID = Int32
@_silgen_name("_CGSDefaultConnection")
func _CGSDefaultConnection() -> CGSConnectionID
@_silgen_name("CGSSetConnectionProperty")
func CGSSetConnectionProperty(
  _ cid: CGSConnectionID, _ target: CGSConnectionID, _ key: CFString, _ value: CFTypeRef
) -> CGError

/// Captures the local mouse/keyboard when the cursor leaves the screen
/// towards the other computer, and injects input coming from it.
/// The window number of an Accessibility window element (private API,
/// stable for years; used by every window manager).
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ wid: UnsafeMutablePointer<CGWindowID>)
  -> AXError

final class InputController {
  static let magic: Int64 = 0x4F4D_4E49  // marks events we posted ourselves

  private let channel: FlutterMethodChannel
  private var tap: CFMachPort?
  /// The other computer's desktop placed on ours (nil = don't cross).
  /// The other computers' desktops placed on ours (empty = disarmed).
  private var peerRects: [CGRect] = []

  // Stand-in display for the other computer (System Settings → Displays).
  private var virtualDisplays: [CGVirtualDisplay] = []
  private var virtualIDs: [CGDirectDisplayID] = []
  /// Extended screens: real extra displays, each shown on another device
  /// (keyed by that device's id).
  private var extDisplays: [String: CGVirtualDisplay] = [:]
  private var extSerial: UInt32 = 0
  /// Extra screens with a place of their own (remembered or dragged there).
  private var extPlaced = Set<CGDirectDisplayID>()
  /// When this Mac's own mouse last moved its own cursor.
  private var ownMoveAt: TimeInterval = 0
  /// Windows found through Accessibility before. macOS leaves windows out of
  /// an app's list now and then (on another space, or a busy app).
  private var axKnown: [Int: AXUIElement] = [:]
  private var axNote = ""
  private var remote = false
  private var cursorHidden = false
  /// The event tap runs on a thread of its own: every mouse move and key of
  /// this whole Mac waits for its answer, and the main thread also does the
  /// app's drawing, encryption and slow calls into other apps. Guards what
  /// the two share; never held while waiting for anything slow.
  private let mu = NSRecursiveLock()
  private var gate = EdgeGate()
  private var injGate = EdgeGate()
  /// The window under the cursor when the button went down (a drag of it
  /// towards another computer needs that computer's stand-in display).
  private var pressed: (id: Int, rect: CGRect)?
  private var pressedAt = CGPoint.zero
  private var standInAskedAt: TimeInterval = 0
  private var escTimes: [TimeInterval] = []
  private var pendingDX = 0.0
  private var pendingDY = 0.0
  private var moveScheduled = false

  // Injection state.
  private let source = CGEventSource(stateID: .hidSystemState)
  private var heldButtons = Set<Int>()
  /// Keys/buttons held when control went to the other computer: their
  /// release belongs to this Mac, or they would stay stuck here.
  private var localKeys = Set<Int>()
  private var localButtons = Set<Int>()
  /// Where our injected moves put the cursor. CGEvent(source:nil).location
  /// lags behind posted events, so reading it per move loses motion.
  private var injPos: CGPoint?
  /// A drag went onto a stand-in display (see handle).
  private var draggedOver = false
  /// The same for a cursor we drive for another computer.
  private var injDraggedOver = false
  /// Other computers' windows shown here.
  fileprivate var proxies: [String: ProxyWindow] = [:]
  private var injTime: TimeInterval = 0
  private var modFlags: CGEventFlags = []
  private var lastDown: (button: Int, time: TimeInterval, count: Int64, loc: CGPoint)?
  private var wheelRestX = 0.0
  private var wheelRestY = 0.0

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    MacUnlock.shared.start()
    // Questions to other apps wait for their answer, by default for many
    // seconds if one hangs: everything here, the links too, would stop.
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      let a = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "hasPermission":
        result(AXIsProcessTrusted())
      case "requestPermission":
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        if let url = URL(
          string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        {
          NSWorkspace.shared.open(url)
        }
        result(nil)
      case "start":
        result(self.start())
      case "screens":
        result(self.displays().map { [$0.minX, $0.minY, $0.width, $0.height] })
      case "monitors":
        result([])
      case "placeVirtual":
        let origins = a["origins"] as? [[Double]] ?? []
        if !self.virtualIDs.isEmpty {
          let real = self.localDisplays()
          var moves: [(CGDirectDisplayID, CGRect)] = []
          for (id, o) in zip(self.virtualIDs, origins) where o.count == 2 {
            guard o[0].isFinite, o[1].isFinite, abs(o[0]) < 1e6, abs(o[1]) < 1e6 else { continue }
            let b = CGDisplayBounds(id)
            let want = CGRect(x: o[0].rounded(), y: o[1].rounded(), width: b.width, height: b.height)
            // Never on top of a real screen (that could make it the main one).
            if real.contains(where: { $0.insetBy(dx: 1, dy: 1).intersects(want) }) { continue }
            if want.origin != b.origin { moves.append((id, want)) }
          }
          // Nothing to move: don't reconfigure (that alone notifies Dart,
          // which would answer with another placement).
          var cfg: CGDisplayConfigRef?
          if !moves.isEmpty, CGBeginDisplayConfiguration(&cfg) == .success {
            for (id, want) in moves {
              CGConfigureDisplayOrigin(cfg, id, Int32(want.minX), Int32(want.minY))
            }
            CGCompleteDisplayConfiguration(cfg, .permanently)
            self.ensureRealMain()
          }
        }
        result(nil)
      case "debug":
        result([
          "trusted": AXIsProcessTrusted(),
          "tapInstalled": self.tap != nil,
          "tapEnabled": self.tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false,
          "peerRects": self.peerRects.map { [$0.minX, $0.minY, $0.width, $0.height] },
          "remote": self.remote,
          "virtualIDs": self.virtualIDs.map { Int($0) },
          "displays": self.displays().map { [$0.minX, $0.minY, $0.width, $0.height] },
          "cursor": { let p = CGEvent(source: nil)?.location ?? .zero; return [p.x, p.y] }(),
        ])
      case "virtualScreens":
        result(
          self.virtualIDs.map {
            let r = CGDisplayBounds($0)
            return [r.minX, r.minY, r.width, r.height]
          })
      case "setVirtual":
        result(
          self.setVirtual(
            enable: a["enable"] as? Bool ?? false,
            sizes: a["sizes"] as? [[Double]] ?? [],
            name: a["name"] as? String ?? "OmniDrop"))
      case "arm":
        let rects: [CGRect] = ((a["rects"] as? [[Double]]) ?? []).compactMap {
          $0.count == 4 && $0[2] > 0 && $0[3] > 0
            ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : nil
        }
        self.locked { self.peerRects = rects }
        result(nil)
      case "unitScale":
        result(1.0)
      case "stopRemote":
        self.stopRemote(at: CGPoint(x: a["x"] as? Double ?? 0, y: a["y"] as? Double ?? 0))
        result(nil)
      case "startCapture":
        self.startCapture(
          maxWidth: a["maxWidth"] as? Int ?? 1600, fps: a["fps"] as? Int ?? 20,
          ext: a["ext"] as? String, result: result)
      case "extendStart":
        result(
          self.extendStart(
            id: a["id"] as? String ?? "", w: a["w"] as? Int ?? 0, h: a["h"] as? Int ?? 0,
            dpr: a["dpr"] as? Double ?? 1, name: a["name"] as? String ?? "OmniDrop"))
      case "extendStop":
        self.extendStop(id: a["id"] as? String ?? "")
        result(nil)
      case "stopCapture":
        self.stopCapture(key: a["ext"] as? String ?? "desk")
        result(nil)
      case "captureControl":
        if #available(macOS 12.3, *), let s = self.streamers[a["key"] as? String ?? "desk"] as? ScreenStreamer {
          if a["keyFrame"] as? Bool == true { s.requestKeyFrame() }
          if let q = a["quality"] as? Double { s.setQuality(q) }
          if a["ack"] as? Bool == true { s.ack() }
        }
        result(nil)
      case "pointTo":
        result(
          self.injectPoint(
            CGPoint(x: a["x"] as? Double ?? 0, y: a["y"] as? Double ?? 0),
            anywhere: a["any"] as? Bool ?? false, window: a["win"] as? Bool ?? false))
      case "pointBy":
        self.injectPointBy(
          dx: a["dx"] as? Double ?? 0, dy: a["dy"] as? Double ?? 0,
          ext: a["ext"] as? String ?? "", home: a["home"] as? Bool ?? false)
        result(nil)
      case "placeExtended":
        if let d = self.extDisplays[a["id"] as? String ?? ""] {
          self.extPlaced.insert(d.displayID)  // no longer put below by itself
          self.place(
            d.displayID, at: CGPoint(x: a["x"] as? Double ?? 0, y: a["y"] as? Double ?? 0))
          self.emit(["t": "screens"])
        }
        result(nil)
      case "unlockCheck":
        // Can take a moment (a wrong one is answered slowly).
        let pw = a["password"] as? String ?? ""
        DispatchQueue.global().async {
          let ok = MacUnlock.check(password: pw)
          DispatchQueue.main.async { result(ok) }
        }
      case "unlockConfigure":
        result(MacUnlock.shared.configure(a["config"] as? String ?? ""))
      case "unlockPhones":
        MacUnlock.shared.setPhones(a["phones"] as? [String] ?? [])
        result(nil)
      case "unlockRemove":
        MacUnlock.shared.remove()
        result(nil)
      case "lockScreen":
        result(Self.lockScreen())
      case "idleSeconds":
        // kCGAnyInputEventType
        result(CGEventSource.secondsSinceLastEventType(
          .hidSystemState, eventType: CGEventType(rawValue: ~0)!))
      case "standInWindows":
        result(self.standInWindows())
      case "videoCodecs":
        result(["h264"])
      case "startWindowCapture":
        self.startWindowCapture(
          id: a["id"] as? Int ?? 0, maxWidth: a["maxWidth"] as? Int ?? 4096,
          codec: a["codec"] as? String, density: a["density"] as? Double ?? 2, result: result)
      case "moveWindow":
        let size: CGSize? = {
          guard let w = a["w"] as? Double, let h = a["h"] as? Double, w >= 40, h >= 40
          else { return nil }
          return CGSize(width: w, height: h)
        }()
        result(self.moveWindow(
          id: a["id"] as? Int ?? 0,
          to: CGPoint(x: a["x"] as? Double ?? 0, y: a["y"] as? Double ?? 0), size: size))
      case "bringBackWindow":
        self.bringBackWindow(id: a["id"] as? Int ?? 0)
        result(nil)
      case "windowState":
        result(self.windowState(id: a["id"] as? Int ?? 0))
      case "windowAct":
        self.windowAct(id: a["id"] as? Int ?? 0, act: a["act"] as? String ?? "")
        result(nil)
      case "windowButton":
        result(self.windowButton(id: a["id"] as? Int ?? 0))
      case "proxyAct":
        self.proxies[a["key"] as? String ?? ""]?.act(a["act"] as? String ?? "")
        result(nil)
      case "focusWindow":
        self.focusWindow(id: a["id"] as? Int ?? 0)
        result(nil)
      case "stopWindowCapture":
        self.stopCapture(key: "w\(a["id"] as? Int ?? 0)")
        result(nil)
      case "proxyShow":
        let r = ((a["rect"] as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
        if r.count == 4 {
          self.proxyShow(
            key: a["key"] as? String ?? "", rect: CGRect(x: r[0], y: r[1], width: r[2], height: r[3]),
            title: a["title"] as? String ?? "")
        }
        result(nil)
      case "proxyFrame":
        if let d = a["data"] as? FlutterStandardTypedData {
          let p = self.proxies[a["key"] as? String ?? ""]
          if a["codec"] as? String == "h264" {
            p?.showVideo(d.data)
          } else {
            p?.show(jpeg: d.data, patch: a["patch"] as? [Int], size: a["size"] as? [Int])
          }
        }
        result(nil)
      case "proxyClose":
        self.proxies.removeValue(forKey: a["key"] as? String ?? "")?.close()
        result(nil)
      case "warpTo":
        self.mu.lock()
        defer { self.mu.unlock() }
        let p = self.inside(CGPoint(x: a["x"] as? Double ?? 0, y: a["y"] as? Double ?? 0))
        CGWarpMouseCursorPosition(p)
        CGAssociateMouseAndMouseCursorPosition(1)  // no 250 ms freeze after the warp
        self.injPos = p
        self.injTime = ProcessInfo.processInfo.systemUptime
        self.post(self.mouseEvent(type: .mouseMoved, at: p, button: .left))
        result(nil)
      case "move":
        self.injectMove(dx: a["dx"] as? Double ?? 0, dy: a["dy"] as? Double ?? 0)
        result(nil)
      case "button":
        self.injectButton(a["b"] as? Int ?? 0, down: a["d"] as? Bool ?? false)
        result(nil)
      case "wheel":
        self.injectWheel(dx: a["dx"] as? Double ?? 0, dy: a["dy"] as? Double ?? 0)
        result(nil)
      case "key":
        self.injectKey(a["code"] as? Int ?? -1, down: a["d"] as? Bool ?? false)
        result(nil)
      case "typeText":
        // As text, whatever the keyboard layout (in short pieces: an event
        // carries at most about 20 characters).
        let text = Array((a["text"] as? String ?? "").utf16)
        var i = 0
        while i < text.count {
          let part = Array(text[i..<min(i + 16, text.count)])
          for down in [true, false] {
            if let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down) {
              e.keyboardSetUnicodeString(stringLength: part.count, unicodeString: part)
              e.setIntegerValueField(.eventSourceUserData, value: InputController.magic)
              e.post(tap: .cghidEventTap)
            }
          }
          i += 16
        }
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      self?.ensureRealMain()
      self?.emit(["t": "screens"])
    }
  }

  private func emit(_ e: [String: Any]) {
    if Thread.isMainThread {
      channel.invokeMethod("event", arguments: e)
    } else {
      DispatchQueue.main.async { [weak self] in
        self?.channel.invokeMethod("event", arguments: e)
      }
    }
  }

  private func locked<T>(_ f: () -> T) -> T {
    mu.lock()
    defer { mu.unlock() }
    return f()
  }

  // MARK: - Dragging windows over

  /// The topmost ordinary window at [p].
  private static func windowAt(_ p: CGPoint) -> (id: Int, rect: CGRect)? {
    let list = CGWindowListCopyWindowInfo(
      [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    for w in list ?? [] {
      guard (w[kCGWindowLayer as String] as? Int) == 0,
        let num = w[kCGWindowNumber as String] as? Int,
        let bd = w[kCGWindowBounds as String] as? NSDictionary,
        let r = CGRect(dictionaryRepresentation: bd as CFDictionary), r.contains(p)
      else { continue }
      return (num, r)
    }
    return nil
  }

  private func notePressed(at p: CGPoint) {
    locked {
      pressed = nil
      pressedAt = p
    }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let w = Self.windowAt(p)
      self?.locked { self?.pressed = w }
    }
  }

  /// Dragging against the edge towards another computer: if it is a window
  /// (not a text selection or a slider), ask for the stand-in displays it
  /// can go on to.
  private func askStandIn() {
    let now = ProcessInfo.processInfo.systemUptime
    let w: (id: Int, rect: CGRect)? = locked {
      guard now - standInAskedAt > 0.5 else { return nil }
      standInAskedAt = now
      return pressed
    }
    guard let w = w else { return }
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      guard
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(w.id))
          as? [[String: Any]],
        let bd = info.first?[kCGWindowBounds as String] as? NSDictionary,
        let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
        hypot(r.minX - w.rect.minX, r.minY - w.rect.minY) > 4
      else { return }
      self?.emit(["t": "standin"])
    }
  }

  // MARK: - Capture

  private func start() -> Bool {
    if tap != nil { return true }
    guard AXIsProcessTrusted() else { return false }
    let types: [CGEventType] = [
      .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
      .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged,
      .otherMouseDragged, .scrollWheel, .keyDown, .keyUp, .flagsChanged,
    ]
    var mask: CGEventMask = 0
    for t in types { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }
    guard
      let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
        eventsOfInterest: mask,
        callback: { _, type, event, refcon in
          let me = Unmanaged<InputController>.fromOpaque(refcon!).takeUnretainedValue()
          return me.handle(type: type, event: event)
        },
        userInfo: Unmanaged.passUnretained(self).toOpaque())
    else { return false }
    self.tap = tap
    let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
    let t = Thread {
      CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
      CGEvent.tapEnable(tap: tap, enable: true)
      CFRunLoopRun()
    }
    t.name = "omnidrop.input"
    t.qualityOfService = .userInteractive
    t.start()
    let cid = _CGSDefaultConnection()
    _ = CGSSetConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    return true
  }

  private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
    mu.lock()
    defer { mu.unlock() }
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
      if let tap = tap { CGEvent.tapEnable(tap: tap, enable: true) }
      return Unmanaged.passUnretained(event)
    }
    if event.getIntegerValueField(.eventSourceUserData) == Self.magic {
      return Unmanaged.passUnretained(event)
    }
    let isMove =
      type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged
      || type == .otherMouseDragged
    let dx = event.getDoubleValueField(.mouseEventDeltaX)
    let dy = event.getDoubleValueField(.mouseEventDeltaY)

    if !remote {
      // Someone moved this Mac's own mouse: our tracked position is stale.
      if isMove {
        injPos = nil
        ownMoveAt = ProcessInfo.processInfo.systemUptime
      }
      // The cursor never stays on the stand-in display: entering it means
      // crossing to the other computer, otherwise it is pushed back.
      // Dragging (a window) onto the other computer's stand-in display:
      // let it go there – the window then shows on that computer. When
      // the button is released the cursor follows it over.
      let onStandIn = virtualIDs.contains(where: { CGDisplayBounds($0).contains(event.location) })
      if type == .leftMouseDragged, !peerRects.isEmpty {
        let ahead = CGPoint(x: event.location.x + dx, y: event.location.y + dy)
        if onStandIn || virtualIDs.contains(where: { CGDisplayBounds($0).contains(ahead) }) {
          draggedOver = true
          askStandIn()  // keeps them while dragging there
          return Unmanaged.passUnretained(event)
        }
      }
      if type == .leftMouseUp, draggedOver {
        draggedOver = false
        if onStandIn {
          let at = event.location
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self, !self.remote else { return }
            // Only follow a window that was really dropped there (not a
            // text selection or slider drag): else come back to our screens.
            if self.standInWindows().isEmpty && !self.proxyOnStandIn() {
              CGWarpMouseCursorPosition(self.inside(at))
              CGAssociateMouseAndMouseCursorPosition(1)
              return
            }
            self.enterRemote()
            self.emit(["t": "edge", "x": at.x, "y": at.y, "src": "local"])
          }
        }
        return Unmanaged.passUnretained(event)
      }
      if type == .leftMouseDown {
        draggedOver = false
        if !peerRects.isEmpty { notePressed(at: event.location) }
      }
      if isMove, onStandIn {
        let at = event.location
        // Already there before this move: left there by the other computer
        // (it used a window here), not a crossing. A nudge of our own mouse
        // must not take over the other computer: back onto our screens.
        let before = CGPoint(x: at.x - dx, y: at.y - dy)
        if virtualIDs.contains(where: { CGDisplayBounds($0).contains(before) }) {
          CGWarpMouseCursorPosition(inside(at))
          CGAssociateMouseAndMouseCursorPosition(1)
          return nil
        }
        let edge = clampToScreens(at)
        if type == .mouseMoved, let q = edgePush(at: edge, dx: dx, dy: dy),
          gate.push(dx: dx, dy: dy)
        {
          enterRemote()
          emit(["t": "edge", "x": q.x, "y": q.y, "src": "local"])
        } else {
          CGWarpMouseCursorPosition(clampToScreens(at))
          CGAssociateMouseAndMouseCursorPosition(1)
        }
        return nil
      }
      if isMove, !peerRects.isEmpty, let q = edgePush(at: event.location, dx: dx, dy: dy) {
        // Something is being dragged: it stays here, unless it is a window
        // (then the stand-in display it can go on to is put there).
        if type != .mouseMoved {
          if type == .leftMouseDragged { askStandIn() }
          return Unmanaged.passUnretained(event)
        }
        // Touching the edge is not enough: the menu bar, scroll bars and
        // the Dock are there. Crossing takes a push.
        guard gate.push(dx: dx, dy: dy) else { return Unmanaged.passUnretained(event) }
        enterRemote()
        emit(["t": "edge", "x": q.x, "y": q.y, "src": "local"])
        return nil
      }
      return Unmanaged.passUnretained(event)
    }

    // Controlling the other computer: swallow everything and forward it.
    switch type {
    case _ where isMove:
      pendingDX += dx
      pendingDY += dy
      if !moveScheduled {
        moveScheduled = true
        DispatchQueue.main.async { [weak self] in self?.flushMove() }
      }
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown,
      .otherMouseUp:
      flushMove()
      let b = Int(event.getIntegerValueField(.mouseEventButtonNumber))
      let down = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
      if !down && localButtons.remove(b) != nil { return Unmanaged.passUnretained(event) }
      emit(["t": "btn", "b": b, "d": down])
    case .scrollWheel:
      flushMove()
      emit([
        "t": "wheel",
        "dx": event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
        "dy": event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1),
      ])
    case .keyDown, .keyUp:
      let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
      if localKeys.contains(code) {
        // Held since before crossing: drop its auto-repeat, keep its release.
        if type == .keyUp {
          localKeys.remove(code)
          return Unmanaged.passUnretained(event)
        }
        return nil
      }
      if type == .keyDown && code == 0x35 && checkEscapeHatch() { return nil }
      emit(["t": "key", "code": code, "d": type == .keyDown])
    case .flagsChanged:
      let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
      if code == 0x39 {  // Caps Lock toggles: send a full press.
        emit(["t": "key", "code": code, "d": true])
        emit(["t": "key", "code": code, "d": false])
      } else if let bit = Self.deviceFlag[code] {
        emit(["t": "key", "code": code, "d": (event.flags.rawValue & bit) != 0])
      }
    default:
      break
    }
    return nil
  }

  // Left/right specific modifier bits (NX_DEVICE*KEYMASK).
  private static let deviceFlag: [Int: UInt64] = [
    0x3B: 0x01, 0x3E: 0x2000, 0x38: 0x02, 0x3C: 0x04,
    0x3A: 0x20, 0x3D: 0x40, 0x37: 0x08, 0x36: 0x10,
  ]

  private func flushMove() {
    mu.lock()
    defer { mu.unlock() }
    moveScheduled = false
    if pendingDX == 0 && pendingDY == 0 { return }
    emit(["t": "move", "dx": pendingDX, "dy": pendingDY])
    pendingDX = 0
    pendingDY = 0
  }

  /// Escape three times within a second always gives the mouse back.
  private func checkEscapeHatch() -> Bool {
    let now = ProcessInfo.processInfo.systemUptime
    escTimes = escTimes.filter { now - $0 < 1.0 } + [now]
    guard escTimes.count >= 3 else { return false }
    escTimes = []
    stopRemote(at: CGEvent(source: nil)?.location ?? .zero)
    emit(["t": "exit"])
    return true
  }

  private func enterRemote() {
    mu.lock()
    defer { mu.unlock() }
    localButtons = Set((0..<5).filter {
      CGEventSource.buttonState(.hidSystemState, button: CGMouseButton(rawValue: UInt32($0))!)
    })
    // Modifiers come back right by themselves (every event carries the flags).
    localKeys = Set((0..<128).filter {
      Self.deviceFlag[$0] == nil && $0 != 0x39
        && CGEventSource.keyState(.hidSystemState, key: CGKeyCode($0))
    })
    remote = true
    draggedOver = false
    pendingDX = 0
    pendingDY = 0
    CGAssociateMouseAndMouseCursorPosition(0)
    if !cursorHidden {
      CGDisplayHideCursor(CGMainDisplayID())
      cursorHidden = true
    }
  }

  private func stopRemote(at p: CGPoint) {
    mu.lock()
    defer { mu.unlock() }
    remote = false
    draggedOver = false
    flushMove()
    CGWarpMouseCursorPosition(inside(p))
    CGAssociateMouseAndMouseCursorPosition(1)
    if cursorHidden {
      CGDisplayShowCursor(CGMainDisplayID())
      cursorHidden = false
    }
  }

  // MARK: - Geometry

  private func displays() -> [CGRect] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    // Our own screens only: not the stand-ins for other computers, and not
    // extra screens shown on phones (they are ordinary displays to macOS,
    // but must not shift how the computers are placed around us).
    let extIDs = Set(extDisplays.values.map { $0.displayID })
    return ids.prefix(Int(n)).filter { !virtualIDs.contains($0) && !extIDs.contains($0) }
      .map { CGDisplayBounds($0) }
  }

  // MARK: - Virtual display

  /// The main display (menu bar, Dock, new windows) is whichever sits at
  /// (0,0). A virtual display must never be it – otherwise the cursor and
  /// menu bar end up on an invisible screen. Shift everything so a real
  /// screen is at (0,0) again.
  private func ensureRealMain() {
    let standIns = virtualIDs + extDisplays.values.map { $0.displayID }
    guard standIns.contains(CGMainDisplayID()) else { return }
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    let all = Array(ids.prefix(Int(n)))
    guard let real = all.first(where: { CGDisplayIsBuiltin($0) != 0 && !standIns.contains($0) })
      ?? all.first(where: { !standIns.contains($0) })
    else { return }
    let shift = CGDisplayBounds(real).origin
    var cfg: CGDisplayConfigRef?
    CGBeginDisplayConfiguration(&cfg)
    for id in all {
      let o = CGDisplayBounds(id).origin
      CGConfigureDisplayOrigin(cfg, id, Int32(o.x - shift.x), Int32(o.y - shift.y))
    }
    CGCompleteDisplayConfiguration(cfg, .permanently)
  }

  /// One virtual display per screen of the other computer.
  private func setVirtual(enable: Bool, sizes: [[Double]], name: String) -> Bool {
    locked { virtualIDs = [] }
    virtualDisplays = []  // releasing them removes the displays
    guard enable else {
      emit(["t": "screens"])
      return true
    }
    for (i, s) in sizes.enumerated()
    where s.count == 2 && s[0].isFinite && s[1].isFinite && s[0] >= 64 && s[1] >= 64
      && s[0] <= 16384 && s[1] <= 16384
    {
      let w = Int(s[0]), h = Int(s[1])
      let desc = CGVirtualDisplayDescriptor()
      desc.queue = DispatchQueue.main
      desc.name = sizes.count > 1 ? "\(name) (\(i + 1))" : name
      // Retina (twice the pixels, same size in points): windows dragged
      // over are drawn at 2x, so their text is as crisp on the other
      // computer as its own (macOS text at 1x looks soft next to Windows').
      desc.maxPixelsWide = UInt32(w * 2)
      desc.maxPixelsHigh = UInt32(h * 2)
      // ~96 dpi so macOS draws it at a sensible size in Settings.
      desc.sizeInMillimeters = CGSize(width: Double(w) * 0.2646, height: Double(h) * 0.2646)
      desc.vendorID = 0x4F44
      desc.productID = 0x4D44
      desc.serialNum = UInt32(i + 1)
      desc.terminationHandler = { _, _ in }
      let settings = CGVirtualDisplaySettings()
      settings.hiDPI = 1
      settings.modes = [
        CGVirtualDisplayMode(width: UInt32(w * 2), height: UInt32(h * 2), refreshRate: 30),
        CGVirtualDisplayMode(width: UInt32(w), height: UInt32(h), refreshRate: 30),
      ]
      guard let d = CGVirtualDisplay(descriptor: desc), d.apply(settings) else { continue }
      virtualDisplays.append(d)
      locked { virtualIDs.append(d.displayID) }

    }
    ensureRealMain()
    // The sharp mode (all the pixels, drawn at half size) can only be set
    // once the display is up: a moment later, then windows shown on the
    // other computer are captured again at the new sharpness.
    for delay in [0.3, 1.0, 2.5] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        self?.sharpenStandIns()
      }
    }
    keepUnderCursor(30)
    return !virtualIDs.isEmpty
  }

  /// New displays in the middle of a drag: macOS moves the dragged window
  /// back onto the screen it was on, away from the cursor. Put it back
  /// under the cursor for as long as the displays settle.
  private func keepUnderCursor(_ times: Int) {
    guard times > 0, let (w, at) = locked({ pressed.map { ($0, pressedAt) } }),
      heldButtons.contains(0)
        || CGEventSource.buttonState(.hidSystemState, button: .left)
        || CGEventSource.buttonState(.combinedSessionState, button: .left)
    else { return }
    if let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(w.id))
      as? [[String: Any]],
      let bd = info.first?[kCGWindowBounds as String] as? NSDictionary,
      let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
      let c = CGEvent(source: nil)?.location
    {
      let want = CGPoint(x: c.x + w.rect.minX - at.x, y: c.y + w.rect.minY - at.y)
      let moved = hypot(r.minX - w.rect.minX, r.minY - w.rect.minY) > 4
      if moved, hypot(r.minX - want.x, r.minY - want.y) > 60,
        let (ax, _) = axWindow(id: w.id)
      {
        var p = want
        if let v = AXValueCreate(.cgPoint, &p) {
          AXUIElementSetAttributeValue(ax, kAXPositionAttribute as CFString, v)
        }
      }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
      self?.keepUnderCursor(times - 1)
    }
  }

  private func sharpenStandIns() {
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    var changed = false
    for id in virtualIDs {
      let b = CGDisplayBounds(id)
      guard let cur = CGDisplayCopyDisplayMode(id), cur.pixelWidth < Int(b.width) * 2,
        let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode],
        let m = modes.first(where: {
          $0.width == Int(b.width) && $0.height == Int(b.height)
            && $0.pixelWidth == Int(b.width) * 2
        }),
        CGDisplaySetDisplayMode(id, m, nil) == .success
      else { continue }
      changed = true
    }
    if changed {
      for key in streamers.keys where key.hasPrefix("w") {
        emit(["t": "captureStopped", "id": key])
      }
    }
  }

  /// Extended screen: an extra display the size of the other device's
  /// screen ([w]×[h] pixels). Sharp (HiDPI) on phones and retina screens.
  private func extendStart(id: String, w: Int, h: Int, dpr: Double, name: String) -> String? {
    extendStop(id: id)
    guard w >= 200, h >= 200, w <= 16384, h <= 16384, dpr.isFinite else {
      return "Ogiltig skärmstorlek"
    }
    let hiDPI = dpr >= 1.5
    let pw = w & ~1, ph = h & ~1
    let lw = hiDPI ? (pw / 2) & ~1 : pw, lh = hiDPI ? (ph / 2) & ~1 : ph
    let desc = CGVirtualDisplayDescriptor()
    desc.queue = DispatchQueue.main
    desc.name = name
    desc.maxPixelsWide = UInt32(pw)
    desc.maxPixelsHigh = UInt32(ph)
    desc.sizeInMillimeters = CGSize(width: Double(lw) * 0.2646, height: Double(lh) * 0.2646)
    desc.vendorID = 0x4F44
    desc.productID = 0x4D45
    extSerial += 1
    desc.serialNum = extSerial
    desc.terminationHandler = { _, _ in }
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = hiDPI ? 1 : 0
    settings.modes = [
      CGVirtualDisplayMode(width: UInt32(pw), height: UInt32(ph), refreshRate: 60)
    ] + (hiDPI ? [CGVirtualDisplayMode(width: UInt32(lw), height: UInt32(lh), refreshRate: 60)] : [])
    guard let d = CGVirtualDisplay(descriptor: desc), d.apply(settings) else {
      return "macOS kunde inte skapa en extra skärm"
    }
    locked { extDisplays[id] = d }
    let extID = d.displayID
    // Pick the sharp mode: all the pixels, drawn at half size.
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    if let modes = CGDisplayCopyAllDisplayModes(extID, opts) as? [CGDisplayMode] {
      let best = modes.first { $0.pixelWidth == pw && $0.width == lw }
        ?? modes.first { $0.width == lw && $0.height == lh }
      if let m = best { CGDisplaySetDisplayMode(extID, m, nil) }
    }
    // A display that was just created can't be moved right away.
    for delay in [0.0, 0.5, 1.5] {
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
        guard let self = self, self.extDisplays[id]?.displayID == extID else { return }
        if !self.extPlaced.contains(extID) { self.placeBelow(extID) }
        self.ensureRealMain()
      }
    }
    ensureRealMain()
    emit(["t": "screens"])
    return nil
  }

  /// macOS puts a new display at the side, often where the stand-ins for
  /// the other computers are. Put an extra screen below ours instead
  /// (under earlier extra screens); the user can move it in Settings.
  private func placeBelow(_ id: CGDirectDisplayID) {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    let others = ids.prefix(Int(n)).filter { $0 != id && !virtualIDs.contains($0) }
      .map { CGDisplayBounds($0) }
    let all = others.reduce(CGRect.null) { $0.union($1) }
    let main = CGDisplayBounds(CGMainDisplayID())
    let me = CGDisplayBounds(id)
    // Below, above, right, left of everything we have: the first side where
    // no other computer is placed and no stand-in display stands (else the
    // mouse would go to the phone instead of that computer).
    let blocked = peerRects + virtualIDs.map { CGDisplayBounds($0) }
    let candidates = [
      CGPoint(x: (main.midX - me.width / 2).rounded(), y: all.maxY),
      CGPoint(x: (main.midX - me.width / 2).rounded(), y: all.minY - me.height),
      CGPoint(x: all.maxX, y: (main.midY - me.height / 2).rounded()),
      CGPoint(x: all.minX - me.width, y: (main.midY - me.height / 2).rounded()),
    ]
    let want = candidates.first { o in
      let r = CGRect(origin: o, size: me.size).insetBy(dx: 1, dy: 1)
      return !blocked.contains { $0.intersects(r) }
    } ?? candidates[0]
    place(id, at: want)
  }

  private func place(_ id: CGDirectDisplayID, at want: CGPoint) {
    if CGDisplayBounds(id).origin == want { return }
    var cfg: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
    CGConfigureDisplayOrigin(cfg, id, Int32(want.x), Int32(want.y))
    CGCompleteDisplayConfiguration(cfg, .forSession)
  }

  private func extendStop(id: String) {
    stopCapture(key: id)
    guard locked({ extDisplays.removeValue(forKey: id) }) != nil else { return }  // releasing removes it
    emit(["t": "screens"])
  }

  private func desktop() -> CGRect {
    displays().reduce(CGRect.null) { $0.union($1) }
  }

  /// Where the cursor may be on this Mac: our screens plus extra screens
  /// shown on phones (not the stand-ins for other computers).
  private func localDisplays() -> [CGRect] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    return ids.prefix(Int(n)).filter { !virtualIDs.contains($0) }.map { CGDisplayBounds($0) }
  }

  private func onScreen(_ p: CGPoint) -> Bool {
    localDisplays().contains { $0.contains(p) }
  }

  /// If the cursor at [p] is pushed off our screens into one of the other
  /// computers' screens, the point where it enters it. Only straight across
  /// the edge they share, and not from the corners of a screen: those are
  /// for hot corners, the clock, the Apple menu.
  private func edgePush(at p: CGPoint, dx: Double, dy: Double) -> CGPoint? {
    if peerRects.isEmpty { return nil }
    let corner: CGFloat = 12
    let here = localDisplays().first { $0.contains(p) }
    func go(_ q: CGPoint, _ sideways: Bool) -> CGPoint? {
      if onScreen(q) { return nil }
      if let h = here {
        let off = sideways ? min(p.y - h.minY, h.maxY - 1 - p.y) : min(p.x - h.minX, h.maxX - 1 - p.x)
        if off < corner { return nil }
      }
      let hit = peerRects.contains {
        $0.insetBy(dx: sideways ? -3 : 0, dy: sideways ? 0 : -3).contains(q)
      }
      return hit ? q : nil
    }
    // The way it is pushed the most.
    if abs(dx) >= abs(dy) {
      return dx == 0 ? nil : go(CGPoint(x: p.x + (dx > 0 ? 2 : -2), y: p.y), true)
    }
    return go(CGPoint(x: p.x, y: p.y + (dy > 0 ? 2 : -2)), false)
  }

  /// Nearest point on our screens, a few points inside the edge.
  private func inside(_ p: CGPoint, inset: CGFloat = 3) -> CGPoint {
    var best = p
    var bestD = CGFloat.greatestFiniteMagnitude
    for d in localDisplays() {
      let i = d.insetBy(dx: min(inset, d.width / 2 - 1), dy: min(inset, d.height / 2 - 1))
      let c = CGPoint(x: min(max(p.x, i.minX), i.maxX), y: min(max(p.y, i.minY), i.maxY))
      let dd = hypot(c.x - p.x, c.y - p.y)
      if dd < bestD {
        bestD = dd
        best = c
      }
    }
    return best
  }

  private func clampToScreens(_ p: CGPoint) -> CGPoint {
    var best = p
    var bestD = CGFloat.greatestFiniteMagnitude
    for d in localDisplays() {
      let c = CGPoint(x: min(max(p.x, d.minX), d.maxX - 1), y: min(max(p.y, d.minY), d.maxY - 1))
      let dd = hypot(c.x - p.x, c.y - p.y)
      if dd < bestD {
        bestD = dd
        best = c
      }
    }
    return best
  }

  // MARK: - Injection

  private func post(_ e: CGEvent?) {
    guard let e = e else { return }
    e.setIntegerValueField(.eventSourceUserData, value: Self.magic)
    e.post(tap: .cghidEventTap)
  }

  private func mouseEvent(type: CGEventType, at p: CGPoint, button: CGMouseButton) -> CGEvent? {
    let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
    e?.flags = modFlags
    return e
  }

  private func injectMove(dx: Double, dy: Double) {
    mu.lock()
    defer { mu.unlock() }
    let now = ProcessInfo.processInfo.systemUptime
    let cur: CGPoint
    if let p = injPos, now - injTime < 0.25 {
      cur = p
    } else {
      cur = CGEvent(source: nil)?.location ?? .zero
    }
    let want = CGPoint(x: cur.x + dx, y: cur.y + dy)
    var p = want
    // Driven by the other computer's mouse and dragging (a window) onto
    // its stand-in display: let the cursor go there, like our own mouse
    // may. The window then shows over there; releasing the button hands
    // the cursor back (see injectButton).
    let onStandIn = { (q: CGPoint) in
      self.virtualIDs.contains(where: { CGDisplayBounds($0).contains(q) })
    }
    if heldButtons.contains(0), !peerRects.isEmpty, !onScreen(want),
      onStandIn(want) || onStandIn(cur)
    {
      p = onStandIn(want) ? want : cur  // past its far edge: stay
      injDraggedOver = true
      askStandIn()
    } else if !onScreen(want) {
      p = clampToScreens(want)
      if peerRects.isEmpty {
        // No layout known here: the computer with the mouse decides.
        emit(["t": "edge", "x": want.x, "y": want.y, "src": "inject"])
      } else if let q = edgePush(at: p, dx: dx, dy: dy) {
        // Pushed off our screens: the computer with the mouse decides where
        // the cursor goes (back, on to another computer, or stays here).
        if heldButtons.contains(0) {
          askStandIn()
        } else if heldButtons.isEmpty, injGate.push(dx: dx, dy: dy, timed: false) {
          emit(["t": "edge", "x": q.x, "y": q.y, "src": "inject"])
        }
      }
    }
    let type: CGEventType
    let btn: CGMouseButton
    if heldButtons.contains(0) {
      (type, btn) = (.leftMouseDragged, .left)
    } else if heldButtons.contains(1) {
      (type, btn) = (.rightMouseDragged, .right)
    } else if !heldButtons.isEmpty {
      (type, btn) = (.otherMouseDragged, .center)
    } else {
      (type, btn) = (.mouseMoved, .left)
    }
    injPos = p
    injTime = now
    let e = mouseEvent(type: type, at: p, button: btn)
    e?.setDoubleValueField(.mouseEventDeltaX, value: dx)
    e?.setDoubleValueField(.mouseEventDeltaY, value: dy)
    post(e)
  }

  /// Viewer clicked/moved at an absolute point of our desktop.
  /// [window]: from a copy of one of our windows; false = ignored because
  /// this Mac's own mouse is being used. (Two that pull at one cursor make
  /// it jump back and forth: whoever sits here goes first.)
  @discardableResult
  private func injectPoint(_ want: CGPoint, anywhere: Bool = false, window: Bool = false) -> Bool {
    mu.lock()
    defer { mu.unlock() }
    if window, !remote, ProcessInfo.processInfo.systemUptime - ownMoveAt < 0.5 { return false }
    let p = anywhere ? want : clampToScreens(want)
    let type: CGEventType
    let btn: CGMouseButton
    if heldButtons.contains(0) {
      (type, btn) = (.leftMouseDragged, .left)
    } else if heldButtons.contains(1) {
      (type, btn) = (.rightMouseDragged, .right)
    } else if !heldButtons.isEmpty {
      (type, btn) = (.otherMouseDragged, .center)
    } else {
      (type, btn) = (.mouseMoved, .left)
    }
    injPos = p
    injTime = ProcessInfo.processInfo.systemUptime
    ProxyView.putAt = p
    post(mouseEvent(type: type, at: p, button: btn))
    return true
  }

  /// Relative movement (a phone used as a touchpad): over our own screens
  /// and the phone's, never onto a stand-in display. With [home], first
  /// onto the screen of device [ext] if the cursor isn't there.
  private func injectPointBy(dx: Double, dy: Double, ext: String, home: Bool) {
    mu.lock()
    defer { mu.unlock() }
    var cur = CGEvent(source: nil)?.location ?? .zero
    if let p = injPos, ProcessInfo.processInfo.systemUptime - injTime < 0.25 { cur = p }
    if home, let d = extDisplays[ext] {
      let r = CGDisplayBounds(d.displayID)
      if !r.isEmpty, !r.contains(cur) { cur = CGPoint(x: r.midX, y: r.midY) }
    }
    injectPoint(CGPoint(x: cur.x + dx, y: cur.y + dy))
  }

  // MARK: - Windows on the other computer

  /// Normal app windows whose middle lies on a stand-in display.
  private func standInWindows() -> [[String: Any]] {
    let stands = virtualIDs.map { CGDisplayBounds($0) }
    if stands.isEmpty { return [] }
    guard
      let list = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    else { return [] }
    let me = ProcessInfo.processInfo.processIdentifier
    var out: [[String: Any]] = []
    for w in list {
      guard (w[kCGWindowLayer as String] as? Int) == 0,
        let pid = w[kCGWindowOwnerPID as String] as? Int32, pid != me,
        let num = w[kCGWindowNumber as String] as? Int,
        let bd = w[kCGWindowBounds as String] as? NSDictionary,
        let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
        r.width > 40, r.height > 40
      else { continue }
      // Partly on a stand-in is enough (a corner dragged over shows there).
      guard stands.contains(where: {
        let i = $0.intersection(r)
        return !i.isNull && i.width >= 32 && i.height >= 32
      }) else { continue }
      let title = (w[kCGWindowName as String] as? String).flatMap { $0.isEmpty ? nil : $0 }
        ?? (w[kCGWindowOwnerName as String] as? String) ?? ""
      out.append(["id": num, "rect": [r.minX, r.minY, r.width, r.height], "title": title])
    }
    return out
  }

  private func startWindowCapture(
    id: Int, maxWidth: Int, codec: String?, density: Double, result: @escaping FlutterResult
  ) {
    guard #available(macOS 12.3, *) else {
      result("kräver macOS 12.3")
      return
    }
    let key = "w\(id)"
    stopCapture(key: key)
    _ = axWindow(id: id)  // found now: it can be moved later
    let s = ScreenStreamer(
      displayID: 0, windowID: CGWindowID(id), maxWidth: maxWidth, fps: 30,
      codec: codec == "h264" ? codec : nil, density: density
    ) { [weak self] jpg, rect, patch, pw, ph in
      self?.emit([
        "t": "frame", "id": key,
        "data": FlutterStandardTypedData(bytes: jpg),
        "rect": [rect.minX, rect.minY, rect.width, rect.height],
        "px": patch, "pw": pw, "ph": ph,
      ])
    }
    s.onVideo = { [weak self] data, rect, whole, pw, ph in
      self?.emit([
        "t": "frame", "id": key,
        "data": FlutterStandardTypedData(bytes: data),
        "rect": [rect.minX, rect.minY, rect.width, rect.height],
        "v": "h264", "key": whole, "pw": pw, "ph": ph,
      ])
    }
    s.onStopped = { [weak self] in self?.emit(["t": "captureStopped", "id": key]) }
    streamers[key] = s
    s.start { err in result(err) }
  }

  /// A copy of another computer's window was dropped on a stand-in
  /// display (dragged back there): the cursor follows it over.
  private func proxyOnStandIn() -> Bool {
    let h = NSScreen.screens.first?.frame.height ?? 0
    return proxies.values.contains { w in
      let mid = CGPoint(x: w.frame.midX, y: h - w.frame.midY)
      return virtualIDs.contains(where: { CGDisplayBounds($0).contains(mid) })
    }
  }

  /// Its copy on another computer was dragged: our window [id] goes to the
  /// same place ([to]: top-left, global coordinates).
  /// Returns what happened (for the log).
  private func moveWindow(id: Int, to: CGPoint, size want: CGSize? = nil) -> String {
    guard AXIsProcessTrusted() else { return "ingen behörighet (Hjälpmedel)" }
    guard let (w, current) = axWindow(id: id) else { return "hittade inte fönstret \(axNote)" }
    var size = current
    // Its copy was snapped, maximized or resized over there: same size here
    // (as far as the app allows).
    if var s = want, abs(s.width - current.width) > 2 || abs(s.height - current.height) > 2,
      let v = AXValueCreate(.cgSize, &s)
    {
      AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, v)
      size = s
    }
    // Exactly where it was dropped – also across two screens – as long as
    // its title bar can still be grabbed: else onto the nearest screen.
    var p = to
    let probe = CGPoint(x: to.x + min(size.width / 2, 60), y: to.y + 10)
    let screens = virtualScreenRects()
    if let d = screens.first(where: { $0.contains(probe) }) {
      p.y = max(p.y, d.minY + menuBar(on: d))  // not under a menu bar
    } else if let d = screens.min(by: { dist($0, probe) < dist($1, probe) }) {
      p.x = max(d.minX - size.width + 120, min(p.x, d.maxX - 120))
      p.y = max(d.minY + menuBar(on: d), min(p.y, d.maxY - 40))
    }
    guard let v = AXValueCreate(.cgPoint, &p) else { return "fel" }
    let err = AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v)
    return err == .success
      ? "flyttat till \(Int(p.x)),\(Int(p.y))" : "gick inte (\(err.rawValue))"
  }

  /// The height of the menu bar on display [d] (0: none there, e.g. with
  /// "Displays have separate Spaces" off, on all but the main one).
  private func menuBar(on d: CGRect) -> CGFloat {
    let h = NSScreen.screens.first?.frame.height ?? 0
    for s in NSScreen.screens {
      let f = s.frame
      let cg = CGRect(x: f.minX, y: h - f.maxY, width: f.width, height: f.height)
      if abs(cg.minX - d.minX) < 1 && abs(cg.minY - d.minY) < 1 {
        return max(0, f.maxY - s.visibleFrame.maxY)
      }
    }
    return 0
  }

  private func dist(_ r: CGRect, _ p: CGPoint) -> CGFloat {
    let dx = max(r.minX - p.x, 0, p.x - r.maxX), dy = max(r.minY - p.y, 0, p.y - r.maxY)
    return dx * dx + dy * dy
  }

  /// Every active display, the stand-ins included.
  private func virtualScreenRects() -> [CGRect] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    return ids.prefix(Int(n)).map { CGDisplayBounds($0) }
  }

  /// The Accessibility element of window [id] (matched by its frame).
  private func axWindow(id: Int) -> (AXUIElement, CGSize)? {
    guard AXIsProcessTrusted(),
      let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id))
        as? [[String: Any]])?.first,
      let pid = info[kCGWindowOwnerPID as String] as? pid_t,
      let bd = info[kCGWindowBounds as String] as? NSDictionary,
      let r = CGRect(dictionaryRepresentation: bd as CFDictionary)
    else { return nil }
    if let w = axKnown[id] {
      var sv: CFTypeRef?
      var wid: CGWindowID = 0
      var size = r.size
      if _AXUIElementGetWindow(w, &wid) == .success, Int(wid) == id,
        AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success,
        let sAX = sv
      {
        AXValueGetValue(sAX as! AXValue, .cgSize, &size)
        return (w, size)
      }
      axKnown[id] = nil
    }
    let app = AXUIElementCreateApplication(pid)
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value)
    var windows = value as? [AXUIElement] ?? []
    // Not always in the list: the one in use is also given separately.
    for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
      var one: CFTypeRef?
      if AXUIElementCopyAttributeValue(app, attr as CFString, &one) == .success, let o = one,
        CFGetTypeID(o) == AXUIElementGetTypeID()
      {
        windows.append(o as! AXUIElement)
      }
    }
    axNote = "(\(err.rawValue), \(windows.count) fönster)"
    // By its window number (exact), else by where it is.
    for w in windows {
      var wid: CGWindowID = 0
      if _AXUIElementGetWindow(w, &wid) == .success, Int(wid) == id {
        var sv: CFTypeRef?
        var size = r.size
        if AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success,
          let sAX = sv
        {
          AXValueGetValue(sAX as! AXValue, .cgSize, &size)
        }
        axKnown[id] = w
        return (w, size)
      }
    }
    for w in windows {
      var pos = CGPoint.zero, size = CGSize.zero
      var pv: CFTypeRef?, sv: CFTypeRef?
      guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pv) == .success,
        AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success,
        let pAX = pv, let sAX = sv,
        AXValueGetValue(pAX as! AXValue, .cgPoint, &pos),
        AXValueGetValue(sAX as! AXValue, .cgSize, &size),
        abs(pos.x - r.minX) < 2, abs(pos.y - r.minY) < 2,
        abs(size.width - r.width) < 2, abs(size.height - r.height) < 2
      else { continue }
      return (w, size)
    }
    return nil
  }

  /// Its computer is gone: moves window [id] from a stand-in display back
  /// onto the main screen (Accessibility, matched by its frame).
  private func bringBackWindow(id: Int) {
    guard AXIsProcessTrusted(),
      let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id))
        as? [[String: Any]])?.first,
      let pid = info[kCGWindowOwnerPID as String] as? pid_t,
      let bd = info[kCGWindowBounds as String] as? NSDictionary,
      let r = CGRect(dictionaryRepresentation: bd as CFDictionary)
    else { return }
    let mid = CGPoint(x: r.midX, y: r.midY)
    guard virtualIDs.contains(where: { CGDisplayBounds($0).contains(mid) }) else { return }
    let app = AXUIElementCreateApplication(pid)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
      let windows = value as? [AXUIElement]
    else { return }
    let main = CGDisplayBounds(CGMainDisplayID())
    for w in windows {
      var pos = CGPoint.zero, size = CGSize.zero
      var pv: CFTypeRef?, sv: CFTypeRef?
      guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &pv) == .success,
        AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sv) == .success,
        let pAX = pv, let sAX = sv,
        AXValueGetValue(pAX as! AXValue, .cgPoint, &pos),
        AXValueGetValue(sAX as! AXValue, .cgSize, &size),
        abs(pos.x - r.minX) < 2, abs(pos.y - r.minY) < 2,
        abs(size.width - r.width) < 2, abs(size.height - r.height) < 2
      else { continue }
      var to = CGPoint(
        x: main.minX + max(0, (main.width - size.width) / 2),
        y: main.minY + max(30, (main.height - size.height) / 2))
      if let v = AXValueCreate(.cgPoint, &to) {
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, v)
      }
      return
    }
  }

  /// Locks the screen at once, as Ctrl-Cmd-Q does.
  static func lockScreen() -> Bool {
    guard
      let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
      let f = dlsym(h, "SACLockScreenImmediate")
    else { return false }
    typealias Lock = @convention(c) () -> Int32
    _ = unsafeBitCast(f, to: Lock.self)()
    return true
  }

  /// Our window [id]: closed, minimized or neither.
  private func windowState(id: Int) -> String {
    // macOS leaves minimized windows out of its window list: ask the window
    // itself (found while it was shown).
    if let w = axKnown[id] {
      var v: CFTypeRef?
      let err = AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &v)
      if err == .success, (v as? Bool) == true { return "min" }
      if err == .invalidUIElement {
        axKnown[id] = nil
        return "gone"
      }
    }
    guard
      let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id))
        as? [[String: Any]])?.first
    else { return "gone" }
    if (info[kCGWindowIsOnscreen as String] as? Bool) == true { return "ok" }
    // Some apps keep a closed window around, unseen.
    return axWindow(id: id) == nil && axNote.hasPrefix("(0,") ? "gone" : "ok"
  }

  private func windowAct(id: Int, act: String) {
    guard let w = axKnown[id] ?? axWindow(id: id)?.0 else { return }
    switch act {
    case "restore":
      AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
    case "close":
      if let b = axButton(w, kAXCloseButtonAttribute) {
        AXUIElementPerformAction(b, kAXPressAction as CFString)
      }
    default: break
    }
  }

  private func axButton(_ w: AXUIElement, _ attr: String) -> AXUIElement? {
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(w, attr as CFString, &v) == .success, let b = v,
      CFGetTypeID(b) == AXUIElementGetTypeID()
    else { return nil }
    return (b as! AXUIElement)
  }

  /// Clicked from the other computer on one of the three round buttons?
  /// Close and minimize are done here, for sure and at once. The green one
  /// would make a full screen of a display nobody sees: the copy is
  /// maximized over there instead, and this window follows.
  private func windowButton(id: Int) -> String? {
    guard let p = injPos,
      let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id))
        as? [[String: Any]])?.first,
      let bd = info[kCGWindowBounds as String] as? NSDictionary,
      let r = CGRect(dictionaryRepresentation: bd as CFDictionary),
      p.y - r.minY < 60, p.x - r.minX < 120,  // else no need to ask the app
      let (w, _) = axWindow(id: id)
    else { return nil }
    func hit(_ attr: String) -> AXUIElement? {
      guard let b = axButton(w, attr) else { return nil }
      var pv: CFTypeRef?, sv: CFTypeRef?
      var pos = CGPoint.zero, size = CGSize.zero
      guard AXUIElementCopyAttributeValue(b, kAXPositionAttribute as CFString, &pv) == .success,
        AXUIElementCopyAttributeValue(b, kAXSizeAttribute as CFString, &sv) == .success,
        let pAX = pv, let sAX = sv,
        AXValueGetValue(pAX as! AXValue, .cgPoint, &pos),
        AXValueGetValue(sAX as! AXValue, .cgSize, &size),
        CGRect(origin: pos, size: size).insetBy(dx: -2, dy: -2).contains(p)
      else { return nil }
      return b
    }
    if let b = hit(kAXCloseButtonAttribute) {
      AXUIElementPerformAction(b, kAXPressAction as CFString)
      return "done"
    }
    if hit(kAXMinimizeButtonAttribute) != nil {
      AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
      return "done"
    }
    if hit(kAXFullScreenButtonAttribute) != nil || hit(kAXZoomButtonAttribute) != nil {
      return "max"
    }
    return nil
  }

  /// Keys typed into this window's copy elsewhere go to the front app here:
  /// make it the app that owns the window.
  private func focusWindow(id: Int) {
    guard
      let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(id))
        as? [[String: Any]],
      let pid = info.first?[kCGWindowOwnerPID as String] as? pid_t,
      pid != ProcessInfo.processInfo.processIdentifier,
      NSWorkspace.shared.frontmostApplication?.processIdentifier != pid
    else { return }
    NSRunningApplication(processIdentifier: pid)?.activate()
  }

  /// Shows another computer's window here, at [rect] (top-left origin).
  private func proxyShow(key: String, rect: CGRect, title: String) {
    let h = NSScreen.screens.first?.frame.height ?? 0
    var frame = NSRect(x: rect.minX, y: h - rect.maxY, width: rect.width, height: rect.height)
    // Never under the menu bar (a PC window has no menu bar to respect,
    // e.g. maximized): its title bar and buttons would be out of reach.
    if let s = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) }),
      frame.maxY > s.visibleFrame.maxY, frame.maxY <= s.frame.maxY + 1
    {
      frame.origin.y = s.visibleFrame.maxY - frame.height
    }
    if let p = proxies[key] {
      if p.isMiniaturized {
        p.title = title
        return
      }
      // Being dragged here: it follows the mouse, not the (later) updates.
      if p.frame != frame, !((p.contentView as? ProxyView)?.dragging ?? false) {
        p.setFrame(frame, display: false)  // same picture, just moved
        p.orderFrontRegardless()  // being moved over there: keep it on top
      }
      p.title = title
      return
    }
    let p = ProxyWindow(frame: frame, key: key) { [weak self] e in self?.emit(e) }
    p.title = title
    proxies[key] = p
    // In front of the other apps' windows (we are usually not the active
    // app): it arrives where the mouse dragged it, on top.
    p.orderFrontRegardless()
  }

  // MARK: - Screen sharing

  /// Running captures: "desk" (main display) and one per extended screen.
  private var streamers: [String: AnyObject] = [:]

  private func startCapture(maxWidth: Int, fps: Int, ext: String?, result: @escaping FlutterResult) {
    guard #available(macOS 12.3, *) else {
      result("Skärmdelning kräver macOS 12.3 eller senare")
      return
    }
    if !CGPreflightScreenCaptureAccess() {
      CGRequestScreenCaptureAccess()  // shows the system prompt once
      result(
        "Macen behöver behörigheten Skärminspelning: Systeminställningar → Integritet och "
          + "säkerhet → Skärm- och systemljudinspelning → slå på OmniDrop, och starta om OmniDrop.")
      return
    }
    let key = ext ?? "desk"
    stopCapture(key: key)
    var target = CGMainDisplayID()
    if let ext = ext {
      guard let d = extDisplays[ext] else {
        result("Den extra skärmen finns inte längre")
        return
      }
      target = d.displayID
    }
    let s = ScreenStreamer(displayID: target, maxWidth: maxWidth, fps: fps) {
      [weak self] jpg, rect, patch, pw, ph in
      self?.emit([
        "t": "frame",
        "id": key,
        "data": FlutterStandardTypedData(bytes: jpg),
        "rect": [rect.minX, rect.minY, rect.width, rect.height],
        "px": patch, "pw": pw, "ph": ph,
      ])
    }
    // Stopped by the system (sleep, display change): Dart starts it again.
    s.onStopped = { [weak self] in self?.emit(["t": "captureStopped", "id": key]) }
    streamers[key] = s
    s.start { err in result(err) }
  }

  private func stopCapture(key: String) {
    if #available(macOS 12.3, *), let s = streamers[key] as? ScreenStreamer { s.stop() }
    streamers[key] = nil
  }

  private func injectButton(_ b: Int, down: Bool) {
    mu.lock()
    defer { mu.unlock() }
    // Click where our last injected move put the cursor, not where the
    // system position still lags behind.
    let p: CGPoint
    if let q = injPos, ProcessInfo.processInfo.systemUptime - injTime < 0.25 {
      p = q
    } else {
      p = CGEvent(source: nil)?.location ?? .zero
    }
    let now = ProcessInfo.processInfo.systemUptime
    var count: Int64 = 1
    if down {
      if let l = lastDown, l.button == b, now - l.time < NSEvent.doubleClickInterval,
        hypot(l.loc.x - p.x, l.loc.y - p.y) < 5
      {
        count = l.count + 1
      }
      lastDown = (b, now, count, p)
      heldButtons.insert(b)
      if b == 0 { notePressed(at: p) }
    } else {
      count = lastDown?.button == b ? lastDown!.count : 1
      heldButtons.remove(b)
      if b == 0, injDraggedOver {
        injDraggedOver = false
        if virtualIDs.contains(where: { CGDisplayBounds($0).contains(p) }) {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self = self else { return }
            // Only follow a window that was really dropped there; else
            // come back to our screens.
            if self.standInWindows().isEmpty {
              let q = self.inside(p)
              self.injPos = q
              self.injTime = ProcessInfo.processInfo.systemUptime
              CGWarpMouseCursorPosition(q)
              CGAssociateMouseAndMouseCursorPosition(1)
              return
            }
            // Over to the computer whose screen that is (it has the mouse).
            self.emit(["t": "edge", "x": p.x, "y": p.y, "src": "inject"])
          }
        }
      }
    }
    let type: CGEventType
    let btn: CGMouseButton
    switch b {
    case 0: (type, btn) = (down ? .leftMouseDown : .leftMouseUp, .left)
    case 1: (type, btn) = (down ? .rightMouseDown : .rightMouseUp, .right)
    default: (type, btn) = (down ? .otherMouseDown : .otherMouseUp, CGMouseButton(rawValue: UInt32(clamping: max(0, b))) ?? .center)
    }
    let e = mouseEvent(type: type, at: p, button: btn)
    e?.setIntegerValueField(.mouseEventClickState, value: count)
    e?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(b))
    post(e)
  }

  private func injectWheel(dx: Double, dy: Double) {
    wheelRestX += dx
    wheelRestY += dy
    let ix = Int32(wheelRestX.rounded(.towardZero))
    let iy = Int32(wheelRestY.rounded(.towardZero))
    if ix == 0 && iy == 0 { return }
    wheelRestX -= Double(ix)
    wheelRestY -= Double(iy)
    post(
      CGEvent(
        scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: iy, wheel2: ix,
        wheel3: 0))
  }

  private static let modifierFlag: [Int: CGEventFlags] = [
    0x37: .maskCommand, 0x36: .maskCommand, 0x38: .maskShift, 0x3C: .maskShift,
    0x3A: .maskAlternate, 0x3D: .maskAlternate, 0x3B: .maskControl, 0x3E: .maskControl,
  ]

  private func injectKey(_ code: Int, down: Bool) {
    guard code >= 0, code <= 0xFFFF,
      let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
    else { return }
    if let flag = Self.modifierFlag[code] {
      if down { modFlags.insert(flag) } else { modFlags.remove(flag) }
      e.type = .flagsChanged
    } else if code == 0x39 {
      if down { modFlags.formSymmetricDifference(.maskAlphaShift) } else { return }
      e.type = .flagsChanged
    }
    e.flags = modFlags
    post(e)
  }
}


/// How hard the cursor must be pushed against an edge to go over to the
/// other computer. Sideways a light push; up and down (the menu bar, the
/// Dock, the taskbar are there) a firm one that lasts a moment.
/// The same numbers are in windows/runner/input_controller.cpp.
struct EdgeGate {
  private var sum = 0.0
  private var since: TimeInterval = 0
  private var last: TimeInterval = 0

  /// [timed] false: moves from another computer come in bursts over the
  /// network, so only how far counts, not for how long.
  mutating func push(dx: Double, dy: Double, timed: Bool = true) -> Bool {
    let now = ProcessInfo.processInfo.systemUptime
    if now - last > 0.25 {
      sum = 0
      since = now
    }
    last = now
    let sideways = abs(dx) >= abs(dy)
    sum += sideways ? abs(dx) : abs(dy)
    guard sum >= (sideways ? 40 : 120), !timed || now - since >= (sideways ? 0.06 : 0.18) else {
      return false
    }
    last = 0
    return true
  }
}

/// Captures one display with ScreenCaptureKit and hands out JPEGs.
@available(macOS 12.3, *)
final class ScreenStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
  init(
    displayID: CGDirectDisplayID, windowID: CGWindowID = 0, maxWidth: Int, fps: Int,
    codec: String? = nil,
    density: Double = 2,
    onFrame: @escaping (Data, CGRect, [Int], Int, Int) -> Void
  ) {
    self.density = max(1, density)
    self.video = codec == "h264"
    self.displayID = displayID
    self.windowID = windowID
    self.maxWidth = max(64, maxWidth)
    self.fps = min(max(1, fps), 60)
    self.onFrame = onFrame
  }

  private let displayID: CGDirectDisplayID
  private let windowID: CGWindowID  // nonzero: capture just this window
  /// Pixels per point at most (the window is drawn at its display's
  /// density and scaled down by the system, which keeps text crisp).
  private let density: Double
  private let maxWidth: Int
  private let fps: Int
  private let onFrame: (Data, CGRect, [Int], Int, Int) -> Void
  private let queue = DispatchQueue(label: "omnidrop.capture")
  private let ctx = CIContext(options: [.useSoftwareRenderer: false])

  // Guarded by lock (touched from main, the capture queue and the
  // ScreenCaptureKit callback queue).
  private let lock = NSLock()
  private var stream: SCStream?
  private var stopped = false
  private var wantKey = true
  private var quality = 0.8
  private var bounds = CGRect.zero
  /// A picture is on its way to Dart: the next waits (no unbounded queue).
  private var pending = false
  /// The newest picture that arrived meanwhile, handled when it's done.
  private var latest: CVPixelBuffer?

  // Capture queue only. The last picture sent, to find what changed.
  private var previous = Data()
  private var lastKey = Date.distantPast
  /// The last whole picture from the system, to send again when nothing
  /// changes (a still screen gives no new pictures).
  private var lastPB: CVPixelBuffer?
  private var lastRect = CGRect.null
  private var ticker: DispatchSourceTimer?
  /// What was sent lossy (JPEG) since the picture was last made exact
  /// (x0, y0, x1, y1): once it stands still it goes again near-losslessly,
  /// so text is sharp while reading and moving stays fast.
  private var refine: (Int, Int, Int, Int)?
  private var lastLossy = Date.distantPast

  /// Called on main when the capture ended by itself (window closed…).
  var onStopped: (() -> Void)?

  /// Video instead of JPEG (H.264, hardware): pieces of video, whole
  /// picture or not, of a w×h picture. Called on main.
  var onVideo: ((Data, CGRect, Bool, Int, Int) -> Void)?
  private var video: Bool
  // Capture queue only.
  private var encoder: H264Encoder?
  /// Times the still picture was encoded again (each one sharper).
  private var sharpened = 0

  private func locked<T>(_ f: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return f()
  }

  /// Video pieces on their way to the viewer. With enough underway the
  /// next picture waits here, as the newest one, instead of queueing on
  /// the network (late) or being thrown away after encoding (costs a whole
  /// picture). Guarded by lock.
  private var inFlight = 0
  private var sentAt = Date.distantPast
  private static let maxInFlight = 3
  private var room: Bool {  // call with the lock held
    if inFlight > 0, Date().timeIntervalSince(sentAt) > 1 { inFlight = 0 }
    return !video || inFlight < ScreenStreamer.maxInFlight
  }

  /// The viewer shows a piece: room for the newest picture.
  func ack() {
    queue.async {
      let next: CVPixelBuffer? = self.locked {
        self.inFlight = max(0, self.inFlight - 1)
        guard !self.stopped, !self.pending, self.room, let n = self.latest else { return nil }
        self.latest = nil
        self.pending = true
        return n
      }
      if let n = next { self.process(n) }
    }
  }

  /// The next picture is sent whole (a viewer missed a part).
  func requestKeyFrame() { locked { wantKey = true } }

  /// JPEG quality, lowered on slow connections.
  func setQuality(_ q: Double) { locked { quality = min(max(q, 0.2), 0.9) } }

  /// [done] is always called exactly once, on main.
  func start(attempt: Int = 0, done: @escaping (String?) -> Void) {
    let finish: (String?) -> Void = { err in DispatchQueue.main.async { done(err) } }
    SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) {
      [weak self] content, error in
      guard let self = self, !self.locked({ self.stopped }) else {
        finish("Skärmfångsten stoppades")
        return
      }
      if self.windowID != 0 {
        guard let win = content?.windows.first(where: { $0.windowID == self.windowID }) else {
          finish("Fönstret finns inte längre")
          return
        }
        self.locked { self.bounds = win.frame }
        // The window is drawn at the pixel density of the display it is
        // on (stand-in displays are 1x): capture at exactly that.
        var scale = 1.0
        var did: CGDirectDisplayID = 0
        var count: UInt32 = 0
        if CGGetDisplaysWithPoint(
          CGPoint(x: win.frame.midX, y: win.frame.midY), 1, &did, &count) == .success, count > 0,
          let mode = CGDisplayCopyDisplayMode(did), mode.width > 0
        {
          scale = Double(mode.pixelWidth) / Double(mode.width)
        }
        let k = min(scale, self.density, Double(self.maxWidth) / Double(max(win.frame.width, 1)))
        let cfg = SCStreamConfiguration()
        cfg.width = max(2, Int(Double(win.frame.width) * k) & ~1)
        cfg.height = max(2, Int(Double(win.frame.height) * k) & ~1)
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(self.fps))
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
      cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = false
        cfg.queueDepth = 5
        self.begin(SCContentFilter(desktopIndependentWindow: win), cfg, finish)
        return
      }
      guard
        let content = content,
        let display = content.displays.first(where: { $0.displayID == self.displayID })
      else {
        // A display that was just created shows up after a moment.
        if attempt < 15 {
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self = self else {
              done("Skärmfångsten stoppades")
              return
            }
            self.start(attempt: attempt + 1, done: done)
          }
        } else {
          finish("Hittade ingen skärm att dela (\(error?.localizedDescription ?? "?"))")
        }
        return
      }
      let b = CGDisplayBounds(display.displayID)
      self.locked { self.bounds = b }
      // Up to the display's real pixels (sharp on retina), at most maxWidth.
      let px = Double(CGDisplayCopyDisplayMode(display.displayID)?.pixelWidth ?? Int(b.width))
      let k = min(px / Double(max(b.width, 1)), Double(self.maxWidth) / Double(max(b.width, 1)))
      let cfg = SCStreamConfiguration()
      // Even sizes keep the JPEG encoder happy.
      cfg.width = max(2, Int(Double(b.width) * k) & ~1)
      cfg.height = max(2, Int(Double(b.height) * k) & ~1)
      cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(self.fps))
      cfg.pixelFormat = kCVPixelFormatType_32BGRA
      cfg.colorSpaceName = CGColorSpace.sRGB
      cfg.showsCursor = true
      cfg.queueDepth = 5
      self.begin(SCContentFilter(display: display, excludingWindows: []), cfg, finish)
    }
  }

  private func begin(
    _ filter: SCContentFilter, _ cfg: SCStreamConfiguration, _ finish: @escaping (String?) -> Void
  ) {
    let s = SCStream(filter: filter, configuration: cfg, delegate: self)
    do {
      try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    } catch {
      finish("Kunde inte starta skärmfångst: \(error.localizedDescription)")
      return
    }
    // Stopped while we were getting here: don't start at all.
    let go: Bool = locked {
      if stopped { return false }
      stream = s
      return true
    }
    guard go else {
      finish("Skärmfångsten stoppades")
      return
    }
    startTicker()
    s.startCapture { [weak self] err in
      // Stopped while starting: stop it now.
      if let self = self, self.locked({ self.stopped }) { s.stopCapture { _ in } }
      finish(err.map { "Kunde inte starta skärmfångst: \($0.localizedDescription)" })
    }
  }

  /// Once a second: a still screen still gets its asked-for whole
  /// picture, the 10 s one and a new position when the display moved.
  private func startTicker() {
    let t = DispatchSource.makeTimerSource(queue: queue)
    t.schedule(deadline: .now() + 0.25, repeating: 0.25)
    t.setEventHandler { [weak self] in self?.tick() }
    locked { ticker = t }
    t.resume()
  }

  private func tick() {
    if video {
      // A whole picture when asked for; when it stands still, the same
      // picture a few more times: video gets sharper with every one.
      var again = false
      let pb: CVPixelBuffer? = locked {
        if stopped || pending || lastPB == nil || !room { return nil }
        if let n = latest {  // waited for room, and no receipt came
          latest = nil
          pending = true
          lastPB = n
          return n
        }
        if !wantKey {
          let still = Date().timeIntervalSince(lastLossy)
          guard sharpened < 5, still > 0.25 + 0.12 * Double(sharpened) else { return nil }
          again = true
        }
        pending = true
        return lastPB
      }
      guard let pb = pb else { return }
      if !video {
        process(pb)
      } else {
        encodeVideo(pb, again: again)
      }
      return
    }
    let moved = windowID == 0 && CGDisplayBounds(displayID) != locked({ lastRect })
    var sharpen = false
    let pb: CVPixelBuffer? = locked {
      if stopped || pending || lastPB == nil { return nil }
      if moved { wantKey = true }
      if !wantKey, refine != nil, Date().timeIntervalSince(lastLossy) > 0.25 {
        sharpen = true
      } else {
        guard wantKey || Date().timeIntervalSince(lastKey) > 10 else { return nil }
      }
      pending = true
      return lastPB
    }
    guard let pb = pb else { return }
    if sharpen { sendExact(pb) } else { process(pb) }
  }

  /// The still picture's lossy parts again, near-losslessly.
  private func sendExact(_ pb: CVPixelBuffer) {
    guard let (x0, y0, x1, y1) = locked({ refine }) else {
      finishOne()
      return
    }
    locked { refine = nil }
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    guard x1 <= w, y1 <= h, x1 > x0, y1 > y0,
      let space = CGColorSpace(name: CGColorSpace.sRGB)
    else {
      finishOne()
      return
    }
    let image = CIImage(cvPixelBuffer: pb).cropped(
      to: CGRect(x: x0, y: h - y1, width: x1 - x0, height: y1 - y0))
    // Near-lossless JPEG: as sharp as PNG to the eye at a fraction of the
    // size (a whole PNG screen is several MB).
    guard
      let png = ctx.jpegRepresentation(
        of: image, colorSpace: space,
        options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.97])
    else {
      finishOne()
      return
    }
    let rect: CGRect = windowID == 0 ? CGDisplayBounds(displayID) : locked { bounds }
    let patch = [x0, y0, x1 - x0, y1 - y0]
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if !self.locked({ self.stopped }) { self.onFrame(png, rect, patch, w, h) }
      self.queue.async { self.finishOne() }
    }
  }

  func stop() {
    let s: SCStream? = locked {
      stopped = true
      latest = nil
      lastPB = nil
      ticker?.cancel()
      ticker = nil
      defer { stream = nil }
      return stream
    }
    s?.stopCapture { _ in }
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard type == .screen, sb.isValid, let pb = sb.imageBuffer else { return }
    // Only pictures with new content (idle frames repeat the last one).
    if let info = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
      as? [[SCStreamFrameInfo: Any]],
      let raw = info.first?[.status] as? Int,
      SCFrameStatus(rawValue: raw) != .complete
    {
      return
    }
    // One picture on its way at a time; keep the newest for afterwards.
    let busy: Bool = locked {
      if stopped { return true }
      if pending || !room {
        latest = pb
        return true
      }
      latest = nil
      pending = true
      return false
    }
    if !busy { process(pb) }
  }

  /// Capture queue: finds what changed, encodes it and hands it to main.
  private func process(_ pb: CVPixelBuffer) {
    if video {
      locked { if !stopped { lastPB = pb } }
      encodeVideo(pb, again: false)
      return
    }
    let (wanted, q) = locked { () -> (Bool, Double) in
      if !stopped { lastPB = pb }
      return (wantKey, quality)
    }
    var key = wanted || Date().timeIntervalSince(lastKey) > 10
    CVPixelBufferLockBaseAddress(pb, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let stride = CVPixelBufferGetBytesPerRow(pb)
    let total = stride * h
    guard w >= 2, h >= 2, total > 0, let base = CVPixelBufferGetBaseAddress(pb) else {
      finishOne()
      return
    }
    if previous.count != total {
      previous = Data(count: total)  // one buffer, reused every picture
      key = true
    }
    var x0 = w, y0 = h, x1 = 0, y1 = 0
    if !key {
      previous.withUnsafeBytes { (old: UnsafeRawBufferPointer) in
        guard let o = old.baseAddress else { return }
        for y in 0..<h {
          let a = base + y * stride, b = o + y * stride
          if memcmp(a, b, w * 4) == 0 { continue }
          if y < y0 { y0 = y }
          y1 = y + 1
          var l = 0
          while l < x0
            && a.load(fromByteOffset: l * 4, as: UInt32.self)
              == b.load(fromByteOffset: l * 4, as: UInt32.self)
          { l += 1 }
          var r = w
          while r > x1
            && a.load(fromByteOffset: (r - 1) * 4, as: UInt32.self)
              == b.load(fromByteOffset: (r - 1) * 4, as: UInt32.self)
          { r -= 1 }
          x0 = min(x0, l)
          x1 = max(x1, r)
        }
      }
      if y1 <= y0 {  // nothing changed
        finishOne()
        return
      }
      // JPEG works in 16-pixel blocks: align so the parts fit seamlessly.
      x0 = (x0 / 16) * 16
      y0 = (y0 / 16) * 16
      x1 = min(w, ((x1 + 15) / 16) * 16)
      y1 = min(h, ((y1 + 15) / 16) * 16)
      if (x1 - x0) * (y1 - y0) * 10 > w * h * 6 { key = true }
    }
    if key { (x0, y0, x1, y1) = (0, 0, w, h) }
    // CIImage counts from the bottom.
    let image = CIImage(cvPixelBuffer: pb).cropped(
      to: CGRect(x: x0, y: h - y1, width: x1 - x0, height: y1 - y0))
    guard
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let jpg = ctx.jpegRepresentation(
        of: image, colorSpace: space,
        options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): q])
    else {
      finishOne()  // nothing sent: wantKey and `previous` stay as they were
      return
    }
    // Sent: remember what the viewer now has.
    previous.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
      guard let d = dst.baseAddress else { return }
      memcpy(d + y0 * stride, base + y0 * stride, (y1 - y0) * stride)
    }
    if key {
      lastKey = Date()
      locked { wantKey = false }
    }
    locked {
      if key || refine == nil {
        refine = (x0, y0, x1, y1)
      } else if let r = refine {
        refine = (min(r.0, x0), min(r.1, y0), max(r.2, x1), max(r.3, y1))
      }
      lastLossy = Date()
    }
    let rect: CGRect = windowID == 0
      ? CGDisplayBounds(displayID)  // it can move (arrangement changes)
      : locked { bounds }
    locked { lastRect = rect }
    let patch = [x0, y0, x1 - x0, y1 - y0]
    DispatchQueue.main.async { [weak self] in
      guard let self = self else { return }
      if !self.locked({ self.stopped }) { self.onFrame(jpg, rect, patch, w, h) }
      self.queue.async { self.finishOne() }
    }
  }

  /// Capture queue: hands [pb] to the video encoder. [again]: the same
  /// still picture once more, to sharpen it.
  private func encodeVideo(_ pb: CVPixelBuffer, again: Bool) {
    let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
    let q = locked { quality }
    // About 0.08 bit per pixel at 30 pictures a second, 3-16 Mbit/s: the
    // network must keep room (Wi-Fi, a 100 Mbit/s port, several windows);
    // a still picture is sharpened by the passes after it anyway.
    let rate = min(16_000_000, max(3_000_000, Int(Double(w * h) * 30 * 0.08 * q / 0.8)))
    var fresh = false
    if encoder == nil || encoder!.width != w || encoder!.height != h {
      encoder = H264Encoder(width: w, height: h, bitrate: rate)
      fresh = true
    }
    guard let enc = encoder else {
      // No video encoder here: JPEG as before (the viewer shows both).
      video = false
      process(pb)
      return
    }
    enc.setBitrate(rate)
    let key: Bool = locked {
      let k = wantKey || fresh
      wantKey = false
      if !again {
        lastLossy = Date()
        sharpened = 0
      } else {
        sharpened += 1
      }
      return k
    }
    let rect: CGRect = windowID == 0 ? CGDisplayBounds(displayID) : locked { bounds }
    enc.encode(pb, key: key) { [weak self] data, whole in
      guard let self = self else { return }
      self.queue.async {
        guard let data = data else {
          if key { self.locked { self.wantKey = true } }
          self.finishOne()
          return
        }
        DispatchQueue.main.async {
          let go: Bool = self.locked {
            if self.stopped { return false }
            self.inFlight += 1
            self.sentAt = Date()
            return true
          }
          if go { self.onVideo?(data, rect, whole, w, h) }
          self.queue.async { self.finishOne() }
        }
      }
    }
  }

  /// One picture is done: handle the newest one that waited, if any.
  private func finishOne() {
    let next: CVPixelBuffer? = locked {
      guard !stopped, room, let n = latest else {
        if stopped { latest = nil }
        pending = false
        return nil
      }
      latest = nil
      return n
    }
    if let n = next { process(n) }
  }

  func stream(_ stream: SCStream, didStopWithError error: Error) {
    let mine: Bool = locked {
      let m = self.stream === stream
      if m { self.stream = nil }
      return m && !stopped
    }
    if mine { DispatchQueue.main.async { [weak self] in self?.onStopped?() } }
  }
}

/// Another computer's window shown here as a window of its own. The
/// picture comes from there; mouse, wheel and keys go back there.
final class ProxyWindow: NSWindow, NSWindowDelegate {
  init(frame: NSRect, key: String, emit: @escaping ([String: Any]) -> Void) {
    let view = ProxyView(key: key, emit: emit)
    super.init(contentRect: frame, styleMask: [.borderless, .miniaturizable], backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    delegate = self
    hasShadow = true
    acceptsMouseMovedEvents = true
    backgroundColor = .black
    collectionBehavior = [.managed, .participatesInCycle]
    contentView = view
  }

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  /// Minimized because the real window was; its size before it filled the
  /// screen.
  private var away = false
  private var before: NSRect?

  func act(_ what: String) {
    switch what {
    case "min":
      away = true
      miniaturize(nil)
    case "show":
      away = false
      if isMiniaturized { deminiaturize(nil) }
    case "max":
      guard let v = (screen ?? NSScreen.main)?.visibleFrame else { return }
      let full = abs(frame.width - v.width) < 8 && abs(frame.height - v.height) < 8
      if full, before == nil { return }
      let to = full ? before! : v
      before = full ? nil : frame
      setFrame(to, display: true)
      (contentView as? ProxyView)?.tellMoved()
    default: break
    }
  }

  func windowDidDeminiaturize(_ n: Notification) {
    guard away else { return }
    away = false
    (contentView as? ProxyView)?.tell("restored")
  }

  private var canvas: CGContext?
  private var decoder: H264Decoder?
  /// The picture shown (kept so its buffer isn't reused while on screen).
  private var current: CVPixelBuffer?
  private var askedAt = Date.distantPast

  /// A piece of video (H.264).
  func showVideo(_ data: Data) {
    if decoder == nil { decoder = H264Decoder() }
    guard let pb = decoder?.decode(data),
      let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue()
    else {
      // Broken or missing the picture it builds on: ask for a whole one
      // (not for every piece until it comes).
      if Date().timeIntervalSince(askedAt) > 0.5 {
        askedAt = Date()
        (contentView as? ProxyView)?.askWhole()
      }
      return
    }
    canvas = nil  // a later JPEG part has nothing to go on
    current = pb
    if let v = contentView, let l = v.layer {
      let r = v.bounds.width * backingScaleFactor / CGFloat(CVPixelBufferGetWidth(pb))
      l.magnificationFilter = r >= 1.9 && abs(r - r.rounded()) < 0.08 ? .nearest : .linear
      l.minificationFilter = .trilinear
      l.contents = surface
    }
  }

  /// A whole picture, or ([patch]) a changed part of a [size] picture
  /// painted onto the one we have.
  func show(jpeg: Data, patch: [Int]?, size: [Int]?) {
    guard let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else { return }
    if let p = patch, let s = size, p.count == 4, s.count == 2 {
      guard let c = canvas, c.width == s[0], c.height == s[1] else {
        // A part without the picture it belongs to: ask for a whole one.
        (contentView as? ProxyView)?.askWhole()
        return
      }
      // CoreGraphics counts from the bottom.
      c.draw(img, in: CGRect(x: p[0], y: s[1] - p[1] - p[3], width: p[2], height: p[3]))
    } else {
      canvas = CGContext(
        data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue)
      canvas?.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
    }
    if let v = contentView, let l = v.layer, let c = canvas, c.width > 0 {
      // A PC window has the PC's pixels; on a retina screen it is shown
      // twice as large. Smooth scaling blurs every letter: an exact 2x
      // with whole pixels looks as sharp as on a normal screen.
      let r = v.bounds.width * backingScaleFactor / CGFloat(c.width)
      l.magnificationFilter = r >= 1.9 && abs(r - r.rounded()) < 0.08 ? .nearest : .linear
      l.minificationFilter = .trilinear
    }
    (contentView as? ProxyView)?.layer?.contents = canvas?.makeImage()
  }
}

final class ProxyView: NSView {
  init(key: String, emit: @escaping ([String: Any]) -> Void) {
    self.key = key
    self.emit = emit
    super.init(frame: .zero)
    wantsLayer = true
    layer?.contentsGravity = .resize
    layer?.backgroundColor = NSColor.black.cgColor
  }

  required init?(coder: NSCoder) { nil }

  private let key: String
  private let emit: ([String: Any]) -> Void
  private var tracking: NSTrackingArea?

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let t = tracking { removeTrackingArea(t) }
    let t = NSTrackingArea(
      rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self)
    addTrackingArea(t)
    tracking = t
  }

  /// Where another computer last put the cursor (top-left origin): that
  /// movement is not the user's and is not sent back to it.
  static var putAt: CGPoint?

  private func pointer(_ e: NSEvent, real: Bool = false) {
    if !real, let q = Self.putAt, let at = e.cgEvent?.location,
      abs(q.x - at.x) < 1.5, abs(q.y - at.y) < 1.5
    {
      return
    }
    let p = convert(e.locationInWindow, from: nil)
    guard bounds.width > 0, bounds.height > 0 else { return }
    emit([
      "t": "wev", "key": key, "k": "ptr",
      "fx": min(max(p.x / bounds.width, 0), 1),
      "fy": min(max(1 - p.y / bounds.height, 0), 1),
    ])
  }

  private func button(_ e: NSEvent, _ b: Int, _ down: Bool) {
    pointer(e, real: true)
    emit(["t": "wev", "key": key, "k": "btn", "b": b, "d": down])
  }

  func askWhole() { tell("whole") }
  func tell(_ what: String) { emit(["t": "wev", "key": key, "k": what]) }

  /// The real window goes where this copy is now, in its size.
  func tellMoved() {
    guard let f = window?.frame else { return }
    let h = NSScreen.screens.first?.frame.height ?? 0
    emit([
      "t": "wev", "key": key, "k": "moved",
      "rect": [f.minX, h - f.maxY, f.width, f.height],
    ])
  }

  override func mouseMoved(with e: NSEvent) { pointer(e) }
  override func mouseDragged(with e: NSEvent) {
    if dragging, let w = window {
      let m = NSEvent.mouseLocation
      if abs(m.x - dragFrom.x) > 3 || abs(m.y - dragFrom.y) > 3 { moved = true }
      if moved {
        w.setFrameOrigin(NSPoint(x: windowFrom.x + m.x - dragFrom.x, y: windowFrom.y + m.y - dragFrom.y))
        // The real window follows along (30 times a second), so it shows
        // on its own computer as soon as it gets there, not on release.
        if Date().timeIntervalSince(liveAt) > 0.033 {
          liveAt = Date()
          let f = w.frame
          let h = NSScreen.screens.first?.frame.height ?? 0
          emit([
            "t": "wev", "key": key, "k": "moved", "live": true,
            "rect": [f.minX, h - f.maxY, f.width, f.height],
          ])
        }
      }
      return
    }
    pointer(e)
  }
  override func rightMouseDragged(with e: NSEvent) { pointer(e) }
  override func otherMouseDragged(with e: NSEvent) { pointer(e) }
  /// Dragged by its title bar: moves right here with the mouse.
  private(set) var dragging = false
  private var moved = false
  private var liveAt = Date.distantPast
  private var dragFrom = NSPoint.zero
  private var windowFrom = NSPoint.zero

  override func mouseDown(with e: NSEvent) {
    window?.makeKeyAndOrderFront(nil)
    window?.makeFirstResponder(self)
    let p = convert(e.locationInWindow, from: nil)
    if p.y > bounds.height - 32, let w = window {  // the title bar strip
      // A drag moves the window (here, and the real one over there when
      // dropped); a click without moving still goes over (tabs).
      dragging = true
      moved = false
      dragFrom = NSEvent.mouseLocation
      windowFrom = w.frame.origin
      return
    }
    button(e, 0, true)
  }
  override func mouseUp(with e: NSEvent) {
    if dragging {
      dragging = false
      if moved, let f = window?.frame {
        // Where it was dropped (top-left origin) – maybe back on its own
        // computer's stand-in display: that computer moves the real one.
        let h = NSScreen.screens.first?.frame.height ?? 0
        emit([
          "t": "wev", "key": key, "k": "moved",
          "rect": [f.minX, h - f.maxY, f.width, f.height],
        ])
      } else {
        button(e, 0, true)
        button(e, 0, false)
      }
      return
    }
    button(e, 0, false)
  }
  override func rightMouseDown(with e: NSEvent) { button(e, 1, true) }
  override func rightMouseUp(with e: NSEvent) { button(e, 1, false) }
  override func otherMouseDown(with e: NSEvent) { button(e, e.buttonNumber, true) }
  override func otherMouseUp(with e: NSEvent) { button(e, e.buttonNumber, false) }

  override func scrollWheel(with e: NSEvent) {
    pointer(e)
    // An ordinary mouse wheel gives lines, not pixels.
    let k = e.hasPreciseScrollingDeltas ? 1.0 : 12.0
    emit([
      "t": "wev", "key": key, "k": "wheel",
      "dx": e.scrollingDeltaX * k, "dy": e.scrollingDeltaY * k,
    ])
  }

  override func keyDown(with e: NSEvent) {
    emit(["t": "wev", "key": key, "k": "key", "code": Int(e.keyCode), "d": true])
  }
  override func keyUp(with e: NSEvent) {
    emit(["t": "wev", "key": key, "k": "key", "code": Int(e.keyCode), "d": false])
  }
  override func flagsChanged(with e: NSEvent) {
    let bit: NSEvent.ModifierFlags
    switch e.keyCode {
    case 56, 60: bit = .shift
    case 59, 62: bit = .control
    case 58, 61: bit = .option
    case 55, 54: bit = .command
    case 57: bit = .capsLock
    default: return
    }
    if e.keyCode == 57 {
      // Caps Lock toggles: a full press each time.
      emit(["t": "wev", "key": key, "k": "key", "code": 57, "d": true])
      emit(["t": "wev", "key": key, "k": "key", "code": 57, "d": false])
      return
    }
    emit(["t": "wev", "key": key, "k": "key", "code": Int(e.keyCode), "d": e.modifierFlags.contains(bit)])
  }
  // ⌘-shortcuts would otherwise be eaten by our own menu.
  override func performKeyEquivalent(with e: NSEvent) -> Bool {
    guard window?.isKeyWindow == true, window?.firstResponder === self else { return false }
    // AppKit doesn't deliver the key-up of ⌘ shortcuts: press and release.
    emit(["t": "wev", "key": key, "k": "key", "code": Int(e.keyCode), "d": true])
    emit(["t": "wev", "key": key, "k": "key", "code": Int(e.keyCode), "d": false])
    return true
  }
}


// MARK: - H.264 video for shared windows

/// Hardware H.264 encoder: BGRA pictures in, Annex B pieces out (SPS and
/// PPS before every whole picture, so a viewer can start from any of them).
final class H264Encoder {
  let width: Int
  let height: Int
  private let session: VTCompressionSession
  private var rate = 0

  init?(width: Int, height: Int, bitrate: Int) {
    self.width = width
    self.height = height
    var made: VTCompressionSession?
    var spec: [CFString: Any] = [:]
    if #available(macOS 11.3, *) {
      // Each picture out as soon as it's in, sized for a live picture.
      spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
    }
    var st = VTCompressionSessionCreate(
      allocator: nil, width: Int32(width), height: Int32(height),
      codecType: kCMVideoCodecType_H264, encoderSpecification: spec as CFDictionary,
      imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
      refcon: nil, compressionSessionOut: &made)
    if st != noErr || made == nil {
      st = VTCompressionSessionCreate(
        allocator: nil, width: Int32(width), height: Int32(height),
        codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
        imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
        refcon: nil, compressionSessionOut: &made)
    }
    guard st == noErr, let s = made else { return nil }
    session = s
    let set: (CFString, Any) -> Void = { k, v in
      VTSessionSetProperty(s, key: k, value: v as CFTypeRef)
    }
    set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
    set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
    set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
    // Whole pictures only when a viewer needs one.
    set(kVTCompressionPropertyKey_MaxKeyFrameInterval, 100_000 as NSNumber)
    set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 3600 as NSNumber)
    set(kVTCompressionPropertyKey_ExpectedFrameRate, 30 as NSNumber)
    // The same colours on every computer (the PC converts with BT.709).
    set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
    set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
    set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
    setBitrate(bitrate)
    VTCompressionSessionPrepareToEncodeFrames(s)
  }

  deinit {
    VTCompressionSessionInvalidate(session)
  }

  func setBitrate(_ b: Int) {
    guard abs(b - rate) > rate / 20 else { return }
    rate = b
    VTSessionSetProperty(
      session, key: kVTCompressionPropertyKey_AverageBitRate, value: b as NSNumber)
  }

  /// [done] is called once, on any thread: the piece (nil: failed) and
  /// whether it is a whole picture.
  func encode(_ pb: CVPixelBuffer, key: Bool, done: @escaping (Data?, Bool) -> Void) {
    let once = Once()
    let pts = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 1_000_000)
    let props: CFDictionary? =
      key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
    let st = VTCompressionSessionEncodeFrame(
      session, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
      frameProperties: props, infoFlagsOut: nil
    ) { status, _, sb in
      guard status == noErr, let sb = sb else {
        if once.first() { done(nil, false) }
        return
      }
      let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)
        as? [[CFString: Any]]
      let whole = !(att?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
      let data = H264Encoder.annexB(sb, whole: whole)
      if once.first() { done(data, whole) }
    }
    if st != noErr, once.first() { done(nil, false) }
  }

  /// The encoder's pieces (4-byte lengths) as a byte stream (start codes).
  static func annexB(_ sb: CMSampleBuffer, whole: Bool) -> Data? {
    guard let bb = CMSampleBufferGetDataBuffer(sb) else { return nil }
    let start: [UInt8] = [0, 0, 0, 1]
    var out = Data()
    if whole, let fd = CMSampleBufferGetFormatDescription(sb) {
      var count = 0
      CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
        fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
        parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
      for i in 0..<count {
        var p: UnsafePointer<UInt8>?
        var n = 0
        if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
          fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &n,
          parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p = p
        {
          out.append(contentsOf: start)
          out.append(p, count: n)
        }
      }
    }
    let total = CMBlockBufferGetDataLength(bb)
    var raw = Data(count: total)
    let ok = raw.withUnsafeMutableBytes { (d: UnsafeMutableRawBufferPointer) -> Bool in
      CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: total, destination: d.baseAddress!)
        == kCMBlockBufferNoErr
    }
    guard ok else { return nil }
    raw.withUnsafeBytes { (r: UnsafeRawBufferPointer) in
      var i = 0
      while i + 4 <= total {
        let n = Int(r[i]) << 24 | Int(r[i + 1]) << 16 | Int(r[i + 2]) << 8 | Int(r[i + 3])
        i += 4
        guard n > 0, i + n <= total else { break }
        out.append(contentsOf: start)
        out.append(r.baseAddress!.advanced(by: i).assumingMemoryBound(to: UInt8.self), count: n)
        i += n
      }
    }
    return out
  }
}

/// True the first time only (thread-safe).
final class Once {
  private let lock = NSLock()
  private var done = false
  func first() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if done { return false }
    done = true
    return true
  }
}

/// Hardware H.264 decoder for another computer's window: Annex B pieces in,
/// BGRA pictures out (IOSurface-backed, to show on a layer as they are).
final class H264Decoder {
  private var session: VTDecompressionSession?
  private var format: CMVideoFormatDescription?
  private var sps = Data()
  private var pps = Data()

  deinit {
    if let s = session { VTDecompressionSessionInvalidate(s) }
  }

  /// The picture, or nil when it couldn't be decoded (a whole one needed).
  func decode(_ data: Data) -> CVPixelBuffer? {
    var newSps: Data?
    var newPps: Data?
    var slices = Data()
    for n in H264Decoder.units(data) {
      switch n[n.startIndex] & 0x1F {
      case 7: newSps = n
      case 8: newPps = n
      case 9: continue  // access unit delimiter
      default:
        var len = UInt32(n.count).bigEndian
        withUnsafeBytes(of: &len) { slices.append(contentsOf: $0) }
        slices.append(n)
      }
    }
    if let s = newSps, let p = newPps, s != sps || p != pps || session == nil {
      if !start(sps: s, pps: p) { return nil }
    }
    guard let session = session, let format = format, !slices.isEmpty else { return nil }
    var bb: CMBlockBuffer?
    let len = slices.count
    guard
      CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: len, blockAllocator: nil,
        customBlockSource: nil, offsetToData: 0, dataLength: len,
        flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &bb) == noErr,
      let block = bb
    else { return nil }
    let copied = slices.withUnsafeBytes { (r: UnsafeRawBufferPointer) in
      CMBlockBufferReplaceDataBytes(
        with: r.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: len)
    }
    guard copied == noErr else { return nil }
    var sb: CMSampleBuffer?
    var size = len
    guard
      CMSampleBufferCreateReady(
        allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
        sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
      let sample = sb
    else { return nil }
    var out: CVPixelBuffer?
    var failed = false
    let st = VTDecompressionSessionDecodeFrame(
      session, sampleBuffer: sample, flags: [], infoFlagsOut: nil
    ) { status, _, image, _, _ in
      if status == noErr, let image = image { out = image } else { failed = true }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    if st != noErr || failed {
      // A broken picture breaks the ones after it: start over at a whole one.
      VTDecompressionSessionInvalidate(session)
      self.session = nil
      return nil
    }
    return out
  }

  private func start(sps s: Data, pps p: Data) -> Bool {
    if let old = session { VTDecompressionSessionInvalidate(old) }
    session = nil
    format = nil
    var fd: CMFormatDescription?
    let st: OSStatus = s.withUnsafeBytes { (sb: UnsafeRawBufferPointer) in
      p.withUnsafeBytes { (pb: UnsafeRawBufferPointer) in
        let ptrs: [UnsafePointer<UInt8>] = [
          sb.baseAddress!.assumingMemoryBound(to: UInt8.self),
          pb.baseAddress!.assumingMemoryBound(to: UInt8.self),
        ]
        let sizes = [s.count, p.count]
        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
          allocator: nil, parameterSetCount: 2, parameterSetPointers: ptrs,
          parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
      }
    }
    guard st == noErr, let base = fd else { return false }
    // Always BT.709, video range: what both encoders produce, whatever the
    // stream itself says (or doesn't).
    var ext = (CMFormatDescriptionGetExtensions(base) as? [CFString: Any]) ?? [:]
    ext[kCMFormatDescriptionExtension_ColorPrimaries] =
      kCMFormatDescriptionColorPrimaries_ITU_R_709_2
    ext[kCMFormatDescriptionExtension_TransferFunction] =
      kCMFormatDescriptionTransferFunction_ITU_R_709_2
    ext[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
    ext[kCMFormatDescriptionExtension_FullRangeVideo] = kCFBooleanFalse
    let dims = CMVideoFormatDescriptionGetDimensions(base)
    var tagged: CMFormatDescription?
    if CMVideoFormatDescriptionCreate(
      allocator: nil, codecType: kCMVideoCodecType_H264, width: dims.width,
      height: dims.height, extensions: ext as CFDictionary, formatDescriptionOut: &tagged)
      != noErr
    {
      tagged = base
    }
    guard let f = tagged else { return false }
    let attrs: [CFString: Any] = [
      kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
      kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
    ]
    var made: VTDecompressionSession?
    guard
      VTDecompressionSessionCreate(
        allocator: nil, formatDescription: f, decoderSpecification: nil,
        imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
        decompressionSessionOut: &made) == noErr,
      let m = made
    else { return false }
    VTSessionSetProperty(m, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
    session = m
    format = f
    sps = s
    pps = p
    return true
  }

  /// The NAL units of an Annex B byte stream, without start codes.
  static func units(_ d: Data) -> [Data] {
    let b = [UInt8](d)
    var marks: [(Int, Int)] = []  // (start code at, unit at)
    var i = 0
    while i + 3 <= b.count {
      if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
        marks.append((i > 0 && b[i - 1] == 0 ? i - 1 : i, i + 3))
        i += 3
      } else {
        i += 1
      }
    }
    var out: [Data] = []
    for (k, m) in marks.enumerated() {
      let end = k + 1 < marks.count ? marks[k + 1].0 : b.count
      if end > m.1 { out.append(Data(b[m.1..<end])) }
    }
    return out
  }
}
