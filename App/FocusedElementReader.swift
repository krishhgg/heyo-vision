import AppKit
import ApplicationServices
import Core
import Synchronization

/// Reads the focused element's role, its subrole and the process ID of the app that owns it, and
/// nothing else.
///
/// `Attribute` lists every Accessibility attribute the app reads. It has no case for a value,
/// title, description, label, help, placeholder or selected text, so no code here can read one.
/// The owner's process ID is resolved to a bundle ID through `NSRunningApplication`, and an owner
/// that cannot be resolved makes the reading unreadable. It never asks for the Accessibility
/// permission.
enum FocusedElementReader {
  private enum Attribute {
    case focusedElement, role, subrole

    var name: CFString {
      switch self {
      case .focusedElement: kAXFocusedUIElementAttribute as CFString
      case .role: kAXRoleAttribute as CFString
      case .subrole: kAXSubroleAttribute as CFString
      }
    }
  }

  /// Each call waits at most this long, in seconds, for an app that does not answer.
  private static let timeout: Float = 0.25
  private static let timeoutIsSet = Mutex(false)

  /// Sets the timeout and says whether it is set. Setting it on the system-wide element sets it
  /// for every Accessibility call this process makes, so it is set once, and again only after a
  /// failure. Every read and every focus observer registration calls this first.
  static func setTimeout() -> Bool {
    timeoutIsSet.withLock { isSet in
      if !isSet {
        isSet = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), timeout) == .success
      }
      return isSet
    }
  }

  /// Runs off the main actor, so an app that does not answer cannot stall input sources.
  @concurrent static func read() async -> Reading<FocusedElement?> {
    guard AXIsProcessTrusted() else { return .permissionMissing }
    guard setTimeout() else { return .unreadable }
    let system = AXUIElementCreateSystemWide()
    var focused: CFTypeRef?
    switch AXUIElementCopyAttributeValue(system, Attribute.focusedElement.name, &focused) {
    case .success: break
    case .noValue: return .known(nil)
    case .apiDisabled: return .permissionMissing
    default: return .unreadable
    }
    guard let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return .unreadable }
    let element = focused as! AXUIElement
    var pid: pid_t = 0
    let owner =
      AXUIElementGetPid(element, &pid) == .success
      ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
    return FocusedElement.reading(
      role: read(.role, of: element), subrole: read(.subrole, of: element), owner: owner)
  }

  private static func read(_ attribute: Attribute, of element: AXUIElement) -> AttributeRead {
    var value: CFTypeRef?
    switch AXUIElementCopyAttributeValue(element, attribute.name, &value) {
    case .success: return (value as? String).map(AttributeRead.string) ?? .notAString
    case .noValue, .attributeUnsupported: return .absent
    case .apiDisabled: return .permissionMissing
    default: return .failed
    }
  }
}
