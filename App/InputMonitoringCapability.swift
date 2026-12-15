import Core
import CoreGraphics
import IOKit.hid

/// Input Monitoring. The tap listens only, so it can never change or block an event, and only for
/// modifier key changes, which carry no text. Making the tap is the delivery, because macOS
/// clears the bits of a mask the process may not listen to and refuses a tap whose mask is then
/// empty. Each event that arrives is dropped unread.
struct InputMonitoringCapability: Capability {
  let permission = Permission.inputMonitoring

  func status() -> PermissionState {
    PermissionState(listenAccess: IOHIDCheckAccess(kIOHIDRequestTypeListenEvent).rawValue)
  }

  @MainActor func ask(current: PermissionState) {
    if current == .notAsked {
      _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    } else {
      openPrivacySettings("Privacy_ListenEvent")
    }
  }

  func start(_ report: @escaping @Sendable (CapabilityEvent) -> Void) -> any CapabilitySession {
    let mask = CGEventMask(1) << CGEventType.flagsChanged.rawValue
    let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
      eventsOfInterest: mask, callback: { _, _, _, _ in nil }, userInfo: nil)
    report(tap == nil ? .failure(.failed(.permissionRefused)) : .delivered)
    return TapSession(tap: tap)
  }
}

private final class TapSession: CapabilitySession, @unchecked Sendable {
  private let tap: CFMachPort?
  init(tap: CFMachPort?) { self.tap = tap }
  func stop() async -> SessionStop {
    if let tap { CFMachPortInvalidate(tap) }
    return .stopped
  }
}
