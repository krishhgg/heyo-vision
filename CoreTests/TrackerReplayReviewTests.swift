import Foundation
import Testing

@testable import Core

private let a = UUID()
private let b = UUID()
private let wall = Date(timeIntervalSince1970: 0)
private let live = LiveConditions(
  frontmostApp: .known("com.example.Editor"),
  exclusions: .known(ExclusionList()), secureInput: false,
  accessibilityTrusted: true, focusObservation: .observing, paused: false)
private let paused = LiveConditions(
  frontmostApp: .known("com.example.Editor"),
  exclusions: .known(ExclusionList()), secureInput: false,
  accessibilityTrusted: true, focusObservation: .observing, paused: true)

private func t(_ boot: UUID, _ n: UInt64) -> GateTime {
  GateTime(boot: boot, continuous: n, uptimeBefore: n, uptimeAfter: n)!
}

private func r(_ boot: UUID, _ n: Int64) -> RecordTime {
  RecordTime(boot: boot, monotonic: .init(nanoseconds: n), date: wall)
}

/// The probes from the review of the tracker replay rules, with times in nanoseconds.
struct TrackerReplayReviewTests {
  // The limit wait, the newest at 200 ms, when a decision at a stale time comes. The waiting ones
  // are placed at their host times, so the stop still ends at 200 ms when the boot changes.
  @Test func aStaleDecisionAtTheLimitDoesNotShortenTheStop() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = gate.sessionIsDue(at: t(a, 0))
    for n in 1..<CaptureGapTracker.waitingLimit {
      _ = tracker.apply(gate.decide(live, clockFailedAt: UInt64(n)), date: wall)
    }
    _ = tracker.apply(gate.decide(live, clockFailedAt: 200_000_000), date: wall)
    _ = tracker.apply(gate.decide(live, at: t(a, 1)), date: wall)
    let gaps = tracker.apply(gate.decide(live, at: t(b, 1)), date: wall)
    #expect(gaps.last?.end == r(a, 200_000_000))
  }

  // The tracker has left boot a and a failed decision waits in boot b. A flush that names a time
  // in boot a places the waiting decision and closes its gaps at it.
  @Test func aFlushInALeftBootPlacesWaitingDecisions() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.decide(live, at: t(a, 1)), date: wall)
    _ = tracker.apply(gate.decide(live, at: t(b, 1)), date: wall)
    _ = tracker.flush(at: r(b, 2))
    _ = tracker.apply(gate.decide(live, clockFailedAt: 3), date: wall)
    let gaps = tracker.flush(at: r(a, 5))
    #expect(gaps.count == CaptureStream.allCases.count)
    #expect(gaps.allSatisfy { $0.start == r(b, 3) && $0.end == r(b, 3) })
    #expect(tracker.open.isEmpty)
    let after = tracker
    #expect(tracker.flush(at: r(a, 6)).isEmpty)
    #expect(tracker == after)
  }

  // The fault uses the full unsigned read, so a failed read far past `Int64.max` is a fault
  // though the decision's capped `read` is the same as the last time's.
  @Test func theFaultUsesTheFullRead() {
    var gate = GateReadings()
    _ = gate.sessionIsDue(at: t(a, UInt64(Int64.max)))
    let decision = gate.decide(live, clockFailedAt: .max)
    #expect(decision.read == .max)
    #expect(decision.answer.stops[.input] == .captureFault)
  }

  // The newest time is a midpoint at the expiry, 1 ns after its continuous read. A failed
  // decision's `read` is still 1 ns short, and the later of the two gives the lapse.
  @Test func theExpiryUsesTheNewestTimeWhenItIsLaterThanTheRead() throws {
    var gate = GateReadings()
    let start = t(a, 0)
    let session = gate.startSessionRead(at: start)
    gate.finishSessionRead(
      session, SessionObservation(onConsole: .boolean(true), screenLocked: .absent))
    let focus = gate.startFocusRead(frontmostApp: live.frontmostApp, at: start)
    gate.finishFocusRead(focus, .known(nil))
    let allowed = gate.decide(live, at: start)
    let expiry = try #require(allowed.spans[.focusedElement]?.validUntil)
    let late = GateTime(
      boot: a, continuous: 299_999_999, uptimeBefore: 299_999_999, uptimeAfter: 300_000_001)!
    _ = gate.sessionIsDue(at: late)
    let decision = gate.decide(live, clockFailedAt: 1)
    #expect(try #require(decision.read) < expiry)
    #expect(decision.lapses[.focusedElement] != nil)
  }

  // The gate has had no time, and the first failed sample comes with a retry. It starts the
  // fault's `maximumAge`.
  @Test func aFirstRetryStartsTheFaultTimer() {
    var gate = GateReadings()
    gate.noteClockRetry(live, clockFailedAt: 0)
    let early = gate.decide(live, clockFailedAt: 299_999_999)
    #expect(early.answer.stops[.input] == .unconfirmed)
    let decision = gate.decide(live, clockFailedAt: 300_000_000)
    #expect(decision.answer.stops[.input] == .captureFault)
  }

  // The gate fails a sample in boot a, then pauses in boot b. The pause comes first and the
  // failure after it. The gate made the failure before the pause, so the tracker stays in boot b.
  @Test func aFailureDelayedPastABootChangeDoesNotMoveTheTrackerBack() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = gate.sessionIsDue(at: t(a, 0))
    let old = gate.decide(live, clockFailedAt: 1)
    _ = tracker.apply(gate.decide(paused, at: t(b, 2)), date: wall)
    #expect(tracker.apply(old, date: wall).isEmpty)
    _ = tracker.apply(gate.decide(paused, at: t(b, 3)), date: wall)
    #expect(tracker.latest == r(b, 3))
  }

  // The same delayed failure, then the current decision again. Neither changes anything.
  @Test func aReplayAfterADelayedFailureChangesNothing() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = gate.sessionIsDue(at: t(a, 0))
    let old = gate.decide(live, clockFailedAt: 1)
    let current = gate.decide(paused, at: t(b, 2))
    _ = tracker.apply(current, date: wall)
    _ = tracker.apply(old, date: wall)
    #expect(tracker.apply(current, date: wall).isEmpty)
    #expect(tracker.latest == r(b, 2))
  }

  // The limit wait, the last of them in boot b, when a later failure from boot a comes. Placing
  // the waiting ones takes the tracker out of boot a, so that failure does not wait and the next
  // pause in boot b is applied. The later failure comes from a copy of the gate, which is the
  // only way a failure in boot a can carry a number above the one in boot b without a counted
  // time between them.
  @Test func aFailureFromABootLeftAtTheLimitDoesNotWait() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = gate.sessionIsDue(at: t(a, 0))
    for n in 1..<CaptureGapTracker.waitingLimit {
      _ = tracker.apply(gate.decide(live, clockFailedAt: UInt64(n)), date: wall)
    }
    var copy = gate
    _ = copy.decide(live, at: t(a, 256))
    let delayed = copy.decide(live, clockFailedAt: 257)
    _ = gate.sessionIsDue(at: t(b, 0))
    _ = tracker.apply(gate.decide(live, clockFailedAt: 1), date: wall)
    _ = tracker.apply(delayed, date: wall)
    #expect(tracker.latest?.boot == b)
    _ = tracker.apply(gate.decide(paused, at: t(b, 2)), date: wall)
    #expect(tracker.open[.input]?.reason == .userPaused)
  }
}
