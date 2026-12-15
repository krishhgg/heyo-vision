import Foundation
import Testing

@testable import Core

private let bootA = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
private let bootB = UUID(uuidString: "00000000-0000-0000-0000-0000000000B1")!
private let editor = "com.example.editor"
private let browser = "com.example.browser"
private let textArea = FocusedElement(role: "AXTextArea", subrole: nil)

/// A gate time `milliseconds` after boot.
private func ms(_ milliseconds: Int64, _ boot: UUID = bootA) -> GateTime {
  GateTime(boot: boot, nanoseconds: milliseconds * 1_000_000)
}

private func nanoseconds(_ duration: Duration) -> Int64 {
  duration.components.seconds * 1_000_000_000 + duration.components.attoseconds / 1_000_000_000
}

private let maximumAge = nanoseconds(GateReadings.maximumAge) / 1_000_000

/// Conditions read just now under which every stream may record, with one change.
private func live(_ change: (inout LiveConditions) -> Void = { _ in }) -> LiveConditions {
  var conditions = LiveConditions(
    frontmostApp: .known(editor), exclusions: ExclusionList(), secureInput: false,
    accessibilityTrusted: true, paused: false,
    streams: Dictionary(uniqueKeysWithValues: CaptureStream.allCases.map { ($0, .available) }))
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

  /// Decides with `conditions` at `time` and checks the stop that covers every stream.
  fileprivate mutating func expect(
    _ reason: CaptureGap.Reason?, _ conditions: LiveConditions = live(), at time: GateTime,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let decision = decide(conditions, at: time)
    #expect(decision.shared == reason, sourceLocation: sourceLocation)
    #expect(decision.allowsAll == (reason == nil), sourceLocation: sourceLocation)
  }
}

/// Readings with a current focus reading under the editor and an unlocked session, at `time`.
private func ready(at time: GateTime = ms(0)) -> GateReadings {
  var readings = GateReadings()
  readings.recordSession(.known(false), at: time)
  readings.read(at: time)
  return readings
}

struct GateReadingsTests {
  @Test func captureIsStoppedBeforeTheFirstReading() {
    var readings = GateReadings()
    readings.expect(.unconfirmed, at: ms(0))
    readings.recordSession(.known(false), at: ms(1))
    readings.expect(.unconfirmed, at: ms(2))
    var focusOnly = GateReadings()
    focusOnly.read(at: ms(1))
    focusOnly.expect(.unconfirmed, at: ms(2))
    readings.read(at: ms(3))
    readings.expect(nil, at: ms(4))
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
    (GateEvent.appActivated, CaptureGap.Reason.unconfirmed), (.didWake, .unconfirmed),
    (.unlocked, .unconfirmed), (.locked, .screenLocked), (.willSleep, .sleep),
  ])
  func aTransitionDiscardsTheFocusReadingAndAnyReadInFlight(
    _ event: GateEvent, reason: CaptureGap.Reason
  ) {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(10))
    readings.note(event, at: ms(20))
    readings.finish(ticket, .known(textArea), kept: false)
    if event != .locked { readings.recordSession(.known(false), at: ms(30)) }
    readings.expect(reason, at: ms(31))
  }

  // The Mac wakes, or the screen unlocks, while a read is pending.
  @Test(arguments: [GateEvent.didWake, .unlocked])
  func aReadPendingAtWakeOrUnlockIsDiscarded(_ event: GateEvent) {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    readings.note(event, at: ms(150))
    readings.finish(ticket, .known(textArea), kept: false)
    // Both notices discard the lock reading too, so it has to be read again.
    #expect(readings.sessionIsDue(at: ms(151)))
    readings.recordSession(.known(false), at: ms(151))
    readings.expect(.unconfirmed, at: ms(152))
    readings.read(at: ms(153))
    readings.expect(nil, at: ms(154))
  }

  // The gate's clock keeps counting through sleep, so the readings from before a sleep are out of
  // date after it even when the wake notice never arrives.
  @Test func aSleepWithoutAWakeNoticeStillOutdatesEveryReading() {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    let afterWake = ms(100 + 60_000)
    readings.finish(ticket, .known(textArea), kept: true)
    readings.expect(.unconfirmed, at: afterWake)
    #expect(readings.sessionIsDue(at: afterWake))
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
    readings.recordSession(.known(false), at: ms(0))
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(0))
    readings.recordSession(.known(false), at: ms(maximumAge - 50))
    // The read finishes late, but its age still counts from its start.
    readings.finish(ticket, .known(textArea), kept: true)
    readings.expect(nil, at: GateTime(boot: bootA, nanoseconds: maximumAge * 1_000_000 - 1))
    readings.expect(.unconfirmed, at: ms(maximumAge))
  }

  // A read that hangs runs the last reading out, and a failure that arrives late is still a fault.
  @Test func aReadThatHangsStopsCaptureAndItsFailureIsAFault() {
    var readings = ready()
    let hung = readings.startFocusRead(frontmostApp: .known(editor), at: ms(100))
    readings.recordSession(.known(false), at: ms(maximumAge - 1))
    readings.expect(nil, at: ms(maximumAge - 1))
    readings.expect(.unconfirmed, at: ms(maximumAge))
    readings.finish(hung, .unreadable, kept: true)
    readings.recordSession(.known(false), at: ms(900))
    readings.expect(.captureFault, at: ms(900))
    readings.recordSession(.known(false), at: ms(5_000))
    readings.expect(.captureFault, at: ms(5_000))
    readings.read(at: ms(5_001))
    readings.expect(nil, at: ms(5_002))
  }

  // An element without a role is malformed. It is a fault, not a safe field.
  @Test func aMalformedReadingIsAFault() {
    var readings = ready()
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(10))
    readings.finish(ticket, FocusedElement.reading(role: .absent, subrole: .absent), kept: true)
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

  // A lock notice is missed. The lock reading falls due, so the next reconcile reads the lock
  // even though no notice arrived.
  @Test func aMissedLockNoticeIsCaughtByTheNextReconcile() {
    var readings = ready()
    let interval = nanoseconds(GateReadings.readInterval) / 1_000_000
    #expect(!readings.sessionIsDue(at: ms(interval - 1)))
    #expect(readings.sessionIsDue(at: ms(interval)))
    readings.read(at: ms(interval))
    readings.recordSession(.known(true), at: ms(interval))
    readings.expect(.screenLocked, at: ms(interval))
  }

  @Test func aLockReadingThatIsNotRenewedStopsCapture() {
    var readings = ready()
    readings.read(at: ms(maximumAge - 10))
    readings.expect(nil, at: ms(maximumAge - 1))
    readings.expect(.unconfirmed, at: ms(maximumAge))
  }

  @Test func anUnreadableLockStateIsAFault() {
    var readings = ready()
    readings.recordSession(.unreadable, at: ms(10))
    readings.expect(.captureFault, at: ms(11))
  }

  @Test func aLockNoticeStopsAtOnceAndAnUnlockNoticeNeedsAFreshRead() {
    var readings = ready()
    readings.note(.locked, at: ms(10))
    readings.expect(.screenLocked, at: ms(11))
    readings.read(at: ms(12))
    readings.expect(.screenLocked, at: ms(13))
    readings.note(.unlocked, at: ms(20))
    readings.read(at: ms(21))
    readings.expect(.unconfirmed, at: ms(22))
    readings.recordSession(.known(false), at: ms(23))
    readings.expect(nil, at: ms(24))
  }

  @Test func aSleepNoticeHoldsUntilTheWakeNoticeOrItsLimit() {
    let limit = nanoseconds(GateReadings.sleepNoticeLimit) / 1_000_000
    var unwoken = ready()
    unwoken.note(.willSleep, at: ms(10))
    unwoken.expect(.sleep, at: ms(10 + limit - 1))
    unwoken.expect(.unconfirmed, at: ms(10 + limit))
    var woken = ready()
    woken.note(.willSleep, at: ms(10))
    woken.note(.didWake, at: ms(20))
    woken.expect(.unconfirmed, at: ms(21))
  }

  @Test func timeGoingBackDiscardsEveryReading() {
    var readings = ready(at: ms(1_000))
    let ticket = readings.startFocusRead(frontmostApp: .known(editor), at: ms(1_010))
    readings.expect(.unconfirmed, at: ms(900))
    #expect(readings.sessionIsDue(at: ms(900)))
    readings.finish(ticket, .known(textArea), kept: false)
  }

  @Test func aNewBootDiscardsEveryReading() {
    var readings = ready()
    readings.note(.willSleep, at: ms(10))
    readings.expect(.unconfirmed, at: ms(20, bootB))
    #expect(readings.sessionIsDue(at: ms(20, bootB)))
  }

  @Test func theLiveConditionsApplyAtOnce() {
    var readings = ready()
    readings.expect(.excludedApp, frontmost("com.apple.Passwords"), at: ms(1))
    readings.read(under: "com.apple.Passwords", at: ms(2))
    readings.expect(.secureInput, live { $0.secureInput = true }, at: ms(3))
  }

  @Test func theReadIntervalLeavesRoomBeforeAReadingExpires() {
    #expect(nanoseconds(GateReadings.readInterval) * 3 <= nanoseconds(GateReadings.maximumAge))
  }

  // The documented limit. A password field that leaves secure input off is focused at 50 ms, just
  // after a read at 0 ms saw an ordinary field. However the later reads go, the gate stops no
  // later than `maximumAge` after that read started.
  @Test(arguments: [true, false])
  func aPasswordFieldIsCaughtWithinTheMaximumAge(readsKeepGoing: Bool) {
    var readings = ready()
    let interval = nanoseconds(GateReadings.readInterval) / 1_000_000
    var lastAllowed: Int64 = 0
    for now in stride(from: Int64(50), through: 2 * maximumAge, by: 1) {
      if readsKeepGoing && now % interval == 0 { readings.read(passwordField, at: ms(now)) }
      if readings.sessionIsDue(at: ms(now)) { readings.recordSession(.known(false), at: ms(now)) }
      if readings.decide(live(), at: ms(now)).allowsAll { lastAllowed = now }
    }
    #expect(lastAllowed < maximumAge)
    if readsKeepGoing { #expect(lastAllowed < interval) }
  }
}
