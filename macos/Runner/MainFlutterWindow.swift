import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // Gives Dart the file paths copied in Finder (⌘C). Flutter's own
    // Clipboard API only exposes text, which for Finder is just the names.
    let channel = FlutterMethodChannel(
      name: "omnidrop/clipboard",
      binaryMessenger: flutterViewController.engine.binaryMessenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "filePaths" else {
        result(FlutterMethodNotImplemented)
        return
      }
      let urls = NSPasteboard.general.readObjects(
        forClasses: [NSURL.self],
        options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
      result(urls.map { $0.path })
    }

    super.awakeFromNib()
  }
}
