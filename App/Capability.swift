import AppKit
import Core
import Synchronization

/// What a running capability reports: a delivery, which for each capability is the event that
/// shows it works, or a failure. Nothing from a frame, an element or an event is passed on.
enum CapabilityEvent: Sendable {
  case delivered
  case failure(CapabilityResult)
}

/// One system capability behind a protocol, so that fixture mode can replace every one of them.
protocol Capability: Sendable {
  var permission: Permission { get }
  /// Reads what macOS reports for the permission in this process. It never makes macOS ask.
  func status() -> PermissionState
  /// Asks macOS for the permission, or opens its System Settings pane when macOS will not ask.
  @MainActor func ask(current: PermissionState)
  /// Starts using the capability. `report` runs on any queue for each delivery and failure until
  /// the returned session stops.
  func start(_ report: @escaping @Sendable (CapabilityEvent) -> Void) -> any CapabilitySession
}

protocol CapabilitySession: Sendable {
  func stop()
}

extension Capability {
  /// Starts the capability and waits for its first delivery. A failure does not end the wait,
  /// because a camera or a read can fail once before it works, so at the timeout the last
  /// failure is the result, or `timedOut` if there was none.
  func test(timeout seconds: Double = 5) async -> CapabilityResult {
    let outcome = FirstDelivery()
    let session = start { outcome.record($0) }
    let result = await outcome.wait(seconds: seconds)
    session.stop()
    return result
  }
}

/// Collects a capability's events until the first delivery or the timeout, whichever is first.
private final class FirstDelivery: Sendable {
  private struct State {
    var lastFailure: CapabilityResult?
    var waiter: CheckedContinuation<CapabilityResult, Never>?
    var result: CapabilityResult?
  }
  private let state = Mutex(State())

  func record(_ event: CapabilityEvent) {
    switch event {
    case .delivered: finish(.works)
    case .failure(let result): state.withLock { $0.lastFailure = result }
    }
  }

  func wait(seconds: Double) async -> CapabilityResult {
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
      finish(state.withLock { $0.lastFailure } ?? .failed(.timedOut))
    }
    return await withCheckedContinuation { continuation in
      let done = state.withLock { state in
        if state.result == nil { state.waiter = continuation }
        return state.result
      }
      if let done { continuation.resume(returning: done) }
    }
  }

  private func finish(_ result: CapabilityResult) {
    let waiter = state.withLock { state -> CheckedContinuation<CapabilityResult, Never>? in
      guard state.result == nil else { return nil }
      state.result = result
      let waiter = state.waiter
      state.waiter = nil
      return waiter
    }
    waiter?.resume(returning: result)
  }
}

/// Opens a pane of the Privacy and Security settings, such as `Privacy_Camera`. Apple does not
/// document these anchors.
@MainActor func openPrivacySettings(_ anchor: String) {
  let address = "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
  if let url = URL(string: address) { NSWorkspace.shared.open(url) }
}
