import AppKit
import SwiftUI

/// A menu-bar item with the permission screen and Quit. The app has no Dock icon.
@main
struct MenuBarApp: App {
  @State private var permissions = PermissionModel(capabilities: [
    CameraCapability(), ScreenCapability(), AccessibilityCapability(),
    InputMonitoringCapability(),
  ])

  var body: some Scene {
    MenuBarExtra(appName, systemImage: "eye") { MenuContent() }
    Window("Permissions", id: "permissions") { PermissionScreen(model: permissions) }
      .windowResizability(.contentSize)
      .defaultLaunchBehavior(.suppressed)
  }
}

let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "App"

private struct MenuContent: View {
  @Environment(\.openWindow) private var openWindow

  var body: some View {
    Button("Permissions…") {
      openWindow(id: "permissions")
      NSApplication.shared.activate()
    }
    Divider()
    Button("Quit \(appName)") { NSApplication.shared.terminate(nil) }
      .keyboardShortcut("q")
  }
}
