/// One capability test as its events arrive. The first event that ends the test sets the result,
/// and every later event is ignored.
public struct CapabilityTest: Sendable {
  public private(set) var result: CapabilityResult?
  private var lastFailure: CapabilityResult?

  /// Begins a test with the status read just before the capability would start. A test whose
  /// permission is not granted ends at once as not tested, and the capability must not start,
  /// because using it could make macOS ask.
  public init(status: PermissionState) {
    if status != .granted { result = .notTested }
  }

  /// A delivery ends the test as working.
  public mutating func delivered() { end(.works) }

  /// A failure does not end the test, because a camera or a read can fail once before it works.
  public mutating func failed(_ failure: CapabilityResult) {
    if result == nil { lastFailure = failure }
  }

  /// A permission that no longer reads as granted ends the test as not tested, even after a
  /// failure, because using the capability could make macOS ask.
  public mutating func permissionMissing() { end(.notTested) }

  /// The timeout ends the test with the last failure, or `timedOut` if there was none.
  public mutating func timedOut() { end(lastFailure ?? .failed(.timedOut)) }

  private mutating func end(_ value: CapabilityResult) {
    if result == nil { result = value }
  }

  /// How long a test waits for its session's stop, in seconds.
  public static let stopDeadline: Double = 3

  /// The result a test reports once its session's stop has returned, or with `stop` nil once
  /// `stopDeadline` has passed. A cancellation wins, because the permission screen cancels a test
  /// whose permission no longer reads as granted, also after a delivery or during the stop. Then a
  /// stop that failed or did not finish wins, because the capability may still run. Otherwise the
  /// recorded result stands.
  public static func reported(
    _ recorded: CapabilityResult, stop: SessionStop?, cancelled: Bool
  ) -> CapabilityResult {
    if cancelled { return .notTested }
    switch stop {
    case nil: return .failed(.didNotStop)
    case .failed(let code): return .failed(.systemError, code: code)
    case .stopped: return recorded
    }
  }
}

/// How a capability session's stop ended.
public enum SessionStop: Equatable, Sendable {
  /// The session stopped, or it never started.
  case stopped
  /// The system stop call failed with this error code.
  case failed(code: Int?)
}

/// The start and the stop of one capability session whose start takes time, such as a camera
/// session or a screen stream. A stop can come at any point. After it the session must not start,
/// a session that never started needs no stop, and a start under way must be followed by exactly
/// one stop.
public struct SessionLifecycle: Sendable {
  private enum Phase { case idle, starting, running, ended }
  private var phase = Phase.idle
  private var stopRequested = false
  private var stoppedItself = false

  /// What the caller of `stop` must do.
  public enum Stop: Equatable, Sendable {
    /// Nothing runs and nothing can start, so the caller waits for nothing.
    case nothingToStop
    /// The session runs, and the caller must stop it now.
    case stopNow
    /// A start is under way, and its caller stops the session once the start returns.
    case startUnderWay
  }

  public init() {}

  /// Asked just before the system start call. After a stop it returns false, and the caller then
  /// starts nothing.
  public mutating func mayStart() -> Bool {
    guard phase == .idle, !stopRequested else { return false }
    phase = .starting
    return true
  }

  /// Records that the system start call returned and the session runs. It returns true when a
  /// stop came while the session started, and the caller must then stop the session itself.
  public mutating func started() -> Bool {
    guard phase == .starting else { return false }
    phase = stopRequested ? .ended : .running
    return stopRequested
  }

  /// Records a stop. A session that has not reached its system start call can no longer start, so
  /// there is nothing to wait for. A session that is still starting is stopped by the caller of
  /// `started`.
  public mutating func stop() -> Stop {
    stopRequested = true
    switch phase {
    case .idle, .ended: return .nothingToStop
    case .starting: return .startUnderWay
    case .running:
      phase = .ended
      return .stopNow
    }
  }

  /// Records that the session stopped on its own, as a screen stream does when it reports an
  /// error. The session then needs no stop.
  public mutating func stoppedOnItsOwn() {
    phase = .ended
    stoppedItself = true
  }

  /// The result of a system stop call that failed with `code`. After the session stopped on its
  /// own the failure is not reported, because the session is stopped.
  public func failedStop(code: Int?) -> SessionStop {
    stoppedItself ? .stopped : .failed(code: code)
  }
}
