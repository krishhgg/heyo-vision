import Core
import CoreGraphics
import IOKit.hid

/// Input Monitoring. The tap listens only, so it can never change or block an event, and only for
/// modifier key changes, which carry no text. Making the tap is the first delivery, because macOS
/// clears the bits of a mask the process may not listen to and refuses a tap whose mask is then
/// empty. Each event that arrives after that is another delivery, passed on by its type alone.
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
    let reporter = TapReporter(report: report)
    let mask = CGEventMask(1) << CGEventType.flagsChanged.rawValue
    let tap = CGEvent.tapCreate(
      tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
      eventsOfInterest: mask,
      callback: { _, type, _, userInfo in
        if let userInfo {
          Unmanaged<TapReporter>.fromOpaque(userInfo).takeUnretainedValue().pass(type)
        }
        return nil
      }, userInfo: Unmanaged.passUnretained(reporter).toOpaque())
    guard let tap else {
      report(.failure(.failed(.permissionRefused)))
      return TapSession(tap: nil, source: nil, reporter: reporter)
    }
    let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    report(.delivered)
    return TapSession(tap: tap, source: source, reporter: reporter)
  }
}

private final class TapReporter: Sendable {
  let report: @Sendable (CapabilityEvent) -> Void
  init(report: @escaping @Sendable (CapabilityEvent) -> Void) { self.report = report }

  /// macOS announces a disabled tap with a special event type, which becomes a failure whose code
  /// is that type.
  func pass(_ type: CGEventType) {
    report(
      type == .flagsChanged ? .delivered : .failure(.failed(.systemError, code: Int(type.rawValue)))
    )
  }
}

/// Holds the reporter that the tap's callback points to until the tap is closed.
private final class TapSession: CapabilitySession, @unchecked Sendable {
  private let tap: CFMachPort?
  private let source: CFRunLoopSource?
  private let reporter: TapReporter

  init(tap: CFMachPort?, source: CFRunLoopSource?, reporter: TapReporter) {
    self.tap = tap
    self.source = source
    self.reporter = reporter
  }

  /// The callback runs on the main run loop, so the tap closes there, and the stop returns once
  /// it has. The session holds the reporter until then.
  func stop() async -> SessionStop {
    await MainActor.run {
      if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
      if let tap { CFMachPortInvalidate(tap) }
    }
    return .stopped
  }
}
