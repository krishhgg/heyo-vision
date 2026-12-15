import Core
import Foundation
import Testing

private let boot = UUID(uuidString: "00000000-0000-0000-0000-0000000000E1")!
private let other = UUID(uuidString: "00000000-0000-0000-0000-0000000000E2")!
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
  fileprivate mutating func refreshProbe(_ time: GateTime, secure: Bool = false) -> GateDecision {
    let session = startSessionRead(at: time)
    finishSessionRead(session, unlocked)
    let poll = startPermissionRead(at: time)
    finishPermissionRead(poll, granted)
    let focus = startFocusRead(frontmostApp: live().frontmostApp, at: time)
    finishFocusRead(focus, .known(nil))
    return decide(live(secure: secure), at: time)
  }
}

/// The probes of the second review of the stop counter.
struct StopCounterRecheckTests {
  @Test func inFlightAndPermissionPolls() throws {
    for lateFocus in [true, false] {
      var g = GateReadings()
      let allow = g.refreshProbe(t(0))
      let focus = g.startFocusRead(frontmostApp: live().frontmostApp, at: t(10))
      let session = g.startSessionRead(at: t(10))
      let sample = try #require(
        HeldSample(.input, takenAt: t(11).host, in: boot, admittedBy: allow))
      g.finishFocusRead(focus, .known(nil))
      g.finishSessionRead(session, unlocked)
      for step in 1...13 {
        let p = g.startPermissionRead(at: t(10 + step * 18, -step))
        g.finishPermissionRead(p, granted)
      }
      _ = g.decide(live(), at: t(250, -13))
      if lateFocus {
        let f = g.startFocusRead(frontmostApp: live().frontmostApp, at: t(260, -13))
        g.finishFocusRead(f, .known(nil))
      } else {
        let s = g.startSessionRead(at: t(260, -13))
        g.finishSessionRead(s, unlocked)
      }
      let d = g.decide(live(), at: t(299, -13))
      #expect(d.answer.allowsAll)
      #expect(d.spans[.input]?.readsStarted == t(10).host)
      #expect(sample.verdict(under: d) == .hold)
      #expect(sample.verdict(under: g.refreshProbe(t(299, -13))) == .keep)
      #expect(sample.verdict(under: g.refreshProbe(t(420, boot: other))) == .drop)
    }
  }

  @Test func retriesAndBoots() {
    for a in [true, false] {
      for b in [true, false] {
        for reboot in [true, false] {
          var g = GateReadings()
          _ = g.refreshProbe(t(0))
          for (retry, ms) in [(a, 200), (b, 100)] {
            if retry {
              g.noteClockRetry(live(secure: true), clockFailedAt: UInt64(t(ms).nanoseconds))
            } else {
              _ = g.decide(live(secure: true), clockFailedAt: UInt64(t(ms).nanoseconds))
            }
          }
          #expect(!g.refreshProbe(t(150)).answer.allowsAll)
          let d = g.refreshProbe(reboot ? t(1, boot: other) : t(201))
          #expect(d.answer.allowsAll)
        }
      }
    }
  }

  @Test func retrySeesTransientCondition() throws {
    for kind in 0...2 {
      var g = GateReadings()
      let board = PublishedDecision()
      board.publish(g.refreshProbe(t(0)))
      let sample = try #require(
        HeldSample(
          .input, takenAt: t(45).host, in: boot, admittedBy: board.decision(for: .input) { t(46) }))
      var l = live()
      if kind == 0 { l.secureInput = true }
      if kind == 1 { l.paused = true }
      if kind == 2 { l.frontmostApp = .known("com.apple.Passwords") }
      g.noteClockRetry(l, clockFailedAt: UInt64(t(50).nanoseconds))
      let d = g.refreshProbe(t(100))
      #expect(d.spans[.input]?.counter == 1)
      #expect(sample.verdict(under: d) == .drop)
      #expect(sample.verdict(under: g.refreshProbe(t(200))) == .drop)
    }
  }

  @Test func delayedRawReading() throws {
    // No sleep since boot. A delayed sample straddles a failure on another queue.
    func awake(_ ms: UInt64) -> GateTime {
      let n = (10000 + ms) * 1_000_000
      return GateTime(boot: boot, continuous: n, uptimeBefore: n, uptimeAfter: n)!
    }
    for retry in [true, false] {
      var g = GateReadings()
      let board = PublishedDecision()
      board.publish(g.refreshProbe(awake(0)))
      let delayed = GateTime(
        boot: boot, continuous: 10_099_900_000,
        uptimeBefore: 10_099_800_000, uptimeAfter: 10_100_600_000)!
      // Secure input on at +99.95 until +180. Old live read is off.
      if retry {
        g.noteClockRetry(live(secure: true), clockFailedAt: 10_100_000_000)
      } else {
        board.publish(g.decide(live(secure: true), clockFailedAt: 10_100_000_000))
      }
      board.publish(g.decide(live(), at: delayed))
      let held = HeldSample(
        .input, takenAt: awake(150).host, in: boot,
        admittedBy: board.decision(for: .input) { awake(151) })
      for ms: UInt64 in [200, 400, 460] { board.publish(g.refreshProbe(awake(ms))) }
      #expect(held?.verdict(under: board.decision(for: .input) { awake(461) }) != .keep)
    }
  }

  @Test func earlyAndLateError() {
    for delta: Int64 in [-400_000, 400_000] {
      var g = GateReadings()
      let mid = 8_000_000_000 + delta
      let initial = GateTime(
        boot: boot, continuous: 10_000_000_000, uptimeBefore: UInt64(mid - 500_000),
        uptimeAfter: UInt64(mid + 500_000))!
      _ = g.refreshProbe(initial)
      let d = g.decide(live(), clockFailedAt: UInt64(t(1100).nanoseconds))
      let error = d.host!.nanoseconds - t(1100, 1000).host.nanoseconds
      // Late by the second the Mac slept, give or take half the span of the uptime reads.
      #expect(error == 1_000_000_000 + delta)
    }
  }

  @Test func faultAfterRecovery() throws {
    var g = GateReadings()
    var tracker = CaptureGapTracker()
    _ = tracker.apply(g.refreshProbe(t(0)), date: wall(0))
    let sleep = 120_000
    _ = tracker.apply(
      g.decide(live(secure: true), clockFailedAt: UInt64(t(sleep + 100).nanoseconds)),
      date: wall(sleep + 100))
    for ms in stride(from: 200, through: 10_000, by: 200) {
      _ = tracker.apply(g.refreshProbe(t(sleep + ms, sleep)), date: wall(sleep + ms))
    }
    let stamp = t(sleep + 10_050, sleep)
    let f = g.startFocusRead(frontmostApp: live().frontmostApp, at: stamp)
    g.finishFocusRead(f, .unreadable)
    let bad = g.decide(live(), at: stamp)
    #expect(bad.answer.shared == .captureFault)
    _ = tracker.apply(bad, date: wall(sleep + 10_050))
    let end = t(sleep + 10_150, sleep)
    let gaps = tracker.apply(g.refreshProbe(end), date: wall(sleep + 10_150))
    let fault = try #require(gaps.first { $0.stream == .gaze && $0.reason == .captureFault })
    #expect(fault.start.monotonic == stamp.host)
    #expect(fault.end.monotonic == end.host)
    #expect(fault.start.date == wall(sleep + 10_050))
    #expect(fault.end.date == wall(sleep + 10_150))
  }

  @Test func lapseAfterAClampedRecovery() throws {
    var g = GateReadings()
    var tr = CaptureGapTracker()
    _ = tr.apply(g.refreshProbe(t(0)), date: wall(0))
    _ = tr.apply(g.decide(live(), clockFailedAt: UInt64(t(1100).nanoseconds)), date: wall(1100))
    _ = tr.apply(g.refreshProbe(t(1200, 1000)), date: wall(1200))
    let d = g.refreshProbe(t(1700, 1000))
    let gaps = tr.apply(d, date: wall(1700))
    #expect(gaps.count == 4)
    #expect(gaps.allSatisfy { $0.reason == .unconfirmed })
    #expect(
      gaps.allSatisfy { $0.start.monotonic == t(500).host && $0.end.monotonic == t(700).host })
    #expect(tr.apply(d, date: wall(1700)).isEmpty)
  }

  @Test func recoveryAfterFailedClock() {
    for retry in [true, false] {
      var g = GateReadings()
      _ = g.refreshProbe(t(0))
      g.note(.locked, at: t(10))
      if retry {
        g.noteClockRetry(live(), clockFailedAt: UInt64(t(200).nanoseconds))
      } else {
        _ = g.decide(live(), clockFailedAt: UInt64(t(200).nanoseconds))
      }
      g.note(.unlocked, at: t(201))
      #expect(g.refreshProbe(t(210)).answer.allowsAll)
    }
  }
}
