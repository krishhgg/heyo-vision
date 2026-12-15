import Core
import Foundation
import Testing

private let a = UUID(uuidString: "00000000-0000-0000-0000-0000000000F1")!
private let b = UUID(uuidString: "00000000-0000-0000-0000-0000000000F2")!
private let unlocked = SessionObservation(onConsole: .boolean(true), screenLocked: .absent)

private func live(secure: Bool = false, paused: Bool = false) -> LiveConditions {
  LiveConditions(
    frontmostApp: .known("com.example.Editor"), exclusions: .known(ExclusionList()),
    secureInput: secure, accessibilityTrusted: true, focusObservation: .observing, paused: paused)
}

/// A time `ms` milliseconds after boot on the continuous clock, after `sleep` milliseconds asleep.
/// `error` moves the uptime midpoint by that many nanoseconds, inside reads 1 ms apart.
private func t(_ ms: Int, sleep: Int = 0, boot: UUID = a, error: Int = 0) -> GateTime {
  let host = UInt64((ms - sleep) * 1_000_000 + error)
  let width: UInt64 = error == 0 ? 0 : 500_000
  return GateTime(
    boot: boot, continuous: UInt64(ms * 1_000_000), uptimeBefore: host - width,
    uptimeAfter: host + width)!
}

private func failed(_ ms: Int) -> UInt64 { UInt64(ms * 1_000_000) }

private func date(_ ms: Int) -> Date { Date(timeIntervalSinceReferenceDate: Double(ms) / 1000) }

private func host(_ ms: Int) -> MonotonicTime { MonotonicTime(nanoseconds: Int64(ms) * 1_000_000) }

extension GateReadings {
  /// Reads the session, the permissions and the focused element at `time`, then decides there.
  fileprivate mutating func refresh(_ time: GateTime) -> GateDecision {
    let session = startSessionRead(at: time)
    finishSessionRead(session, unlocked)
    let poll = startPermissionRead(at: time)
    finishPermissionRead(poll, [.screen: .available, .gaze: .available, .input: .available])
    let focus = startFocusRead(frontmostApp: live().frontmostApp, at: time)
    finishFocusRead(focus, .known(nil))
    return decide(live(), at: time)
  }
}

/// The input stream's gaps as reason, start and end, with the times in host milliseconds.
private func input(_ gaps: [CaptureGap]) -> [Span] {
  gaps.filter { $0.stream == .input }.map {
    Span(reason: $0.reason, start: $0.start.monotonic, end: $0.end.monotonic)
  }
}

private struct Span: Equatable {
  var reason: CaptureGap.Reason
  var start: MonotonicTime
  var end: MonotonicTime

  init(reason: CaptureGap.Reason, start: MonotonicTime, end: MonotonicTime) {
    (self.reason, self.start, self.end) = (reason, start, end)
  }

  init(_ reason: CaptureGap.Reason, _ start: Int, _ end: Int) {
    self.init(reason: reason, start: host(start), end: host(end))
  }
}

/// The probes of the third review of the stop counter.
struct StopCounterRecheck2Tests {
  // The gate moves to a new boot while the tracker's newest decision is from the old one, and a
  // failed decision waits. Placing it flushes the old boot, which must not place it again.
  @Test func aBootChangeWhileADecisionWaitsPlacesItOnce() {
    for flush in [false, true] {
      var gate = GateReadings()
      var tracker = CaptureGapTracker()
      _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
      _ = gate.sessionIsDue(at: t(1_000, boot: b))
      let stop = gate.decide(live(secure: true), clockFailedAt: failed(1_100))
      #expect(tracker.apply(stop, date: date(21_100)).isEmpty)
      let gaps =
        flush
        ? tracker.flush(at: RecordTime(boot: b, monotonic: host(1_200), date: date(21_200)))
        : tracker.apply(gate.refresh(t(1_200, boot: b)), date: date(21_200))
      #expect(input(gaps) == [Span(.secureInput, 1_100, 1_200)])
    }
  }

  // A decision the tracker has applied comes again while a failed one waits. It is ignored and
  // does not place the waiting one.
  @Test func aReplayedDecisionDoesNotPlaceAWaitingOne() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let first = gate.refresh(t(10_000))
    _ = tracker.apply(first, date: date(10_000))
    _ = tracker.apply(gate.decide(live(), clockFailedAt: failed(10_500)), date: date(10_500))
    let before = tracker
    #expect(tracker.apply(first, date: date(10_000)).isEmpty)
    #expect(tracker == before)
    let gaps = tracker.apply(gate.refresh(t(10_600)), date: date(10_600))
    #expect(
      input(gaps) == [Span(.unconfirmed, 10_300, 10_500), Span(.captureFault, 10_500, 10_600)])
  }

  // Two failed decisions wait and an older decision comes again, then one of the waiting ones.
  @Test func decisionsNoNewerThanAWaitingOneAreIgnored() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let first = gate.refresh(t(10_000))
    _ = tracker.apply(first, date: date(10_000))
    let secure = gate.decide(live(secure: true), clockFailedAt: failed(10_100))
    _ = tracker.apply(secure, date: date(10_100))
    _ = tracker.apply(gate.decide(live(), clockFailedAt: failed(10_500)), date: date(10_500))
    let before = tracker
    #expect(tracker.apply(first, date: date(10_000)).isEmpty)
    #expect(tracker.apply(secure, date: date(10_100)).isEmpty)
    #expect(tracker == before)
    let gaps = tracker.apply(gate.refresh(t(10_600)), date: date(10_600))
    #expect(
      input(gaps) == [Span(.secureInput, 10_100, 10_500), Span(.captureFault, 10_500, 10_600)])
    let after = tracker
    #expect(tracker.apply(secure, date: date(10_100)).isEmpty)
    #expect(tracker == after)
  }

  // The Mac sleeps for two minutes before a failed decision. Its lapse moves back with it and
  // stops at the decision the gate made before, so no gap starts before boot. That holds when the
  // tracker applied that decision, when it flushed after it and when it never got it.
  @Test(arguments: ["applied", "flushed", "missed"])
  func aLapseMovedBackStopsAtThePreviousDecision(first: String) {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let allowed = gate.refresh(t(10_000))
    if first != "missed" { _ = tracker.apply(allowed, date: date(10_000)) }
    if first == "flushed" {
      _ = tracker.flush(at: RecordTime(boot: a, monotonic: host(10_000), date: date(10_000)))
    }
    _ = tracker.apply(gate.decide(live(), clockFailedAt: failed(130_100)), date: date(130_100))
    let gaps = tracker.apply(gate.refresh(t(130_200, sleep: 120_000)), date: date(130_200))
    #expect(
      input(gaps) == [Span(.unconfirmed, 10_000, 10_100), Span(.captureFault, 10_100, 10_200)])
  }

  // The tracker has applied nothing in the boot, and the Mac sleeps after a failed decision. The
  // decision is placed early by the sleep, and no earlier than boot.
  @Test func aFailedDecisionIsNotPlacedBeforeBoot() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = gate.refresh(t(10_000))
    _ = tracker.apply(gate.decide(live(), clockFailedAt: failed(10_100)), date: date(10_100))
    let gaps = tracker.apply(gate.refresh(t(130_200, sleep: 120_000)), date: date(130_200))
    #expect(input(gaps) == [Span(.unconfirmed, 0, 10_200)])
  }

  // A flush in one boot does not hold back a decision in the next.
  @Test func aFlushDoesNotHoldBackADecisionInAnotherBoot() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    _ = tracker.flush(at: RecordTime(boot: a, monotonic: host(10_400), date: date(10_400)))
    let stop = gate.decide(live(secure: true), at: t(1_000, boot: b))
    _ = tracker.apply(stop, date: date(21_000))
    let gaps = tracker.apply(gate.refresh(t(1_200, boot: b)), date: date(21_200))
    #expect(input(gaps) == [Span(.secureInput, 1_000, 1_200)])
  }

  // The Mac sleeps for a second and two clock samples fail, 200 ms apart, before one counts. The
  // Mac stayed awake from the first failure on, so each failed decision is placed at its real
  // moment and the fault keeps its 800 ms.
  @Test func twoFailedDecisionsAfterOneSleepKeepTheirMoments() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    let secure = gate.decide(live(secure: true), clockFailedAt: failed(11_100))
    _ = tracker.apply(secure, date: date(11_100))
    _ = tracker.apply(gate.decide(live(), clockFailedAt: failed(11_300)), date: date(11_300))
    let gaps = tracker.apply(gate.refresh(t(12_100, sleep: 1_000)), date: date(12_100))
    #expect(
      input(gaps) == [
        Span(.unconfirmed, 10_000, 10_100), Span(.secureInput, 10_100, 10_300),
        Span(.captureFault, 10_300, 11_100),
      ])
  }

  // A flush names a time before the newest decision applied. The waiting decision is placed at
  // that newest decision, not before it.
  @Test func aFlushBeforeTheNewestDecisionPlacesAWaitingOneThere() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    let stop = gate.decide(live(secure: true), clockFailedAt: failed(10_100))
    _ = tracker.apply(stop, date: date(10_100))
    let gaps = tracker.flush(at: RecordTime(boot: a, monotonic: host(9_900), date: date(9_900)))
    #expect(input(gaps) == [Span(.secureInput, 10_000, 10_000)])
  }

  // The app flushes at 10400 ms and goes on. The clock sample then fails, the Mac sleeps for five
  // seconds and a time counts. The failed decision is placed early by the sleep, and no earlier
  // than the flush.
  @Test func aFailedDecisionAfterAFlushIsPlacedNoEarlierThanTheFlush() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    _ = tracker.flush(at: RecordTime(boot: a, monotonic: host(10_400), date: date(10_400)))
    _ = tracker.apply(gate.decide(live(), clockFailedAt: failed(10_600)), date: date(10_600))
    let gaps = tracker.apply(gate.refresh(t(15_700, sleep: 5_000)), date: date(15_700))
    #expect(input(gaps) == [Span(.captureFault, 10_400, 10_700)])
    #expect(gaps.allSatisfy { $0.start.date == date(10_600) && $0.end.date == date(15_700) })
  }

  // A stream's readings ran out at 10300 ms, before a flush at 10400 ms. The decision after the
  // flush starts the stream's gap at the flush, so the gap does not cover time before it.
  @Test func aLapseBeforeAFlushStartsAtTheFlush() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    _ = tracker.flush(at: RecordTime(boot: a, monotonic: host(10_400), date: date(10_400)))
    #expect(tracker.apply(gate.decide(live(), at: t(10_600)), date: date(10_600)).isEmpty)
    let gaps = tracker.apply(gate.refresh(t(10_700)), date: date(10_700))
    #expect(input(gaps) == [Span(.unconfirmed, 10_400, 10_700)])
    #expect(gaps.allSatisfy { $0.start.date == date(10_400) })
  }

  // A second flush at an earlier time does not move the time nothing is placed before.
  @Test func anEarlierSecondFlushKeepsTheFirst() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    _ = tracker.flush(at: RecordTime(boot: a, monotonic: host(10_400), date: date(10_400)))
    _ = tracker.flush(at: RecordTime(boot: a, monotonic: host(10_100), date: date(10_100)))
    _ = tracker.apply(gate.decide(live(), at: t(10_600)), date: date(10_600))
    let gaps = tracker.apply(gate.refresh(t(10_700)), date: date(10_700))
    #expect(input(gaps) == [Span(.unconfirmed, 10_400, 10_700)])
  }

  // A decision from another boot leaves a waiting failed decision at its host time.
  @Test func aDecisionFromAnotherBootLeavesAWaitingOneAtItsHostTime() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    let stop = gate.decide(live(secure: true), clockFailedAt: failed(10_100))
    _ = tracker.apply(stop, date: date(10_100))
    let gaps = tracker.apply(gate.refresh(t(1_000, boot: b)), date: date(13_000))
    #expect(input(gaps) == [Span(.secureInput, 10_100, 10_100)])
    #expect(tracker.latest == RecordTime(boot: b, monotonic: host(1_000), date: date(13_000)))
  }

  // With no sleep, the uptime midpoint of the last time that counted read 0.4 ms late, so the
  // failed decision's host time is 0.4 ms late. The tracker places it from the next time that
  // counts, whose midpoint is exact.
  @Test func aMidpointErrorDoesNotMoveAFailedDecision() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let first = gate.refresh(t(10_000, sleep: 2_000, error: 400_000))
    _ = tracker.apply(first, date: date(10_000))
    let stop = gate.decide(live(secure: true), clockFailedAt: failed(10_100))
    #expect(stop.host == MonotonicTime(nanoseconds: 8_100_400_000))
    _ = tracker.apply(stop, date: date(10_100))
    let later = GateTime(
      boot: a, continuous: 10_100_300_000, uptimeBefore: 8_100_300_000,
      uptimeAfter: 8_100_300_000)!
    let gaps = tracker.apply(gate.refresh(later), date: date(10_101))
    #expect(
      input(gaps) == [
        Span(
          reason: .secureInput, start: host(8_100),
          end: MonotonicTime(nanoseconds: 8_100_300_000))
      ])
  }

  // A failed decision made before the gate had any time has no boot. The tracker does not hold it.
  @Test func aFailedDecisionWithNoBootIsNotHeld() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let stop = gate.decide(live(secure: true), clockFailedAt: failed(100))
    #expect(stop.boot == nil)
    #expect(tracker.apply(stop, date: date(100)).isEmpty)
    #expect(tracker == CaptureGapTracker())
    #expect(tracker.apply(gate.refresh(t(200)), date: date(200)).isEmpty)
  }

  // A lock notice comes at 10100.0 ms. An unlock notice follows whose sample was taken before
  // it, at 10099.9 ms, and whose uptime midpoint makes its reported time 10100.2 ms. The gate
  // compares the continuous reads, so the older unlock does not end the lock.
  @Test func anOlderUnlockDoesNotEndANewerLockNotice() {
    for delayedUnlock in [true, false] {
      var gate = GateReadings()
      _ = gate.refresh(t(10_000))
      gate.note(.locked, at: t(10_100))
      if delayedUnlock {
        let delayed = GateTime(
          boot: a, continuous: 10_099_900_000, uptimeBefore: 10_099_800_000,
          uptimeAfter: 10_100_600_000)!
        gate.note(.unlocked, at: delayed)
      }
      #expect(gate.refresh(t(10_101)).answer.shared == .screenLocked)
    }
  }

  // A failed sample's read past `Int64.max` still stands before every time the gate can be given.
  @Test func aFailedReadPastInt64StillRejectsOlderEvidence() {
    let top = UInt64(Int64.max)
    let endpoint = GateTime(boot: a, continuous: top, uptimeBefore: top, uptimeAfter: top)!
    for retry in [true, false] {
      var gate = GateReadings()
      gate.note(.locked, at: t(10_000))
      if retry {
        gate.noteClockRetry(live(secure: true), clockFailedAt: top + 1)
      } else {
        _ = gate.decide(live(secure: true), clockFailedAt: top + 1)
      }
      gate.note(.unlocked, at: endpoint)
      #expect(!gate.refresh(endpoint).answer.allowsAll)
    }
  }
}

/// The probes of the fourth review of the stop counter.
struct StopCounterRecheck3Tests {
  private func record(_ nanoseconds: Int64, date ms: Int) -> RecordTime {
    RecordTime(boot: a, monotonic: MonotonicTime(nanoseconds: nanoseconds), date: date(ms))
  }

  // A flush names the last time the host clock can hold. A decision the gate made before it,
  // with a lapse, is placed at the flush and its lapse is left out. The sum used to overflow.
  @Test func aDecisionAfterAFlushAtTheLastTimeIsPlacedThere() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    gate.noteClockRetry(live(), clockFailedAt: failed(10_700))
    let late = gate.decide(live(), at: t(10_600, sleep: 500))
    #expect(late.host == host(10_100))
    _ = tracker.flush(at: record(.max, date: 15_000))
    #expect(tracker.apply(late, date: date(10_600)).isEmpty)
    #expect(tracker.latest == record(.max, date: 10_600))
  }

  // A flush names a time before boot, which no clock gives. Nothing is placed before boot.
  @Test func aFlushBeforeBootDoesNotMoveADecisionBeforeBoot() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = gate.refresh(t(10_000))
    _ = tracker.flush(at: record(-1_000_000, date: 0))
    let stop = gate.decide(live(secure: true), clockFailedAt: failed(10_100))
    _ = tracker.apply(stop, date: date(10_100))
    let gaps = tracker.apply(gate.refresh(t(130_200, sleep: 120_000)), date: date(130_200))
    #expect(input(gaps) == [Span(.secureInput, 0, 10_200)])
  }

  // A flush names the first time the host clock can hold. The count of the lapse's wall clock
  // from it used to overflow.
  @Test func aLapseAfterAFlushAtTheFirstTimeKeepsItsMoment() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = gate.refresh(t(10_000))
    _ = tracker.flush(at: record(.min, date: 0))
    let gaps = tracker.apply(gate.refresh(t(10_500)), date: date(10_500))
    #expect(input(gaps) == [Span(.unconfirmed, 10_300, 10_500)])
    #expect(gaps.allSatisfy { $0.start.date == date(10_500) })
  }

  // After a flush at 10400 ms, a decision is applied through `apply(_:at:)` at 10100 ms. A gate
  // decision that follows is still placed no earlier than the flush.
  @Test func aDecisionAppliedByTimeDoesNotLowerTheFlushBound() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.decide(live(secure: true), at: t(10_000)), date: date(10_000))
    let pass = gate.refresh(t(10_100))
    let stop = gate.decide(live(paused: true), at: t(10_200))
    let closed = tracker.flush(at: record(10_400_000_000, date: 10_400))
    #expect(input(closed) == [Span(.secureInput, 10_000, 10_400)])
    _ = tracker.apply(pass.answer, at: record(10_100_000_000, date: 10_100))
    _ = tracker.apply(stop, date: date(10_200))
    _ = gate.decide(live(), at: t(10_490))
    let gaps = tracker.apply(gate.refresh(t(10_500)), date: date(10_500))
    #expect(input(gaps) == [Span(.userPaused, 10_400, 10_500)])
  }

  // The tracker applied nothing before a flush at 10100 ms. The lapse of the next decision takes
  // a wall clock counted forward from the flush.
  @Test func aLapseAfterAFlushCountsItsWallClockFromTheFlush() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = gate.refresh(t(10_000))
    _ = tracker.flush(at: record(10_100_000_000, date: 10_100))
    let gaps = tracker.apply(gate.refresh(t(10_600)), date: date(11_600))
    #expect(input(gaps) == [Span(.unconfirmed, 10_300, 10_600)])
    #expect(gaps.allSatisfy { $0.start.date == date(10_300) && $0.end.date == date(11_600) })
  }

  // A time no clock gives comes through `apply(_:at:)` and through a flush, before and after
  // decisions with a lapse and a failed sample. No sum overflows and no gap starts before boot.
  @Test(arguments: [Int64.min, -1, .max])
  func aTimeNoClockGivesDoesNotOverflow(nanoseconds: Int64) {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let allowed = gate.refresh(t(10_000))
    var gaps = tracker.apply(allowed.answer, at: record(nanoseconds, date: 10_000))
    gaps += tracker.apply(gate.decide(live(), clockFailedAt: failed(10_500)), date: date(10_500))
    gaps += tracker.apply(gate.refresh(t(10_600)), date: date(10_600))
    gaps += tracker.flush(at: record(nanoseconds, date: 10_700))
    gaps += tracker.apply(gate.decide(live(), clockFailedAt: failed(11_000)), date: date(11_000))
    gaps += tracker.apply(gate.refresh(t(11_100)), date: date(11_100))
    gaps += tracker.flush(at: record(11_200_000_000, date: 11_200))
    #expect(
      gaps.allSatisfy { $0.start.monotonic >= host(0) && $0.start.monotonic <= $0.end.monotonic })
    #expect(gaps.allSatisfy { $0.start.date <= $0.end.date })
  }

  // The uptime midpoint read 0.4 ms early at the last time that counted and 0.4 ms late at the
  // next, with no sleep between. The failed decision moves 0.8 ms later, and its lapse with it.
  @Test func aLapseMovesLaterWithItsDecision() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000, sleep: 2_000, error: -400_000)), date: date(10_000))
    let stop = gate.decide(live(secure: true), clockFailedAt: failed(10_500))
    #expect(stop.host == MonotonicTime(nanoseconds: 8_499_600_000))
    _ = tracker.apply(stop, date: date(10_500))
    let later = gate.refresh(t(10_501, sleep: 2_000, error: 400_000))
    let gaps = tracker.apply(later, date: date(10_501))
    let lapse = MonotonicTime(nanoseconds: 8_300_400_000)
    let moment = MonotonicTime(nanoseconds: 8_500_400_000)
    let end = MonotonicTime(nanoseconds: 8_501_400_000)
    #expect(
      input(gaps) == [
        Span(reason: .unconfirmed, start: lapse, end: moment),
        Span(reason: .secureInput, start: moment, end: end),
      ])
  }
}

/// A fixed sequence of pseudo-random numbers, so a failing run can be repeated.
private struct Sequence {
  var state: UInt64

  mutating func next(_ bound: Int) -> Int {
    state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
    return Int((state >> 33) % UInt64(bound))
  }
}

/// Random runs of decisions, failed samples, sleeps, replays, flushes and boot changes. Whatever
/// the order, no gap starts before boot or ends before it starts, and a stream's gaps in one boot
/// come in order and do not overlap.
struct StopCounterRandomRunTests {
  @Test(arguments: 0..<200) func gapsStayOrdered(seed: Int) {
    var random = Sequence(state: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 &+ 1)
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    var (boot, now, slept, wall) = (a, 10_000, 0, 10_000)
    var made: [(GateDecision, Date)] = []
    var gaps: [CaptureGap] = []
    func apply(_ decision: GateDecision) {
      made.append((decision, date(wall)))
      gaps += tracker.apply(decision, date: date(wall))
    }
    for _ in 0..<60 {
      let step = 1 + random.next(250)
      (now, wall) = (now + step, wall + step)
      switch random.next(12) {
      case 0, 1, 2: apply(gate.refresh(t(now, sleep: slept, boot: boot)))
      case 3: apply(gate.decide(live(secure: true), at: t(now, sleep: slept, boot: boot)))
      case 4, 5: apply(gate.decide(live(), clockFailedAt: failed(now)))
      case 6: apply(gate.decide(live(paused: true), clockFailedAt: failed(now)))
      case 7:
        let asleep = random.next(5_000)
        (now, slept, wall) = (now + asleep, slept + asleep, wall + asleep)
      case 8: apply(gate.decide(live(), at: t(now - min(now, 60), sleep: slept, boot: boot)))
      case 9:
        if !made.isEmpty {
          let (decision, date) = made[random.next(made.count)]
          gaps += tracker.apply(decision, date: date)
        }
      case 10:
        let end = RecordTime(boot: boot, monotonic: host(now - slept), date: date(wall))
        gaps += tracker.flush(at: end)
        made = []
      default:
        if random.next(4) == 0 {
          (boot, now, slept) = (UUID(), 1_000 + random.next(1_000), 0)
          made = []
        }
      }
    }
    gaps += tracker.flush(
      at: RecordTime(boot: boot, monotonic: host(now - slept), date: date(wall)))
    var last: [UUID: [CaptureStream: MonotonicTime]] = [:]
    for gap in gaps {
      #expect(gap.start.boot == gap.end.boot)
      #expect(gap.start.monotonic >= host(0))
      #expect(gap.start.monotonic <= gap.end.monotonic)
      #expect(gap.start.date <= gap.end.date)
      if let end = last[gap.start.boot]?[gap.stream] { #expect(gap.start.monotonic >= end) }
      last[gap.start.boot, default: [:]][gap.stream] = gap.end.monotonic
    }
  }
}
