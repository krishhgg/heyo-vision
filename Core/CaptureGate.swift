/// A condition the app read, or why it has no reading. The gate treats every case but `known` as
/// a stop.
public enum Reading<Value: Equatable & Sendable>: Equatable, Sendable {
  case known(Value)
  /// The app could not read the condition because a permission is missing.
  case permissionMissing
  /// A read failed, for example because an app did not answer or answered with a malformed value.
  case unreadable
  /// The app has no reading that is still current, for example because none has finished since
  /// the frontmost app changed.
  case unconfirmed

  /// The stop an unread condition causes, or nil when the condition is known.
  var unknownReason: CaptureGap.Reason? {
    switch self {
    case .known: nil
    case .permissionMissing: .permissionMissing
    case .unreadable: .captureFault
    case .unconfirmed: .unconfirmed
    }
  }
}

extension Reading where Value == String {
  /// A blank bundle ID reads as unreadable, because no exclusion can name it.
  var checkedBundleID: Reading<String> {
    if case .known(let id) = self, id.allSatisfy(\.isWhitespace) { return .unreadable }
    return self
  }
}

/// What one Accessibility attribute read returned.
public enum AttributeRead: Equatable, Sendable {
  /// The call succeeded with a string.
  case string(String)
  /// The call succeeded with a value that is not a string.
  case notAString
  /// The element has no such attribute, or no value for it.
  case absent
  /// Accessibility access is missing.
  case permissionMissing
  /// The call failed for another reason, such as an app that did not answer in time.
  case failed
}

/// The role and subrole of the focused Accessibility element. The app reads nothing else from it.
public struct FocusedElement: Equatable, Sendable {
  public static let secureTextField = "AXSecureTextField"

  /// Every Accessibility element has a role, so a reading without one is malformed.
  public var role: String
  public var subrole: String?

  public init(role: String, subrole: String?) {
    self.role = role
    self.subrole = subrole
  }

  /// A password field has the subrole `AXSecureTextField`. The role is checked too, so an app
  /// that puts the name in the wrong attribute still stops capture.
  public var isSecureTextField: Bool {
    subrole == Self.secureTextField || role == Self.secureTextField
  }

  /// Turns what the role and subrole reads returned into a reading of the focused element.
  ///
  /// The role must be a string that is not blank. The subrole may be absent, and when it is there
  /// it must be a string that is not blank. Anything else is malformed and reads as unreadable,
  /// which stops capture as a fault.
  public static func reading(role: AttributeRead, subrole: AttributeRead)
    -> Reading<FocusedElement?>
  {
    if role == .permissionMissing || subrole == .permissionMissing { return .permissionMissing }
    guard case .string(let role) = role, !role.allSatisfy(\.isWhitespace) else {
      return .unreadable
    }
    switch subrole {
    case .absent: return .known(FocusedElement(role: role, subrole: nil))
    case .string(let subrole) where !subrole.allSatisfy(\.isWhitespace):
      return .known(FocusedElement(role: role, subrole: subrole))
    default: return .unreadable
    }
  }
}

/// Whether one stream can record, apart from the stops that cover every stream.
public enum StreamAvailability: Equatable, Sendable {
  case available
  case permissionMissing
  case cameraInUse
  case faulted

  var stop: CaptureGap.Reason? {
    switch self {
    case .available: nil
    case .permissionMissing: .permissionMissing
    case .cameraInUse: .cameraInUse
    case .faulted: .captureFault
    }
  }
}

/// What the capture gate knows at one moment. Every reading starts unconfirmed and every stream
/// starts with no availability, so a condition that nobody filled in stops capture.
public struct CaptureConditions: Equatable, Sendable {
  /// The frontmost app's bundle ID. No frontmost app, an app without a bundle ID and a blank ID
  /// are all unreadable.
  public var frontmostApp: Reading<String>
  public var exclusions: ExclusionList
  public var secureInput: Reading<Bool>
  /// `.known(nil)` means that no element has focus, which is known and not a stop.
  public var focusedElement: Reading<FocusedElement?>
  /// True while the screen is locked or another user's session is on the console.
  public var screenLocked: Reading<Bool>
  /// A stream without an entry stops as unconfirmed.
  public var streams: [CaptureStream: StreamAvailability]
  public var paused: Bool
  public var asleep: Bool

  public init(
    frontmostApp: Reading<String> = .unconfirmed, exclusions: ExclusionList = ExclusionList(),
    secureInput: Reading<Bool> = .unconfirmed,
    focusedElement: Reading<FocusedElement?> = .unconfirmed,
    screenLocked: Reading<Bool> = .unconfirmed, streams: [CaptureStream: StreamAvailability] = [:],
    paused: Bool = false, asleep: Bool = false
  ) {
    self.frontmostApp = frontmostApp
    self.exclusions = exclusions
    self.secureInput = secureInput
    self.focusedElement = focusedElement
    self.screenLocked = screenLocked
    self.streams = streams
    self.paused = paused
    self.asleep = asleep
  }
}

/// The gate's answer at one moment. Only `CaptureGate.decide(_:)` makes one, and it gives every
/// stream an answer, so a stream with no stop is one the gate allowed.
public struct CaptureDecision: Equatable, Sendable {
  /// The stop that covers every stream, if one holds.
  public let shared: CaptureGap.Reason?
  /// Why each stopped stream stopped.
  public let stops: [CaptureStream: CaptureGap.Reason]

  public func allows(_ stream: CaptureStream) -> Bool { stops[stream] == nil }
  public var allowsAll: Bool { stops.isEmpty }
}

public enum CaptureGate {
  /// Decides, for each stream, whether it may record. When several stops hold, the first in this
  /// order is reported: paused, asleep, screen locked, excluded app, secure text field, secure
  /// input, a condition unread for lack of permission, a condition whose read failed, a condition
  /// with no current reading, and then the stream's own availability.
  public static func decide(_ conditions: CaptureConditions) -> CaptureDecision {
    let shared = sharedStop(conditions)
    var stops: [CaptureStream: CaptureGap.Reason] = [:]
    for stream in CaptureStream.allCases {
      if let shared {
        stops[stream] = shared
      } else if let availability = conditions.streams[stream] {
        stops[stream] = availability.stop
      } else {
        stops[stream] = .unconfirmed
      }
    }
    return CaptureDecision(shared: shared, stops: stops)
  }

  private static func sharedStop(_ conditions: CaptureConditions) -> CaptureGap.Reason? {
    let app = conditions.frontmostApp.checkedBundleID
    if conditions.paused { return .userPaused }
    if conditions.asleep { return .sleep }
    if conditions.screenLocked == .known(true) { return .screenLocked }
    if case .known(let id) = app, conditions.exclusions.excludes(id) { return .excludedApp }
    if case .known(let element?) = conditions.focusedElement, element.isSecureTextField {
      return .secureTextField
    }
    if conditions.secureInput == .known(true) { return .secureInput }
    let unread = [
      app.unknownReason, conditions.focusedElement.unknownReason,
      conditions.secureInput.unknownReason, conditions.screenLocked.unknownReason,
    ]
    let order: [CaptureGap.Reason] = [.permissionMissing, .captureFault, .unconfirmed]
    return order.first { unread.contains($0) }
  }
}
