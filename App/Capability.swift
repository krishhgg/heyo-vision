import AppKit
import Core
import Synchronization

/// What a running capability reports: a delivery, which for each capability is the event that
/// shows it works, a failure, or a permission that no longer reads as granted. Nothing from a
/// frame, an element or an event is passed on.
enum CapabilityEvent: Sendable {
  case delivered
  case failure(CapabilityResult)
  case permissionMissing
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
  /// Stops the capability and returns once it has stopped, including a start still under way.
  func stop() async
}

extension Capability {
  /// Reads the permission status, then starts the capability only if the status is granted, and
  /// waits for its first delivery. A failure does not end the wait, because a camera or a read can
  /// fail once before it works, so at the timeout the last failure is the result, or `timedOut` if
  /// there was none. Cancelling the task, which the permission screen does when the status no
  /// longer reads as granted, ends the test as not tested. The result is returned only after the
  /// session has stopped.
  func test(timeout seconds: Double = 5) async -> CapabilityResult {
    let outcome = FirstDelivery(CapabilityTest(status: status()))
    guard outcome.mayStart else { return .notTested }
    let session = start { outcome.record($0) }
    let result = await withTaskCancellationHandler {
      await outcome.wait(seconds: seconds)
    } onCancel: {
      outcome.record(.permissionMissing)
    }
    await session.stop()
    return result
  }
}

/// Collects a capability's events in a `CapabilityTest` until it has a result, and hands that
/// result to the waiter.
private final class FirstDelivery: Sendable {
  private struct State {
    var test: CapabilityTest
    var waiter: CheckedContinuation<CapabilityResult, Never>?
  }
  private let state: Mutex<State>

  init(_ test: CapabilityTest) { state = Mutex(State(test: test)) }

  var mayStart: Bool { state.withLock { $0.test.result == nil } }

  func record(_ event: CapabilityEvent) {
    update { test in
      switch event {
      case .delivered: test.delivered()
      case .failure(let result): test.failed(result)
      case .permissionMissing: test.permissionMissing()
      }
    }
  }

  func wait(seconds: Double) async -> CapabilityResult {
    DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { [self] in
      update { $0.timedOut() }
    }
    return await withCheckedContinuation { continuation in
      let done = state.withLock { state in
        if state.test.result == nil { state.waiter = continuation }
        return state.test.result
      }
      if let done { continuation.resume(returning: done) }
    }
  }

  private func update(_ change: (inout CapabilityTest) -> Void) {
    let ended = state.withLock {
      state -> (CheckedContinuation<CapabilityResult, Never>, CapabilityResult)? in
      change(&state.test)
      guard let result = state.test.result, let waiter = state.waiter else { return nil }
      state.waiter = nil
      return (waiter, result)
    }
    if let (waiter, result) = ended { waiter.resume(returning: result) }
  }
}

/// Opens a pane of the Privacy and Security settings, such as `Privacy_Camera`. Apple does not
/// document these anchors.
@MainActor func openPrivacySettings(_ anchor: String) {
  let address = "x-apple.systempreferences:com.apple.preference.security?\(anchor)"
  if let url = URL(string: address) { NSWorkspace.shared.open(url) }
}
