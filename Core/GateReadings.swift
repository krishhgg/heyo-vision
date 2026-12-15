import Foundation

/// A moment on the clock the capture gate measures the age of its readings with.
///
/// `nanoseconds` counts from boot and keeps counting while the Mac sleeps, as
/// `mach_continuous_time` does, so a reading taken before a sleep is out of date after it even
/// when no wake notification arrives. It is not `MonotonicTime`, which stops during sleep.
/// `sleptNanoseconds` is how long the Mac has slept since boot. It is the gap between that clock
/// and one that stops during sleep, so when it grows, the Mac has slept and woken.
public struct GateTime: Equatable, Sendable {
  /// The widest span between the two reads of the clock that stops during sleep that
  /// `init(boot:continuous:uptimeBefore:uptimeAfter:)` accepts.
  public static let measurementLimit = Duration.milliseconds(1)

  public var boot: UUID
  public var nanoseconds: Int64
  public var sleptNanoseconds: Int64

  public init(boot: UUID, nanoseconds: Int64, sleptNanoseconds: Int64) {
    self.boot = boot
    self.nanoseconds = nanoseconds
    self.sleptNanoseconds = sleptNanoseconds
  }

  /// Builds a time from one read of the clock that runs through sleep, taken between two reads of
  /// the clock that stops during sleep, all in nanoseconds. The time slept is measured against the
  /// midpoint of the two, so it is off by at most half their span. Returns nil when the span is
  /// wider than `measurementLimit`, because the time slept would be too uncertain.
  public init?(boot: UUID, continuous: UInt64, uptimeBefore: UInt64, uptimeAfter: UInt64) {
    guard uptimeBefore <= uptimeAfter,
      uptimeAfter - uptimeBefore <= UInt64(Self.measurementLimit.nanoseconds),
      let continuous = Int64(exactly: continuous),
      let uptime = Int64(exactly: uptimeBefore + (uptimeAfter - uptimeBefore) / 2)
    else { return nil }
    self.init(boot: boot, nanoseconds: continuous, sleptNanoseconds: continuous - uptime)
  }
}

/// A change the app learned of from a notification. A notification only makes the gate react
/// sooner. The gate stays correct when one is late or never arrives, except for the limits that
/// `docs/decisions.md` states.
public enum GateEvent: Equatable, Sendable {
  /// Another app became frontmost. The lock reading falls due at once.
  case appActivated
  /// The focused element changed inside the frontmost app.
  case focusChanged
  /// The Mac is about to sleep.
  case willSleep
  /// The Mac woke.
  case didWake
  /// The screen locked.
  case locked
  /// The screen unlocked.
  case unlocked
  /// This user's session stopped being the active one, as at a switch to another user. The
  /// session is off the console until the next dictionary reading.
  case sessionResigned
  /// This user's session became the active one again. That shows neither that it is on the
  /// console nor that the screen is unlocked, so the console is unknown until the next dictionary
  /// reading.
  case sessionActivated
}

/// Whether the app hears when the focused element changes inside the frontmost app.
public enum FocusObservation: Equatable, Sendable {
  /// The app is registered for the frontmost app's focus changes.
  case observing
  /// The app is still registering for the frontmost app's focus changes.
  case pending
  /// The frontmost app refused the registration, or the registration could not be made.
  case failed
}

/// The conditions the app reads again at every decision, because each read is cheap.
public struct LiveConditions: Equatable, Sendable {
  /// The frontmost app's bundle ID, or `.unreadable` when there is no frontmost app or it has no
  /// bundle ID.
  public var frontmostApp: Reading<String>
  public var exclusions: Reading<ExclusionList>
  public var secureInput: Bool
  public var accessibilityTrusted: Bool
  public var focusObservation: FocusObservation
  public var paused: Bool
  /// The frontmost app's process ID at each point where the app took it during the decision. They
  /// differ when the frontmost app changed during the reads. Two instances of an app can share a
  /// bundle ID, so the process IDs are compared.
  public var frontmostProcessIDs: [Int32?]

  public init(
    frontmostApp: Reading<String>, exclusions: Reading<ExclusionList>, secureInput: Bool,
    accessibilityTrusted: Bool, focusObservation: FocusObservation, paused: Bool,
    frontmostProcessIDs: [Int32?] = []
  ) {
    self.frontmostApp = frontmostApp
    self.exclusions = exclusions
    self.secureInput = secureInput
    self.accessibilityTrusted = accessibilityTrusted
    self.focusObservation = focusObservation
    self.paused = paused
    self.frontmostProcessIDs = frontmostProcessIDs
  }
}

/// Marks one focus read, so that its result can be checked against what happened while it ran.
/// Only `GateReadings` makes one, and it counts only in the value that made it. The newest read
/// started is not always the one that sampled last, so focus reads must not overlap.
public struct FocusTicket: Equatable, Sendable {
  let serial: Int
  let epoch: Int
  let started: GateTime
  let frontmostApp: Reading<String>
}

/// Marks one poll of the permissions, so that its result can be checked against what happened
/// while it ran. Only `GateReadings` makes one, and it counts only in the value that made it.
/// Polls must not overlap, for the same reason as focus reads.
public struct PermissionTicket: Equatable, Sendable {
  let serial: Int
  let epoch: Int
  let started: GateTime
}

/// The capture gate's readings of the conditions that are too slow to read at every decision,
/// and the rules for when each still counts.
///
/// The app reads the focused element and the lock state on a schedule and polls the permissions,
/// tells this value about transitions it hears of, and passes the cheap conditions in at every
/// decision. A transition discards the focus reading, and a result from a read that started before
/// it is thrown away. A focus reading counts only under the frontmost app it was read under. A
/// known reading counts only until its maximum age, measured from when its read started. A read
/// that failed is kept until a newer reading replaces it, so it reports a fault even when it ran
/// long. A sleep notice stops capture until there is evidence of a wake, and a lock holds until
/// there is evidence of an unlock. Whether the session is on the console is a separate fact, and
/// no reading of it adds or ends a lock. A wake discards every reading. Time going back, a time
/// slept that shrinks and arithmetic that overflows discard every reading and keep the sleep and
/// the lock. A new boot discards everything.
public struct GateReadings: Equatable, Sendable {
  /// How long a known focus or lock reading stays current, counted from when its read started.
  public static let maximumAge = Duration.milliseconds(300)
  /// How often the app reads the focused element and the lock state.
  public static let readInterval = Duration.milliseconds(100)
  /// How long a permission poll stays current, counted from when it started.
  public static let permissionMaximumAge = Duration.seconds(3)
  /// How often the app polls the Input Monitoring, Camera and Screen Recording permissions.
  public static let permissionInterval = Duration.seconds(1)
  /// The least growth in `GateTime.sleptNanoseconds` from one moment to the next that counts as a
  /// sleep and a wake.
  public static let wakeEvidence = Duration.milliseconds(10)

  private struct Timed<Value: Equatable & Sendable>: Equatable, Sendable {
    var reading: Reading<Value>
    var started: GateTime
  }

  /// A lock notice that no unlock has ended, and whether a dictionary reading taken after it
  /// showed the lock.
  private enum LockNotice: Equatable, Sendable { case unconfirmed, confirmed }

  private var focus: Timed<FocusedElement?>?
  /// The ticket of the read that `focus` came from.
  private var focusTicket: FocusTicket?
  /// Whether this user's session is off the console, from the dictionary or a notice.
  private var offConsole: Timed<Bool>?
  private var permissions: Timed<[CaptureStream: StreamAvailability]>?
  /// The serial of the poll that `permissions` came from.
  private var permissionSerial = 0
  private var asleep = false
  private var lockNotice: LockNotice?
  /// Whether the last dictionary reading on the console showed the screen locked.
  private var dictionaryLocked = false
  /// Goes up at every transition. A focus ticket from an earlier epoch is out of date.
  private var epoch = 0
  /// Goes up whenever every reading is discarded and at a new boot. A permission ticket from an
  /// earlier one is out of date.
  private var permissionEpoch = 0
  private var serial = 0
  private var latest: GateTime?
  /// The most time slept that this boot has shown. Only growth past it is a wake.
  private var mostSlept: Int64 = .min
  private var lastApp: Reading<String>?
  private var lastTrusted: Bool?
  private var lastPaused: Bool?
  private var lastObservation: FocusObservation?
  private var lastSession: SessionState?

  public init() {}

  /// Starts a focus read under `frontmostApp`. Pass the ticket back with the result.
  public mutating func startFocusRead(frontmostApp: Reading<String>, at time: GateTime)
    -> FocusTicket
  {
    let app = frontmostApp.checkedBundleID
    observe(time)
    if Self.changed(&lastApp, to: app) { discardFocus() }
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

  /// Starts a poll of the permissions. Pass the ticket back with the result.
  public mutating func startPermissionRead(at time: GateTime) -> PermissionTicket {
    observe(time)
    serial += 1
    return PermissionTicket(serial: serial, epoch: permissionEpoch, started: time)
  }

  /// Keeps the result of the poll that `ticket` started, unless the Mac woke, time went back or a
  /// poll that started later has already finished. Returns whether it was kept.
  @discardableResult
  public mutating func finishPermissionRead(
    _ ticket: PermissionTicket, _ result: [CaptureStream: StreamAvailability]
  ) -> Bool {
    guard ticket.epoch == permissionEpoch, ticket.serial > permissionSerial else { return false }
    permissions = Timed(reading: .known(result), started: ticket.started)
    permissionSerial = ticket.serial
    return true
  }

  /// Keeps what the session dictionary said, from a read that started at `time`. Nil means that
  /// the dictionary could not be copied. A change in what it means is a transition. A reading on
  /// the console that shows the lock confirms a lock notice, and one that shows no lock ends a
  /// confirmed notice. A reading off the console says nothing about the lock. A read that started
  /// before the newest moment the gate has seen may have sampled the dictionary before a notice.
  /// It can show a lock, it discards every reading, and it is not kept.
  public mutating func recordSession(_ observation: SessionObservation?, at time: GateTime) {
    let state = observation?.state ?? .unreadable
    if let latest, latest.boot == time.boot, time.nanoseconds < latest.nanoseconds {
      discardReadings()
      if state == .locked { dictionaryLocked = true }
      return
    }
    observe(time)
    if state != lastSession { discardFocus() }
    lastSession = state
    switch state {
    case .locked:
      dictionaryLocked = true
      if lockNotice == .unconfirmed { lockNotice = .confirmed }
    case .unlocked:
      dictionaryLocked = false
      if lockNotice == .confirmed { lockNotice = nil }
    case .offConsole, .unreadable: break
    }
    offConsole = Timed(reading: state.offConsole, started: time)
  }

  /// Whether the lock state should be read again, because there is no reading or the one there is
  /// is at least `readInterval` old.
  public func sessionIsDue(at time: GateTime) -> Bool {
    guard let offConsole else { return true }
    return !Self.isYounger(than: Self.readInterval, offConsole.started, at: time)
  }

  /// Applies a transition the app heard of from a notification. Nil means that the app has no
  /// usable time.
  public mutating func note(_ event: GateEvent, at time: GateTime?) {
    if let time { observe(time) }
    discardFocus()
    switch event {
    case .focusChanged: break
    case .willSleep: asleep = true
    case .didWake: wake()
    case .locked: lockNotice = .unconfirmed
    case .unlocked:
      lockNotice = nil
      offConsole = nil
    case .sessionResigned: offConsole = time.map { Timed(reading: .known(true), started: $0) }
    case .appActivated, .sessionActivated: offConsole = nil
    }
  }

  /// Decides at `time` from the readings that still count and the conditions read just now. A
  /// change of frontmost app, of Accessibility trust, of focus observation or of the pause switch
  /// since the last call is a transition and discards the focus reading first. A frontmost app
  /// that changed during the reads is a transition too, and makes the decision `unconfirmed`. Nil
  /// means that the app has no usable time, so no timed reading counts.
  public mutating func decide(_ live: LiveConditions, at time: GateTime?) -> CaptureDecision {
    let app = live.frontmostApp.checkedBundleID
    if let time { observe(time) }
    let heldStill = Set(live.frontmostProcessIDs).count <= 1
    let changes = [
      !heldStill,
      Self.changed(&lastApp, to: app), Self.changed(&lastTrusted, to: live.accessibilityTrusted),
      Self.changed(&lastObservation, to: live.focusObservation),
      Self.changed(&lastPaused, to: live.paused),
    ]
    if changes.contains(true) { discardFocus() }
    var streams: [CaptureStream: StreamAvailability] = [:]
    if case .known(let polled) = current(permissions, Self.permissionMaximumAge, at: time) {
      streams = polled
    }
    streams[.focusedElement] = live.accessibilityTrusted ? .available : .permissionMissing
    let conditions = CaptureConditions(
      frontmostApp: heldStill ? app : .unconfirmed, exclusions: live.exclusions,
      secureInput: .known(live.secureInput),
      focusedElement: focusReading(live, under: app, at: time),
      screenLocked: lockNotice != nil || dictionaryLocked
        ? .known(true) : current(offConsole, Self.maximumAge, at: time),
      streams: streams, paused: live.paused, asleep: asleep)
    return CaptureGate.decide(conditions)
  }

  /// While focus changes are not observed, an element that shows a stop of its own still reports
  /// it, and so does a read that failed. Anything else stops for the observation.
  private func focusReading(_ live: LiveConditions, under app: Reading<String>, at time: GateTime?)
    -> Reading<FocusedElement?>
  {
    guard live.accessibilityTrusted else { return .permissionMissing }
    let read =
      focusTicket?.frontmostApp == app ? current(focus, Self.maximumAge, at: time) : .unconfirmed
    let unobserved: Reading<FocusedElement?>
    switch live.focusObservation {
    case .observing: return read
    case .pending: unobserved = .unconfirmed
    case .failed: unobserved = .unreadable
    }
    switch read {
    case .known(let element?) where element.showsStop(live.exclusions): return read
    case .known, .unconfirmed: return unobserved
    case .permissionMissing, .unreadable: return read
    }
  }

  /// A known reading counts until it is `maximumAge` old. A failed read stops capture whatever its
  /// age, so it counts until it is replaced. With no usable time, no reading can be aged.
  private func current<Value>(_ timed: Timed<Value>?, _ maximumAge: Duration, at time: GateTime?)
    -> Reading<Value>
  {
    guard let time else { return .unreadable }
    guard let timed else { return .unconfirmed }
    guard case .known = timed.reading else { return timed.reading }
    return Self.isYounger(than: maximumAge, timed.started, at: time) ? timed.reading : .unconfirmed
  }

  /// An age too large to measure is not younger than anything.
  private static func isYounger(than limit: Duration, _ start: GateTime, at time: GateTime) -> Bool
  {
    let (age, overflow) = time.nanoseconds.subtractingReportingOverflow(start.nanoseconds)
    return start.boot == time.boot && !overflow && age >= 0 && age < limit.nanoseconds
  }

  /// Sets `last` to `value` and says whether it held a different value before.
  private static func changed<Value: Equatable>(_ last: inout Value?, to value: Value) -> Bool {
    defer { last = value }
    return last.map { $0 != value } ?? false
  }

  /// A new boot discards everything. Time going back, a time slept that shrinks by more than
  /// two measurements can differ, and a change too large to measure discard every reading. Growth
  /// in the time slept past the most it has shown is a wake, so a drop and a rebound are not.
  private mutating func observe(_ time: GateTime) {
    defer {
      latest = time
      mostSlept = max(mostSlept, time.sleptNanoseconds)
    }
    guard let latest else { return }
    let shrink = latest.sleptNanoseconds.subtractingReportingOverflow(time.sleptNanoseconds)
    let growth = time.sleptNanoseconds.subtractingReportingOverflow(mostSlept)
    if latest.boot != time.boot {
      var fresh = GateReadings()
      fresh.epoch = epoch + 1
      fresh.permissionEpoch = permissionEpoch + 1
      fresh.serial = serial
      self = fresh
    } else if time.nanoseconds < latest.nanoseconds || shrink.overflow || growth.overflow
      || shrink.partialValue > GateTime.measurementLimit.nanoseconds
    {
      discardReadings()
    } else if growth.partialValue >= Self.wakeEvidence.nanoseconds {
      wake()
    }
  }

  /// A wake ends a sleep notice and discards every reading. A lock stays.
  private mutating func wake() {
    asleep = false
    discardReadings()
  }

  private mutating func discardReadings() {
    discardFocus()
    offConsole = nil
    permissions = nil
    permissionEpoch += 1
  }

  private mutating func discardFocus() {
    focus = nil
    focusTicket = nil
    epoch += 1
  }
}

extension FocusedElement {
  /// Whether the element alone stops capture, as a secure text field, an excluded owner or a part
  /// that could not be read. The default exclusions apply when the list is not known.
  fileprivate func showsStop(_ exclusions: Reading<ExclusionList>) -> Bool {
    let element = checked
    let list = if case .known(let list) = exclusions { list } else { ExclusionList() }
    return element.isSecureTextField || !element.isComplete
      || element.owner.map(list.excludes) == true
  }
}

extension Duration {
  /// The duration in whole nanoseconds, for comparing with `GateTime`.
  var nanoseconds: Int64 {
    components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
  }
}
