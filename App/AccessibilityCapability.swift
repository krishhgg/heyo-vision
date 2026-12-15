import ApplicationServices
import Core
import Foundation

/// Accessibility. Each read asks the system-wide element for `AXFocusedUIElement`, then asks the
/// element it returns for `AXRole`. Neither call reads a label or a value, both results are
/// dropped, and no other attribute is read. A delivery is a read whose role is a string. A read
/// runs every 100 ms until the session stops, and each one first checks that the permission still
/// reads as granted.
struct AccessibilityCapability: Capability {
  let permission = Permission.accessibility

  func status() -> PermissionState { PermissionState(trusted: AXIsProcessTrusted()) }

  /// macOS answers only yes or no, so this asks, which shows the prompt while the process is not
  /// trusted, and opens the pane.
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

  /// Reads `AXFocusedUIElement`, then `AXRole` of that element, and keeps neither. A role that
  /// is not a string counts as a failed read.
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
  func stop() async -> SessionStop {
    await withCheckedContinuation { done in
      timer.setCancelHandler { done.resume(returning: .stopped) }
      timer.cancel()
    }
  }
}
