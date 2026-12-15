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
  /// A malformed bundle ID reads as unreadable. A blank one cannot be named by any exclusion, and a
  /// bundle ID never holds whitespace, so one with whitespace at either end is malformed too.
  var checkedBundleID: Reading<String> {
    if case .known(let id) = self, !id.isWellFormedName { return .unreadable }
    return self
  }
}

extension Reading where Value == FocusedElement? {
  /// A malformed element reads as unreadable, whoever made it.
  var checkedElement: Reading<FocusedElement?> {
    if case .known(let element?) = self, !element.isWellFormed { return .unreadable }
    return self
  }
}

extension String {
  /// Whether the string is not blank and has no whitespace at either end. Bundle IDs, roles and
  /// subroles never do.
  var isWellFormedName: Bool {
    guard let first, let last else { return false }
    return !first.isWhitespace && !last.isWhitespace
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

/// The role and subrole of the focused Accessibility element, and the app that owns it. The app
/// reads nothing else from the element.
///
/// Outside `Core` the only way to make one is `reading(role:subrole:owner:)`, which refuses a
/// malformed element, and the properties cannot change. The gate checks every element again.
public struct FocusedElement: Equatable, Sendable {
  public static let secureTextField = "AXSecureTextField"

  /// Every Accessibility element has a role, so a reading without one is malformed.
  public let role: String
  public let subrole: String?
  /// The bundle ID of the app whose process owns the element. It can differ from the frontmost
  /// app, as for a floating panel.
  public let owner: String

  /// Makes an element without any check. `reading(role:subrole:owner:)` is the checked way.
  init(role: String, subrole: String?, owner: String) {
    self.role = role
    self.subrole = subrole
    self.owner = owner
  }

  /// A role that is not blank, a subrole that is absent or not blank, and an owner that is not
  /// blank, none of them with whitespace at either end.
  var isWellFormed: Bool {
    role.isWellFormedName && (subrole?.isWellFormedName ?? true) && owner.isWellFormedName
  }

  /// A password field has the subrole `AXSecureTextField`. The role is checked too, so an app
  /// that puts the name in the wrong attribute still stops capture.
  public var isSecureTextField: Bool {
    subrole == Self.secureTextField || role == Self.secureTextField
  }

  /// Turns what the role and subrole reads returned, and the bundle ID of the app that owns the
  /// element, into a reading of the focused element. `owner` is nil when it could not be found.
  ///
  /// The role must be a string. The subrole may be absent, and when it is there it must be a
  /// string. Each string, and the owner, must not be blank or have whitespace at either end.
  /// Anything else is malformed and reads as unreadable, which stops capture as a fault.
  public static func reading(role: AttributeRead, subrole: AttributeRead, owner: String?)
    -> Reading<FocusedElement?>
  {
    if role == .permissionMissing || subrole == .permissionMissing { return .permissionMissing }
    guard case .string(let role) = role, let owner else { return .unreadable }
    let element: FocusedElement
    switch subrole {
    case .absent: element = FocusedElement(role: role, subrole: nil, owner: owner)
    case .string(let subrole): element = FocusedElement(role: role, subrole: subrole, owner: owner)
    default: return .unreadable
    }
    return element.isWellFormed ? .known(element) : .unreadable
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
  /// The frontmost app's bundle ID. No frontmost app, an app without a bundle ID, and an ID that
  /// is blank or has whitespace at either end are all unreadable.
  public var frontmostApp: Reading<String>
  /// The default exclusions apply even when this is not known, because only the user's own entries
  /// can be unreadable.
  public var exclusions: Reading<ExclusionList>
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
    frontmostApp: Reading<String> = .unconfirmed,
    exclusions: Reading<ExclusionList> = .unconfirmed,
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
  /// order is reported: paused, asleep, screen locked, an excluded app frontmost or owning the
  /// focused element, secure text field, secure input, a condition unread for lack of permission,
  /// a condition whose read failed, a condition with no current reading, and then the stream's own
  /// availability.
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
    let focused = conditions.focusedElement.checkedElement
    let exclusions =
      if case .known(let list) = conditions.exclusions { list } else { ExclusionList() }
    if conditions.paused { return .userPaused }
    if conditions.asleep { return .sleep }
    if conditions.screenLocked == .known(true) { return .screenLocked }
    if case .known(let id) = app, exclusions.excludes(id) { return .excludedApp }
    if case .known(let element?) = focused, exclusions.excludes(element.owner) {
      return .excludedApp
    }
    if case .known(let element?) = focused, element.isSecureTextField { return .secureTextField }
    if conditions.secureInput == .known(true) { return .secureInput }
    let unread = [
      app.unknownReason, conditions.exclusions.unknownReason, focused.unknownReason,
      conditions.secureInput.unknownReason, conditions.screenLocked.unknownReason,
    ]
    let order: [CaptureGap.Reason] = [.permissionMissing, .captureFault, .unconfirmed]
    return order.first { unread.contains($0) }
  }
}
