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

/// A gate time `milliseconds` after boot, after the Mac has slept for `slept` milliseconds.
private func ms(_ milliseconds: Int64, _ boot: UUID = bootA, slept: Int64 = 0) -> GateTime {
  GateTime(boot: boot, nanoseconds: milliseconds * 1_000_000, sleptNanoseconds: slept * 1_000_000)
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
    _ reason: CaptureGap.Reason?, _ conditions: LiveConditions = live(), at time: GateTime?,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let decision = decide(conditions, at: time)
    #expect(decision.shared == reason, sourceLocation: sourceLocation)
    #expect(decision.allowsAll == (reason == nil), sourceLocation: sourceLocation)
  }

  /// Decides at `time` and checks that only the streams whose permissions are polled stop, with
  /// `reason`.
  fileprivate mutating func expectPolledStreams(
    _ reason: CaptureGap.Reason, at time: GateTime,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let decision = decide(live(), at: time)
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
    #expect(readings.sessionIsDue(at: ms(151)))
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
    #expect(readings.sessionIsDue(at: ms(260, slept: 150)))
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
    let below = GateTime(boot: bootA, nanoseconds: 20_000_000, sleptNanoseconds: evidence - 1)
    readings.expect(.sleep, at: below)
    let wake = GateTime(boot: bootA, nanoseconds: 30_000_000, sleptNanoseconds: 2 * evidence - 1)
    readings.expect(.unconfirmed, at: wake)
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
    #expect(GateTime(boot: bootA, continuous: .max, uptimeBefore: 1, uptimeAfter: 2) == nil)
    // Just after boot the uptime read after the continuous one can pass it.
    let early = GateTime(boot: bootA, continuous: 100, uptimeBefore: 99, uptimeAfter: 103)
    #expect(early?.sleptNanoseconds == -1)
  }

  // Accessibility is revoked after a good reading, and then another app comes to the front.
  @Test func revokingAccessibilityStopsAtOnceAndRestoringItNeedsAFreshRead() {
    var readings = ready()
    let revoked = live {
      $0.accessibilityTrusted = false
      $0.frontmostApp = .known(browser)
    }
    let decision = readings.decide(revoked, at: ms(10))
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
    readings.expect(
      nil, at: GateTime(boot: bootA, nanoseconds: maximumAge * 1_000_000 - 1, sleptNanoseconds: 0))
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
    #expect(!readings.sessionIsDue(at: ms(interval - 1)))
    #expect(readings.sessionIsDue(at: ms(interval)))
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
      #expect(readings.sessionIsDue(at: ms(20)))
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
    let decision = readings.decide(live(), at: ms(5_011))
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
    #expect(readings.sessionIsDue(at: ms(900)))
    readings.finish(ticket, .known(textArea), kept: false)
    readings.readAll(at: ms(901))
    readings.expect(nil, at: ms(902))
    var asleep = readings
    asleep.note(.willSleep, at: ms(910))
    asleep.expect(.sleep, at: ms(800))
    var locked = readings
    locked.note(.locked, at: ms(910))
    locked.readAll(at: ms(800))
    locked.expect(.screenLocked, at: ms(801))
  }

  @Test func aNewBootDiscardsEverything() {
    var readings = ready()
    readings.note(.willSleep, at: ms(10))
    readings.note(.locked, at: ms(11))
    readings.expect(.unconfirmed, at: ms(20, bootB))
    #expect(readings.sessionIsDue(at: ms(20, bootB)))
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

  // An app switch makes the lock reading due, so the next decision reads the dictionary first.
  @Test func anAppSwitchMakesTheLockReadingDueAtOnce() {
    var readings = ready()
    #expect(!readings.sessionIsDue(at: ms(10)))
    readings.note(.appActivated, at: ms(10))
    #expect(readings.sessionIsDue(at: ms(10)))
  }

  // Each measurement of the time slept is off by up to half of `measurementLimit`, so two
  // moments with no sleep between them can differ by up to `measurementLimit`. A larger shrink
  // is a bad measurement, and the readings are discarded.
  @Test func aTimeSleptThatShrinksMoreThanTheMeasurementLimitDiscardsTheReadings() {
    let limit = GateTime.measurementLimit.nanoseconds
    let before: Int64 = 50_000_000
    var readings = ready(at: ms(0, slept: 50))
    readings.expect(
      nil, at: GateTime(boot: bootA, nanoseconds: 1, sleptNanoseconds: before - limit))
    let shrunk = GateTime(boot: bootA, nanoseconds: 2, sleptNanoseconds: before - 2 * limit - 1)
    readings.expect(.unconfirmed, at: shrunk)
  }

  // The time slept drops and comes back. Coming back to a value it showed before is no evidence
  // of a wake, so a sleep notice holds. Growth past the most it has shown is still a wake.
  @Test func aReboundAfterABadMeasurementDoesNotEndASleepNotice() {
    var readings = ready(at: ms(0, slept: 50))
    readings.note(.willSleep, at: ms(10, slept: 50))
    readings.expect(.sleep, at: ms(20, slept: 0))
    readings.expect(.sleep, at: ms(30, slept: 50))
    readings.expect(.unconfirmed, at: ms(40, slept: 60))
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

  // Times this far apart never occur on a Mac, but arithmetic on them must not trap. The readings
  // are uncertain, so they are discarded, and a sleep notice holds.
  @Test(arguments: [
    (Int64(-1), Int64(0), Int64.max, Int64(0)), (0, -1, 1, .max), (0, .max, 1, .min),
  ])
  func extremeTimesDiscardTheReadingsInsteadOfTrapping(
    from: Int64, sleptFrom: Int64, to: Int64, sleptTo: Int64
  ) {
    var readings = GateReadings()
    readings.readAll(at: GateTime(boot: bootA, nanoseconds: from, sleptNanoseconds: sleptFrom))
    var asleep = readings
    let later = GateTime(boot: bootA, nanoseconds: to, sleptNanoseconds: sleptTo)
    readings.expect(.unconfirmed, at: later)
    asleep.note(
      .willSleep, at: GateTime(boot: bootA, nanoseconds: from, sleptNanoseconds: sleptFrom))
    asleep.expect(.sleep, at: later)
  }

  // The frontmost app can change while the app takes the other readings, and two instances of an
  // app can share a bundle ID. When the process IDs taken at the start, from the focus observer
  // and at the end differ, the decision is refused and the focus reading is discarded.
  @Test func aFrontmostAppThatChangesDuringADecisionRefusesIt() {
    var readings = ready()
    readings.expect(.unconfirmed, live { $0.frontmostProcessIDs = [1, 1, 2] }, at: ms(10))
    readings.expect(.unconfirmed, live { $0.frontmostProcessIDs = [2, 2, 2] }, at: ms(11))
    readings.read(at: ms(12))
    readings.expect(nil, live { $0.frontmostProcessIDs = [2, 2, 2] }, at: ms(13))
  }

  // With no usable time no reading can be aged, so every stream stops as a fault until a
  // measurement succeeds. A stop that needs no time still comes first.
  @Test func withNoUsableTimeEveryStreamStopsAsAFault() {
    var readings = ready()
    readings.expect(.captureFault, at: nil)
    readings.expect(.userPaused, live { $0.paused = true }, at: nil)
    readings.note(.locked, at: nil)
    readings.expect(.screenLocked, at: nil)
    readings.note(.unlocked, at: nil)
    readings.expect(.captureFault, at: nil)
    readings.readAll(at: ms(10))
    readings.expect(nil, at: ms(11))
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
      if readings.decide(live(), at: ms(now)).allowsAll { lastAllowed = now }
    }
    #expect(lastAllowed < maximumAge)
    if readsKeepGoing { #expect(lastAllowed < interval) }
  }
}
