import Flutter
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var clipboardChannel: FlutterMethodChannel?
  private var screenChannel: FlutterMethodChannel?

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
