import Core
import Foundation
import Testing

private let boot = UUID(uuidString: "00000000-0000-0000-0000-0000000000D1")!
private let other = UUID(uuidString: "00000000-0000-0000-0000-0000000000D2")!
private let unlocked = SessionObservation(onConsole: .boolean(true), screenLocked: .absent)
private let granted: [CaptureStream: StreamAvailability] = [
  .input: .available, .screen: .available, .gaze: .available,
]

// All offsets are in milliseconds from 10 s continuous, 8 s host.
private func t(_ ms: Int, _ extraSleep: Int = 0, boot id: UUID = boot) -> GateTime {
  let uptime = UInt64(8000 + ms - extraSleep) * 1_000_000
  return GateTime(
    boot: id, continuous: UInt64(10000 + ms) * 1_000_000, uptimeBefore: uptime, uptimeAfter: uptime)!
}

private func wall(_ ms: Int) -> Date {
  Date(timeIntervalSinceReferenceDate: Double(818_985_600_000 + ms) / 1000)
}

private func live(secure: Bool = false) -> LiveConditions {
  LiveConditions(
    frontmostApp: .known("com.example.Editor"), exclusions: .known(ExclusionList()),
    secureInput: secure, accessibilityTrusted: true, focusObservation: .observing, paused: false)
}

extension GateReadings {
  fileprivate mutating func refreshReview(_ time: GateTime, secure: Bool = false) -> GateDecision {
    let session = startSessionRead(at: time)
    finishSessionRead(session, unlocked)
    let poll = startPermissionRead(at: time)
    finishPermissionRead(poll, granted)
    let focus = startFocusRead(frontmostApp: live().frontmostApp, at: time)
    finishFocusRead(focus, .known(nil))
    return decide(live(secure: secure), at: time)
  }
}

struct StopCounterReviewTests {
  @Test func confirmationNeedsReadingsAfterTheSample() throws {
    var gate = GateReadings()
    let first = gate.refreshReview(t(0))
    let sample = try #require(HeldSample(.input, takenAt: t(1).host, in: boot, admittedBy: first))
    // A password field gains focus at +1 and keeps it. No more focus or session reads.
    for step in 1...3 {
      _ = gate.sessionIsDue(at: t(step * 50, -step))
    }
    let confirmation = gate.decide(live(), at: t(299, -3))
    #expect(sample.verdict(under: confirmation) != .keep)
  }

  @Test func manySmallShrinksCannotSubstituteForFreshReadings() throws {
    var gate = GateReadings()
    let first = gate.refreshReview(t(0))
    let sample = try #require(HeldSample(.input, takenAt: t(1).host, in: boot, admittedBy: first))
    for step in 1...160 {
      _ = gate.sessionIsDue(at: t(step, -step))
    }
    let confirmation = gate.decide(live(), at: t(161, -160))
    #expect(sample.verdict(under: confirmation) != .keep)
  }

  @Test func failedDecisionCannotBeUndoneByOlderEvidence() {
    var gate = GateReadings()
    let board = PublishedDecision()
    board.publish(gate.refreshReview(t(0)))
    let delayed = t(100)
    let stop = gate.decide(live(secure: true), clockFailedAt: UInt64(t(200).nanoseconds))
    #expect(stop.answer.shared == .secureInput)
    board.publish(stop)
    // Secure input ends at +240. An older timestamp arrives after the failed decision.
    board.publish(gate.decide(live(), at: delayed))
    let admission = board.decision(for: .input) { t(245) }
    let sample = HeldSample(.input, takenAt: t(220).host, in: boot, admittedBy: admission)
    for ms in [250, 450, 550] { board.publish(gate.refreshReview(t(ms))) }
    #expect(sample?.verdict(under: board.decision(for: .input) { t(551) }) != .keep)
  }

  @Test func lateSampleAtTheLastStoppedHostTickIsNotFromTheNewSpan() {
    var gate = GateReadings()
    _ = gate.refreshReview(t(0))
    _ = gate.decide(live(secure: true), at: t(50))
    let stopped = gate.decide(live(secure: true), at: t(100))
    #expect(stopped.answer.shared == .secureInput)
    // A sample at +100 arrives after 20 ms of sleep, when host time is unchanged.
    let resumed = gate.refreshReview(t(120, 20))
    #expect(stopped.host == resumed.host)
    let sample = HeldSample(.input, takenAt: t(100).host, in: boot, admittedBy: resumed)
    _ = gate.refreshReview(t(320, 20))
    let confirmation = gate.refreshReview(t(421, 20))
    #expect(sample?.verdict(under: confirmation) != .keep)
  }

  @Test func aLaterStopCanDropMoreThan301Milliseconds() throws {
    var gate = GateReadings()
    let first = gate.refreshReview(t(0))
    let sample = try #require(HeldSample(.input, takenAt: t(1).host, in: boot, admittedBy: first))
    _ = gate.refreshReview(t(200))
    let last = gate.refreshReview(t(300))
    #expect(sample.verdict(under: last) == .hold)
    let stop = gate.decide(live(secure: true), at: t(400))
    #expect(sample.verdict(under: stop) == .drop)
  }

  @Test func aFailedClockDoesNotBackdateAFaultToTheLastGoodTime() throws {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refreshReview(t(0)), date: wall(0))
    // Capture became unconfirmed at +300, the first clock failure was at +5000.
    let failure = gate.decide(live(), clockFailedAt: UInt64(t(5000).nanoseconds))
    _ = tracker.apply(failure, date: wall(5000))
    let gaps = tracker.apply(gate.refreshReview(t(5010)), date: wall(5010))
    let fault = try #require(gaps.first { $0.stream == .input && $0.reason == .captureFault })
    #expect(fault.start.monotonic >= t(4700).host)
  }

  @Test func aLateClockFaultMustNotOverwriteAnEarlierKnownStop() throws {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refreshReview(t(0)), date: wall(0))
    let secure = gate.decide(live(secure: true), at: t(200))
    _ = tracker.apply(secure, date: wall(200))
    // Secure input ends just before the clock fails at +5000. There has been no sleep.
    let failure = gate.decide(live(), clockFailedAt: UInt64(t(5000).nanoseconds))
    // The failed decision waits for the next time that counts, which bounds its moment.
    #expect(tracker.apply(failure, date: wall(5000)).isEmpty)
    let gaps = tracker.apply(gate.refreshReview(t(5010)), date: wall(5010))
    let earlier = try #require(gaps.first { $0.stream == .gaze && $0.reason == .secureInput })
    #expect(earlier.end.monotonic == t(5000).host)
    let fault = try #require(gaps.first { $0.stream == .gaze && $0.reason == .captureFault })
    #expect(fault.start.monotonic == t(5000).host)
  }
}

struct StopCounterAdditionalReviewTests {
  @Test func retryStopCannotBeUndoneByOlderEvidence() {
    var gate = GateReadings()
    _ = gate.refreshReview(t(0))
    let delayed = t(100)
    // Secure input is observed at +200 and remains on until +240.
    gate.noteClockRetry(live(secure: true), clockFailedAt: UInt64(t(200).nanoseconds))
    let stale = gate.decide(live(), at: delayed)
    let sample = HeldSample(.input, takenAt: t(220).host, in: boot, admittedBy: stale)
    _ = gate.refreshReview(t(250))
    _ = gate.refreshReview(t(450))
    let confirmation = gate.refreshReview(t(550))
    #expect(sample?.verdict(under: confirmation) != .keep)
  }

  @Test func transientSecureInputBetweenDecisionsCanGoUnseen() throws {
    var gate = GateReadings()
    let board = PublishedDecision()
    board.publish(gate.refreshReview(t(0)))
    // Secure input from +35 to +65, with no decision or notice in that interval.
    let admission = board.decision(for: .input) { t(50) }
    let sample = try #require(
      HeldSample(.input, takenAt: t(50).host, in: boot, admittedBy: admission))
    for ms in [100, 200, 300, 400] { board.publish(gate.refreshReview(t(ms))) }
    #expect(sample.verdict(under: board.decision(for: .input) { t(410) }) == .keep)
  }

  @Test func publicationChecksCallerAndRunsSamplingOutsideMutex() {
    var gate = GateReadings()
    let first = gate.refreshReview(t(0))
    let board = PublishedDecision()
    board.publish(first)
    for bad in [t(300), t(301), t(1, boot: other), t(-1), t(1, 2), t(50, 10), t(50, -2)] {
      #expect(board.decision(for: .input) { bad } == nil)
    }
    #expect(board.decision(for: .input) { nil } == nil)
    let stopped = gate.decide(live(secure: true), at: t(10))
    let snapshot = board.decision(for: .input) {
      #expect(board.decision(for: .input) { t(5) } != nil)
      board.publish(stopped)
      board.publish(first)
      return t(20)
    }
    #expect(snapshot?.time?.nanoseconds == t(0).nanoseconds)
    #expect(board.decision(for: .input) { t(21) } == nil)
  }

  @Test func aPermissionResultEndsOnlyTheAffectedSpan() throws {
    var gate = GateReadings()
    let first = gate.refreshReview(t(0))
    let input = try #require(HeldSample(.input, takenAt: t(10).host, in: boot, admittedBy: first))
    let gaze = try #require(HeldSample(.gaze, takenAt: t(10).host, in: boot, admittedBy: first))
    let poll = gate.startPermissionRead(at: t(20))
    var revoked = granted
    revoked[.gaze] = .permissionMissing
    gate.finishPermissionRead(poll, revoked)
    _ = gate.refreshReview(t(100))
    let after = gate.refreshReview(t(320))
    #expect(input.verdict(under: after) == .keep)
    #expect(gaze.verdict(under: after) == .drop)
    #expect(after.spans[.gaze]?.counter == 1)
  }

  @Test func eventsAndReadsEndSpansAndRecover() throws {
    for i in 0...13 {
      var gate = GateReadings()
      let first = gate.refreshReview(t(0))
      let sample = try #require(
        HeldSample(.input, takenAt: t(10).host, in: boot, admittedBy: first))
      switch i {
      case 0:
        gate.note(.locked, at: t(20))
        gate.note(.unlocked, at: t(30))
      case 1:
        gate.note(.willSleep, at: t(20))
        gate.note(.didWake, at: t(30))
      case 2: gate.note(.appActivated, at: nil)
      case 3: gate.note(.focusChanged, at: t(20))
      case 4:
        gate.note(.sessionResigned, at: nil)
        gate.note(.sessionActivated, at: t(30))
      case 5:
        let ticket = gate.startFocusRead(frontmostApp: live().frontmostApp, at: t(20))
        gate.finishFocusRead(ticket, .unconfirmed)
      case 6:
        let ticket = gate.startSessionRead(at: t(20))
        gate.finishSessionRead(ticket, nil)
      case 7:
        let ticket = gate.startFocusRead(frontmostApp: live().frontmostApp, at: t(20))
        gate.finishFocusRead(
          ticket,
          FocusedElement.reading(
            role: .string("AXTextField"), subrole: .string("AXSecureTextField"),
            owner: "com.example.Editor"))
      case 8: _ = gate.sessionIsDue(at: t(-1))
      case 9: gate.noteClockRetry(live(secure: true), clockFailedAt: UInt64(t(20).nanoseconds))
      case 10: _ = gate.decide(live(), clockFailedAt: UInt64(t(30).nanoseconds))
      case 11:
        gate.note(.willSleep, at: t(20))
        _ = gate.sessionIsDue(at: t(50, 10))
      case 12:
        let ticket = gate.startSessionRead(at: t(20))
        gate.finishSessionRead(
          ticket, SessionObservation(onConsole: .boolean(true), screenLocked: .boolean(true)))
      default: _ = gate.sessionIsDue(at: t(20, -2))
      }
      let sleep = i == 11 ? 10 : 0
      _ = gate.refreshReview(t(100, sleep))
      let after = gate.refreshReview(t(350, sleep))
      #expect(after.answer.allowsAll)
      #expect(after.spans[.input]?.counter == 1)
      #expect(sample.verdict(under: after) == .drop)
    }
  }

  @Test func aBootChangeRejectsAlreadyHeldSamples() throws {
    var gate = GateReadings()
    let first = gate.refreshReview(t(0))
    let sample = try #require(HeldSample(.input, takenAt: t(10).host, in: boot, admittedBy: first))
    let after = gate.refreshReview(t(400, boot: other))
    #expect(sample.verdict(under: after) == .drop)
  }

  @Test func mixedPermissionAndFocusLapses() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refreshReview(t(0)), date: wall(0))
    for ms in stride(from: 200, through: 2800, by: 200) {
      let ticket = gate.startSessionRead(at: t(ms))
      gate.finishSessionRead(ticket, unlocked)
      let f = gate.startFocusRead(frontmostApp: live().frontmostApp, at: t(ms))
      gate.finishFocusRead(f, .known(nil))
      #expect(tracker.apply(gate.decide(live(), at: t(ms)), date: wall(ms)).isEmpty)
    }
    let gaps = tracker.apply(gate.refreshReview(t(3200)), date: wall(3200))
    #expect(gaps.count == 4)
    for gap in gaps {
      #expect(gap.start.monotonic == t(gap.stream == .focusedElement ? 3100 : 3000).host)
      #expect(gap.end.monotonic == t(3200).host)
      #expect(gap.start.date <= gap.end.date)
    }
    #expect(tracker.apply(gate.refreshReview(t(3500)), date: wall(3500)).isEmpty)
  }

}
