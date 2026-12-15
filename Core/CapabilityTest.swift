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
}

/// The start and the stop of one capability session whose start takes time, such as a camera
/// session or a screen stream. A stop can come at any point. After it the session must not start,
/// a session that never started needs no stop, and a start under way must be followed by exactly
/// one stop.
public struct SessionLifecycle: Sendable {
  private enum Phase { case idle, starting, running, ended }
  private var phase = Phase.idle
  private var stopRequested = false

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

  /// Records a stop. It returns true only for a session that runs, which the caller must then
  /// stop. A session that is still starting is stopped by the caller of `started`.
  public mutating func stop() -> Bool {
    stopRequested = true
    guard phase == .running else { return false }
    phase = .ended
    return true
  }
}
