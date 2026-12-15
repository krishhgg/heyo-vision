import ApplicationServices
import Core
import Foundation

/// Hears when the focused element changes inside one app.
///
/// It registers for one Accessibility notification, the focused-element-changed notification of
/// the app it follows, and for nothing else. The registration waits on that app, so it runs off
/// the main actor. The notifications arrive on the main run loop. It never asks for the
/// Accessibility permission.
@MainActor
final class FocusChangeObserver {
  /// How long to wait before registering again with an app that refused.
  private static let retryDelay = Duration.seconds(1)
  /// The observer whose notifications reach `onChange`. The callback is a C function, so it cannot
  /// capture one.
  private static weak var active: FocusChangeObserver?

  private let onChange: @MainActor () -> Void
  /// The process ID that `follow(_:)` was last given.
  private(set) var target: pid_t?
  private var observer: AXObserver?
  private var registering = false
  private var failedAt: ContinuousClock.Instant?
  /// Goes up whenever the target changes, so that a registration with an earlier target is dropped.
  private var generation = 0

  /// `onChange` runs on the main actor at each focus change and whenever `observation` changes.
  init(onChange: @escaping @MainActor () -> Void) {
    self.onChange = onChange
    Self.active = self
  }

  /// Whether focus changes are observed in the app that `follow(_:)` was last given.
  var observation: FocusObservation {
    if observer != nil { return .observing }
    return failedAt == nil ? .pending : .failed
  }

  /// Follows the app with process ID `pid`. A new app drops the registration with the old one and
  /// starts one with the new app. A registration that failed is tried again after `retryDelay`.
  func follow(_ pid: pid_t?) {
    if pid != target {
      if let observer {
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
      }
      observer = nil
      registering = false
      failedAt = nil
      generation += 1
      target = pid
    }
    guard let pid, observer == nil, !registering else { return }
    if let failedAt, ContinuousClock.now - failedAt < Self.retryDelay { return }
    registering = true
    let generation = generation
    Task {
      let registered = await Self.register(pid)
      guard generation == self.generation else { return }
      registering = false
      if let registered {
        let source = AXObserverGetRunLoopSource(registered)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        observer = registered
        failedAt = nil
      } else {
        failedAt = .now
      }
      onChange()
    }
  }

  @concurrent private static func register(_ pid: pid_t) async -> AXObserver? {
    guard FocusedElementReader.setTimeout() else { return nil }
    var observer: AXObserver?
    guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return nil }
    let app = AXUIElementCreateApplication(pid)
    let notification = kAXFocusedUIElementChangedNotification as CFString
    let added = AXObserverAddNotification(observer, app, notification, nil)
    return added == .success ? observer : nil
  }

  /// Runs on the main run loop, where the observer's source is attached.
  private nonisolated static let callback: AXObserverCallback = { observer, _, _, _ in
    let sender = ObjectIdentifier(observer)
    MainActor.assumeIsolated {
      guard let active, let current = active.observer, ObjectIdentifier(current) == sender
      else { return }
      active.onChange()
    }
  }
}
