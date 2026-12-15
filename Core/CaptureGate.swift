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
  /// A malformed bundle ID reads as unreadable, because no exclusion can be checked against it.
  var checkedBundleID: Reading<String> {
    if case .known(let id) = self, !id.isWellFormedName { return .unreadable }
    return self
  }
}

extension String {
  /// Whether the string is a name the gate can compare: at least one character, and only ASCII
  /// letters, digits, periods, hyphens and underscores. Accessibility roles and subroles are
  /// such names, and so is nearly every bundle ID. Whitespace, control characters and letters
  /// from other scripts could make two different names look or compare alike, so a name with
  /// any of them is malformed.
  var isWellFormedName: Bool {
    !isEmpty
      && utf8.allSatisfy { byte in
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
          UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "."), UInt8(ascii: "-"),
          UInt8(ascii: "_"):
          true
        default: false
        }
      }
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

/// What the app read of the focused Accessibility element: its role, its subrole and the app
/// that owns it. The app reads nothing else from the element.
///
/// A part that could not be read is nil and makes the element incomplete. The gate stops on an
/// incomplete element, but first it reports what the parts it has show, so a secure text field
/// or an excluded owner is logged as such even when another read failed or Accessibility access
/// was missing for it.
///
/// Outside `Core` the only way to make one is `reading(role:subrole:owner:)`, and the properties
/// cannot change. The gate checks every element again.
public struct FocusedElement: Equatable, Sendable {
  public static let secureTextField = "AXSecureTextField"

  /// Every Accessibility element has a role, so nil means the role could not be read.
  public let role: String?
  /// Nil when the element has no subrole, which is normal, or when its read failed.
  public let subrole: String?
  /// The bundle ID of the app whose process owns the element, or nil when it could not be found.
  /// It can differ from the frontmost app, as for a floating panel.
  public let owner: String?
  /// False when the subrole read failed, which nil alone cannot say.
  let subroleWasRead: Bool
  /// True when the role or the subrole read said that Accessibility access is missing. The
  /// element is then incomplete, and the gate reports the missing permission and not a fault.
  let permissionMissing: Bool

  /// Makes an element without any check. `reading(role:subrole:owner:)` is the checked way.
  init(
    role: String?, subrole: String?, owner: String?, subroleWasRead: Bool = true,
    permissionMissing: Bool = false
  ) {
    self.role = role
    self.subrole = subrole
    self.owner = owner
    self.subroleWasRead = subroleWasRead
    self.permissionMissing = permissionMissing
  }

  /// The element with every malformed part removed, so that nothing compares against a name the
  /// gate cannot trust.
  var checked: FocusedElement {
    let role = role.flatMap { $0.isWellFormedName ? $0 : nil }
    let owner = owner.flatMap { $0.isWellFormedName ? $0 : nil }
    let subroleIsUsable = subrole?.isWellFormedName ?? true
    return FocusedElement(
      role: role, subrole: subroleIsUsable ? subrole : nil, owner: owner,
      subroleWasRead: subroleWasRead && subroleIsUsable, permissionMissing: permissionMissing)
  }

  /// Whether the role, the subrole and the owner were all read. Only a checked element answers
  /// this for malformed parts.
  var isComplete: Bool { role != nil && owner != nil && subroleWasRead }

  /// Why a part of the element is missing, or nil when it is complete. A read that said
  /// Accessibility access is missing comes before any other failed part.
  var failure: Reading<FocusedElement?>? {
    if permissionMissing { return .permissionMissing }
    return checked.isComplete ? nil : .unreadable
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
  /// string. Each string, and the owner, must be a well-formed name. A part that is anything else
  /// is left out, and the element is incomplete, which stops capture as a fault unless the other
  /// parts show a secure text field or an excluded owner. A read that says Accessibility access
  /// is missing leaves its part out in the same way, and the stop is then a missing permission
  /// unless a stop earlier in the gate's order holds.
  public static func reading(role: AttributeRead, subrole: AttributeRead, owner: String?)
    -> Reading<FocusedElement?>
  {
    let roleName: String? = if case .string(let name) = role { name } else { nil }
    let subroleName: String? = if case .string(let name) = subrole { name } else { nil }
    let element = FocusedElement(
      role: roleName, subrole: subroleName, owner: owner,
      subroleWasRead: subroleName != nil || subrole == .absent,
      permissionMissing: role == .permissionMissing || subrole == .permissionMissing)
    return .known(element.checked)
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
  /// is not a well-formed name are all unreadable.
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
        // Only gaze uses the camera, so the camera reason on another stream is a mistake by the
        // caller. The stream still stops, with a reason that does not mislead.
        let misplaced = availability == .cameraInUse && stream != .gaze
        stops[stream] = misplaced ? .captureFault : availability.stop
      } else {
        stops[stream] = .unconfirmed
      }
    }
    return CaptureDecision(shared: shared, stops: stops)
  }

  private static func sharedStop(_ conditions: CaptureConditions) -> CaptureGap.Reason? {
    let app = conditions.frontmostApp.checkedBundleID
    // What the focused element shows is used even when the element is incomplete, and what it
    // lacks is counted as a failed read below.
    var element: FocusedElement?
    var focusUnread = conditions.focusedElement.unknownReason
    if case .known(let read?) = conditions.focusedElement {
      element = read.checked
      focusUnread = read.failure?.unknownReason
    }
    let exclusions =
      if case .known(let list) = conditions.exclusions { list } else { ExclusionList() }
    if conditions.paused { return .userPaused }
    if conditions.asleep { return .sleep }
    if conditions.screenLocked == .known(true) { return .screenLocked }
    if case .known(let id) = app, exclusions.excludes(id) { return .excludedApp }
    if let owner = element?.owner, exclusions.excludes(owner) { return .excludedApp }
    if element?.isSecureTextField == true { return .secureTextField }
    if conditions.secureInput == .known(true) { return .secureInput }
    let unread = [
      app.unknownReason, conditions.exclusions.unknownReason, focusUnread,
      conditions.secureInput.unknownReason, conditions.screenLocked.unknownReason,
    ]
    let order: [CaptureGap.Reason] = [.permissionMissing, .captureFault, .unconfirmed]
    return order.first { unread.contains($0) }
  }
}
