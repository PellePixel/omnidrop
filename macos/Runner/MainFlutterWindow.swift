import ApplicationServices
import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var input: InputController?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    let messenger = flutterViewController.engine.binaryMessenger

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
final class InputController {
  static let magic: Int64 = 0x4F4D_4E49  // marks events we posted ourselves

  private let channel: FlutterMethodChannel
  private var tap: CFMachPort?
  private var armed: [String: (Double, Double)] = [:]

  // Stand-in display for the other computer (System Settings → Displays).
  private var virtualDisplay: CGVirtualDisplay?
  private var virtualID: CGDirectDisplayID?
  private var remote = false
  private var cursorHidden = false
  private var escTimes: [TimeInterval] = []
  private var pendingDX = 0.0
  private var pendingDY = 0.0
  private var moveScheduled = false

  // Injection state.
  private let source = CGEventSource(stateID: .hidSystemState)
  private var heldButtons = Set<Int>()
  private var modFlags: CGEventFlags = []
  private var lastDown: (button: Int, time: TimeInterval, count: Int64, loc: CGPoint)?
  private var wheelRestX = 0.0
  private var wheelRestY = 0.0

  init(channel: FlutterMethodChannel) {
    self.channel = channel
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
        if let id = self.virtualID {
          var cfg: CGDisplayConfigRef?
          CGBeginDisplayConfiguration(&cfg)
          CGConfigureDisplayOrigin(
            cfg, id, Int32((a["x"] as? Double ?? 0).rounded()),
            Int32((a["y"] as? Double ?? 0).rounded()))
          CGCompleteDisplayConfiguration(cfg, .permanently)
        }
        result(nil)
      case "debug":
        result([
          "trusted": AXIsProcessTrusted(),
          "tapInstalled": self.tap != nil,
          "tapEnabled": self.tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false,
          "armed": self.armed.mapValues { [$0.0, $0.1] },
          "remote": self.remote,
          "virtualID": Int(self.virtualID ?? 0),
          "displays": self.displays().map { [$0.minX, $0.minY, $0.width, $0.height] },
          "cursor": { let p = CGEvent(source: nil)?.location ?? .zero; return [p.x, p.y] }(),
        ])
      case "virtualScreen":
        if let id = self.virtualID {
          let r = CGDisplayBounds(id)
          result([r.minX, r.minY, r.width, r.height])
        } else {
          result(nil)
        }
      case "setVirtual":
        result(
          self.setVirtual(
            enable: a["enable"] as? Bool ?? false,
            w: Int(a["w"] as? Double ?? 0), h: Int(a["h"] as? Double ?? 0),
            name: a["name"] as? String ?? "OmniDrop"))
      case "arm":
        var edges: [String: (Double, Double)] = [:]
        for (side, r) in a["edges"] as? [String: [Double]] ?? [:] where r.count == 2 {
          edges[side] = (r[0], r[1])
        }
        self.armed = edges
        result(nil)
      case "stopRemote":
        self.stopRemote(side: a["side"] as? String ?? "right", pos: a["pos"] as? Double ?? 0.5)
        result(nil)
      case "warpEdge":
        let p = self.edgePoint(side: a["side"] as? String ?? "right", pos: a["pos"] as? Double ?? 0.5)
        CGWarpMouseCursorPosition(p)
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
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.emit(["t": "screens"]) }
  }

  private func emit(_ e: [String: Any]) {
    channel.invokeMethod("event", arguments: e)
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
    CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    let cid = _CGSDefaultConnection()
    _ = CGSSetConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    return true
  }

  private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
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
      // The cursor never stays on the stand-in display: entering it means
      // crossing to the other computer, otherwise it is pushed back.
      if isMove, let vid = virtualID, CGDisplayBounds(vid).contains(event.location) {
        let back = clampToScreens(event.location)
        if let (side, pos) = edgePush(at: back, dx: dx, dy: dy) {
          enterRemote()
          emit(["t": "edge", "side": side, "pos": pos, "src": "local"])
        } else {
          CGWarpMouseCursorPosition(back)
        }
        return nil
      }
      if isMove, !armed.isEmpty, let (side, pos) = edgePush(at: event.location, dx: dx, dy: dy) {
        enterRemote()
        emit(["t": "edge", "side": side, "pos": pos, "src": "local"])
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
    stopRemote(side: armed.keys.first ?? "right", pos: 0.5)
    emit(["t": "exit"])
    return true
  }

  private func enterRemote() {
    remote = true
    pendingDX = 0
    pendingDY = 0
    CGAssociateMouseAndMouseCursorPosition(0)
    if !cursorHidden {
      CGDisplayHideCursor(CGMainDisplayID())
      cursorHidden = true
    }
  }

  private func stopRemote(side: String, pos: Double) {
    remote = false
    flushMove()
    CGWarpMouseCursorPosition(edgePoint(side: side, pos: pos))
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
    return ids.prefix(Int(n)).filter { $0 != virtualID }.map { CGDisplayBounds($0) }
  }

  // MARK: - Virtual display

  private func setVirtual(enable: Bool, w: Int, h: Int, name: String) -> Bool {
    virtualDisplay = nil  // releasing it removes the display
    virtualID = nil
    guard enable, w > 0, h > 0 else {
      emit(["t": "screens"])
      return true
    }
    let desc = CGVirtualDisplayDescriptor()
    desc.queue = DispatchQueue.main
    desc.name = name
    desc.maxPixelsWide = UInt32(w)
    desc.maxPixelsHigh = UInt32(h)
    // ~96 dpi so macOS draws it at a sensible size in Settings.
    desc.sizeInMillimeters = CGSize(width: Double(w) * 0.2646, height: Double(h) * 0.2646)
    desc.vendorID = 0x4F44
    desc.productID = 0x4D44
    desc.serialNum = 1
    desc.terminationHandler = { _, _ in }
    let display = CGVirtualDisplay(descriptor: desc)
    let settings = CGVirtualDisplaySettings()
    settings.hiDPI = 0
    settings.modes = [CGVirtualDisplayMode(width: UInt32(w), height: UInt32(h), refreshRate: 30)]
    guard let d = display, d.apply(settings) else { return false }
    virtualDisplay = d
    virtualID = d.displayID
    return true
  }

  private func desktop() -> CGRect {
    displays().reduce(CGRect.null) { $0.union($1) }
  }

  private func onScreen(_ p: CGPoint) -> Bool {
    displays().contains { $0.contains(p) }
  }

  /// Fraction along the desktop edge for [side].
  private func fraction(_ p: CGPoint, side: String) -> Double {
    let u = desktop()
    let f =
      (side == "left" || side == "right")
      ? (p.y - u.minY) / max(u.height, 1) : (p.x - u.minX) / max(u.width, 1)
    return min(max(f, 0), 1)
  }

  /// If the cursor is pressed against an outer edge on an armed side.
  private func edgePush(at p: CGPoint, dx: Double, dy: Double) -> (String, Double)? {
    for (side, range) in armed {
      let probe: CGPoint
      let pushing: Bool
      switch side {
      case "right":
        probe = CGPoint(x: p.x + 2, y: p.y)
        pushing = dx > 0
      case "left":
        probe = CGPoint(x: p.x - 2, y: p.y)
        pushing = dx < 0
      case "top":
        probe = CGPoint(x: p.x, y: p.y - 2)
        pushing = dy < 0
      default:
        probe = CGPoint(x: p.x, y: p.y + 2)
        pushing = dy > 0
      }
      let f = fraction(p, side: side)
      // Only where the other computer's screens actually touch ours.
      if pushing && !onScreen(probe) && f >= range.0 && f <= range.1 {
        return (side, f)
      }
    }
    return nil
  }

  /// A point just inside the outer edge [side] at fraction [pos].
  private func edgePoint(side: String, pos: Double, inset: CGFloat = 3) -> CGPoint {
    let u = desktop()
    let ds = displays()
    let horizontal = side == "left" || side == "right"
    let target = horizontal ? u.minY + pos * u.height : u.minX + pos * u.width
    // Displays touching that outer edge.
    let edgeDs = ds.filter {
      switch side {
      case "right": return $0.maxX >= u.maxX - 1
      case "left": return $0.minX <= u.minX + 1
      case "top": return $0.minY <= u.minY + 1
      default: return $0.maxY >= u.maxY - 1
      }
    }
    let d =
      edgeDs.min(by: { a, b in
        dist(target, horizontal ? a.minY : a.minX, horizontal ? a.maxY : a.maxX)
          < dist(target, horizontal ? b.minY : b.minX, horizontal ? b.maxY : b.maxX)
      }) ?? u
    let along =
      horizontal
      ? min(max(target, d.minY + 1), d.maxY - 2) : min(max(target, d.minX + 1), d.maxX - 2)
    switch side {
    case "right": return CGPoint(x: d.maxX - inset, y: along)
    case "left": return CGPoint(x: d.minX + inset, y: along)
    case "top": return CGPoint(x: along, y: d.minY + inset)
    default: return CGPoint(x: along, y: d.maxY - inset)
    }
  }

  private func dist(_ v: CGFloat, _ lo: CGFloat, _ hi: CGFloat) -> CGFloat {
    v < lo ? lo - v : (v > hi ? v - hi : 0)
  }

  private func clampToScreens(_ p: CGPoint) -> CGPoint {
    var best = p
    var bestD = CGFloat.greatestFiniteMagnitude
    for d in displays() {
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
    let cur = CGEvent(source: nil)?.location ?? .zero
    let want = CGPoint(x: cur.x + dx, y: cur.y + dy)
    var p = want
    if !onScreen(want) {
      p = clampToScreens(want)
      if let (side, pos) = edgePush(at: p, dx: dx, dy: dy) {
        emit(["t": "edge", "side": side, "pos": pos, "src": "inject"])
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
    let e = mouseEvent(type: type, at: p, button: btn)
    e?.setDoubleValueField(.mouseEventDeltaX, value: dx)
    e?.setDoubleValueField(.mouseEventDeltaY, value: dy)
    post(e)
  }

  private func injectButton(_ b: Int, down: Bool) {
    let p = CGEvent(source: nil)?.location ?? .zero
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
    } else {
      count = lastDown?.button == b ? lastDown!.count : 1
      heldButtons.remove(b)
    }
    let type: CGEventType
    let btn: CGMouseButton
    switch b {
    case 0: (type, btn) = (down ? .leftMouseDown : .leftMouseUp, .left)
    case 1: (type, btn) = (down ? .rightMouseDown : .rightMouseUp, .right)
    default: (type, btn) = (down ? .otherMouseDown : .otherMouseUp, CGMouseButton(rawValue: UInt32(b)) ?? .center)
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
    guard code >= 0, let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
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
