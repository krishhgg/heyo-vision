import AppKit
import Core
import SwiftUI

/// A menu-bar item with the capture state, the pause switch and Quit. The app has no Dock icon
/// and no window.
@main
struct MenuBarApp: App {
  private let name =
    Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "App"
  @State private var gate = LiveCaptureGate()

  var body: some Scene {
    MenuBarExtra(name, systemImage: gate.decision.allowsAll ? "eye" : "eye.slash") {
      Text(name)
      Text(gate.decision.stateInWords(exclusionsInvalid: gate.exclusionsInvalid))
      Divider()
      Toggle("Pause capture", isOn: $gate.paused)
      Divider()
      Button("Quit \(name)") { NSApplication.shared.terminate(nil) }
        .keyboardShortcut("q")
    }
  }
}

extension CaptureDecision {
  /// The capture state as one sentence for the menu. A fault while the saved exclusions are not
  /// valid is put down to them.
  func stateInWords(exclusionsInvalid: Bool) -> String {
    if shared == .userPaused { return "Paused." }
    if shared == .captureFault, exclusionsInvalid {
      return "Stopped because the saved list of excluded apps is not valid."
    }
    if let shared { return "Stopped because \(Self.words(for: shared))." }
    return allowsAll ? "All inputs allowed." : "Some inputs allowed."
  }

  /// Words for a stop that covers every stream. The only permission behind such a stop is
  /// Accessibility, because it is needed to read the focused element.
  private static func words(for reason: CaptureGap.Reason) -> String {
    switch reason {
    case .excludedApp: "an excluded app is in front or has focus"
    case .secureInput: "secure input is on"
    case .secureTextField: "a password field is focused"
    case .userPaused: "capture is paused"
    case .sleep: "the Mac is asleep"
    case .screenLocked: "the screen is locked"
    case .cameraInUse: "another app is using the camera"
    case .permissionMissing: "Accessibility permission is missing"
    case .captureFault: "the app could not check whether capture is safe"
    case .unconfirmed: "the app is still checking whether capture is safe"
    }
  }
}
