/// A condition the app read, or why it could not read it. The gate treats an unread condition as
/// a stop.
public enum Reading<Value: Equatable & Sendable>: Equatable, Sendable {
  case known(Value)
  /// The app could not read the condition because a permission is missing.
  case permissionMissing
  /// The app could not read the condition for another reason, such as an app that did not answer.
  case unreadable

  /// The stop an unread condition causes, or nil when the condition is known.
  var unknownReason: CaptureGap.Reason? {
    switch self {
    case .known: nil
    case .permissionMissing: .permissionMissing
    case .unreadable: .captureFault
    }
  }
}

/// The role and subrole of the focused Accessibility element. The app reads nothing else from it.
public struct FocusedElement: Equatable, Sendable {
  public static let secureTextField = "AXSecureTextField"

  public var role: String?
  public var subrole: String?

  public init(role: String?, subrole: String?) {
    self.role = role
    self.subrole = subrole
  }

  /// A password field has the subrole `AXSecureTextField`. The role is checked too, so an app
  /// that puts the name in the wrong attribute still stops capture.
  public var isSecureTextField: Bool {
    subrole == Self.secureTextField || role == Self.secureTextField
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

/// What the capture gate knows at one moment. Every reading starts unread and every stream starts
/// with no availability, so a condition that nobody filled in stops capture.
public struct CaptureConditions: Equatable, Sendable {
  /// The frontmost app's bundle ID. An app with no bundle ID, or no frontmost app, is unreadable.
  public var frontmostApp: Reading<String>
  public var exclusions: ExclusionList
  public var secureInput: Reading<Bool>
  /// `.known(nil)` means that no element has focus, which is known and not a stop.
  public var focusedElement: Reading<FocusedElement?>
  /// A stream without an entry stops with `captureFault`.
  public var streams: [CaptureStream: StreamAvailability]
  public var paused: Bool
  public var asleep: Bool
  public var screenLocked: Bool

  public init(
    frontmostApp: Reading<String> = .unreadable, exclusions: ExclusionList = ExclusionList(),
    secureInput: Reading<Bool> = .unreadable,
    focusedElement: Reading<FocusedElement?> = .unreadable,
    streams: [CaptureStream: StreamAvailability] = [:], paused: Bool = false,
    asleep: Bool = false, screenLocked: Bool = false
  ) {
    self.frontmostApp = frontmostApp
    self.exclusions = exclusions
    self.secureInput = secureInput
    self.focusedElement = focusedElement
    self.streams = streams
    self.paused = paused
    self.asleep = asleep
    self.screenLocked = screenLocked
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
  /// input, a condition unread for lack of permission, a condition unread for another reason,
  /// and then the stream's own availability.
  public static func decide(_ conditions: CaptureConditions) -> CaptureDecision {
    let shared = sharedStop(conditions)
    var stops: [CaptureStream: CaptureGap.Reason] = [:]
    for stream in CaptureStream.allCases {
      stops[stream] = shared ?? (conditions.streams[stream] ?? .faulted).stop
    }
    return CaptureDecision(shared: shared, stops: stops)
  }

  private static func sharedStop(_ conditions: CaptureConditions) -> CaptureGap.Reason? {
    if conditions.paused { return .userPaused }
    if conditions.asleep { return .sleep }
    if conditions.screenLocked { return .screenLocked }
    if case .known(let app) = conditions.frontmostApp, conditions.exclusions.excludes(app) {
      return .excludedApp
    }
    if case .known(let element?) = conditions.focusedElement, element.isSecureTextField {
      return .secureTextField
    }
    if conditions.secureInput == .known(true) { return .secureInput }
    let unread = [
      conditions.frontmostApp.unknownReason, conditions.focusedElement.unknownReason,
      conditions.secureInput.unknownReason,
    ]
    if unread.contains(.permissionMissing) { return .permissionMissing }
    if unread.contains(.captureFault) { return .captureFault }
    return nil
  }
}
