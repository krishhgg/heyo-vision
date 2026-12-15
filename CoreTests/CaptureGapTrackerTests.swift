import Foundation
import Testing

@testable import Core

private let bootA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
private let bootB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

/// A record time `seconds` into a boot. Boot B starts an hour after boot A on the wall clock.
private func at(_ seconds: Int64, _ boot: UUID = bootA) -> RecordTime {
  let start: Double = boot == bootA ? 1_797_292_800 : 1_797_296_400
  return RecordTime(
    boot: boot, monotonic: MonotonicTime(nanoseconds: seconds * 1_000_000_000),
    date: Date(timeIntervalSince1970: start + Double(seconds)))
}

private let allowed = CaptureGate.decide(clearConditions())
private let paused = CaptureGate.decide(conditions { $0.paused = true })
private let secureInput = CaptureGate.decide(conditions { $0.secureInput = .known(true) })
private let cameraTaken = CaptureGate.decide(conditions { $0.streams[.gaze] = .cameraInUse })
private let unconfirmed = CaptureGate.decide(conditions { $0.focusedElement = .unconfirmed })

/// One gap on every stream.
private func gaps(_ reason: CaptureGap.Reason, _ start: RecordTime, _ end: RecordTime)
  -> [CaptureGap]
{
  CaptureStream.allCases.map { CaptureGap(stream: $0, reason: reason, start: start, end: end) }
}

struct CaptureGapTrackerTests {
  @Test func anAllowedFirstDecisionOpensNoGap() {
    var tracker = CaptureGapTracker()
    #expect(tracker.apply(allowed, at: at(1)).isEmpty)
    #expect(tracker.open.isEmpty)
    #expect(tracker.latest == at(1))
  }

  // Capture is stopped before the first decision, and a stopped first decision keeps it so
  // from that moment. No gap reaches back before the app was watching.
  @Test func aStoppedFirstDecisionOpensAGapAtItsOwnTime() {
    var tracker = CaptureGapTracker()
    #expect(tracker.apply(paused, at: at(1)).isEmpty)
    #expect(tracker.open[.screen] == CaptureGapTracker.OpenGap(reason: .userPaused, start: at(1)))
    #expect(tracker.open.count == 4)
  }

  @Test func aResumeClosesTheGap() {
    var tracker = CaptureGapTracker()
    _ = tracker.apply(allowed, at: at(1))
    #expect(tracker.apply(paused, at: at(2)).isEmpty)
    #expect(tracker.apply(paused, at: at(3)).isEmpty)
    #expect(tracker.apply(allowed, at: at(5)) == gaps(.userPaused, at(2), at(5)))
    #expect(tracker.open.isEmpty)
  }

  @Test func aReasonChangeWithoutAResumeClosesOneGapAndOpensTheNext() {
    var tracker = CaptureGapTracker()
    _ = tracker.apply(paused, at: at(1))
    #expect(tracker.apply(secureInput, at: at(4)) == gaps(.userPaused, at(1), at(4)))
    #expect(tracker.open[.input]?.start == at(4))
    #expect(tracker.apply(allowed, at: at(6)) == gaps(.secureInput, at(4), at(6)))
  }

  @Test func aStreamStopTouchesOnlyItsStream() {
    var tracker = CaptureGapTracker()
    _ = tracker.apply(allowed, at: at(1))
    _ = tracker.apply(cameraTaken, at: at(2))
    #expect(tracker.open.keys.sorted { $0.rawValue < $1.rawValue } == [.gaze])
    // A shared stop takes over the open gaze gap and opens the others.
    let closed = tracker.apply(paused, at: at(3))
    #expect(closed == [CaptureGap(stream: .gaze, reason: .cameraInUse, start: at(2), end: at(3))])
    #expect(tracker.apply(allowed, at: at(4)) == gaps(.userPaused, at(3), at(4)))
  }

  // The newer decision already describes the present, so a late one changes nothing.
  @Test func aDecisionOlderThanTheNewestIsIgnored() {
    var tracker = CaptureGapTracker()
    _ = tracker.apply(allowed, at: at(1))
    _ = tracker.apply(paused, at: at(5))
    #expect(tracker.apply(allowed, at: at(3)).isEmpty)
    #expect(tracker.latest == at(5))
    #expect(tracker.open.count == 4)
    #expect(tracker.apply(allowed, at: at(7)) == gaps(.userPaused, at(5), at(7)))
  }

  // Two short unconfirmed stops, as after two focus changes, with capture allowed for one
  // millisecond between them.
  @Test func twoUnconfirmedStopsWithABriefAllowedMomentBetweenThemAreTwoGaps() {
    func ms(_ milliseconds: Int64) -> RecordTime {
      RecordTime(
        boot: bootA, monotonic: MonotonicTime(nanoseconds: milliseconds * 1_000_000),
        date: Date(timeIntervalSince1970: 1_797_292_800 + Double(milliseconds) / 1000))
    }
    var tracker = CaptureGapTracker()
    _ = tracker.apply(allowed, at: ms(1_000))
    #expect(tracker.apply(unconfirmed, at: ms(1_010)).isEmpty)
    #expect(tracker.apply(allowed, at: ms(1_014)) == gaps(.unconfirmed, ms(1_010), ms(1_014)))
    #expect(tracker.apply(unconfirmed, at: ms(1_015)).isEmpty)
    #expect(tracker.apply(allowed, at: ms(1_019)) == gaps(.unconfirmed, ms(1_015), ms(1_019)))
    #expect(tracker.open.isEmpty)
  }

  @Test func decisionsAtTheSameInstantApplyInTheOrderTheyArrive() {
    var tracker = CaptureGapTracker()
    _ = tracker.apply(paused, at: at(5))
    #expect(tracker.apply(allowed, at: at(5)) == gaps(.userPaused, at(5), at(5)))
    #expect(tracker.open.isEmpty)
  }

  // Gaps never span a boot. The old boot's gaps close at the last moment known in it.
  @Test func aRebootClosesTheOldBootsGapsAtItsLastKnownMoment() {
    var tracker = CaptureGapTracker()
    _ = tracker.apply(paused, at: at(10))
    _ = tracker.apply(paused, at: at(20))
    #expect(tracker.apply(paused, at: at(1, bootB)) == gaps(.userPaused, at(10), at(20)))
    #expect(tracker.open[.gaze]?.start == at(1, bootB))
    #expect(
      tracker.apply(allowed, at: at(2, bootB)) == gaps(.userPaused, at(1, bootB), at(2, bootB)))
  }

  @Test func aRebootIntoAnAllowedDecisionLeavesNothingOpen() {
    var tracker = CaptureGapTracker()
    _ = tracker.apply(cameraTaken, at: at(10))
    let closed = tracker.apply(allowed, at: at(1, bootB))
    #expect(closed == [CaptureGap(stream: .gaze, reason: .cameraInUse, start: at(10), end: at(10))])
    #expect(tracker.open.isEmpty)
    #expect(tracker.latest == at(1, bootB))
  }

  @Test func aFlushClosesEveryOpenGapAndStartsOver() {
    var tracker = CaptureGapTracker()
    _ = tracker.apply(paused, at: at(1))
    #expect(tracker.flush(at: at(9)) == gaps(.userPaused, at(1), at(9)))
    #expect(tracker.open.isEmpty)
    #expect(tracker.latest == nil)
    #expect(tracker.flush(at: at(10)).isEmpty)
    #expect(tracker.apply(allowed, at: at(11)).isEmpty)
  }

  @Test func aFlushAtAStaleTimeOrInAnotherBootEndsAtTheNewestDecision() {
    var stale = CaptureGapTracker()
    _ = stale.apply(paused, at: at(5))
    #expect(stale.flush(at: at(3)) == gaps(.userPaused, at(5), at(5)))
    var rebooted = CaptureGapTracker()
    _ = rebooted.apply(paused, at: at(5))
    #expect(rebooted.flush(at: at(1, bootB)) == gaps(.userPaused, at(5), at(5)))
  }

  @Test func aFlushBeforeAnyDecisionReturnsNothing() {
    var tracker = CaptureGapTracker()
    #expect(tracker.flush(at: at(1)).isEmpty)
  }
}

/// A replay of a synthetic session. Each step changes the conditions, a stand-in input source
/// records the step's keystrokes only when the gate allows it, and the gaps are collected. The
/// secret keystrokes must never reach the stand-in buffer.
struct CaptureGateReplayTests {
  private struct Step {
    var second: Int64
    var change: (inout CaptureConditions) -> Void
    var keys: String
    var expected: CaptureGap.Reason?
  }

  @Test func secretsNeverReachTheBufferAndEveryStopLeavesAGap() {
    let steps = [
      Step(second: 0, change: { _ in }, keys: "notes", expected: nil),
      Step(
        second: 10, change: { $0.frontmostApp = .known("com.1password.1password") },
        keys: "SECRET-vault", expected: .excludedApp),
      Step(
        second: 20, change: { $0.frontmostApp = .known("com.1password.1password.helper") },
        keys: "SECRET-helper", expected: .excludedApp),
      Step(
        second: 30,
        change: {
          $0.frontmostApp = .known("com.example.browser")
          $0.focusedElement = .known(passwordField)
          $0.secureInput = .known(true)
        }, keys: "SECRET-field", expected: .secureTextField),
      Step(
        second: 40,
        change: { $0.focusedElement = .known(FocusedElement(role: "AXGroup", subrole: nil)) },
        keys: "SECRET-lingering", expected: .secureInput),
      Step(second: 50, change: { $0.secureInput = .known(false) }, keys: "search", expected: nil),
      Step(
        second: 55, change: { $0.focusedElement = .unconfirmed }, keys: "SECRET-unchecked",
        expected: .unconfirmed),
      Step(
        second: 60, change: { $0.focusedElement = .permissionMissing }, keys: "SECRET-unread",
        expected: .permissionMissing),
      Step(
        second: 70, change: { $0.focusedElement = .known(nil) }, keys: "back",
        expected: nil),
      Step(second: 80, change: { $0.paused = true }, keys: "SECRET-paused", expected: .userPaused),
      Step(
        second: 90, change: { $0.screenLocked = .known(true) }, keys: "SECRET-locked",
        expected: .userPaused),
      Step(
        second: 100, change: { $0.paused = false }, keys: "SECRET-login",
        expected: .screenLocked),
      Step(second: 110, change: { $0.screenLocked = .known(false) }, keys: "done", expected: nil),
    ]
    var current = clearConditions()
    var tracker = CaptureGapTracker()
    var buffer: [String] = []
    var written: [CaptureGap] = []
    for step in steps {
      step.change(&current)
      let decision = CaptureGate.decide(current)
      #expect(decision.shared == step.expected, "at \(step.second) s")
      #expect(decision.allowsAll == (step.expected == nil), "at \(step.second) s")
      if decision.allows(.input) { buffer.append(step.keys) }
      written += tracker.apply(decision, at: at(step.second))
    }
    written += tracker.flush(at: at(120))

    #expect(buffer == ["notes", "search", "back", "done"])
    #expect(!buffer.contains { $0.hasPrefix("SECRET") })
    let inputGaps = written.filter { $0.stream == .input }.map {
      [
        $0.reason.rawValue, "\($0.start.monotonic.nanoseconds / 1_000_000_000)",
        "\($0.end.monotonic.nanoseconds / 1_000_000_000)",
      ]
    }
    #expect(
      inputGaps == [
        ["excludedApp", "10", "30"], ["secureTextField", "30", "40"], ["secureInput", "40", "50"],
        ["unconfirmed", "55", "60"], ["permissionMissing", "60", "70"],
        ["userPaused", "80", "100"], ["screenLocked", "100", "110"],
      ])
    #expect(written.count == inputGaps.count * CaptureStream.allCases.count)
  }
}
