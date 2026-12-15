import Foundation

/// A moment on the clock the capture gate measures the age of its readings with.
///
/// It counts nanoseconds from boot and keeps counting while the Mac sleeps, as
/// `mach_continuous_time` does, so a reading taken before a sleep is out of date after it even
/// when no wake notification arrives. It is not `MonotonicTime`, which stops during sleep.
public struct GateTime: Equatable, Sendable {
  public var boot: UUID
  public var nanoseconds: Int64

  public init(boot: UUID, nanoseconds: Int64) {
    self.boot = boot
    self.nanoseconds = nanoseconds
  }
}

/// A change the app learned of from a notification. A notification only makes the gate react
/// sooner. The gate stays correct when one is late or never arrives.
public enum GateEvent: Equatable, Sendable {
  /// Another app became frontmost.
  case appActivated
  /// The Mac is about to sleep.
  case willSleep
  /// The Mac woke.
  case didWake
  /// The screen locked, or this user's session left the console.
  case locked
  /// The screen unlocked, or this user's session returned to the console.
  case unlocked
}

/// The conditions the app reads again at every decision, because each read is cheap.
public struct LiveConditions: Equatable, Sendable {
  /// The frontmost app's bundle ID, or `.unreadable` when there is no frontmost app or it has no
  /// bundle ID.
  public var frontmostApp: Reading<String>
  public var exclusions: ExclusionList
  public var secureInput: Bool
  public var accessibilityTrusted: Bool
  public var paused: Bool
  public var streams: [CaptureStream: StreamAvailability]

  public init(
    frontmostApp: Reading<String>, exclusions: ExclusionList, secureInput: Bool,
    accessibilityTrusted: Bool, paused: Bool, streams: [CaptureStream: StreamAvailability]
  ) {
    self.frontmostApp = frontmostApp
    self.exclusions = exclusions
    self.secureInput = secureInput
    self.accessibilityTrusted = accessibilityTrusted
    self.paused = paused
    self.streams = streams
  }
}

/// Marks one focus read, so that its result can be checked against what happened while it ran.
/// Only `GateReadings` makes one.
public struct FocusTicket: Equatable, Sendable {
  let serial: Int
  let epoch: Int
  let started: GateTime
  let frontmostApp: Reading<String>
}

/// The capture gate's readings of the conditions that are too slow to read at every decision,
/// and the rules for when each still counts.
///
/// The app reads the focused element on a schedule and the lock state when it falls due, tells
/// this value about transitions it hears of, and passes the cheap conditions in at every decision.
/// A transition discards the focus reading, and a result from a read that started before it is
/// thrown away. A focus reading counts only under the frontmost app it was read under. A known
/// reading counts only until it is `maximumAge` old, measured from when its read started. A read
/// that failed is kept until a newer reading replaces it, so it reports a fault even when it ran
/// long. Time going back or a new boot discards every reading.
public struct GateReadings: Equatable, Sendable {
  /// How long a known reading stays current, counted from when its read started.
  public static let maximumAge = Duration.milliseconds(300)
  /// How often the app reads the focused element and the lock state.
  public static let readInterval = Duration.milliseconds(100)
  /// How long a sleep notice stops capture when no wake notice follows it.
  public static let sleepNoticeLimit = Duration.seconds(30)

  private struct Timed<Value: Equatable & Sendable>: Equatable, Sendable {
    var reading: Reading<Value>
    var started: GateTime
  }

  private var focus: Timed<FocusedElement?>?
  /// The ticket of the read that `focus` came from.
  private var focusTicket: FocusTicket?
  private var session: Timed<Bool>?
  private var sleepNotice: GateTime?
  /// Goes up at every transition. A ticket from an earlier epoch is out of date.
  private var epoch = 0
  private var serial = 0
  private var latest: GateTime?
  private var lastApp: Reading<String>?
  private var lastTrusted: Bool?
  private var lastPaused: Bool?

  public init() {}

  /// Starts a focus read under `frontmostApp`. Pass the ticket back with the result.
  public mutating func startFocusRead(frontmostApp: Reading<String>, at time: GateTime)
    -> FocusTicket
  {
    let app = frontmostApp.checkedBundleID
    observe(time)
    observe(app: app)
    serial += 1
    return FocusTicket(serial: serial, epoch: epoch, started: time, frontmostApp: app)
  }

  /// Keeps the result of the read that `ticket` started, unless a transition came after the read
  /// started or a read that started later has already finished. Returns whether it was kept.
  @discardableResult
  public mutating func finishFocusRead(_ ticket: FocusTicket, _ result: Reading<FocusedElement?>)
    -> Bool
  {
    guard ticket.epoch == epoch, ticket.serial > focusTicket?.serial ?? 0 else { return false }
    focus = Timed(reading: result, started: ticket.started)
    focusTicket = ticket
    return true
  }

  /// Keeps a reading of whether the screen is locked or another user's session is on the console,
  /// from a read that started at `time`.
  public mutating func recordSession(_ locked: Reading<Bool>, at time: GateTime) {
    observe(time)
    session = Timed(reading: locked, started: time)
  }

  /// Whether the lock state should be read again, because there is no reading or the one there is
  /// is at least `readInterval` old.
  public func sessionIsDue(at time: GateTime) -> Bool {
    guard let session else { return true }
    return !Self.isYounger(than: Self.readInterval, session.started, at: time)
  }

  /// Applies a transition the app heard of from a notification.
  public mutating func note(_ event: GateEvent, at time: GateTime) {
    observe(time)
    discardFocus()
    switch event {
    case .appActivated: break
    case .willSleep: sleepNotice = time
    case .didWake:
      sleepNotice = nil
      session = nil
    case .locked: session = Timed(reading: .known(true), started: time)
    case .unlocked: session = nil
    }
  }

  /// Decides at `time` from the readings that still count and the conditions read just now. A
  /// change of frontmost app, of Accessibility trust or of the pause switch since the last call is
  /// a transition and discards the focus reading first.
  public mutating func decide(_ live: LiveConditions, at time: GateTime) -> CaptureDecision {
    let app = live.frontmostApp.checkedBundleID
    observe(time)
    observe(app: app)
    if let lastTrusted, lastTrusted != live.accessibilityTrusted { discardFocus() }
    if let lastPaused, lastPaused != live.paused { discardFocus() }
    lastTrusted = live.accessibilityTrusted
    lastPaused = live.paused
    let conditions = CaptureConditions(
      frontmostApp: app, exclusions: live.exclusions, secureInput: .known(live.secureInput),
      focusedElement: live.accessibilityTrusted
        ? focusReading(under: app, at: time) : .permissionMissing,
      screenLocked: current(session, at: time), streams: live.streams, paused: live.paused,
      asleep: sleepNotice.map { Self.isYounger(than: Self.sleepNoticeLimit, $0, at: time) } ?? false
    )
    return CaptureGate.decide(conditions)
  }

  private func focusReading(under app: Reading<String>, at time: GateTime)
    -> Reading<FocusedElement?>
  {
    guard focusTicket?.frontmostApp == app else { return .unconfirmed }
    return current(focus, at: time)
  }

  /// A known reading counts until it is `maximumAge` old. A failed read stops capture whatever its
  /// age, so it counts until it is replaced.
  private func current<Value>(_ timed: Timed<Value>?, at time: GateTime) -> Reading<Value> {
    guard let timed else { return .unconfirmed }
    guard case .known = timed.reading else { return timed.reading }
    return Self.isYounger(than: Self.maximumAge, timed.started, at: time)
      ? timed.reading : .unconfirmed
  }

  private static func isYounger(than limit: Duration, _ start: GateTime, at time: GateTime) -> Bool
  {
    let (seconds, attoseconds) = limit.components
    let age = time.nanoseconds - start.nanoseconds
    return start.boot == time.boot && age >= 0
      && age < seconds * 1_000_000_000 + attoseconds / 1_000_000_000
  }

  /// Time going back, or a new boot, discards every reading and every remembered condition.
  private mutating func observe(_ time: GateTime) {
    if let latest, latest.boot != time.boot || time.nanoseconds < latest.nanoseconds {
      discardFocus()
      session = nil
      sleepNotice = nil
      lastApp = nil
      lastTrusted = nil
      lastPaused = nil
    }
    latest = time
  }

  private mutating func observe(app: Reading<String>) {
    if let lastApp, lastApp != app { discardFocus() }
    lastApp = app
  }

  private mutating func discardFocus() {
    focus = nil
    focusTicket = nil
    epoch += 1
  }
}
