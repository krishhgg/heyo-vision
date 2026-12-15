import Foundation
import Testing

@testable import Core

private let bootA = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
private let bootB = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
private let browser = "com.example.browser"
private let textArea = FocusedElement(role: "AXTextArea", subrole: nil)
private let unlocked = SessionObservation(onConsole: .boolean(true), screenLocked: .absent)
private let locked = SessionObservation(onConsole: .boolean(true), screenLocked: .boolean(true))
private let offConsole = SessionObservation(onConsole: .boolean(false), screenLocked: .absent)
private let granted: [CaptureStream: StreamAvailability] = [
  .input: .available, .gaze: .available, .screen: .available,
]

/// A gate time `nanoseconds` after boot, after the Mac has slept for `slept` nanoseconds. It is
/// made the way the app makes one, so no test uses a time that `GateTime` refuses.
private func ns(_ nanoseconds: Int64, slept: Int64 = 0, _ boot: UUID = bootA) -> GateTime {
  let uptime = UInt64(nanoseconds - slept)
  return GateTime(
    boot: boot, continuous: UInt64(nanoseconds), uptimeBefore: uptime, uptimeAfter: uptime)!
}

/// A gate time `milliseconds` after boot, after the Mac has slept for `slept` milliseconds.
private func ms(_ milliseconds: Int64, _ boot: UUID = bootA, slept: Int64 = 0) -> GateTime {
  ns(milliseconds * 1_000_000, slept: slept * 1_000_000, boot)
}

private func milliseconds(_ duration: Duration) -> Int64 { duration.nanoseconds / 1_000_000 }

private let maximumAge = milliseconds(GateReadings.maximumAge)
private let interval = milliseconds(GateReadings.readInterval)
private let permissionAge = milliseconds(GateReadings.permissionMaximumAge)

/// Conditions read just now under which every stream may record, with one change.
private func live(_ change: (inout LiveConditions) -> Void = { _ in }) -> LiveConditions {
  var conditions = LiveConditions(
    frontmostApp: .known(editor), exclusions: .known(ExclusionList()), secureInput: false,
    accessibilityTrusted: true, focusObservation: .observing, paused: false)
  change(&conditions)
  return conditions
}

private func frontmost(_ app: String) -> LiveConditions { live { $0.frontmostApp = .known(app) } }

extension GateReadings {
  /// Reads the session dictionary in a read that starts at `time` and finishes at once.
  fileprivate mutating func recordSession(_ observation: SessionObservation?, at time: GateTime) {
    let ticket = startSessionRead(at: time)
    finishSessionRead(ticket, observation)
  }

  /// Finishes the session read `ticket` started and checks whether it was current.
  fileprivate mutating func finish(
    _ ticket: SessionTicket, _ observation: SessionObservation?, current: Bool,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let wasCurrent = finishSessionRead(ticket, observation)
    #expect(wasCurrent == current, sourceLocation: sourceLocation)
  }

  /// Reads the focused element under `app` at `time` and checks that the result was kept.
  fileprivate mutating func read(
    _ element: FocusedElement? = textArea, under app: String = editor, at time: GateTime,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let ticket = startFocusRead(frontmostApp: .known(app), at: time)
    let kept = finishFocusRead(ticket, .known(element))
    #expect(kept, sourceLocation: sourceLocation)
  }

  /// Finishes the read `ticket` started and checks whether the result was kept.
  fileprivate mutating func finish(
    _ ticket: FocusTicket, _ result: Reading<FocusedElement?>, kept: Bool,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let wasKept = finishFocusRead(ticket, result)
    #expect(wasKept == kept, sourceLocation: sourceLocation)
  }

  /// Polls the permissions at `time` and checks that the result was kept.
  fileprivate mutating func poll(
    _ result: [CaptureStream: StreamAvailability] = granted, at time: GateTime,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let ticket = startPermissionRead(at: time)
    let kept = finishPermissionRead(ticket, result)
    #expect(kept, sourceLocation: sourceLocation)
  }

  /// Finishes the poll `ticket` started and checks whether the result was kept.
  fileprivate mutating func finish(
    _ ticket: PermissionTicket, _ result: [CaptureStream: StreamAvailability], kept: Bool,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let wasKept = finishPermissionRead(ticket, result)
    #expect(wasKept == kept, sourceLocation: sourceLocation)
  }

  /// Takes every reading again at `time`, as the app does after a wake.
  fileprivate mutating func readAll(at time: GateTime) {
    recordSession(unlocked, at: time)
    poll(at: time)
    read(at: time)
  }

  /// Decides with `conditions` at `time` and checks the stop that covers every stream.
  fileprivate mutating func expect(
    _ reason: CaptureGap.Reason?, _ conditions: LiveConditions = live(), at time: GateTime,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let decision = decide(conditions, at: time).answer
    #expect(decision.shared == reason, sourceLocation: sourceLocation)
    #expect(decision.allowsAll == (reason == nil), sourceLocation: sourceLocation)
  }

  /// Decides with a clock sample that failed, whose continuous read was `continuous`, and checks
  /// the stop that covers every stream.
  fileprivate mutating func expect(
    _ reason: CaptureGap.Reason?, _ conditions: LiveConditions = live(),
    clockFailedAt continuous: UInt64, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let decision = decide(conditions, clockFailedAt: continuous).answer
    #expect(decision.shared == reason, sourceLocation: sourceLocation)
    #expect(decision.allowsAll == (reason == nil), sourceLocation: sourceLocation)
  }

  /// Asks whether the lock reading is due at `time` and checks the answer.
  fileprivate mutating func expectSessionDue(
    _ due: Bool, at time: GateTime, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let answer = sessionIsDue(at: time)
    #expect(answer == due, sourceLocation: sourceLocation)
  }

  /// Decides at `time` and checks that only the streams whose permissions are polled stop, with
  /// `reason`.
  fileprivate mutating func expectPolledStreams(
    _ reason: CaptureGap.Reason, at time: GateTime,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let decision = decide(live(), at: time).answer
    #expect(decision.shared == nil, sourceLocation: sourceLocation)
    #expect(decision.stops == granted.mapValues { _ in reason }, sourceLocation: sourceLocation)
  }
}

/// Readings with a current focus reading under the editor, an unlocked session and every
/// permission granted, at `time`.
private func ready(at time: GateTime = ms(0)) -> GateReadings {
  var readings = GateReadings()
  readings.readAll(at: time)
  return readings
}

struct GateReadingsTests {
  @Test func captureIsStoppedBeforeTheFirstReading() {
    var readings = GateReadings()
    readings.expect(.unconfirmed, at: ms(0))
    readings.recordSession(unlocked, at: ms(1))
    readings.expect(.unconfirmed, at: ms(2))
    var focusOnly = GateReadings()
    focusOnly.read(at: ms(1))
    focusOnly.expect(.unconfirmed, at: ms(2))
    readings.read(at: ms(3))
    // Before the first permission poll, only the focus stream may record.
    readings.expectPolledStreams(.unconfirmed, at: ms(4))
    readings.poll(at: ms(5))
    readings.expect(nil, at: ms(6))
  }

  // The focus changes while a read is running. The app switches after the read starts, so its
  // result could describe either app.
  @Test func aReadThatStartedBeforeAnAppSwitchIsDiscarded() {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    readings.expect(.unconfirmed, frontmost(browser), at: ms(101))
    readings.finish(ticket, .known(textArea), kept: false)
    readings.expect(.unconfirmed, frontmost(browser), at: ms(102))
    readings.read(under: browser, at: ms(103))
    readings.expect(nil, frontmost(browser), at: ms(104))
  }

  @Test func aReadThatFinishesBeforeTheSwitchIsSeenStillDoesNotCountUnderTheNewApp() {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    readings.finish(ticket, .known(textArea), kept: true)
    readings.expect(.unconfirmed, frontmost(browser), at: ms(101))
    // Switching back does not bring the old reading back.
    readings.expect(.unconfirmed, at: ms(102))
  }

  @Test(arguments: [
    (GateEvent.appActivated, CaptureGap.Reason.unconfirmed), (.focusChanged, .unconfirmed),
    (.didWake, .unconfirmed), (.unlocked, .unconfirmed), (.locked, .screenLocked),
    (.willSleep, .sleep), (.sessionResigned, .unconfirmed), (.sessionActivated, .unconfirmed),
  ])
  func aTransitionDiscardsTheFocusReadingAndAnyReadInFlight(
    _ event: GateEvent, reason: CaptureGap.Reason
  ) {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(10))
    readings.note(event, at: ms(20))
    readings.finish(ticket, .known(textArea), kept: false)
    readings.recordSession(unlocked, at: ms(30))
    readings.poll(at: ms(30))
    readings.expect(reason, at: ms(31))
  }

  // A password field gains focus and loses it again between two reads, while a read that started
  // before both changes is still running. The app hears of each change.
  @Test func aSecureFieldFocusedBetweenReadsStopsCaptureWhenTheAppHearsOfIt() {
    var readings = ready()
    let pending = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    readings.expect(nil, at: ms(119))
    readings.note(.focusChanged, at: ms(120))
    for now in Int64(120)..<150 { readings.expect(.unconfirmed, at: ms(now)) }
    readings.note(.focusChanged, at: ms(150))
    // The pending read may have seen either field, so its result does not count.
    readings.finish(pending, .known(textArea), kept: false)
    readings.expect(.unconfirmed, at: ms(181))
    readings.read(at: ms(190))
    readings.expect(nil, at: ms(191))
  }

  // The documented limit. The same password field comes and goes with no focus-change event, as
  // in a floating panel of an app that is not frontmost. The gate never sees it. A field that
  // stays focused until the next read is seen by that read.
  @Test func aFocusChangeTheAppDoesNotHearOfIsSeenOnlyByTheNextRead() {
    var readings = ready()
    let pending = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    for now in Int64(120)..<150 { readings.expect(nil, at: ms(now)) }
    readings.finish(pending, .known(textArea), kept: true)
    readings.expect(nil, at: ms(181))
    readings.read(passwordField, at: ms(200))
    readings.expect(.secureTextField, at: ms(201))
  }

  @Test func capturePausesUntilFocusChangesAreObservedForTheFrontmostApp() {
    var readings = ready()
    readings.expect(.unconfirmed, live { $0.focusObservation = .pending }, at: ms(10))
    // A read that starts before the registration finishes does not count after it.
    let early = readings.startFocusRead(frontmostApp: .known(editor), at: ms(11))
    readings.expect(.unconfirmed, at: ms(12))
    readings.finish(early, .known(textArea), kept: false)
    readings.expect(.unconfirmed, at: ms(13))
    readings.read(at: ms(14))
    readings.expect(nil, at: ms(15))
    // An app that refuses the registration stops every stream as a fault.
    readings.expect(.captureFault, live { $0.focusObservation = .failed }, at: ms(20))
    readings.read(at: ms(21))
    readings.expect(.captureFault, live { $0.focusObservation = .failed }, at: ms(22))
    readings.expect(.permissionMissing, live { $0.accessibilityTrusted = false }, at: ms(23))
  }

  // The Mac wakes, the screen unlocks or the session becomes active while a read is pending.
  @Test(arguments: [GateEvent.didWake, .unlocked, .sessionActivated])
  func aReadPendingAtWakeOrUnlockIsDiscarded(_ event: GateEvent) {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    readings.note(event, at: ms(150))
    readings.finish(ticket, .known(textArea), kept: false)
    // Each notice discards the lock reading too, so it has to be read again.
    readings.expectSessionDue(true, at: ms(151))
    readings.recordSession(unlocked, at: ms(151))
    readings.poll(at: ms(151))
    readings.expect(.unconfirmed, at: ms(152))
    readings.read(at: ms(153))
    readings.expect(nil, at: ms(154))
  }

  // The time slept grows, so the Mac slept and woke, though no notice arrived. Every reading
  // from before the sleep is discarded, and so is every read and poll pending across it. The sleep
  // is short enough that the focus reading would otherwise still count.
  @Test func aSleepWithoutAnyNoticeDiscardsEveryReadingAtWake() {
    var readings = ready()
    let read = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    let poll = readings.startPermissionRead(at: ms(100))
    readings.finish(read, .known(textArea), kept: true)
    let pending = readings.startFocusRead(frontmostApp: .known(editor), at: ms(110))
    readings.expect(nil, at: ms(110))
    readings.expect(.unconfirmed, at: ms(260, slept: 150))
    readings.expectSessionDue(true, at: ms(260, slept: 150))
    readings.finish(pending, .known(textArea), kept: false)
    readings.finish(poll, granted, kept: false)
    readings.recordSession(unlocked, at: ms(261, slept: 150))
    readings.read(at: ms(261, slept: 150))
    readings.expectPolledStreams(.unconfirmed, at: ms(262, slept: 150))
    readings.poll(at: ms(263, slept: 150))
    readings.expect(nil, at: ms(264, slept: 150))
  }

  // The sleep notice arrives and the Mac keeps running for a while before it sleeps, or never
  // sleeps. Fresh readings during that time do not reopen capture. Only a wake does.
  @Test func aSleepNoticeHoldsUntilEvidenceOfAWake() {
    var readings = ready()
    readings.note(.willSleep, at: ms(10))
    for now in stride(from: Int64(100), through: 120_000, by: Int(interval)) {
      readings.recordSession(unlocked, at: ms(now))
      readings.read(at: ms(now))
      if now % 1_000 == 0 { readings.poll(at: ms(now)) }
      readings.expect(.sleep, at: ms(now))
    }
    var byNotice = readings
    byNotice.note(.didWake, at: ms(120_001))
    byNotice.expect(.unconfirmed, at: ms(120_002))
    byNotice.readAll(at: ms(120_003))
    byNotice.expect(nil, at: ms(120_004))
    var byClock = readings
    byClock.expect(.unconfirmed, at: ms(180_000, slept: 60_000))
    byClock.readAll(at: ms(180_001, slept: 60_000))
    byClock.expect(nil, at: ms(180_002, slept: 60_000))
  }

  @Test func growthInTimeSleptBelowTheWakeEvidenceIsNotAWake() {
    let evidence = GateReadings.wakeEvidence.nanoseconds
    var readings = ready()
    readings.note(.willSleep, at: ms(10))
    readings.expect(.sleep, at: ns(20_000_000, slept: evidence - 1))
    readings.expect(.unconfirmed, at: ns(30_000_000, slept: evidence))
  }

  // Each uptime read may be off by up to half the span between the two, so the time slept at two
  // moments may differ by up to a whole span with no sleep at all.
  @Test func theTimeSleptIsMeasuredCloselyEnoughToTellAWakeFromNoise() throws {
    let limit = UInt64(GateTime.measurementLimit.nanoseconds)
    #expect(GateTime.measurementLimit < GateReadings.wakeEvidence)
    let (continuous, uptime): (UInt64, UInt64) = (5_000_000_000, 1_000_000_000)
    let time = try #require(
      GateTime(
        boot: bootA, continuous: continuous, uptimeBefore: uptime, uptimeAfter: uptime + limit))
    #expect(time.nanoseconds == 5_000_000_000)
    #expect(time.sleptNanoseconds == 4_000_000_000 - Int64(limit / 2))
    let tooWide = GateTime(
      boot: bootA, continuous: continuous, uptimeBefore: uptime, uptimeAfter: uptime + limit + 1)
    #expect(tooWide == nil)
    #expect(GateTime(boot: bootA, continuous: 5_000, uptimeBefore: 2, uptimeAfter: 1) == nil)
  }

  // Just after boot the uptime midpoint can pass the continuous read. A shortfall up to
  // `measurementLimit` counts as no sleep, and a larger one is refused. The time slept never
  // passes the time since boot, because an uptime read is never below zero.
  @Test func aGateTimeIsCheckedWhenItIsMade() throws {
    let limit = UInt64(GateTime.measurementLimit.nanoseconds)
    let early = try #require(
      GateTime(boot: bootA, continuous: 100, uptimeBefore: 99, uptimeAfter: 103))
    #expect(early.sleptNanoseconds == 0)
    // The host time is the midpoint of the uptime reads, not the earlier continuous read.
    #expect(early.nanoseconds == 101)
    #expect(early.host == MonotonicTime(nanoseconds: 101))
    let atLimit = try #require(
      GateTime(boot: bootA, continuous: 100, uptimeBefore: 100 + limit, uptimeAfter: 100 + limit))
    #expect(atLimit.sleptNanoseconds == 0)
    #expect(atLimit.host == MonotonicTime(nanoseconds: 100 + Int64(limit)))
    let past = GateTime(
      boot: bootA, continuous: 100, uptimeBefore: 101 + limit, uptimeAfter: 101 + limit)
    #expect(past == nil)
    let most = try #require(
      GateTime(boot: bootA, continuous: 5_000, uptimeBefore: 0, uptimeAfter: 0))
    #expect(most.sleptNanoseconds == most.nanoseconds)
    #expect(most.host == MonotonicTime(nanoseconds: 0))
    #expect(ms(500, slept: 200).host == MonotonicTime(nanoseconds: 300_000_000))
  }

  // Accessibility is revoked after a good reading, and then another app comes to the front.
  @Test func revokingAccessibilityStopsAtOnceAndRestoringItNeedsAFreshRead() {
    var readings = ready()
    let revoked = live {
      $0.accessibilityTrusted = false
      $0.frontmostApp = .known(browser)
    }
    let decision = readings.decide(revoked, at: ms(10)).answer
    #expect(
      decision.stops
        == Dictionary(uniqueKeysWithValues: CaptureStream.allCases.map { ($0, .permissionMissing) })
    )
    // A read that starts without access and finishes after it is back does not count.
    let ticket = readings.startFocusRead(frontmostApp: .known(browser), at: ms(20))
    readings.expect(.unconfirmed, frontmost(browser), at: ms(30))
    readings.finish(ticket, .known(textArea), kept: false)
    readings.expect(.unconfirmed, frontmost(browser), at: ms(31))
    readings.read(under: browser, at: ms(40))
    readings.expect(nil, frontmost(browser), at: ms(41))
  }

  @Test func aReadingThatFinishesWhileAccessibilityIsMissingNeverCounts() {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(10))
    readings.finish(ticket, .known(textArea), kept: true)
    readings.expect(.permissionMissing, live { $0.accessibilityTrusted = false }, at: ms(11))
    readings.expect(.unconfirmed, at: ms(12))
  }

  @Test func pausingAndResumingDiscardTheFocusReading() {
    var readings = ready()
    readings.expect(.userPaused, live { $0.paused = true }, at: ms(10))
    readings.expect(.unconfirmed, at: ms(11))
    readings.read(at: ms(12))
    readings.expect(nil, at: ms(13))
  }

  @Test func aFocusReadingExpiresCountedFromWhenItsReadStarted() {
    var readings = GateReadings()
    readings.recordSession(unlocked, at: ms(0))
    readings.poll(at: ms(0))
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(0))
    readings.recordSession(unlocked, at: ms(maximumAge - 50))
    // The read finishes late, but its age still counts from its start.
    readings.finish(ticket, .known(textArea), kept: true)
    readings.expect(nil, at: ns(maximumAge * 1_000_000 - 1))
    readings.expect(.unconfirmed, at: ms(maximumAge))
  }

  // A read that hangs runs the last reading out, and a failure that arrives late is still a fault.
  @Test func aReadThatHangsStopsCaptureAndItsFailureIsAFault() {
    var readings = ready()
    let hung = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    readings.recordSession(unlocked, at: ms(maximumAge - 1))
    readings.expect(nil, at: ms(maximumAge - 1))
    readings.expect(.unconfirmed, at: ms(maximumAge))
    readings.finish(hung, .unreadable, kept: true)
    readings.recordSession(unlocked, at: ms(900))
    readings.expect(.captureFault, at: ms(900))
    readings.recordSession(unlocked, at: ms(5_000))
    readings.poll(at: ms(5_000))
    readings.expect(.captureFault, at: ms(5_000))
    readings.read(at: ms(5_001))
    readings.expect(nil, at: ms(5_002))
  }

  // An element without a role is malformed. It is a fault, not a safe field.
  @Test func aMalformedReadingIsAFault() {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(10))
    let malformed = FocusedElement.reading(role: .absent, subrole: .absent, owner: editor)
    readings.finish(ticket, malformed, kept: true)
    readings.expect(.captureFault, at: ms(11))
  }

  @Test func aBlankFrontmostAppIsAFault() {
    var readings = ready()
    readings.expect(.captureFault, live { $0.frontmostApp = .known(" \n") }, at: ms(10))
    readings.read(under: "", at: ms(11))
    readings.expect(.captureFault, live { $0.frontmostApp = .known("") }, at: ms(12))
  }

  @Test func anOlderReadCannotReplaceANewerReading() {
    var readings = ready()
    let older = readings.startFocusRead(frontmostApp: .known(editor), at: ms(10))
    let newer = readings.startFocusRead(frontmostApp: .known(editor), at: ms(20))
    readings.finish(newer, .known(passwordField), kept: true)
    readings.finish(older, .known(textArea), kept: false)
    readings.expect(.secureTextField, at: ms(21))
  }

  // A floating panel of a password manager has focus while an editor is frontmost.
  @Test func anExcludedOwnerUnderAFrontmostAppThatIsNotExcludedStopsEveryStream() {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(10))
    let panel = FocusedElement.reading(
      role: .string("AXTextField"), subrole: .absent, owner: "com.1password.1password")
    readings.finish(ticket, panel, kept: true)
    readings.expect(.excludedApp, at: ms(11))
  }

  @Test func savedExclusionsThatCannotBeReadAreAFault() {
    var readings = ready()
    readings.expect(.captureFault, live { $0.exclusions = .unreadable }, at: ms(10))
    let passwords = live {
      $0.frontmostApp = .known("com.apple.Passwords")
      $0.exclusions = .unreadable
    }
    // The default exclusions still apply.
    readings.expect(.excludedApp, passwords, at: ms(11))
  }

  // A lock notice is missed. The lock reading falls due, so the next reconcile reads the lock
  // even though no notice arrived.
  @Test func aMissedLockNoticeIsCaughtByTheNextReconcile() {
    var readings = ready()
    readings.expectSessionDue(false, at: ms(interval - 1))
    readings.expectSessionDue(true, at: ms(interval))
    readings.read(at: ms(interval))
    readings.recordSession(locked, at: ms(interval))
    readings.expect(.screenLocked, at: ms(interval))
  }

  // The screen locks and unlocks with no notice at all, while a read that started before the
  // lock is still running. Each change the session dictionary shows is a transition.
  @Test func aLockAndAnUnlockSeenOnlyByPollingDiscardAReadPendingAcrossThem() {
    var readings = ready()
    let pending = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    readings.recordSession(locked, at: ms(110))
    readings.expect(.screenLocked, at: ms(111))
    readings.recordSession(unlocked, at: ms(210))
    readings.finish(pending, .known(textArea), kept: false)
    readings.expect(.unconfirmed, at: ms(221))
    readings.read(at: ms(230))
    readings.expect(nil, at: ms(231))
  }

  @Test func aSessionThatRecoversFromAnUnreadableStateIsATransition() {
    var readings = ready()
    let pending = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    readings.recordSession(nil, at: ms(110))
    readings.expect(.captureFault, at: ms(111))
    readings.recordSession(unlocked, at: ms(210))
    readings.finish(pending, .known(textArea), kept: false)
    readings.expect(.unconfirmed, at: ms(211))
  }

  @Test func aLockReadingThatIsNotRenewedStopsCapture() {
    var readings = ready()
    readings.read(at: ms(maximumAge - 10))
    readings.expect(nil, at: ms(maximumAge - 1))
    readings.expect(.unconfirmed, at: ms(maximumAge))
  }

  @Test func sessionFieldsAreToldApartByType() {
    #expect(SessionField(nil) == .absent)
    #expect(SessionField(kCFBooleanTrue) == .boolean(true))
    #expect(SessionField(kCFBooleanFalse) == .boolean(false))
    #expect(SessionField(true) == .boolean(true))
    // Swift would convert these numbers to Booleans.
    #expect(NSNumber(value: 1) as? Bool == true)
    #expect(SessionField(NSNumber(value: 1)) == .malformed)
    #expect(SessionField(NSNumber(value: 0)) == .malformed)
    #expect(SessionField(1) == .malformed)
    #expect(SessionField("true") == .malformed)
    #expect(SessionField([true]) == .malformed)
  }

  @Test(arguments: [
    nil, SessionObservation(onConsole: .absent, screenLocked: .absent),
    SessionObservation(onConsole: .malformed, screenLocked: .absent),
    SessionObservation(onConsole: .absent, screenLocked: .boolean(false)),
    SessionObservation(onConsole: .boolean(true), screenLocked: .malformed),
  ])
  func aSessionThatCannotBeReadIsAFault(_ observation: SessionObservation?) {
    var readings = ready()
    readings.recordSession(observation, at: ms(10))
    readings.read(at: ms(11))
    readings.expect(.captureFault, at: ms(12))
  }

  @Test(arguments: [
    (SessionField.boolean(true), SessionField.absent, CaptureGap.Reason?.none),
    (.boolean(true), .boolean(false), nil), (.boolean(true), .boolean(true), .screenLocked),
    (.boolean(false), .absent, .screenLocked), (.boolean(false), .malformed, .screenLocked),
  ])
  func aSessionIsLockedWhenItIsOffTheConsoleOrReportsALock(
    onConsole: SessionField, screenLocked: SessionField, reason: CaptureGap.Reason?
  ) {
    var readings = ready()
    readings.recordSession(
      SessionObservation(onConsole: onConsole, screenLocked: screenLocked), at: ms(10))
    readings.read(at: ms(11))
    readings.expect(reason, at: ms(12))
  }

  // Whether the session dictionary reports a real lock has not been checked on hardware, so a
  // dictionary that never showed the lock does not end a lock that a notice reported.
  @Test func aLockNoticeTheDictionaryNeverConfirmedHoldsUntilAnUnlockNotice() {
    var readings = ready()
    readings.note(.locked, at: ms(10))
    for now in stride(from: Int64(100), through: 10_000, by: Int(interval)) {
      readings.recordSession(unlocked, at: ms(now))
      readings.read(at: ms(now))
      if now % 1_000 == 0 { readings.poll(at: ms(now)) }
      readings.expect(.screenLocked, at: ms(now))
    }
    // A wake keeps the lock.
    readings.expect(.screenLocked, at: ms(20_000, slept: 9_000))
    readings.readAll(at: ms(20_001, slept: 9_000))
    readings.expect(.screenLocked, at: ms(20_002, slept: 9_000))
    readings.note(.unlocked, at: ms(20_010, slept: 9_000))
    readings.read(at: ms(20_011, slept: 9_000))
    readings.expect(.unconfirmed, at: ms(20_012, slept: 9_000))
    readings.recordSession(unlocked, at: ms(20_013, slept: 9_000))
    readings.expect(nil, at: ms(20_014, slept: 9_000))
  }

  // An off-console reading says nothing about the screen lock, so it neither confirms nor ends a
  // lock notice, whichever of the two comes first.
  @Test(arguments: [true, false])
  func aLockNoticeHoldsThroughALeaveAndAReturnToTheConsole(noticeFirst: Bool) {
    var readings = ready()
    if noticeFirst {
      readings.note(.locked, at: ms(10))
      readings.recordSession(offConsole, at: ms(100))
    } else {
      readings.recordSession(offConsole, at: ms(10))
      readings.note(.locked, at: ms(100))
    }
    readings.expect(.screenLocked, at: ms(101))
    readings.recordSession(unlocked, at: ms(200))
    readings.read(at: ms(201))
    readings.expect(.screenLocked, at: ms(202))
  }

  // A dictionary that showed the lock before the notice arrived has not confirmed the notice.
  @Test func aDictionaryReadingFromBeforeALockNoticeDoesNotConfirmIt() {
    var readings = ready()
    readings.recordSession(locked, at: ms(10))
    readings.note(.locked, at: ms(20))
    readings.recordSession(unlocked, at: ms(100))
    readings.read(at: ms(101))
    readings.expect(.screenLocked, at: ms(102))
  }

  // The read's start time is what orders it against a notice, whenever its result arrives.
  @Test func aReadThatStartedBeforeALockNoticeDoesNotConfirmItWhenItFinishesLater() {
    var readings = ready()
    readings.note(.locked, at: ms(20))
    readings.recordSession(locked, at: ms(10))
    readings.recordSession(unlocked, at: ms(30))
    readings.read(at: ms(31))
    readings.expect(.screenLocked, at: ms(32))
  }

  @Test(arguments: [true, false])
  func aReadThatStartedBeforeTheNewestMomentDoesNotEndALock(notice: Bool) {
    var readings = ready()
    if notice { readings.note(.locked, at: ms(10)) }
    readings.recordSession(locked, at: ms(20))
    readings.recordSession(unlocked, at: ms(15))
    readings.poll(at: ms(31))
    readings.read(at: ms(31))
    readings.expect(.screenLocked, at: ms(32))
  }

  @Test func aSessionReadingThatArrivesOutOfOrderIsNotKept() {
    var readings = ready(at: ms(20))
    readings.recordSession(unlocked, at: ms(15))
    readings.poll(at: ms(21))
    readings.read(at: ms(21))
    readings.expect(.unconfirmed, at: ms(22))
    readings.recordSession(unlocked, at: ms(23))
    readings.expect(nil, at: ms(24))
  }

  // Distributed notifications can be lost. A dictionary that showed the lock after the notice
  // and then shows it gone on the console is evidence that the screen unlocked, so a lost unlock
  // notice does not keep capture stopped until a relaunch. A lock that only the dictionary
  // reported ends the same way.
  @Test(arguments: [(true, false), (true, true), (false, false), (false, true)])
  func aLockTheDictionaryShowedEndsWhenItShowsTheLockGone(notice: Bool, leavesConsole: Bool) {
    var readings = ready()
    if notice { readings.note(.locked, at: ms(10)) }
    readings.recordSession(locked, at: ms(20))
    readings.read(at: ms(21))
    readings.expect(.screenLocked, at: ms(22))
    if leavesConsole {
      readings.recordSession(offConsole, at: ms(25))
      readings.expect(.screenLocked, at: ms(26))
    }
    readings.recordSession(unlocked, at: ms(30))
    readings.expect(.unconfirmed, at: ms(31))
    readings.read(at: ms(32))
    readings.expect(nil, at: ms(33))
  }

  // Session activation is a session switching in, which does not show that the screen unlocked.
  @Test func sessionActivationDoesNotEndALock() {
    var readings = ready()
    readings.note(.locked, at: ms(10))
    readings.note(.sessionResigned, at: ms(20))
    readings.note(.sessionActivated, at: ms(30))
    readings.recordSession(unlocked, at: ms(40))
    readings.read(at: ms(41))
    readings.expect(.screenLocked, at: ms(42))
  }

  // Resigning takes the session off the console at once. Becoming active leaves the console
  // unknown until the next dictionary reading, and neither notice is a screen lock.
  @Test(arguments: [true, false])
  func theSessionLeavesTheConsoleAtOnceAndReturnsAtTheNextDictionaryReading(activated: Bool) {
    var readings = ready()
    readings.note(.sessionResigned, at: ms(10))
    readings.read(at: ms(11))
    readings.expect(.screenLocked, at: ms(12))
    if activated {
      readings.note(.sessionActivated, at: ms(20))
      readings.expectSessionDue(true, at: ms(20))
      readings.read(at: ms(21))
      readings.expect(.unconfirmed, at: ms(22))
    }
    readings.recordSession(unlocked, at: ms(110))
    readings.read(at: ms(111))
    readings.expect(nil, at: ms(112))
  }

  @Test func anUnlockNoticeWhileTheDictionaryStillReportsALockKeepsCaptureStopped() {
    var readings = ready()
    readings.recordSession(locked, at: ms(10))
    readings.note(.unlocked, at: ms(20))
    readings.recordSession(locked, at: ms(21))
    readings.read(at: ms(22))
    readings.expect(.screenLocked, at: ms(23))
  }

  // The permission poll stalls, for example while the user changes a permission in System
  // Settings. The focus and lock readings keep refreshing, but the last poll runs out.
  @Test func permissionsExpireWhenTheirPollStalls() throws {
    var readings = ready()
    var stalled: PermissionTicket?
    for now in stride(from: Int64(100), through: 5_000, by: Int(interval)) {
      if now == 1_000 { stalled = readings.startPermissionRead(at: ms(now)) }
      readings.recordSession(unlocked, at: ms(now))
      readings.read(at: ms(now))
      if now < permissionAge {
        readings.expect(nil, at: ms(now))
      } else {
        readings.expectPolledStreams(.unconfirmed, at: ms(now))
      }
    }
    // The stalled poll's result is as old as the poll, so it is out of date when it arrives.
    readings.finish(try #require(stalled), granted, kept: true)
    readings.expectPolledStreams(.unconfirmed, at: ms(5_001))
    var revoked = granted
    revoked[.screen] = .permissionMissing
    readings.poll(revoked, at: ms(5_010))
    let decision = readings.decide(live(), at: ms(5_011)).answer
    #expect(decision.stops == [.screen: .permissionMissing])
  }

  @Test(arguments: [true, false])
  func aWakeDiscardsThePermissionsAndAPollPendingAcrossIt(notified: Bool) {
    var readings = ready()
    let pending = readings.startPermissionRead(at: ms(50))
    if notified { readings.note(.didWake, at: ms(1_050)) }
    let afterWake = ms(1_060, slept: notified ? 0 : 1_000)
    readings.recordSession(unlocked, at: afterWake)
    readings.read(at: afterWake)
    readings.finish(pending, granted, kept: false)
    readings.expectPolledStreams(.unconfirmed, at: afterWake)
    readings.poll(at: afterWake)
    readings.expect(nil, at: afterWake)
  }

  @Test func anOlderPollCannotReplaceANewerOne() {
    var readings = ready()
    let older = readings.startPermissionRead(at: ms(10))
    let newer = readings.startPermissionRead(at: ms(20))
    readings.finish(newer, [:], kept: true)
    readings.finish(older, granted, kept: false)
    readings.expectPolledStreams(.unconfirmed, at: ms(21))
  }

  @Test func timeGoingBackDiscardsEveryReadingAndKeepsTheSleepAndTheLock() {
    var readings = ready(at: ms(1_000))
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(1_010))
    readings.expect(.unconfirmed, at: ms(900))
    readings.expectSessionDue(true, at: ms(900))
    readings.finish(ticket, .known(textArea), kept: false)
    // Nothing read before the newest time, 1,010 ms, counts.
    readings.recordSession(unlocked, at: ms(901))
    let read = readings.startFocusRead(frontmostApp: .known(editor), at: ms(901))
    readings.finish(read, .known(textArea), kept: false)
    let poll = readings.startPermissionRead(at: ms(901))
    readings.finish(poll, granted, kept: false)
    readings.expect(.unconfirmed, at: ms(902))
    readings.readAll(at: ms(1_010))
    readings.expect(nil, at: ms(1_011))
    var asleep = readings
    asleep.note(.willSleep, at: ms(1_020))
    asleep.expect(.sleep, at: ms(800))
    var locked = readings
    locked.note(.locked, at: ms(1_020))
    locked.recordSession(unlocked, at: ms(800))
    locked.expect(.screenLocked, at: ms(801))
  }

  // A time that went back discards a reading that stopped capture or a stream. A read or a poll
  // that starts before the newest time then shows no stop. It is older than what was discarded,
  // so it is not kept, and the decision at the next newer time stops.
  @Test func aReadOrAPollThatStartsBeforeTheNewestTimeIsNotKept() {
    var revoked = granted
    revoked[.screen] = .permissionMissing
    var readings = ready()
    readings.read(passwordField, at: ms(30))
    readings.poll(revoked, at: ms(30))
    readings.expect(.secureTextField, at: ms(31))
    readings.expectSessionDue(true, at: ms(5))
    readings.recordSession(unlocked, at: ms(25))
    let read = readings.startFocusRead(frontmostApp: .known(editor), at: ms(25))
    readings.finish(read, .known(textArea), kept: false)
    let poll = readings.startPermissionRead(at: ms(25))
    readings.finish(poll, granted, kept: false)
    readings.expect(.unconfirmed, at: ms(32))
    readings.readAll(at: ms(33))
    readings.expect(nil, at: ms(34))
  }

  // A session read that started before the newest time arrives late and shows a lock. The next
  // reading shows no lock, which is an unlock, so a focus read from while the lock held does not
  // count, whether it had finished or was in flight.
  @Test func aLockThatAnOutOfOrderReadingShowedDiscardsFocusWhenItEnds() {
    var readings = ready()
    readings.expect(nil, at: ms(20))
    readings.recordSession(locked, at: ms(10))
    readings.poll(at: ms(22))
    var inFlight = readings
    readings.read(at: ms(22))
    readings.recordSession(unlocked, at: ms(30))
    readings.expect(.unconfirmed, at: ms(31))
    readings.read(at: ms(32))
    readings.expect(nil, at: ms(33))
    let ticket = inFlight.startFocusRead(frontmostApp: .known(editor), at: ms(22))
    inFlight.recordSession(unlocked, at: ms(30))
    inFlight.finish(ticket, .known(textArea), kept: false)
    inFlight.expect(.unconfirmed, at: ms(31))
  }

  // The session resigns and no notice says that it became active again. The reading that shows it
  // back on the console is a transition, so a focus read from while it was away does not count.
  @Test(arguments: [ms(10), nil] as [GateTime?])
  func aReadingThatEndsAResignationDiscardsTheFocusReading(noticed: GateTime?) {
    var readings = ready()
    readings.note(.sessionResigned, at: noticed)
    readings.read(at: ms(20))
    readings.recordSession(unlocked, at: ms(30))
    readings.expect(.unconfirmed, at: ms(31))
    readings.read(at: ms(32))
    readings.expect(nil, at: ms(33))
  }

  // A time from the boot before does not bring that boot back. Nothing read at it counts, and the
  // gate stays in the new boot.
  @Test func aBootTheGateHasLeftDoesNotComeBack() {
    var readings = ready()
    readings.expect(.unconfirmed, at: ms(5, bootB))
    readings.recordSession(unlocked, at: ms(20))
    let read = readings.startFocusRead(frontmostApp: .known(editor), at: ms(20))
    readings.finish(read, .known(textArea), kept: false)
    let poll = readings.startPermissionRead(at: ms(20))
    readings.finish(poll, granted, kept: false)
    readings.expect(.unconfirmed, at: ms(21))
    readings.readAll(at: ms(6, bootB))
    readings.expect(nil, at: ms(7, bootB))
  }

  @Test func aNewBootDiscardsEverything() {
    var readings = ready()
    readings.note(.willSleep, at: ms(10))
    readings.note(.locked, at: ms(11))
    readings.expect(.unconfirmed, at: ms(20, bootB))
    readings.expectSessionDue(true, at: ms(20, bootB))
    readings.readAll(at: ms(21, bootB))
    readings.expect(nil, at: ms(22, bootB))
  }

  @Test func theLiveConditionsApplyAtOnce() {
    var readings = ready()
    readings.expect(.excludedApp, frontmost("com.apple.Passwords"), at: ms(1))
    readings.read(under: "com.apple.Passwords", at: ms(2))
    readings.expect(.secureInput, live { $0.secureInput = true }, at: ms(3))
  }

  // The login window draws the lock screen. The frontmost app is read at every decision, so the
  // first decision while the login window is frontmost stops.
  @Test func theLoginWindowStopsEveryStream() {
    #expect(ExclusionList().excludes("com.apple.loginwindow"))
    var readings = ready()
    readings.expect(.excludedApp, frontmost("com.apple.loginwindow"), at: ms(10))
  }

  // An app activation notice makes the lock reading due, so the next decision reads the
  // dictionary first.
  @Test func anAppActivationNoticeMakesTheLockReadingDueAtOnce() {
    var readings = ready()
    readings.expectSessionDue(false, at: ms(10))
    readings.note(.appActivated, at: ms(10))
    readings.expectSessionDue(true, at: ms(10))
  }

  // Each measurement of the time slept is off by up to half of `measurementLimit`, so two
  // moments with no sleep between them can differ by up to `measurementLimit`. A larger shrink
  // is a bad measurement, and the readings are discarded.
  @Test func aTimeSleptThatShrinksMoreThanTheMeasurementLimitDiscardsTheReadings() {
    let limit = GateTime.measurementLimit.nanoseconds
    let before: Int64 = 50_000_000
    var readings = ready(at: ms(100, slept: 50))
    let ticket = readings.startPermissionRead(at: ms(100, slept: 50))
    readings.expect(nil, at: ns(100_000_001, slept: before - limit))
    readings.expect(.unconfirmed, at: ns(100_000_002, slept: before - 2 * limit - 1))
    readings.finish(ticket, granted, kept: false)
  }

  // The time slept drops and comes back. A wake is growth over the time slept at the notice, so
  // coming back to it does not end the notice, although it discards the readings.
  @Test func aReboundAfterABadMeasurementDoesNotEndASleepNotice() {
    var readings = ready(at: ms(100, slept: 50))
    readings.note(.willSleep, at: ms(110, slept: 50))
    readings.expect(.sleep, at: ms(120, slept: 0))
    readings.expect(.sleep, at: ms(130, slept: 50))
    // The drop put the host clock at 120 ms. Growth counts once the host clock is back there.
    readings.expect(.sleep, at: ms(140, slept: 60))
    readings.expect(.unconfirmed, at: ms(180, slept: 60))
    // A notice whose own time slept shrank counts from the last usable time before it, and its
    // host clock was at 110 ms.
    var shrunk = ready(at: ms(100, slept: 50))
    shrunk.note(.willSleep, at: ms(110, slept: 0))
    shrunk.expect(.sleep, at: ms(120, slept: 50))
    shrunk.expect(.sleep, at: ms(130, slept: 60))
    shrunk.expect(.unconfirmed, at: ms(170, slept: 60))
  }

  // The review's sequence. The time slept drops, fresh readings are taken, and then it grows by
  // 20 ms, less than it showed before the drop. Growth over the previous time is a wake, so the
  // readings and the reads and polls in flight are discarded.
  @Test func growthAfterADropInTheTimeSleptDiscardsTheReadings() {
    var readings = ready(at: ms(100, slept: 50))
    readings.expect(nil, at: ms(100, slept: 50))
    readings.expect(.unconfirmed, at: ms(110))
    readings.readAll(at: ms(111))
    readings.expect(nil, at: ms(111))
    var rebound = readings
    readings.expect(.unconfirmed, at: ms(132, slept: 20))
    let read = rebound.startFocusRead(frontmostApp: .known(editor), at: ms(112))
    let poll = rebound.startPermissionRead(at: ms(112))
    rebound.expect(.unconfirmed, at: ms(170, slept: 50))
    rebound.finish(read, .known(textArea), kept: false)
    rebound.finish(poll, granted, kept: false)
  }

  // The Mac sleeps for 150 ms with no notice between a focus read and the next decision. The
  // reading is younger than `maximumAge`, but the growth in the time slept discards it, also
  // after a bad measurement once showed more time slept.
  @Test(arguments: [0, 200] as [Int64])
  func aShortSleepWithNoNoticeDiscardsAFocusReadTakenBeforeIt(sleptBefore: Int64) {
    var readings = ready(at: ms(400, slept: sleptBefore))
    // After the bad measurement, the first time is not usable and nothing read at it counts.
    readings.recordSession(unlocked, at: ms(410))
    readings.readAll(at: ms(411))
    readings.read(at: ms(500))
    readings.expect(nil, at: ms(500))
    readings.expect(.unconfirmed, at: ms(660, slept: 150))
  }

  // The clock sample taken for a sleep notice fails. A wake is measured from the last usable time
  // before the notice, or from the next one when there was none.
  @Test func aSleepNoticeWithNoUsableTimeCountsFromTheNearestUsableTime() {
    var readings = ready(at: ms(100, slept: 20))
    readings.note(.willSleep, at: nil)
    readings.readAll(at: ms(200, slept: 25))
    readings.expect(.sleep, at: ms(200, slept: 25))
    readings.expect(.unconfirmed, at: ms(300, slept: 30))
    readings.readAll(at: ms(301, slept: 30))
    readings.expect(nil, at: ms(302, slept: 30))
    var first = GateReadings()
    first.note(.willSleep, at: nil)
    first.readAll(at: ms(500, slept: 200))
    first.expect(.sleep, at: ms(500, slept: 200))
    first.expect(.sleep, at: ms(600, slept: 209))
    first.expect(.unconfirmed, at: ms(700, slept: 210))
  }

  @Test func aNoticeWithNoUsableTimeStillApplies() {
    var locked = ready()
    locked.note(.locked, at: nil)
    locked.expect(.screenLocked, at: ms(10))
    var resigned = ready()
    resigned.note(.sessionResigned, at: nil)
    resigned.expect(.screenLocked, at: ms(10))
    var focus = ready()
    focus.note(.focusChanged, at: nil)
    focus.expect(.unconfirmed, at: ms(10))
  }

  // The review's sequence. A time that went back reaches the gate between a lock notice and a
  // session read that started before the notice. The read shows the lock, but it is older than the
  // notice, so it does not confirm it and a later unlocked reading does not end it.
  @Test func aTimeThatWentBackDoesNotLetAnOlderReadConfirmALockNotice() {
    var readings = ready()
    readings.note(.locked, at: ms(20))
    readings.expectSessionDue(true, at: ms(5))
    readings.recordSession(locked, at: ms(10))
    for time in stride(from: Int64(30), through: 430, by: 100) {
      readings.readAll(at: ms(time))
      readings.expect(.screenLocked, at: ms(time + 1))
    }
    readings.note(.unlocked, at: ms(440))
    readings.readAll(at: ms(441))
    readings.expect(nil, at: ms(442))
  }

  // The review's sequence. A wake or an unlock notice timed before the newest time the gate has
  // seen does not end the sleep notice or the lock that came after it.
  @Test func aNoticeTimedBeforeALaterStopDoesNotEndIt() {
    var asleep = ready()
    asleep.note(.willSleep, at: ms(20))
    asleep.note(.didWake, at: ms(10))
    asleep.readAll(at: ms(30))
    asleep.expect(.sleep, at: ms(31))
    asleep.note(.didWake, at: ms(40))
    asleep.readAll(at: ms(41))
    asleep.expect(nil, at: ms(42))
    var lock = ready()
    lock.note(.locked, at: ms(20))
    lock.note(.unlocked, at: ms(10))
    lock.readAll(at: ms(30))
    lock.expect(.screenLocked, at: ms(31))
    lock.note(.unlocked, at: ms(40))
    lock.readAll(at: ms(41))
    lock.expect(nil, at: ms(42))
  }

  // The review's sequence. The first thing a new gate hears is that the session resigned, and the
  // clock sample for the notice failed. The notice still holds, so a failed focus read after it
  // reports the lock, which comes first in the gate's order, and not a fault.
  @Test func aResignationWithNoTimeHoldsUntilTheNextSessionReading() {
    var readings = GateReadings()
    readings.note(.sessionResigned, at: nil)
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(2))
    readings.finish(ticket, .unreadable, kept: true)
    readings.expect(.screenLocked, at: ms(3))
    readings.expect(.screenLocked, at: ms(3 + maximumAge))
    readings.readAll(at: ms(400))
    readings.expect(nil, at: ms(401))
  }

  // The review's sequence. A time that went back reaches the gate after a sleep notice, and then a
  // wake notice timed before the sleep notice shows 10 ms of sleep. That growth is older than the
  // notice, so it does not end it. Growth at a time after the notice does.
  @Test func anOlderWakeDoesNotEndASleepNoticeThroughTheSleepItShows() {
    var readings = ready()
    readings.note(.willSleep, at: ms(100))
    readings.expectSessionDue(true, at: ms(5))
    readings.note(.didWake, at: ms(20, slept: 10))
    for time in stride(from: Int64(110), through: 510, by: 100) {
      readings.readAll(at: ms(time, slept: 9))
      readings.expect(.sleep, at: ms(time + 1, slept: 9))
    }
    readings.readAll(at: ms(520, slept: 10))
    readings.expect(nil, at: ms(521, slept: 10))
  }

  // A usable time before the newest one does not set the time slept that a sleep notice with no
  // time counts from. The 20 ms slept before the notice would otherwise end it.
  @Test func anOlderTimeDoesNotSetTheTimeSleptThatASleepNoticeCountsFrom() {
    var readings = ready(at: ms(100, slept: 20))
    readings.expectSessionDue(true, at: ms(50))
    readings.expectSessionDue(true, at: ms(60))
    readings.note(.willSleep, at: nil)
    readings.readAll(at: ms(110, slept: 20))
    readings.expect(.sleep, at: ms(111, slept: 20))
    readings.readAll(at: ms(130, slept: 30))
    readings.expect(nil, at: ms(131, slept: 30))
  }

  // The review's sequence. A time that went back reaches the gate, the session resigns with a
  // failed clock sample, and a session read that started before the newest time shows the console.
  // The read is older than the notice, so it does not end it.
  @Test func anOlderReadingDoesNotEndAResignationWithNoTime() {
    var readings = ready(at: ms(20))
    readings.expectSessionDue(true, at: ms(5))
    readings.note(.sessionResigned, at: nil)
    readings.recordSession(unlocked, at: ms(10))
    for time in stride(from: Int64(30), through: 430, by: 100) {
      readings.poll(at: ms(time))
      readings.read(at: ms(time))
      readings.expect(.screenLocked, at: ms(time + 1))
    }
    readings.readAll(at: ms(440))
    readings.expect(nil, at: ms(441))
  }

  // The review's sequence. A session read starts, the session resigns with a failed clock sample,
  // a delayed notice arrives with an older time, and the read finishes and shows the console. The
  // read started before the resignation, so it does not end it. A read that starts after it does.
  @Test func aSessionReadThatStartedBeforeAResignationWithNoTimeDoesNotEndIt() {
    var readings = ready()
    readings.expectSessionDue(true, at: ms(100))
    let ticket = readings.startSessionRead(at: ms(110))
    readings.expect(.unconfirmed, clockFailedAt: 120_000_000)
    readings.note(.sessionResigned, at: nil)
    readings.note(.focusChanged, at: ms(105))
    readings.finish(ticket, unlocked, current: false)
    readings.poll(at: ms(130))
    readings.read(at: ms(130))
    readings.expect(.screenLocked, at: ms(131))
    readings.readAll(at: ms(140))
    readings.expect(nil, at: ms(141))
  }

  // A notice that the session became active ends a resignation with no time when it has no time
  // itself, because it arrived after it, or when its time is not before the newest one.
  @Test func aResignationWithNoTimeEndsWhenTheSessionBecomesActive() {
    var untimed = ready(at: ms(20))
    untimed.note(.sessionResigned, at: nil)
    untimed.note(.sessionActivated, at: nil)
    untimed.expect(.unconfirmed, at: ms(21))
    untimed.readAll(at: ms(22))
    untimed.expect(nil, at: ms(23))
    var older = ready(at: ms(20))
    older.note(.sessionResigned, at: nil)
    older.note(.sessionActivated, at: ms(10))
    older.recordSession(unlocked, at: ms(15))
    older.expect(.screenLocked, at: ms(16))
    older.note(.sessionActivated, at: ms(30))
    older.expect(.unconfirmed, at: ms(31))
    older.readAll(at: ms(32))
    older.expect(nil, at: ms(33))
  }

  // A session read is in flight when a notice about the session arrives, or when every reading is
  // discarded. It sampled the dictionary at an unknown moment around the notice, so it is not
  // current: it does not show the console, and the next read does.
  @Test(arguments: [
    GateEvent.locked, .unlocked, .sessionResigned, .sessionActivated, .appActivated, .didWake,
  ])
  func aSessionReadThatANoticeCameAfterIsNotCurrent(_ event: GateEvent) {
    var readings = ready()
    let ticket = readings.startSessionRead(at: ms(10))
    readings.note(event, at: ms(20))
    readings.finish(ticket, unlocked, current: false)
    readings.poll(at: ms(21))
    readings.read(at: ms(21))
    let holds = event == .locked || event == .sessionResigned
    readings.expect(holds ? .screenLocked : .unconfirmed, at: ms(22))
    if event == .locked { readings.note(.unlocked, at: ms(23)) }
    readings.readAll(at: ms(24))
    readings.expect(nil, at: ms(25))
  }

  // The review's sequences. A session read starts, the session resigns, and the read finishes
  // unreadable or off the console. It is not current, so it does not replace the resignation,
  // which keeps its reason and its full age.
  @Test(arguments: [nil, offConsole] as [SessionObservation?])
  func aSessionReadThatIsNotCurrentDoesNotReplaceAResignation(_ result: SessionObservation?) {
    var readings = ready()
    let ticket = readings.startSessionRead(at: ms(10))
    readings.note(.sessionResigned, at: ms(20))
    readings.expect(.screenLocked, at: ms(20))
    readings.finish(ticket, result, current: false)
    readings.expect(.screenLocked, at: ms(21))
    readings.expect(.screenLocked, at: ms(19 + maximumAge))
    readings.expect(.unconfirmed, at: ms(20 + maximumAge))
  }

  // The review's sequence. A notice makes the lock reading due at once. A session read that was
  // in flight finishes off the console and is not current, so the reading is still due.
  @Test(arguments: [GateEvent.appActivated, .unlocked, .sessionActivated])
  func aSessionReadThatIsNotCurrentDoesNotPutOffTheNextRead(_ event: GateEvent) {
    var readings = ready()
    let ticket = readings.startSessionRead(at: ms(10))
    readings.note(event, at: ms(20))
    readings.expectSessionDue(true, at: ms(20))
    readings.finish(ticket, offConsole, current: false)
    readings.expectSessionDue(true, at: ms(21))
    readings.expect(.unconfirmed, at: ms(22))
  }

  // A session read that started before a lock notice shows the lock when it finishes. It may have
  // sampled the dictionary before the notice, so it does not confirm it, and a later unlocked
  // reading does not end the notice.
  @Test func aSessionReadThatStartedBeforeALockNoticeDoesNotConfirmIt() {
    var readings = ready()
    let ticket = readings.startSessionRead(at: ms(10))
    readings.note(.locked, at: ms(20))
    readings.finish(ticket, locked, current: false)
    readings.readAll(at: ms(30))
    readings.expect(.screenLocked, at: ms(31))
    readings.note(.unlocked, at: ms(40))
    readings.readAll(at: ms(41))
    readings.expect(nil, at: ms(42))
  }

  // The review's sequence. A session read whose time is earlier on the continuous clock and later
  // on the host clock shows a lock. A reading that is earlier than it on the host clock does not
  // end the lock, and one that is past it on both clocks does.
  @Test func aLockShownAtAnOlderTimeHoldsUntilBothClocksPassIt() {
    var readings = ready(at: ms(100, slept: 50))
    readings.recordSession(locked, at: ms(90))
    readings.recordSession(unlocked, at: ms(110, slept: 50))
    readings.expect(.screenLocked, at: ms(111, slept: 50))
    readings.readAll(at: ms(140, slept: 50))
    readings.expect(nil, at: ms(141, slept: 50))
  }

  // Two session reads overlap, which the caller must not let happen. The one that started first
  // finishes last and does not replace what the later one showed.
  @Test func anOlderSessionReadDoesNotEndALockANewerOneShowed() {
    var readings = ready()
    let older = readings.startSessionRead(at: ms(10))
    let newer = readings.startSessionRead(at: ms(20))
    readings.finish(newer, locked, current: true)
    readings.finish(older, unlocked, current: false)
    readings.poll(at: ms(21))
    readings.read(at: ms(21))
    readings.expect(.screenLocked, at: ms(22))
  }

  // A time that went back discards a reading or a notice that showed the session off the console.
  // A session read that started before that reading or notice then shows the console. It is older
  // than what was discarded, so it does not count, and capture waits for a read at a newer time.
  @Test func anOlderReadingDoesNotShowTheSessionOnTheConsole() {
    var read = ready()
    read.recordSession(offConsole, at: ms(30))
    read.expect(.screenLocked, at: ms(31))
    var noticed = ready()
    noticed.note(.sessionResigned, at: ms(30))
    noticed.expect(.screenLocked, at: ms(31))
    for var readings in [read, noticed] {
      readings.expectSessionDue(true, at: ms(5))
      readings.recordSession(unlocked, at: ms(25))
      readings.poll(at: ms(32))
      readings.read(at: ms(32))
      readings.expect(.unconfirmed, at: ms(33))
      readings.readAll(at: ms(34))
      readings.expect(nil, at: ms(35))
    }
  }

  // The time slept cannot grow by more than the time that passed. A time that says so has a host
  // clock that went back, and it discards the readings like a time that went back.
  @Test func aHostClockThatWentBackDiscardsEveryReading() {
    var readings = ready(at: ms(1_010))
    readings.expect(nil, at: ms(1_010))
    readings.expect(.unconfirmed, at: ms(1_011, slept: 6))
    // Readings count again once the host clock has passed where it was, 1,010 ms.
    readings.recordSession(unlocked, at: ms(1_012, slept: 6))
    let read = readings.startFocusRead(frontmostApp: .known(editor), at: ms(1_012, slept: 6))
    readings.finish(read, .known(textArea), kept: false)
    readings.expect(.unconfirmed, at: ms(1_013, slept: 6))
    readings.readAll(at: ms(1_016, slept: 6))
    readings.expect(nil, at: ms(1_017, slept: 6))
    // A lock notice at host time 1,020 ms. The next times are later on the continuous clock and
    // earlier on the host clock, so a reading at one of them does not confirm the notice.
    var noticed = ready(at: ms(1_020))
    noticed.note(.locked, at: ms(1_020))
    noticed.expect(.screenLocked, at: ms(1_021, slept: 6))
    noticed.recordSession(locked, at: ms(1_022, slept: 6))
    noticed.recordSession(unlocked, at: ms(1_023, slept: 6))
    noticed.expect(.screenLocked, at: ms(1_024, slept: 6))
    noticed.readAll(at: ms(1_030, slept: 6))
    noticed.expect(.screenLocked, at: ms(1_031, slept: 6))
  }

  // A session reading whose time slept shrank is a bad measurement. It can show a lock, and it
  // neither confirms a lock notice nor ends a lock.
  @Test func aSessionReadingWithABadTimeNeitherConfirmsNorEndsALock() {
    var readings = ready(at: ms(100, slept: 50))
    readings.note(.locked, at: ms(110, slept: 50))
    readings.recordSession(locked, at: ms(120, slept: 40))
    readings.readAll(at: ms(130, slept: 40))
    readings.expect(.screenLocked, at: ms(131, slept: 40))
    var shown = ready(at: ms(100, slept: 50))
    shown.recordSession(locked, at: ms(110, slept: 50))
    shown.recordSession(unlocked, at: ms(120, slept: 40))
    shown.expect(.screenLocked, at: ms(121, slept: 40))
    shown.readAll(at: ms(130, slept: 40))
    shown.expect(nil, at: ms(131, slept: 40))
  }

  // The review's sequence. A decision at 130 ms, then a clock sample at 120 ms reaches
  // `sessionIsDue(at:)` first, as when the app asks before it decides. The question applies the
  // time, so the time that went back discards the readings and the next decision stops.
  @Test func aTimeThatWentBackIsNotHiddenByTheLockScheduleQuestion() {
    var readings = ready(at: ms(100))
    readings.expect(nil, at: ms(130))
    readings.expectSessionDue(true, at: ms(120))
    readings.expect(.unconfirmed, at: ms(131))
  }

  // The review's sequence. A read whose attribute calls fail, or are refused for lack of access,
  // finishes late, and the decision comes exactly `maximumAge` after the read started. The element
  // has expired, but what failed still decides the reason, while focus changes are observed and
  // while the registration is pending.
  @Test(
    arguments: [FocusObservation.observing, .pending],
    [
      (AttributeRead.failed, CaptureGap.Reason.captureFault),
      (.permissionMissing, .permissionMissing),
    ]
  )
  func aLatePartialReadKeepsItsReasonWhenItExpires(
    _ observation: FocusObservation, _ failure: (AttributeRead, CaptureGap.Reason)
  ) {
    var readings = ready()
    let conditions = live { $0.focusObservation = observation }
    readings.expect(observation == .pending ? .unconfirmed : nil, conditions, at: ms(1))
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(2))
    readings.recordSession(unlocked, at: ms(2 + maximumAge))
    let partial = FocusedElement.reading(role: failure.0, subrole: failure.0, owner: editor)
    readings.finish(ticket, partial, kept: true)
    readings.expect(failure.1, conditions, at: ms(2 + maximumAge))
  }

  // A clock sample fails, as when the two uptime reads are too far apart. No reading that needs a
  // time counts, so the decision stops as `unconfirmed`. Once no sample has succeeded for
  // `maximumAge`, it stops as `captureFault`. A stop that needs no time keeps its place in the
  // gate's order, and a single failure changes no reading.
  @Test func aFailedClockSampleStopsAndIsAFaultOnceNoSampleHasSucceededForTheMaximumAge() {
    let age = UInt64(GateReadings.maximumAge.nanoseconds)
    let last: UInt64 = 100_000_000
    var readings = ready(at: ms(100))
    readings.expect(.unconfirmed, clockFailedAt: last + 1_000_000)
    readings.expect(.unconfirmed, clockFailedAt: last + age - 1)
    readings.expect(.captureFault, clockFailedAt: last + age)
    readings.expect(.secureInput, live { $0.secureInput = true }, clockFailedAt: last + age)
    readings.expect(.userPaused, live { $0.paused = true }, clockFailedAt: last + age)
    var once = ready(at: ms(100))
    once.expect(.unconfirmed, clockFailedAt: last + 1_000_000)
    once.expect(nil, at: ms(102))
    var failedRead = ready(at: ms(100))
    let ticket = failedRead.startFocusRead(frontmostApp: .known(editor), at: ms(101))
    failedRead.finish(ticket, .unreadable, kept: true)
    failedRead.expect(.captureFault, clockFailedAt: last + 2_000_000)
    var never = GateReadings()
    let first: UInt64 = 5_000_000_000
    never.expect(.unconfirmed, clockFailedAt: first)
    never.expect(.unconfirmed, clockFailedAt: first + age - 1)
    never.expect(.captureFault, clockFailedAt: first + age)
    never.readAll(at: ms(5_400))
    never.expect(nil, at: ms(5_400))
  }

  // While focus changes are not observed, what the element shows still counts. A known stop is
  // reported, a read that failed is a fault, and anything else stops for the observation.
  @Test(arguments: [
    (
      FocusObservation.pending, Reading<FocusedElement?>.known(passwordField),
      CaptureGap.Reason.secureTextField
    ),
    (
      .pending,
      .known(FocusedElement(role: "AXTextField", subrole: nil, owner: "com.1password.1password")),
      .excludedApp
    ),
    (.pending, .unreadable, .captureFault),
    (
      .pending, FocusedElement.reading(role: .absent, subrole: .absent, owner: editor),
      .captureFault
    ),
    (.pending, .known(textArea), .unconfirmed), (.pending, .known(nil), .unconfirmed),
    (.failed, .known(passwordField), .secureTextField), (.failed, .known(textArea), .captureFault),
  ])
  func whileFocusChangesAreNotObservedTheElementStillCounts(
    _ observation: FocusObservation, _ result: Reading<FocusedElement?>, reason: CaptureGap.Reason
  ) {
    var readings = ready()
    let unobserved = live { $0.focusObservation = observation }
    readings.expect(observation == .pending ? .unconfirmed : .captureFault, unobserved, at: ms(10))
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(11))
    readings.finish(ticket, result, kept: true)
    readings.expect(reason, unobserved, at: ms(12))
  }

  // A time below zero, a time slept below minus `measurementLimit` and a time past `Int64.max`
  // cannot be made, so no difference the gate takes can overflow. The widest times it accepts
  // reach every comparison.
  @Test func extremeTimesAreRefusedWhenTheyAreMade() {
    let limit = UInt64(GateTime.measurementLimit.nanoseconds)
    let past = UInt64(Int64.max) + 1
    #expect(GateTime(boot: bootA, continuous: past, uptimeBefore: 0, uptimeAfter: 0) == nil)
    #expect(GateTime(boot: bootA, continuous: .max, uptimeBefore: .max, uptimeAfter: .max) == nil)
    #expect(
      GateTime(boot: bootA, continuous: past - 1, uptimeBefore: past, uptimeAfter: past) == nil)
    #expect(
      GateTime(boot: bootA, continuous: 0, uptimeBefore: limit + 1, uptimeAfter: limit + 1) == nil)
    var readings = GateReadings()
    readings.readAll(at: ns(0))
    var asleep = readings
    readings.expect(.unconfirmed, at: ns(.max))
    asleep.note(.willSleep, at: ns(0))
    asleep.expect(.unconfirmed, at: ns(.max, slept: .max))
    asleep.readAll(at: ns(.max, slept: .max))
    asleep.expect(nil, at: ns(.max, slept: .max))
  }

  @Test func eachIntervalLeavesRoomBeforeItsReadingExpires() {
    #expect(GateReadings.readInterval * 3 <= GateReadings.maximumAge)
    #expect(GateReadings.permissionInterval * 3 <= GateReadings.permissionMaximumAge)
  }

  // A password field that leaves secure input off is focused at 50 ms, just after a read at 0 ms
  // saw an ordinary field, and no focus-change event arrives. However the later reads go, the gate
  // stops no later than `maximumAge` after that read started.
  @Test(arguments: [true, false])
  func aPasswordFieldIsCaughtWithinTheMaximumAge(readsKeepGoing: Bool) {
    var readings = ready()
    var lastAllowed: Int64 = 0
    for now in stride(from: Int64(50), through: 2 * maximumAge, by: 1) {
      if readsKeepGoing && now % interval == 0 { readings.read(passwordField, at: ms(now)) }
      if readings.sessionIsDue(at: ms(now)) { readings.recordSession(unlocked, at: ms(now)) }
      if readings.decide(live(), at: ms(now)).answer.allowsAll { lastAllowed = now }
    }
    #expect(lastAllowed < maximumAge)
    if readsKeepGoing { #expect(lastAllowed < interval) }
  }
}
