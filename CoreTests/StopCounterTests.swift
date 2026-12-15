import Foundation
import Testing

@testable import Core

private let boot = UUID(uuidString: "00000000-0000-0000-0000-0000000000C1")!
private let nextBoot = UUID(uuidString: "00000000-0000-0000-0000-0000000000C2")!
/// Every test starts after the Mac has slept this many milliseconds since boot, so host times and
/// times on the clock that runs through sleep differ.
private let sleptBefore: Int64 = 2_000
private let unlocked = SessionObservation(onConsole: .boolean(true), screenLocked: .absent)
private let granted: [CaptureStream: StreamAvailability] = [
  .input: .available, .gaze: .available, .screen: .available,
]
private let textArea = FocusedElement(role: "AXTextArea", subrole: nil)

/// A gate time `nanoseconds` after boot, after `sleptBefore` plus `slept` nanoseconds of sleep.
private func ns(_ nanoseconds: Int64, slept: Int64 = 0, _ boot: UUID = boot) -> GateTime {
  let uptime = UInt64(nanoseconds - sleptBefore * 1_000_000 - slept)
  return GateTime(
    boot: boot, continuous: UInt64(nanoseconds), uptimeBefore: uptime, uptimeAfter: uptime)!
}

/// A gate time `milliseconds` after boot, after `sleptBefore` plus `slept` milliseconds of sleep.
private func at(_ milliseconds: Int64, slept: Int64 = 0, _ boot: UUID = boot) -> GateTime {
  ns(milliseconds * 1_000_000, slept: slept * 1_000_000, boot)
}

/// The host time of `at(milliseconds, slept:)`.
private func host(_ milliseconds: Int64, slept: Int64 = 0) -> MonotonicTime {
  MonotonicTime(nanoseconds: (milliseconds - sleptBefore - slept) * 1_000_000)
}

/// The wall clock `milliseconds` after boot, a whole millisecond that a record keeps exactly.
private func date(_ milliseconds: Int64) -> Date {
  Date(timeIntervalSinceReferenceDate: Double(818_985_600_000 + milliseconds) / 1000)
}

private func record(_ milliseconds: Int64) -> RecordTime {
  RecordTime(boot: boot, monotonic: host(milliseconds), date: date(milliseconds))
}

/// Conditions read just now under which every stream may record, with one change.
private func live(_ change: (inout LiveConditions) -> Void = { _ in }) -> LiveConditions {
  var conditions = LiveConditions(
    frontmostApp: .known(editor), exclusions: .known(ExclusionList()), secureInput: false,
    accessibilityTrusted: true, focusObservation: .observing, paused: false)
  change(&conditions)
  return conditions
}

extension GateReadings {
  /// Reads the session, the permissions and the focused element at `time`, then decides there.
  fileprivate mutating func refresh(
    at time: GateTime, _ conditions: LiveConditions = live(),
    element: FocusedElement? = textArea
  ) -> GateDecision {
    let session = startSessionRead(at: time)
    finishSessionRead(session, unlocked)
    let poll = startPermissionRead(at: time)
    finishPermissionRead(poll, granted)
    let focus = startFocusRead(frontmostApp: conditions.frontmostApp, at: time)
    finishFocusRead(focus, .known(element))
    return decide(conditions, at: time)
  }
}

/// A stand-in input source on another queue. It asks the published decision when a sample
/// arrives and again later, holds each sample until a decision keeps or drops it, and commits
/// what it keeps to `buffer`.
private struct Source {
  let board: PublishedDecision
  var held: [(sample: HeldSample, label: String)] = []
  var buffer: [String] = []

  /// A sample taken at `taken` arrives when the caller's clock reads `now`.
  mutating func take(_ label: String, takenAt taken: MonotonicTime, arrivingAt now: GateTime) {
    let decision = board.decision(for: .input, sampling: { now })
    if let sample = HeldSample(.input, takenAt: taken, in: now.boot, admittedBy: decision) {
      held.append((sample, label))
    }
  }

  /// Checks every held sample against the published decision when the caller's clock reads `now`.
  mutating func review(at now: GateTime) {
    let decision = board.decision(for: .input, sampling: { now })
    var still: [(sample: HeldSample, label: String)] = []
    for item in held {
      switch item.sample.verdict(under: decision) {
      case .keep: buffer.append(item.label)
      case .hold: still.append(item)
      case .drop: break
      }
    }
    held = still
  }
}

/// A gate, a published decision and a source, with every decision fed to a gap tracker.
private struct Replay {
  var gate = GateReadings()
  let board = PublishedDecision()
  lazy var source = Source(board: board)
  var tracker = CaptureGapTracker()
  var gaps: [CaptureGap] = []

  mutating func publish(_ decision: GateDecision, wall: Int64) {
    board.publish(decision)
    gaps += tracker.apply(decision, date: date(wall))
  }

  /// Refreshes and decides every 100 ms from `start` through `end`, with the source reviewing
  /// its samples after each decision.
  mutating func run(from start: Int64, through end: Int64, slept: Int64 = 0) {
    for now in stride(from: start, through: end, by: 100) {
      publish(gate.refresh(at: at(now, slept: slept)), wall: now)
      source.review(at: at(now, slept: slept))
    }
  }
}

/// Replays in which a stop, or a moment the gate could not see, falls inside a sample's hold. A
/// sample labelled as a secret must never reach the source's buffer.
struct StopCounterReplayTests {
  // The user pauses and resumes inside the hold of a sample, and the source, on another queue,
  // never asks while the pause is published. The decision that comes a hold after the sample
  // allows the stream, but in a new span.
  @Test func aResumeInsideTheHoldDropsTheSample() {
    var replay = Replay()
    replay.publish(replay.gate.refresh(at: at(10_000)), wall: 10_000)
    replay.source.take("SECRET-held", takenAt: host(10_050), arrivingAt: at(10_051))
    replay.publish(replay.gate.decide(live { $0.paused = true }, at: at(10_120)), wall: 10_120)
    replay.publish(replay.gate.decide(live(), at: at(10_150)), wall: 10_150)
    replay.run(from: 10_200, through: 10_800)
    replay.source.take("after", takenAt: host(10_250), arrivingAt: at(10_850))
    replay.run(from: 10_900, through: 11_000)
    #expect(replay.source.buffer == ["after"])
    #expect(replay.source.held.isEmpty)
  }

  // A camera callback for a frame taken during a pause arrives after the resume. The published
  // decision allows the stream, but the frame is older than the span.
  @Test func aCallbackAfterAResumeForAFrameTakenDuringTheStopIsDropped() {
    var replay = Replay()
    replay.publish(replay.gate.refresh(at: at(10_000)), wall: 10_000)
    replay.publish(replay.gate.decide(live { $0.paused = true }, at: at(10_100)), wall: 10_100)
    replay.publish(replay.gate.decide(live(), at: at(10_150)), wall: 10_150)
    let resumed = replay.gate.refresh(at: at(10_160))
    replay.publish(resumed, wall: 10_160)
    #expect(resumed.spans[.input]?.allowedSince == host(10_160))
    replay.source.take("SECRET-paused", takenAt: host(10_120), arrivingAt: at(10_170))
    replay.source.take("after", takenAt: host(10_165), arrivingAt: at(10_170))
    replay.run(from: 10_200, through: 10_600)
    #expect(replay.source.buffer == ["after"])
  }

  // The screen locks and unlocks between two decisions. Both notices arrive, and the second
  // ends the first before any decision sees it.
  @Test func aLockAndUnlockBetweenTwoDecisionsDropsTheSamplesHeldAcrossThem() {
    var replay = Replay()
    replay.publish(replay.gate.refresh(at: at(10_000)), wall: 10_000)
    replay.source.take("SECRET-locked", takenAt: host(10_050), arrivingAt: at(10_051))
    replay.gate.note(.locked, at: at(10_060))
    replay.gate.note(.unlocked, at: at(10_080))
    let after = replay.gate.refresh(at: at(10_100))
    replay.publish(after, wall: 10_100)
    #expect(after.answer.allowsAll)
    replay.source.take("after", takenAt: host(10_110), arrivingAt: at(10_111))
    replay.run(from: 10_200, through: 10_600)
    #expect(replay.source.buffer == ["after"])
  }

  // The main actor stalls past the last decision's `validUntil`, then takes fresh readings before
  // it decides. The fresh decision allows capture, but in a new span, and the stall is a gap.
  @Test func aStalledMainActorThatRenewsItsReadingsStartsANewSpan() {
    var replay = Replay()
    let first = replay.gate.refresh(at: at(10_000))
    replay.publish(first, wall: 10_000)
    #expect(first.spans[.input]?.validUntil == at(10_300).nanoseconds)
    replay.source.take("SECRET-stall", takenAt: host(10_100), arrivingAt: at(10_101))
    // A source that asks during the stall is told to stop.
    replay.source.take("SECRET-unwatched", takenAt: host(10_320), arrivingAt: at(10_321))
    let renewed = replay.gate.refresh(at: at(10_500))
    replay.publish(renewed, wall: 10_500)
    #expect(renewed.answer.allowsAll)
    #expect(renewed.spans[.input]?.allowedSince == host(10_500))
    replay.source.take("SECRET-late", takenAt: host(10_350), arrivingAt: at(10_510))
    replay.run(from: 10_600, through: 11_000)
    #expect(replay.source.buffer.isEmpty)
    #expect(replay.gaps.map(\.stream) == CaptureStream.allCases)
    #expect(replay.gaps.allSatisfy { $0.reason == .unconfirmed })
    let gaps = replay.gaps.map { [$0.start, $0.end] }
    #expect(gaps == Array(repeating: [record(10_300), record(10_500)], count: 4))
  }

  // The Mac sleeps for 20 ms with no notice. The next focus read's time shows the sleep, and
  // the readings are discarded before any decision.
  @Test func anUnnoticedSleepFoundByAReadEndsTheSpan() {
    var replay = Replay()
    replay.publish(replay.gate.refresh(at: at(10_000)), wall: 10_000)
    replay.source.take("SECRET-asleep", takenAt: host(10_050), arrivingAt: at(10_051))
    let ticket = replay.gate.startFocusRead(frontmostApp: .known(editor), at: at(10_100, slept: 20))
    replay.gate.finishFocusRead(ticket, .known(textArea))
    replay.run(from: 10_110, through: 10_610, slept: 20)
    #expect(replay.source.buffer.isEmpty)
    #expect(replay.source.held.isEmpty)
  }

  // A refresh pass sees secure input on, and its clock sample fails. The app records what the
  // pass saw and retries. By the retry, secure input is off again.
  @Test func aStopSeenBeforeAClockRetryEndsTheSpan() {
    var replay = Replay()
    replay.publish(replay.gate.refresh(at: at(10_000)), wall: 10_000)
    replay.source.take("SECRET-typed", takenAt: host(10_050), arrivingAt: at(10_051))
    replay.gate.noteClockRetry(
      live { $0.secureInput = true }, clockFailedAt: UInt64(at(10_100).nanoseconds))
    let retried = replay.gate.decide(live(), at: at(10_101))
    replay.publish(retried, wall: 10_101)
    #expect(retried.answer.allowsAll)
    replay.run(from: 10_200, through: 10_600)
    #expect(replay.source.buffer.isEmpty)
  }

  // A pass whose sample fails and that saw nothing new does not end the span.
  @Test func aClockRetryThatSawNoStopKeepsTheSpan() {
    var replay = Replay()
    replay.publish(replay.gate.refresh(at: at(10_000)), wall: 10_000)
    replay.source.take("kept", takenAt: host(10_050), arrivingAt: at(10_051))
    replay.gate.noteClockRetry(live(), clockFailedAt: UInt64(at(10_100).nanoseconds))
    replay.publish(replay.gate.decide(live(), at: at(10_101)), wall: 10_101)
    replay.run(from: 10_200, through: 10_400)
    #expect(replay.source.buffer == ["kept"])
  }
}

struct StopCounterTests {
  // A cached allow counts until the nanosecond before `validUntil` and not at it.
  @Test func aCachedAllowIsRejectedAtExactlyValidUntil() throws {
    var gate = GateReadings()
    let board = PublishedDecision()
    let decision = gate.refresh(at: at(10_000))
    board.publish(decision)
    let until = try #require(decision.spans[.input]?.validUntil)
    #expect(until == at(10_300).nanoseconds)
    #expect(board.decision(for: .input, sampling: { ns(until - 1) }) != nil)
    #expect(board.decision(for: .input, sampling: { ns(until) }) == nil)
    // The decision itself stops counting at the same moment.
    var stalled = gate
    let late = stalled.decide(live(), at: ns(until))
    #expect(late.answer.shared == .unconfirmed)
  }

  @Test func theEntryForOtherQueuesStopsOnAnyTimeThatOutdatesTheDecision() {
    var gate = GateReadings()
    let board = PublishedDecision()
    board.publish(gate.refresh(at: at(10_000)))
    func answer(_ time: GateTime?) -> Bool { board.decision(for: .input) { time } != nil }
    let limit = GateTime.measurementLimit.nanoseconds
    let evidence = GateReadings.wakeEvidence.nanoseconds
    let base = at(10_000).nanoseconds
    #expect(answer(at(10_100)))
    #expect(!answer(nil))
    #expect(!answer(at(10_100, nextBoot)))
    #expect(!answer(at(9_999)))
    // The host clock went back while the clock that runs through sleep went forward.
    #expect(!answer(ns(base + 1_000_000, slept: 2_000_000)))
    #expect(answer(ns(base + 50_000_000, slept: evidence - 1)))
    #expect(!answer(ns(base + 50_000_000, slept: evidence)))
    #expect(answer(ns(base + 50_000_000, slept: -limit)))
    #expect(!answer(ns(base + 50_000_000, slept: -limit - 1)))
    // A stream the decision stops is stopped whatever the time.
    board.publish(gate.decide(live { $0.paused = true }, at: at(10_050)))
    #expect(!answer(at(10_100)))
  }

  @Test func anOlderDecisionDoesNotReplaceANewerOne() {
    var gate = GateReadings()
    let board = PublishedDecision()
    let allowed = gate.refresh(at: at(10_000))
    let stopped = gate.decide(live { $0.paused = true }, at: at(10_050))
    board.publish(stopped)
    board.publish(allowed)
    #expect(board.decision(for: .input, sampling: { at(10_060) }) == nil)
  }

  // The counter goes up once for each span that ends, and a new boot ends every span without
  // starting the count again.
  @Test func theCounterSurvivesANewBoot() {
    var gate = GateReadings()
    let first = gate.refresh(at: at(10_000))
    let sample = HeldSample(.screen, takenAt: host(10_001), in: boot, admittedBy: first)
    #expect(gate.refresh(at: at(10_100)).spans[.screen]?.counter == first.spans[.screen]?.counter)
    _ = gate.decide(live { $0.paused = true }, at: at(10_200))
    _ = gate.decide(live(), at: at(10_250))
    let resumed = gate.refresh(at: at(10_300))
    let rebooted = gate.refresh(at: at(10_000, nextBoot))
    let counters = [first, resumed, rebooted].map { $0.spans[.screen]?.counter }
    #expect(counters == [0, 1, 2])
    #expect(sample?.verdict(under: rebooted) == .drop)
  }

  // A focus read that saw a password field is replaced by a newer one before any decision. The
  // stop it saw still ends the span.
  @Test func aFocusResultThatShowsAStopEndsTheSpanBeforeAnyDecision() {
    var gate = GateReadings()
    let first = gate.refresh(at: at(10_000))
    let sample = HeldSample(.input, takenAt: host(10_010), in: boot, admittedBy: first)
    let seen = gate.startFocusRead(frontmostApp: .known(editor), at: at(10_020))
    gate.finishFocusRead(seen, .known(passwordField))
    let later = gate.refresh(at: at(10_100))
    #expect(later.answer.allowsAll)
    #expect(sample?.verdict(under: later) == .drop)
  }

  // A sample at exactly `allowedSince` is refused, because the host clock stops during sleep and
  // that tick can belong to the stop before the span.
  @Test func aSampleIsHeldUntilADecisionAHoldingPeriodLaterInTheSameSpan() throws {
    var gate = GateReadings()
    let first = gate.refresh(at: at(10_000))
    let taken = ns(at(10_000).nanoseconds + 1)
    let sample = try #require(HeldSample(.gaze, takenAt: taken.host, in: boot, admittedBy: first))
    #expect(HeldSample(.gaze, takenAt: host(10_000), in: boot, admittedBy: first) == nil)
    #expect(HeldSample(.gaze, takenAt: taken.host, in: boot, admittedBy: nil) == nil)
    _ = gate.refresh(at: at(10_200))
    let hold = HeldSample.holdingPeriod.nanoseconds
    #expect(hold == GateReadings.maximumAge.nanoseconds + GateTime.measurementLimit.nanoseconds)
    let early = gate.refresh(at: ns(taken.nanoseconds + hold - 1))
    let due = gate.refresh(at: ns(taken.nanoseconds + hold))
    #expect(sample.verdict(under: early) == .hold)
    #expect(sample.verdict(under: due) == .keep)
    #expect(sample.verdict(under: nil) == .drop)
  }

  // Small shrinks in the time slept put the host clock ahead of the other clock, so a decision a
  // holding period after the sample can still use a read that started before it. Such a decision
  // does not keep the sample. Each of the two reads is the old one once.
  @Test func aSampleIsKeptOnlyUnderReadsThatStartedAfterIt() throws {
    for oldFocus in [true, false] {
      var gate = GateReadings()
      let first = gate.refresh(at: at(10_000))
      let sample = try #require(
        HeldSample(.input, takenAt: host(10_001), in: boot, admittedBy: first))
      for step in Int64(1)...3 { _ = gate.sessionIsDue(at: at(10_000 + 50 * step, slept: -step)) }
      if oldFocus {
        let session = gate.startSessionRead(at: at(10_200, slept: -3))
        gate.finishSessionRead(session, unlocked)
      } else {
        let ticket = gate.startFocusRead(frontmostApp: .known(editor), at: at(10_200, slept: -3))
        gate.finishFocusRead(ticket, .known(textArea))
      }
      let late = gate.decide(live(), at: at(10_299, slept: -3))
      #expect(late.host == host(10_302))
      #expect(late.spans[.input]?.readsStarted == host(10_000))
      #expect(sample.verdict(under: late) == .hold)
      let fresh = gate.refresh(at: at(10_299, slept: -3))
      #expect(sample.verdict(under: fresh) == .keep)
    }
  }

  // A failed clock sample stops every stream with no time. The tracker holds the decision until
  // a time that counts, or a flush, bounds its moment. With no sleep, its gap sits at the newest
  // host time the gate has seen plus the time on the other clock since then, and when it comes
  // after `validUntil`, the gap starts there.
  @Test func aFailedClockDecisionIsAStopWithNoTime() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    let board = PublishedDecision()
    _ = tracker.apply(gate.refresh(at: at(10_000)), date: date(10_000))
    let soon = gate.decide(live(), clockFailedAt: UInt64(at(10_100).nanoseconds))
    board.publish(soon)
    #expect(soon.time == nil)
    #expect(soon.host == host(10_100))
    #expect(soon.answer.shared == .unconfirmed)
    #expect(board.decision(for: .input, sampling: { at(10_100) }) == nil)
    #expect(tracker.apply(soon, date: date(10_100)).isEmpty)
    #expect(tracker.open.isEmpty)
    let opened = tracker.apply(gate.refresh(at: at(10_150)), date: date(10_150))
    #expect(opened.map(\.reason) == Array(repeating: .unconfirmed, count: 4))
    #expect(opened.allSatisfy { $0.start == record(10_100) && $0.end == record(10_150) })
    var lapsed = GateReadings()
    var lapsedTracker = CaptureGapTracker()
    _ = lapsedTracker.apply(lapsed.refresh(at: at(10_000)), date: date(10_000))
    _ = lapsedTracker.apply(lapsed.refresh(at: at(10_100)), date: date(10_100))
    // The newest time is past the 10_100 decision's `validUntil` of 10_400, so the gap starts at
    // the host time of `validUntil`.
    _ = lapsed.sessionIsDue(at: at(10_420))
    let late = lapsed.decide(live(), clockFailedAt: UInt64(at(10_450).nanoseconds))
    #expect(late.answer.shared == .unconfirmed)
    #expect(late.host == host(10_450))
    #expect(late.lapses[.input] == host(10_400))
    #expect(lapsedTracker.apply(late, date: date(10_450)).isEmpty)
    let flushed = lapsedTracker.flush(at: record(10_460))
    #expect(flushed.map(\.reason) == Array(repeating: .unconfirmed, count: 4))
    #expect(flushed.allSatisfy { $0.start == record(10_400) && $0.end == record(10_460) })
    // When the newest time is before `validUntil`, the gap still starts at its host time, worked
    // out as if the Mac had not slept since the newest time.
    var fault = GateReadings()
    var faultTracker = CaptureGapTracker()
    _ = faultTracker.apply(fault.refresh(at: at(10_000)), date: date(10_000))
    _ = faultTracker.apply(fault.refresh(at: at(10_100)), date: date(10_100))
    _ = fault.sessionIsDue(at: at(10_200))
    // No sample has succeeded for the maximum age, so the stop is a fault.
    let faulted = fault.decide(live(), clockFailedAt: UInt64(at(10_500).nanoseconds))
    #expect(faulted.answer.shared == .captureFault)
    #expect(faulted.lapses[.input] == host(10_400))
    #expect(faultTracker.apply(faulted, date: date(10_500)).isEmpty)
    let lapse = faultTracker.apply(fault.refresh(at: at(10_600)), date: date(10_600))
    #expect(
      lapse.map(\.reason)
        == Array(repeating: .unconfirmed, count: 4) + Array(repeating: .captureFault, count: 4))
    #expect(lapse.prefix(4).allSatisfy { $0.start == record(10_400) && $0.end == record(10_500) })
    #expect(lapse.suffix(4).allSatisfy { $0.start == record(10_500) && $0.end == record(10_600) })
    // A time whose host clock went back does not count, and the time slept it shows does not
    // place a later failed decision early.
    var glitch = GateReadings()
    _ = glitch.refresh(at: at(10_000))
    _ = glitch.sessionIsDue(at: at(10_100, slept: 200))
    let placed = glitch.decide(live(), clockFailedAt: UInt64(at(10_200).nanoseconds))
    #expect(placed.host == host(10_200))
    // With no time at all in the launch, the decision has no boot and the tracker ignores it.
    var never = GateReadings()
    let none = never.decide(live(), clockFailedAt: 5_000_000_000)
    #expect(none.boot == nil)
    #expect(tracker.apply(none, date: date(10_500)).isEmpty)
  }

  // The Mac sleeps for a second with no notice, and the first clock sample after the wake fails.
  // The failed decision gives a host time a second late. The next decision counts, and the
  // tracker places the failed one at that decision's host time less the 100 ms between the two
  // continuous reads, which is its real moment. The lapse moves back with it and stops at the
  // previous decision. A decision the gate made earlier is ignored.
  @Test func aFailedDecisionAfterASleepIsPlacedFromTheNextTimeThatCounts() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(at: at(10_000)), date: date(10_000))
    let failed = gate.decide(live(), clockFailedAt: UInt64(at(11_100).nanoseconds))
    #expect(failed.host == host(11_100))
    #expect(tracker.apply(failed, date: date(11_100)).isEmpty)
    #expect(tracker.latest == record(10_000))
    let woke = gate.refresh(at: at(11_200, slept: 1_000))
    #expect(woke.host == host(10_200))
    let closed = tracker.apply(woke, date: date(11_200))
    let failure = RecordTime(boot: boot, monotonic: host(10_100), date: date(11_100))
    let wake = RecordTime(boot: boot, monotonic: host(10_200), date: date(11_200))
    #expect(
      closed.map(\.reason)
        == Array(repeating: .unconfirmed, count: 4) + Array(repeating: .captureFault, count: 4))
    #expect(closed.prefix(4).allSatisfy { $0.start == record(10_000) && $0.end == failure })
    #expect(closed.suffix(4).allSatisfy { $0.start == failure && $0.end == wake })
    #expect(tracker.open.isEmpty)
    #expect(tracker.apply(failed, date: date(11_300)).isEmpty)
    let later = gate.refresh(at: at(11_300, slept: 1_000))
    #expect(tracker.apply(later, date: date(11_300)).isEmpty)
    #expect(tracker.open.isEmpty)
    #expect(tracker.latest == RecordTime(boot: boot, monotonic: host(10_300), date: date(11_300)))
  }

  // The clock sample fails and then the Mac sleeps for a second. The tracker takes the second
  // between the two continuous reads as time awake, so it places the failed decision early, and
  // never before the decision it applied last.
  @Test func aFailedDecisionBeforeASleepIsPlacedNoEarlierThanTheLastDecision() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(at: at(10_000)), date: date(10_000))
    let failed = gate.decide(live(), clockFailedAt: UInt64(at(10_100).nanoseconds))
    #expect(tracker.apply(failed, date: date(10_100)).isEmpty)
    let woke = gate.refresh(at: at(11_300, slept: 1_000))
    let closed = tracker.apply(woke, date: date(11_300))
    let start = RecordTime(boot: boot, monotonic: host(10_000), date: date(10_100))
    let wake = RecordTime(boot: boot, monotonic: host(10_300), date: date(11_300))
    #expect(closed.map(\.reason) == Array(repeating: .unconfirmed, count: 4))
    #expect(closed.allSatisfy { $0.start == start && $0.end == wake })
  }

  // No time counts again before the app quits. The flush places the waiting decision no later
  // than its own time, and a decision that comes while one waits waits behind it.
  @Test func aFlushPlacesAWaitingFailedDecisionNoLaterThanItsTime() {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(at: at(10_000)), date: date(10_000))
    let failed = gate.decide(live(), clockFailedAt: UInt64(at(11_100).nanoseconds))
    #expect(tracker.apply(failed, date: date(11_100)).isEmpty)
    let again = gate.decide(
      live { $0.paused = true }, clockFailedAt: UInt64(at(11_120).nanoseconds))
    #expect(tracker.apply(again, date: date(11_120)).isEmpty)
    let quit = RecordTime(boot: boot, monotonic: host(10_150), date: date(11_150))
    let closed = tracker.flush(at: quit)
    let first = RecordTime(boot: boot, monotonic: host(10_150), date: date(11_100))
    let second = RecordTime(boot: boot, monotonic: host(10_150), date: date(11_120))
    #expect(
      closed.map(\.reason)
        == Array(repeating: .unconfirmed, count: 4) + Array(repeating: .captureFault, count: 4)
        + Array(repeating: .userPaused, count: 4))
    #expect(closed.prefix(4).allSatisfy { $0.start == record(10_000) && $0.end == first })
    #expect(closed.dropFirst(4).prefix(4).allSatisfy { $0.start == first && $0.end == second })
    #expect(closed.suffix(4).allSatisfy { $0.start == second && $0.end == quit })
    #expect(tracker.open.isEmpty)
    #expect(tracker.latest == nil)
  }

  // After a sleep the clock sample fails, and then a decision comes with a sample taken before
  // the failed one. That time does not count, so it cannot bound the failed decision, and both
  // wait for the next time that counts.
  @Test func aTimeThatDoesNotCountDoesNotPlaceAWaitingDecision() throws {
    var gate = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(gate.refresh(at: at(10_000)), date: date(10_000))
    let failed = gate.decide(live(), clockFailedAt: UInt64(at(11_100).nanoseconds))
    #expect(tracker.apply(failed, date: date(11_100)).isEmpty)
    let delayed = gate.decide(live(), at: at(11_050, slept: 1_000))
    #expect(delayed.host == host(10_050))
    #expect(tracker.apply(delayed, date: date(11_150)).isEmpty)
    #expect(tracker.latest == record(10_000))
    let woke = gate.refresh(at: at(11_200, slept: 1_000))
    let closed = tracker.apply(woke, date: date(11_200))
    let fault = try #require(closed.first { $0.stream == .input && $0.reason == .captureFault })
    #expect(fault.start == RecordTime(boot: boot, monotonic: host(10_100), date: date(11_100)))
    #expect(closed.last?.end == RecordTime(boot: boot, monotonic: host(10_200), date: date(11_200)))
    #expect(tracker.open.isEmpty)
  }
}
