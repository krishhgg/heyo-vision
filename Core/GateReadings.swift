import Foundation

/// A moment on the clock the capture gate measures the age of its readings with.
///
/// `nanoseconds` counts from boot and keeps counting while the Mac sleeps, as
/// `mach_continuous_time` does. `sleptNanoseconds` is how long the Mac has slept since boot, the
/// gap between that clock and the host clock of `MonotonicTime`, which stops during sleep. The
/// memberwise initializer checks nothing and is internal. Outside `Core` the only way to make one
/// is `init(boot:continuous:uptimeBefore:uptimeAfter:)`, so both counts are at least zero and the
/// time slept is never more than the time since boot.
public struct GateTime: Equatable, Sendable {
  /// The widest span between the two uptime reads that `GateTime` accepts.
  public static let measurementLimit = Duration.milliseconds(1)

  public let boot: UUID
  public let nanoseconds: Int64
  public let sleptNanoseconds: Int64
  /// The continuous clock read the time was made from. It is before `nanoseconds` when the
  /// uptime midpoint read past it.
  let read: Int64
}

extension GateTime {
  /// Builds a time from one continuous clock read taken between two uptime reads, in nanoseconds.
  /// The time slept is measured against the midpoint of the uptime reads, so it is off by at most
  /// half their span. Just after boot the midpoint can read past the continuous clock. When it
  /// does so by `measurementLimit` or less, the time is the midpoint and the time slept is zero,
  /// so `host` is always the midpoint. Returns nil when the span or a larger shortfall passes
  /// `measurementLimit`, or when the time does not fit in an `Int64`.
  public init?(boot: UUID, continuous: UInt64, uptimeBefore: UInt64, uptimeAfter: UInt64) {
    let limit = UInt64(Self.measurementLimit.nanoseconds)
    guard uptimeBefore <= uptimeAfter, uptimeAfter - uptimeBefore <= limit else { return nil }
    let uptime = uptimeBefore + (uptimeAfter - uptimeBefore) / 2
    guard uptime <= continuous || uptime - continuous <= limit,
      let elapsed = Int64(exactly: max(continuous, uptime))
    else { return nil }
    self.init(
      boot: boot, nanoseconds: elapsed, sleptNanoseconds: elapsed - Int64(uptime),
      read: Int64(continuous))
  }

  /// The same moment on the host clock, which stops during sleep and which sample timestamps use.
  /// It is the midpoint of the two uptime reads the time was made from.
  public var host: MonotonicTime { MonotonicTime(nanoseconds: nanoseconds - sleptNanoseconds) }
}

/// A change the app learned of from a notification. A notification can make the gate react
/// sooner, and `docs/decisions.md` states what is lost when one is late or never arrives.
public enum GateEvent: Sendable {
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
  /// This user's session stopped being the active one, as at a switch to another user.
  case sessionResigned
  /// This user's session became the active one again, which says nothing about the console.
  case sessionActivated
}

/// Whether the app hears when the focused element changes inside the frontmost app.
public enum FocusObservation: Sendable {
  /// The app is registered for the frontmost app's focus changes.
  case observing
  /// The app is still registering for the frontmost app's focus changes.
  case pending
  /// The frontmost app refused the registration, or the registration could not be made.
  case failed
}

/// The conditions the app reads again at every decision, because each read is cheap.
public struct LiveConditions: Sendable {
  /// The frontmost app's bundle ID, or `.unreadable` when there is none or it has no bundle ID.
  public var frontmostApp: Reading<String>
  public var exclusions: Reading<ExclusionList>
  public var secureInput: Bool
  public var accessibilityTrusted: Bool
  public var focusObservation: FocusObservation
  public var paused: Bool

  public init(
    frontmostApp: Reading<String>, exclusions: Reading<ExclusionList>, secureInput: Bool,
    accessibilityTrusted: Bool, focusObservation: FocusObservation, paused: Bool
  ) {
    self.frontmostApp = frontmostApp
    self.exclusions = exclusions
    self.secureInput = secureInput
    self.accessibilityTrusted = accessibilityTrusted
    self.focusObservation = focusObservation
    self.paused = paused
  }
}

/// Marks one focus read, so that its result can be checked against what happened while it ran.
/// It counts only in the `GateReadings` value that made it. Focus reads must not overlap.
public struct FocusTicket: Sendable {
  let serial: Int
  let epoch: Int
  let started: GateTime
  let frontmostApp: Reading<String>
  /// False when the read started at a time that was not usable or was before the newest one.
  let counts: Bool
}

/// Marks one poll of the permissions, so that its result can be checked against what happened
/// while it ran. It counts only in the `GateReadings` value that made it. Polls must not overlap.
public struct PermissionTicket: Sendable {
  let serial: Int
  let epoch: Int
  let started: GateTime
  /// False when the poll started at a time that was not usable or was before the newest one.
  let counts: Bool
}

/// Marks one read of the session dictionary, so that its result can be checked against what
/// happened while it ran. It counts only in the `GateReadings` value that made it. Reads must not
/// overlap.
public struct SessionTicket: Sendable {
  let serial: Int
  let epoch: Int
  let started: GateTime
  /// False when the read started at a time that was not usable or was before the newest one.
  let counts: Bool
}

/// The capture gate's readings of the conditions that are too slow to read at every decision,
/// and the rules for when each still counts, which `docs/decisions.md` states. Every entry that
/// takes a `GateTime` compares it with the previous one and the newest one first.
public struct GateReadings: Sendable {
  /// How long a known focus or lock reading stays current, counted from when its read started.
  public static let maximumAge = Duration.milliseconds(300)
  /// How often the app reads the focused element and the lock state.
  public static let readInterval = Duration.milliseconds(100)
  /// How long a permission poll stays current, counted from when it started.
  public static let permissionMaximumAge = Duration.seconds(3)
  /// How often the app polls the Input Monitoring, Camera and Screen Recording permissions.
  public static let permissionInterval = Duration.seconds(1)
  /// The least growth in `GateTime.sleptNanoseconds` that counts as a sleep and a wake.
  public static let wakeEvidence = Duration.milliseconds(10)

  private struct Timed<Value: Equatable & Sendable> {
    var reading: Reading<Value>
    var started: GateTime
  }

  /// Whether a dictionary reading taken after the lock notice showed the lock.
  private enum LockNotice { case unconfirmed, confirmed }

  private var focus: (ticket: FocusTicket, reading: Reading<FocusedElement?>)?
  /// Whether this user's session is off the console, from the dictionary or a notice.
  private var offConsole: Timed<Bool>?
  /// A notice that the session resigned whose clock sample failed, so it cannot expire by age. It
  /// holds until a session read that started after it, or a notice that the session became active.
  private var resignedWithNoTime = false
  /// Goes up at a notice of a lock, an unlock, an app activation, or the session resigning or
  /// becoming active, and whenever every reading is discarded. It outdates every session ticket
  /// from before.
  private var sessionEpoch = 0
  /// The serial of the last session read that was current when it finished.
  private var sessionSerial = 0
  private var permissions: Timed<[CaptureStream: StreamAvailability]>?
  /// The serial of the poll that `permissions` came from.
  private var permissionSerial = 0
  private var asleep = false
  /// The time slept that a wake must grow past by `wakeEvidence`, once there is a usable time.
  private var sleptAtNotice: Int64?
  private var lockNotice: LockNotice?
  /// Whether the last dictionary reading on the console showed the screen locked.
  private var dictionaryLocked = false
  /// Goes up at every transition, and outdates every focus ticket from before.
  private var epoch = 0
  /// Goes up whenever every reading is discarded, and outdates every permission ticket from before.
  private var permissionEpoch = 0
  private var serial = 0
  /// The previous time the gate was given, which the next one is compared with.
  private var latest: GateTime?
  /// The boots the gate was in before this one. A time from one of them does not count.
  private var leftBoots: Set<UUID> = []
  /// The newest time this boot has shown on each clock. A time before either does not count.
  private var newest: (time: Int64, host: Int64)?
  /// The time slept at the last time that counted.
  private var usableSlept: Int64?
  /// The continuous clock read of the first failed sample, for when no sample has succeeded.
  private var firstFailure: UInt64?
  /// The newest continuous clock read the gate was given in this boot, from a time or from a
  /// failed sample. A time whose own read is before it does not count, so older evidence cannot
  /// end a notice or undo a stop that a failed decision or a retry saw.
  private var newestRead: UInt64 = 0
  private var lastApp: Reading<String>?
  private var lastTrusted: Bool?
  private var lastPaused: Bool?
  private var lastObservation: FocusObservation?
  /// What the session was last shown or told to be. A reading that differs is a transition. A
  /// reading that cannot show the console does not set it to unlocked.
  private var lastSession: SessionState?
  /// The exclusions of the last decision, which a focus result is checked against.
  private var lastExclusions: Reading<ExclusionList> = .unconfirmed
  /// Each stream's stop counter, which survives a new boot.
  private var counters: [CaptureStream: Int] = [:]
  /// The host time each stream's allowed span began at, while the span is open.
  private var allowedSince: [CaptureStream: MonotonicTime] = [:]
  /// The last decision, whose `validUntil` the next one is compared with.
  private var previous: GateDecision?

  public init() {}

  /// Starts a focus read under `frontmostApp`. Pass the ticket back with the result.
  public mutating func startFocusRead(frontmostApp: Reading<String>, at time: GateTime)
    -> FocusTicket
  {
    let app = frontmostApp.checkedBundleID
    let counts = observe(time)
    if Self.changed(&lastApp, to: app) { discardFocus() }
    serial += 1
    return FocusTicket(
      serial: serial, epoch: epoch, started: time, frontmostApp: app, counts: counts)
  }

  /// Keeps the result of the read that `ticket` started, unless a transition came after the read
  /// started, a read that started later has already finished, or the read started at a time that
  /// was not usable or was before the newest one. Returns whether it was kept. A result that
  /// shows a stop of its own, under the last decision's exclusions, or is not known ends every
  /// allowed span, whether or not it is kept.
  @discardableResult
  public mutating func finishFocusRead(_ ticket: FocusTicket, _ result: Reading<FocusedElement?>)
    -> Bool
  {
    if result.showsStop(lastExclusions) { end() }
    guard ticket.counts, ticket.epoch == epoch, ticket.serial > focus?.ticket.serial ?? 0 else {
      return false
    }
    focus = (ticket, result)
    return true
  }

  /// Starts a poll of the permissions. Pass the ticket back with the result.
  public mutating func startPermissionRead(at time: GateTime) -> PermissionTicket {
    let counts = observe(time)
    serial += 1
    return PermissionTicket(
      serial: serial, epoch: permissionEpoch, started: time, counts: counts)
  }

  /// Keeps the result of the poll that `ticket` started, unless every reading was discarded, a
  /// poll that started later has already finished, or the poll started at a time that was not
  /// usable or was before the newest one. Returns whether it was kept. A polled stream that the
  /// result does not show as available has its allowed span ended, whether or not it is kept.
  @discardableResult
  public mutating func finishPermissionRead(
    _ ticket: PermissionTicket, _ result: [CaptureStream: StreamAvailability]
  ) -> Bool {
    end(CaptureStream.allCases.filter { $0 != .focusedElement && result[$0] != .available })
    guard ticket.counts, ticket.epoch == permissionEpoch, ticket.serial > permissionSerial else {
      return false
    }
    permissions = Timed(reading: .known(result), started: ticket.started)
    permissionSerial = ticket.serial
    return true
  }

  /// Starts a read of the session dictionary. Pass the ticket back with the result.
  public mutating func startSessionRead(at time: GateTime) -> SessionTicket {
    let counts = observe(time)
    serial += 1
    return SessionTicket(serial: serial, epoch: sessionEpoch, started: time, counts: counts)
  }

  /// Takes what the session dictionary said in the read that `ticket` started. Nil means that the
  /// dictionary could not be copied. The read is current unless a notice that outdates session
  /// tickets came or every reading was discarded after it started, a read that started later has
  /// already been current, or it started at a time that was not usable or was before the newest
  /// one. A read that is not current may have sampled the dictionary before a notice. It can show
  /// a lock. It neither confirms a lock notice nor ends a lock, it does not end a resignation, and
  /// it does not set the console reading, so it neither replaces a newer reading or notice nor
  /// puts off the next read. Its result is still compared with what the session was last shown or
  /// told to be. A difference discards the focus reading, and a result other than unlocked sets
  /// `lastSession`. Returns whether the read was current. A result other than unlocked ends every
  /// allowed span, whether or not the read was current.
  @discardableResult
  public mutating func finishSessionRead(
    _ ticket: SessionTicket, _ observation: SessionObservation?
  ) -> Bool {
    let state = observation?.state ?? .unreadable
    let current = ticket.counts && ticket.epoch == sessionEpoch && ticket.serial > sessionSerial
    if state != .unlocked { end() }
    if state != lastSession { discardFocus() }
    if current || state != .unlocked { lastSession = state }
    switch state {
    case .locked:
      dictionaryLocked = true
      if current, lockNotice == .unconfirmed { lockNotice = .confirmed }
    case .unlocked where current:
      dictionaryLocked = false
      if lockNotice == .confirmed { lockNotice = nil }
    case .unlocked, .offConsole, .unreadable: break
    }
    guard current else { return false }
    (resignedWithNoTime, sessionSerial) = (false, ticket.serial)
    offConsole = Timed(reading: state.offConsole, started: ticket.started)
    return true
  }

  /// Whether the lock state should be read again, because there is no reading or the one there is
  /// is at least `readInterval` old. It applies `time` first, as every other entry does.
  public mutating func sessionIsDue(at time: GateTime) -> Bool {
    observe(time)
    guard let offConsole else { return true }
    return !Self.isYounger(than: Self.readInterval, offConsole.started, at: time)
  }

  /// Applies a transition the app heard of from a notification. `time` is nil when the clock
  /// sample taken for the notice failed. A wake, an unlock or a session that became active whose
  /// time is not usable, or is before the newest time the gate has seen, does not end the sleep
  /// notice, the lock or a resignation with no time. One with no time does, because it arrived
  /// after the notice it ends.
  public mutating func note(_ event: GateEvent, at time: GateTime?) {
    let settles = time.map { observe($0) } ?? true
    discardFocus()
    switch event {
    case .focusChanged: break
    case .willSleep:
      asleep = true
      sleptAtNotice = usableSlept
    case .didWake:
      if settles { asleep = false }
      discardReadings()
    case .locked:
      lockNotice = .unconfirmed
      sessionEpoch += 1
    case .unlocked:
      if settles { lockNotice = nil }
      discardSession()
    case .sessionResigned:
      discardSession()
      offConsole = time.map { Timed(reading: .known(true), started: $0) }
      lastSession = .offConsole
      if time == nil { resignedWithNoTime = true }
    case .sessionActivated:
      if settles { resignedWithNoTime = false }
      discardSession()
    case .appActivated: discardSession()
    }
  }

  /// Decides at `time` from the readings that still count and the conditions read just now.
  public mutating func decide(_ live: LiveConditions, at time: GateTime) -> GateDecision {
    let counted = observe(time)
    let now = time.boot == latest?.boot ? time.nanoseconds : nil
    let answer = conclude(live, at: time, clockFault: false)
    return record(answer, at: time, now: now, read: counted ? time.read : nil)
  }

  /// Decides when the clock sample for this decision failed, from the one continuous clock read
  /// that the sample took. No reading that needs a time counts, so every stream stops, and once
  /// no sample has succeeded for `maximumAge`, the missing lock reading is a fault. A time whose
  /// continuous read is before the read no longer counts. The later of the read and the newest
  /// continuous read the gate was given in the boot, capped at `Int64.max`, is the decision's
  /// `read`. The fault uses the full unsigned read. The host estimate uses the capped read. The
  /// expiry comparison uses the later of the capped read and the newest `GateTime.nanoseconds`.
  public mutating func decide(_ live: LiveConditions, clockFailedAt continuous: UInt64)
    -> GateDecision
  {
    if latest == nil, firstFailure == nil { firstFailure = continuous }
    let since = latest.map { UInt64($0.nanoseconds) } ?? firstFailure ?? continuous
    newestRead = max(newestRead, continuous)
    let fault = newestRead >= since && newestRead - since >= Self.maximumAge.nanoseconds
    let answer = conclude(live, at: nil, clockFault: fault)
    let read = Int64(clamping: newestRead)
    return record(answer, at: nil, now: read, read: read)
  }

  /// Takes the conditions a refresh pass read before its clock sample failed, when the app
  /// retries the sample instead of deciding. A change they show since the last decision is a
  /// transition, as in `decide`. A stream they would stop, judged at the previous time the gate
  /// was given, has its allowed span ended, so a retry that succeeds can allow it only with a new
  /// counter and `allowedSince`. `continuous` is the one continuous clock read the failed sample
  /// took, and a time before it no longer counts. When the gate has had no time, the first such
  /// read starts the `maximumAge` of the clock fault, as a failed decision's does.
  public mutating func noteClockRetry(_ live: LiveConditions, clockFailedAt continuous: UInt64) {
    if latest == nil, firstFailure == nil { firstFailure = continuous }
    newestRead = max(newestRead, continuous)
    let answer = conclude(live, at: latest, clockFault: false)
    end(CaptureStream.allCases.filter { !answer.allows($0) })
  }

  /// Applies the stop counter's rules to `answer`, made at `time`. `now` is the decision's time on
  /// the clock that runs through sleep, or the continuous read of a failed sample, and nil for a
  /// time from another boot. The newest time stands in when it is later. A stream whose previous
  /// decision's `validUntil` is not after that has its span ended first, and so does every stream
  /// `answer` stops. `read` is the decision's `read`.
  private mutating func record(
    _ answer: CaptureDecision, at time: GateTime?, now: Int64?, read: Int64?
  ) -> GateDecision {
    let reached = max(now ?? 0, newest?.time ?? 0)
    // Turns a time on the clock that runs through sleep into host time, as if the Mac had not
    // slept since the last time that counted.
    let slept = usableSlept ?? newest.map { $0.time - $0.host } ?? 0
    let reads = focus.flatMap { focus in
      offConsole.map { min(focus.ticket.started.host, $0.started.host) }
    }
    var lapses: [CaptureStream: MonotonicTime] = [:]
    var spans: [CaptureStream: StreamSpan] = [:]
    for stream in CaptureStream.allCases {
      if let made = previous?.host, let until = previous?.spans[stream]?.validUntil,
        reached >= until
      {
        end([stream])
        lapses[stream] = MonotonicTime(nanoseconds: max(made.nanoseconds, until - slept))
      }
      var validUntil: Int64?
      var readsStarted: MonotonicTime?
      if answer.allows(stream), let newest {
        allowedSince[stream] = allowedSince[stream] ?? MonotonicTime(nanoseconds: newest.host)
        (validUntil, readsStarted) = (expiry(of: stream), reads)
      } else {
        end([stream])
      }
      spans[stream] = StreamSpan(
        counter: counters[stream] ?? 0, allowedSince: allowedSince[stream], validUntil: validUntil,
        readsStarted: readsStarted)
    }
    serial += 1
    var host = newest.map { MonotonicTime(nanoseconds: $0.host) }
    if time == nil, let now, let newest {
      host = MonotonicTime(nanoseconds: max(newest.host, now - slept))
    }
    let decision = GateDecision(
      answer: answer, time: time, boot: latest?.boot, host: host, spans: spans, lapses: lapses,
      lapseFloor: previous?.host, serial: serial, read: read)
    previous = decision
    return decision
  }

  /// When the earliest reading that an allowed `stream` used stops counting: the focus and lock
  /// readings, and the permission poll for a stream that needs one.
  private func expiry(of stream: CaptureStream) -> Int64? {
    func limit(_ start: GateTime, _ age: Duration) -> Int64 {
      let (sum, overflow) = start.nanoseconds.addingReportingOverflow(age.nanoseconds)
      return overflow ? .max : sum
    }
    guard let focus, let offConsole else { return nil }
    var until = min(
      limit(focus.ticket.started, Self.maximumAge), limit(offConsole.started, Self.maximumAge))
    if stream != .focusedElement {
      guard let permissions else { return nil }
      until = min(until, limit(permissions.started, Self.permissionMaximumAge))
    }
    return until
  }

  /// A change of frontmost app, of Accessibility trust, of focus observation or of the pause
  /// switch since the last decision is a transition and discards the focus reading first.
  private mutating func conclude(_ live: LiveConditions, at time: GateTime?, clockFault: Bool)
    -> CaptureDecision
  {
    let app = live.frontmostApp.checkedBundleID
    lastExclusions = live.exclusions
    let changes = [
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
    var lock = current(offConsole, Self.maximumAge, at: time)
    if lockNotice != nil || dictionaryLocked || resignedWithNoTime { lock = .known(true) }
    if clockFault, lock == .unconfirmed { lock = .unreadable }
    let conditions = CaptureConditions(
      frontmostApp: app, exclusions: live.exclusions, secureInput: .known(live.secureInput),
      focusedElement: focusReading(live, under: app, at: time), screenLocked: lock,
      streams: streams, paused: live.paused, asleep: asleep)
    return CaptureGate.decide(conditions)
  }

  /// What the focus reading counts as, fresh or not. A read that failed, or a part of one, keeps
  /// its reason at any age. An element that shows a stop of its own reports it while it is fresh.
  /// Anything else counts only while it is fresh and focus changes are observed.
  private func focusReading(_ live: LiveConditions, under app: Reading<String>, at time: GateTime?)
    -> Reading<FocusedElement?>
  {
    guard live.accessibilityTrusted else { return .permissionMissing }
    let unobserved: Reading<FocusedElement?> =
      live.focusObservation == .failed ? .unreadable : .unconfirmed
    guard let focus, focus.ticket.frontmostApp == app else { return unobserved }
    let fresh = Self.isYounger(than: Self.maximumAge, focus.ticket.started, at: time)
    switch focus.reading {
    case .known(let element):
      if !fresh, let failure = element?.failure { return failure }
      let showsStop = element?.showsStop(live.exclusions) == true
      let counts = fresh && (live.focusObservation == .observing || showsStop)
      return counts ? focus.reading : unobserved
    case .permissionMissing, .unreadable: return focus.reading
    case .unconfirmed: return unobserved
    }
  }

  /// A known reading counts until it is `maximumAge` old, and never without a time. A failed read
  /// stops capture whatever its age, so it counts until it is replaced.
  private func current<Value>(_ timed: Timed<Value>?, _ maximumAge: Duration, at time: GateTime?)
    -> Reading<Value>
  {
    guard let timed else { return .unconfirmed }
    guard case .known = timed.reading else { return timed.reading }
    return Self.isYounger(than: maximumAge, timed.started, at: time) ? timed.reading : .unconfirmed
  }

  private static func isYounger(than limit: Duration, _ start: GateTime, at time: GateTime?)
    -> Bool
  {
    guard let time else { return false }
    let age = time.nanoseconds - start.nanoseconds
    return start.boot == time.boot && age >= 0 && age < limit.nanoseconds
  }

  /// Sets `last` to `value` and says whether it held a different value before.
  private static func changed<Value: Equatable>(_ last: inout Value?, to value: Value) -> Bool {
    defer { last = value }
    return last.map { $0 != value } ?? false
  }

  /// Compares `time` with the previous time and with the newest one this boot has shown on each
  /// clock. A time from a new boot discards everything. A time counts when it is not from a boot
  /// the gate has left, when neither clock went back against either, which for the host clock and
  /// the previous time means the time slept grew by no more than the time that passed, when its
  /// own continuous read is not before the newest one of a time or a failed sample in this boot,
  /// and when its time slept did not shrink by more than `measurementLimit`. A time that does not
  /// count discards every reading.
  /// So does a wake. Returns whether `time` counts. Only a read that starts at such a time can
  /// allow capture, only such a time confirms or ends a notice, and only such a time counts toward
  /// the growth that ends a sleep notice.
  @discardableResult
  private mutating func observe(_ time: GateTime) -> Bool {
    guard !leftBoots.contains(time.boot) else {
      discardReadings()
      return false
    }
    defer { latest = time }
    if let latest, latest.boot != time.boot {
      end()
      let kept = (epoch + 1, permissionEpoch + 1, sessionEpoch + 1, serial, counters)
      let left = leftBoots.union([latest.boot])
      self = GateReadings()
      (epoch, permissionEpoch, sessionEpoch, serial, counters) = kept
      leftBoots = left
    }
    let host = time.nanoseconds - time.sleptNanoseconds
    var counts = newest.map { time.nanoseconds >= $0.time && host >= $0.host } ?? true
    if UInt64(time.read) < newestRead { counts = false }
    newest = (max(newest?.time ?? 0, time.nanoseconds), max(newest?.host ?? 0, host))
    newestRead = max(newestRead, UInt64(time.read))
    if let latest, latest.boot == time.boot {
      let passed = time.nanoseconds - latest.nanoseconds
      let growth = time.sleptNanoseconds - latest.sleptNanoseconds
      if passed < 0 || growth > passed || growth < -GateTime.measurementLimit.nanoseconds {
        counts = false
      }
      if growth >= Self.wakeEvidence.nanoseconds { discardReadings() }
    }
    guard counts else {
      discardReadings()
      return false
    }
    usableSlept = time.sleptNanoseconds
    if asleep {
      let baseline = sleptAtNotice ?? time.sleptNanoseconds
      sleptAtNotice = baseline
      if time.sleptNanoseconds - baseline >= Self.wakeEvidence.nanoseconds {
        asleep = false
        discardReadings()
      }
    }
    return true
  }

  private mutating func discardReadings() {
    discardFocus()
    discardSession()
    permissions = nil
    permissionEpoch += 1
  }

  private mutating func discardSession() {
    offConsole = nil
    sessionEpoch += 1
  }

  /// Discarding the focus reading stops every stream until the next read, so it ends every
  /// allowed span.
  private mutating func discardFocus() {
    focus = nil
    epoch += 1
    end()
  }

  /// Ends the allowed span of each of `streams` that has one, which advances its counter.
  private mutating func end(_ streams: [CaptureStream] = CaptureStream.allCases) {
    for stream in streams where allowedSince.removeValue(forKey: stream) != nil {
      counters[stream, default: 0] += 1
    }
  }
}

extension Reading where Value == FocusedElement? {
  /// Whether a focus result stops capture whatever its age: it is not known, or the element
  /// shows a stop of its own.
  fileprivate func showsStop(_ exclusions: Reading<ExclusionList>) -> Bool {
    guard case .known(let element) = self else { return true }
    return element?.showsStop(exclusions) == true
  }
}

extension FocusedElement {
  /// Whether the element alone stops capture, as a secure text field, an excluded owner or a part
  /// that could not be read. The default exclusions apply when the list is not known.
  fileprivate func showsStop(_ exclusions: Reading<ExclusionList>) -> Bool {
    let list = if case .known(let list) = exclusions { list } else { ExclusionList() }
    return failure != nil || checked.isSecureTextField || checked.owner.map(list.excludes) == true
  }
}

extension Duration {
  /// The duration in whole nanoseconds, for comparing with `GateTime`.
  var nanoseconds: Int64 {
    components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000
  }
}
