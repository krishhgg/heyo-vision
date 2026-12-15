import Foundation

/// One value from the session dictionary, told apart by its type.
public enum SessionField: Equatable, Sendable {
  case absent
  case boolean(Bool)
  /// Present but not a Core Foundation Boolean. A number is malformed too, although Swift would
  /// convert a 0 or a 1 to a Boolean.
  case malformed

  public init(_ value: Any?) {
    guard let value else {
      self = .absent
      return
    }
    let object = value as AnyObject
    if CFGetTypeID(object) == CFBooleanGetTypeID(), let flag = object as? Bool {
      self = .boolean(flag)
    } else {
      self = .malformed
    }
  }
}

/// The two fields of the session dictionary that the capture gate reads.
public struct SessionObservation: Equatable, Sendable {
  /// Whether this user's session is the one on the console.
  public var onConsole: SessionField
  /// Whether the screen is locked. The key is absent while the screen is unlocked.
  public var screenLocked: SessionField

  public init(onConsole: SessionField, screenLocked: SessionField) {
    self.onConsole = onConsole
    self.screenLocked = screenLocked
  }

  /// A session off the console stops capture whatever its lock field says, and the gate ignores
  /// that field. A session on the console is unlocked only when its lock field is false or absent.
  /// Every other combination is unreadable.
  var state: SessionState {
    switch (onConsole, screenLocked) {
    case (.boolean(false), _): .offConsole
    case (.boolean(true), .boolean(true)): .locked
    case (.boolean(true), .boolean(false)), (.boolean(true), .absent): .unlocked
    default: .unreadable
    }
  }
}

/// What one session observation means to the capture gate.
enum SessionState: Equatable, Sendable {
  case unlocked, locked, offConsole, unreadable

  /// Whether the session is off the console. The lock is a separate fact.
  var offConsole: Reading<Bool> {
    switch self {
    case .unlocked, .locked: .known(false)
    case .offConsole: .known(true)
    case .unreadable: .unreadable
    }
  }
}
