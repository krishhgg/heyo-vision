import ApplicationServices
import Core
import Foundation

/// Accessibility. A delivery is a read of the focused element's role that returns a string. The
/// role is dropped, and no other attribute is read, so no value or label is ever touched. A read
/// runs every 100 ms until the session stops.
struct AccessibilityCapability: Capability {
  let permission = Permission.accessibility

  func status() -> PermissionState { PermissionState(trusted: AXIsProcessTrusted()) }

  /// macOS answers only yes or no, so this asks, which shows the prompt, and opens the pane.
  @MainActor func ask(current: PermissionState) {
    // The value of kAXTrustedCheckOptionPrompt, which Swift 6 cannot read as a shared variable.
    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    openPrivacySettings("Privacy_Accessibility")
  }

  func start(_ report: @escaping @Sendable (CapabilityEvent) -> Void) -> any CapabilitySession {
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "capability.ax"))
    timer.setEventHandler {
      guard status() == .granted else { return report(.permissionMissing) }
      let error = Self.readFocusedRole()
      if error == .success {
        report(.delivered)
      } else {
        let refused = error == .apiDisabled
        report(
          .failure(.failed(refused ? .permissionRefused : .systemError, code: Int(error.rawValue))))
      }
    }
    timer.schedule(deadline: .now(), repeating: .milliseconds(100))
    timer.resume()
    return TimerSession(timer: timer)
  }

  /// Reads the focused element, then its role, and keeps neither. A role that is not a string
  /// counts as a failed read.
  private static func readFocusedRole() -> AXError {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.5)
    var focused: CFTypeRef?
    let found = AXUIElementCopyAttributeValue(
      system, kAXFocusedUIElementAttribute as CFString, &focused)
    guard found == .success, let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else {
      return found == .success ? .failure : found
    }
    var role: CFTypeRef?
    let read = AXUIElementCopyAttributeValue(
      focused as! AXUIElement, kAXRoleAttribute as CFString, &role)
    guard read == .success else { return read }
    return role is String ? .success : .failure
  }
}

private final class TimerSession: CapabilitySession, @unchecked Sendable {
  private let timer: any DispatchSourceTimer
  init(timer: any DispatchSourceTimer) { self.timer = timer }
  /// Returns after a read under way has finished, because the cancel handler runs only then.
  func stop() async {
    await withCheckedContinuation { done in
      timer.setCancelHandler { done.resume() }
      timer.cancel()
    }
  }
}
