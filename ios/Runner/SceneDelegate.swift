import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  // omnidrop://unlock and omnidrop://lock (e.g. from iOS Tweaks): the same as
  // the "Lås upp dator" and "Lås dator" actions, nothing more. Any app or web
  // page can open such a link, so unlocking still needs Face ID and the
  // computer's own checks; locking opens nothing.
  override func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    connectionOptions.urlContexts.forEach { OmniDropLink.handle($0.url) }
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    URLContexts.forEach { OmniDropLink.handle($0.url) }
    super.scene(scene, openURLContexts: URLContexts)
  }
}

enum OmniDropLink {
  static func handle(_ url: URL) {
    guard url.scheme?.lowercased() == "omnidrop" else { return }
    switch url.host?.lowercased() {
    case "unlock": PhoneUnlock.requestWake()
    case "lock":
      // At once, without waiting for links; the app tries again over its
      // links if there was nobody to send to.
      if BackgroundLock.lockAll().isEmpty {
        UserDefaults.standard.set(Date(), forKey: "omnidrop-lock-request")
      } else {
        // Sent: away again, the app was only the way there.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { PhoneUnlock.leave() }
      }
    default: return
    }
    NotificationCenter.default.post(name: .omniDropWake, object: nil)
  }
}
