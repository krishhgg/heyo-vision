import AppKit
import SwiftUI

/// A menu-bar item with a Quit entry. The app has no Dock icon and no window.
@main
struct MenuBarApp: App {
  private let name =
    Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "App"

  var body: some Scene {
    MenuBarExtra(name, systemImage: "eye") {
      Button("Quit \(name)") { NSApplication.shared.terminate(nil) }
        .keyboardShortcut("q")
    }
  }
}
