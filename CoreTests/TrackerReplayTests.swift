import Foundation
import Testing

@testable import Core

private let a = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
private let b = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
private let unlocked = SessionObservation(onConsole: .boolean(true), screenLocked: .absent)

private func live(secure: Bool = false, paused: Bool = false) -> LiveConditions {
  LiveConditions(
    frontmostApp: .known("com.example.Editor"), exclusions: .known(ExclusionList()),
    secureInput: secure, accessibilityTrusted: true, focusObservation: .observing, paused: paused)
}

/// A time `ms` milliseconds after boot, on both clocks, with no sleep.
private func t(_ ms: Int, boot: UUID = a) -> GateTime {
  let nanoseconds = UInt64(ms * 1_000_000)
  return GateTime(
    boot: boot, continuous: nanoseconds, uptimeBefore: nanoseconds, uptimeAfter: nanoseconds)!
}

private func failed(_ ms: Int) -> UInt64 { UInt64(ms * 1_000_000) }

private func date(_ ms: Int) -> Date { Date(timeIntervalSinceReferenceDate: Double(ms) / 1000) }

private func host(_ ms: Int) -> MonotonicTime { MonotonicTime(nanoseconds: Int64(ms) * 1_000_000) }

private func record(_ ms: Int, boot: UUID = a) -> RecordTime {
  RecordTime(boot: boot, monotonic: host(ms), date: date(ms))
}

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

/// Replays, boot changes, held samples, the waiting list and failed reads in the gap tracker.
struct TrackerReplayTests {
  private let limit = CaptureGapTracker.waitingLimit

  // A stop the tracker applied comes again after a flush, behind a newer decision. It is
  // ignored, so the stop is not recorded twice.
  @Test func anOlderDecisionReplayedAfterAFlushIsIgnored() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let secure = gate.decide(live(secure: true), at: t(10_000))
    _ = tracker.apply(secure, date: date(10_000))
    _ = tracker.apply(gate.refresh(t(10_100)), date: date(10_100))
    _ = tracker.flush(at: record(10_200))
    let before = tracker
    let replayed = tracker.apply(secure, date: date(10_000))
    #expect(replayed.isEmpty)
    #expect(tracker == before)
    let gaps = tracker.apply(gate.refresh(t(10_300)), date: date(10_300))
    #expect(gaps.isEmpty)
  }

  // The last decision applied comes again after a flush. It counts as a first decision and
  // reopens its stop at the flush. Once applied, it is ignored when it comes a third time.
  @Test func theLastDecisionReplayedAfterAFlushCountsAsAFirst() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    let secure = gate.decide(live(secure: true), at: t(10_100))
    _ = tracker.apply(secure, date: date(10_100))
    let closed = tracker.flush(at: record(10_200))
    #expect(input(closed) == [Span(.secureInput, 10_100, 10_200)])
    let again = tracker.apply(secure, date: date(10_100))
    #expect(again.isEmpty)
    #expect(tracker.open[.input]?.start.monotonic == host(10_200))
    let before = tracker
    let third = tracker.apply(secure, date: date(10_100))
    #expect(third.isEmpty)
    #expect(tracker == before)
    let gaps = tracker.apply(gate.refresh(t(10_300)), date: date(10_300))
    #expect(input(gaps) == [Span(.secureInput, 10_200, 10_300)])
  }

  // The tracker moves to boot b. Decisions, a time and a flush from boot a then change nothing,
  // except that the flush closes boot b's gaps at the newest decision. The failed decision from
  // boot a does not wait.
  @Test func aBootTheTrackerHasLeftChangesNothing() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let old = gate.decide(live(secure: true), at: t(10_000))
    _ = tracker.apply(old, date: date(10_000))
    let stale = gate.decide(live(), clockFailedAt: failed(10_050))
    let moved = tracker.apply(gate.refresh(t(1_000, boot: b)), date: date(11_000))
    #expect(input(moved) == [Span(.secureInput, 10_000, 10_000)])
    _ = tracker.apply(gate.decide(live(paused: true), at: t(1_100, boot: b)), date: date(11_100))
    let before = tracker
    let replayed = tracker.apply(old, date: date(10_000))
    #expect(replayed.isEmpty)
    let late = tracker.apply(stale, date: date(10_050))
    #expect(late.isEmpty)
    let timed = tracker.apply(old.answer, at: record(10_500))
    #expect(timed.isEmpty)
    #expect(tracker == before)
    let newest = tracker.latest
    let closed = tracker.flush(at: record(10_600))
    #expect(input(closed) == [Span(.userPaused, 1_100, 1_100)])
    #expect(closed.allSatisfy { $0.end == newest })
    let flushed = tracker
    let again = tracker.flush(at: record(10_700))
    #expect(again.isEmpty)
    #expect(tracker == flushed)
  }

  // A flush with no newest decision moves the tracker to boot b. Boot a is then left, so a
  // replayed decision from it does not close boot b's gaps.
  @Test func aFlushInANewBootLeavesTheOldOne() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let old = gate.decide(live(secure: true), at: t(10_000))
    _ = tracker.apply(old, date: date(10_000))
    _ = tracker.flush(at: record(10_100))
    _ = tracker.flush(at: record(1_000, boot: b))
    _ = tracker.apply(gate.decide(live(paused: true), at: t(1_100, boot: b)), date: date(11_100))
    let replayed = tracker.apply(old, date: date(10_000))
    #expect(replayed.isEmpty)
    let gaps = tracker.apply(gate.refresh(t(1_200, boot: b)), date: date(11_200))
    #expect(input(gaps) == [Span(.userPaused, 1_100, 1_200)])
  }

  // A frame taken in boot a reaches the source after the gate moved to boot b, where its host
  // time is after `allowedSince`. It is not admitted.
  @Test func aSampleFromAnotherBootIsNotAdmitted() {
    var gate = GateReadings()
    _ = gate.refresh(t(10_000))
    let rebooted = gate.refresh(t(1_000, boot: b))
    let old = HeldSample(.input, takenAt: host(5_000), in: a, admittedBy: rebooted)
    #expect(old == nil)
    let current = HeldSample(.input, takenAt: host(5_000), in: b, admittedBy: rebooted)
    #expect(current != nil)
  }

  // Within one `GateReadings` value a new boot also changes the counter, so a second value in
  // boot b, with the same counter, reaches the boot check on its own.
  @Test func aSampleIsDroppedUnderADecisionFromAnotherBoot() throws {
    var first = GateReadings()
    let admission = first.refresh(t(10_000))
    let sample = try #require(
      HeldSample(.input, takenAt: host(10_001), in: a, admittedBy: admission))
    var second = GateReadings()
    let later = second.refresh(t(10_400, boot: b))
    #expect(later.spans[.input]?.counter == admission.spans[.input]?.counter)
    let verdict = sample.verdict(under: later)
    #expect(verdict == .drop)
    var same = GateReadings()
    let control = same.refresh(t(10_400))
    let kept = sample.verdict(under: control)
    #expect(kept == .keep)
  }

  // The wall clock is set back by a minute while a gap is open. The gap's end date is before its
  // start date, and its host times stay in order.
  @Test func aWallClockSetBackCanEndAGapBeforeItStarts() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.decide(live(secure: true), at: t(10_000)), date: date(70_000))
    let gaps = tracker.apply(gate.refresh(t(10_100)), date: date(10_100))
    #expect(input(gaps) == [Span(.secureInput, 10_000, 10_100)])
    #expect(gaps.allSatisfy { $0.end.date < $0.start.date })
  }

  // A reading that starts at the last time the clock can hold expires at `Int64.max`.
  @Test func validUntilIsCappedAtTheLastTime() {
    let top = UInt64(Int64.max)
    var gate = GateReadings()
    let decision = gate.refresh(
      GateTime(boot: a, continuous: top, uptimeBefore: top, uptimeAfter: top)!)
    #expect(decision.answer.allowsAll)
    #expect(decision.spans[.input]?.validUntil == .max)
  }

  // Every clock sample fails for longer than twice the limit. Each decision that comes when the
  // limit wait places the waiting ones, so `latest` moves to the newest of them and the new
  // decision waits alone.
  @Test func noMoreThanTheLimitWait() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    for i in 0...(2 * limit) {
      let stop = gate.decide(live(paused: i % 2 == 0), clockFailedAt: failed(10_100 + i))
      let gaps = tracker.apply(stop, date: date(10_100 + i))
      let placed = i / limit * limit
      #expect(tracker.latest?.monotonic == host(placed == 0 ? 10_000 : 10_100 + placed - 1))
      #expect(gaps.isEmpty == (i % limit != 0 || i == 0))
    }
  }

  // The limit wait, the newest a secure input stop, when another failed decision comes. Every
  // waiting decision is placed at its host time, so no reason and no part of the stop is lost.
  @Test func decisionsPlacedAtTheLimitKeepTheirReasons() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    for i in 0..<limit - 1 {
      let stop = gate.decide(live(), clockFailedAt: failed(10_100 + i))
      _ = tracker.apply(stop, date: date(10_100 + i))
    }
    _ = tracker.apply(
      gate.decide(live(secure: true), clockFailedAt: failed(10_400)), date: date(10_400))
    var gaps = tracker.apply(
      gate.decide(live(), clockFailedAt: failed(10_500)), date: date(10_500))
    #expect(tracker.latest?.monotonic == host(10_400))
    gaps += tracker.apply(gate.refresh(t(10_600)), date: date(10_600))
    #expect(
      input(gaps) == [
        Span(.unconfirmed, 10_100, 10_300), Span(.captureFault, 10_300, 10_400),
        Span(.secureInput, 10_400, 10_500), Span(.captureFault, 10_500, 10_600),
      ])
  }

  // The tracker misses an allowing decision, so a waiting decision after the first carries
  // lapses. It is the newest when the limit wait, and it is placed with its pause.
  @Test func aWaitingDecisionWithLapsesIsPlacedAtTheLimit() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    for i in 0..<limit - 1 {
      let stop = gate.decide(live(), clockFailedAt: failed(10_100 + i))
      _ = tracker.apply(stop, date: date(10_100 + i))
    }
    _ = gate.refresh(t(11_000))
    let lapsed = gate.decide(live(paused: true), clockFailedAt: failed(11_400))
    #expect(lapsed.lapses[.input] == host(11_300))
    _ = tracker.apply(lapsed, date: date(11_400))
    var gaps = tracker.apply(
      gate.decide(live(), clockFailedAt: failed(11_500)), date: date(11_500))
    gaps += tracker.apply(gate.refresh(t(11_600)), date: date(11_600))
    #expect(
      input(gaps) == [
        Span(.unconfirmed, 10_100, 10_300), Span(.captureFault, 10_300, 11_400),
        Span(.userPaused, 11_400, 11_500), Span(.captureFault, 11_500, 11_600),
      ])
  }

  // The limit wait, the newest the first decision in boot b, when another comes. Boot a's gaps
  // end at its newest decision and boot b's stop starts at its first.
  @Test func decisionsPlacedAtTheLimitKeepABootsFirstStop() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    for i in 0..<limit - 1 {
      let stop = gate.decide(live(), clockFailedAt: failed(10_100 + i))
      _ = tracker.apply(stop, date: date(10_100 + i))
    }
    _ = gate.sessionIsDue(at: t(1_000, boot: b))
    _ = tracker.apply(gate.decide(live(), clockFailedAt: failed(1_100)), date: date(1_100))
    var gaps = tracker.apply(
      gate.decide(live(secure: true), clockFailedAt: failed(1_200)), date: date(1_200))
    gaps += tracker.apply(gate.refresh(t(1_300, boot: b)), date: date(1_300))
    #expect(
      input(gaps) == [
        Span(.unconfirmed, 10_100, 10_300), Span(.captureFault, 10_300, 10_354),
        Span(.unconfirmed, 1_100, 1_200), Span(.secureInput, 1_200, 1_300),
      ])
  }

  // The limit wait, the newest the last decision in boot a, when a decision from boot b comes.
  // Boot a's gaps still end at that last decision.
  @Test func decisionsPlacedAtTheLimitKeepABootsLastStop() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    for i in 0..<limit - 1 {
      let stop = gate.decide(live(), clockFailedAt: failed(10_100 + i))
      _ = tracker.apply(stop, date: date(10_100 + i))
    }
    _ = tracker.apply(
      gate.decide(live(secure: true), clockFailedAt: failed(10_400)), date: date(10_400))
    _ = gate.sessionIsDue(at: t(1_000, boot: b))
    var gaps = tracker.apply(
      gate.decide(live(), clockFailedAt: failed(1_100)), date: date(1_100))
    gaps += tracker.apply(gate.refresh(t(1_200, boot: b)), date: date(1_200))
    #expect(
      input(gaps) == [
        Span(.unconfirmed, 10_100, 10_300), Span(.captureFault, 10_300, 10_400),
        Span(.secureInput, 10_400, 10_400), Span(.unconfirmed, 1_100, 1_200),
      ])
  }

  // `sessionIsDue` sees 10400 ms after the readings ran out at 10300 ms. A failed sample taken at
  // 10100 ms comes after it. The decision is placed by the newer read, so its gap does not start
  // before the readings ran out.
  @Test func aFailedDecisionAfterANewerTimeIsPlacedByTheNewerRead() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(t(10_000)), date: date(10_000))
    _ = gate.sessionIsDue(at: t(10_400))
    let stop = gate.decide(live(secure: true), clockFailedAt: failed(10_100))
    #expect(stop.read == Int64(failed(10_400)))
    #expect(stop.host == host(10_400))
    _ = tracker.apply(stop, date: date(10_400))
    let gaps = tracker.apply(gate.refresh(t(10_500)), date: date(10_500))
    #expect(
      input(gaps) == [Span(.unconfirmed, 10_300, 10_400), Span(.secureInput, 10_400, 10_500)])
  }

  // A failed sample at 10400 ms comes 400 ms after the last time that counted, so the missing
  // lock reading is a fault. A failed sample taken at 10100 ms comes after it. It is judged at
  // the newer read, so the fault stands.
  @Test func aLateOlderFailedSampleKeepsTheClockFault() {
    var gate = GateReadings()
    _ = gate.refresh(t(10_000))
    let early = gate.decide(live(), clockFailedAt: failed(10_299))
    let fault = gate.decide(live(), clockFailedAt: failed(10_400))
    let late = gate.decide(live(), clockFailedAt: failed(10_100))
    #expect(early.answer != fault.answer)
    #expect(late.answer == fault.answer)
  }
}
