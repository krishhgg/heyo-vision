/// A macOS permission the app needs, one for each capture stream. The raw values are written to
/// verification evidence and never change.
public enum Permission: String, Codable, CodingKeyRepresentable, CaseIterable, Sendable {
  case camera
  case screenRecording
  case accessibility
  case inputMonitoring

  /// The stream that stops when this permission is missing.
  public var stream: CaptureStream {
    switch self {
    case .camera: .gaze
    case .screenRecording: .screen
    case .accessibility: .focusedElement
    case .inputMonitoring: .input
    }
  }
}

/// What macOS reports for one permission in the running process. The raw values are written to
/// verification evidence and never change.
public enum PermissionState: String, Codable, Sendable {
  case granted
  case denied
  case notAsked
  /// macOS answered with a value outside the ones its documentation lists.
  case unknown

  /// Maps the raw value of `AVAuthorizationStatus`: 0 not determined, 1 restricted, 2 denied and
  /// 3 authorized. Restricted reads as denied, because the user cannot grant it either.
  public init(cameraAuthorization raw: Int) {
    self =
      switch raw {
      case 0: .notAsked
      case 1, 2: .denied
      case 3: .granted
      default: .unknown
      }
  }

  /// Maps the raw value of `IOHIDAccessType` for listen access: 0 granted, 1 denied and 2 unknown,
  /// which is what macOS answers before it has asked the user.
  public init(listenAccess raw: UInt32) {
    self =
      switch raw {
      case 0: .granted
      case 1: .denied
      case 2: .notAsked
      default: .unknown
      }
  }

  /// Screen Recording and Accessibility answer only yes or no, so a permission that macOS has not
  /// asked about yet reads as denied.
  public init(trusted: Bool) {
    self = trusted ? .granted : .denied
  }
}

/// What a capability test found: whether the capability works, not only whether its permission
/// reads as granted. The raw values are written to verification evidence and never change.
public struct CapabilityResult: Codable, Equatable, Sendable {
  public enum Outcome: String, Codable, Sendable {
    /// The camera delivered a frame, screen capture delivered a frame, a read of the focused
    /// element's role succeeded, or a listen-only event tap was made.
    case works
    case failed
    /// The permission is not granted, so the test did not run, because using the capability
    /// could make macOS ask.
    case notTested
    /// The Mac has no camera, or no display to capture.
    case unavailable
  }

  public enum Failure: String, Codable, Sendable {
    case timedOut
    /// macOS refused for lack of the permission.
    case permissionRefused
    /// Another error, whose code is in `code`.
    case systemError
    /// The session did not stop within `CapabilityTest.stopDeadline`. It still stops once the
    /// system call it waits for returns.
    case didNotStop
    /// macOS answered with a value that does not match what the person set up, such as a lock
    /// key that read as locked before the person locked the screen.
    case unexpectedReading
  }

  public let outcome: Outcome
  public let failure: Failure?
  /// The error code macOS returned, when it returned one.
  public let code: Int?

  private init(_ outcome: Outcome, failure: Failure? = nil, code: Int? = nil) {
    self.outcome = outcome
    self.failure = failure
    self.code = code
  }

  public static let works = CapabilityResult(.works)
  public static let notTested = CapabilityResult(.notTested)
  public static let unavailable = CapabilityResult(.unavailable)

  public static func failed(_ failure: Failure, code: Int? = nil) -> CapabilityResult {
    CapabilityResult(.failed, failure: failure, code: code)
  }
}
