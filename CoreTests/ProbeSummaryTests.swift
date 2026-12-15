import Testing

@testable import Core

/// Builds a probe log line by line. Each line comes some milliseconds after the last one, and
/// time asleep moves only the continuous clock, as on a Mac.
private struct SyntheticLog {
  private var uptime: Int64 = 7_000_000_000
  private var continuous: Int64 = 9_000_000_000
  private var lines: [String] = []

  mutating func add(_ text: String, after milliseconds: Int64 = 0, asleep: Int64 = 0) {
    uptime += milliseconds * 1_000_000
    continuous += (milliseconds + asleep) * 1_000_000
    lines.append("\(uptime) \(continuous) \(text)")
  }

  /// Appends a line whose clocks read `milliseconds` before the last line's, as when a process
  /// takes its time and then writes after another process.
  mutating func addLate(_ text: String, takenBefore milliseconds: Int64) {
    let earlier = milliseconds * 1_000_000
    lines.append("\(uptime - earlier) \(continuous - earlier) \(text)")
  }

  var summary: ProbeSummary { ProbeSummary(log: lines.joined(separator: "\n") + "\n") }
}

private let granted = "granted granted granted granted"

struct ProbeSummaryTests {
  @Test func tickGapsAreCountedWithinEachPhase() {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase ticksIdle")
    for gap: Int64 in [0, 100, 250, 350, 100] { log.add("tick \(granted) 0 1", after: gap) }
    log.add("phase ticksActivity", after: 5000)
    for gap: Int64 in [100, 100] { log.add("tick \(granted) 0 1", after: gap) }

    let summary = log.summary
    #expect(
      summary.ticks["ticksIdle"]
        == .init(count: 5, longestGap: 350_000_000, over200ms: 2, over300ms: 1))
    #expect(
      summary.ticks["ticksActivity"]
        == .init(count: 2, longestGap: 100_000_000, over200ms: 0, over300ms: 0))
    #expect(
      summary.lines.contains(
        "ticks, ticksIdle: 5, longest gap 350.000 ms, 2 over 200 ms, 1 over 300 ms"))
  }

  @Test func aProbeStartedAgainDoesNotCountTheTimeItWasGone() {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase watch")
    log.add("tick \(granted) 0 1", after: 100)
    log.add("start watch", after: 60_000)
    log.add("phase watch")
    log.add("tick \(granted) 0 1", after: 100)

    let summary = log.summary
    #expect(summary.ticks["watch"]?.count == 2)
    #expect(summary.ticks["watch"]?.longestGap == 0)
    #expect(summary.windows.map(\.mark) == ["watch", "watch"])
  }

  @Test func sleepCountsOnTheTimelineButNotAsATickGap() {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase watch")
    log.add("tick \(granted) 0 1")
    log.add("notice willSleep", after: 50)
    log.add("tick \(granted) 0 1", after: 50, asleep: 1_200_000)
    log.add("notice didWake", after: 10)

    let summary = log.summary
    #expect(summary.ticks["watch"]?.longestGap == 100_000_000)
    let texts = summary.timeline.map(\.text)
    #expect(texts.contains("slept 1200.0 s"))
    #expect(texts.firstIndex(of: "notice willSleep")! < texts.firstIndex(of: "slept 1200.0 s")!)
    #expect(summary.timeline.last?.at == 1_200_110_000_000)
  }

  @Test func clockSpansArePerPhase() {
    var log = SyntheticLog()
    log.add("phase clockIdle")
    for span in [500_000, 1_500_000, 900_000] { log.add("span \(span)", after: 1) }
    log.add("phase clockLoad")
    log.add("span 2000000", after: 1)

    let summary = log.summary
    #expect(summary.spans["clockIdle"] == .init(count: 3, over1ms: 1, longest: 1_500_000))
    #expect(summary.spans["clockLoad"] == .init(count: 1, over1ms: 1, longest: 2_000_000))
    #expect(summary.lines.contains("clock spans, clockIdle: 1 of 3 over 1 ms, longest 1.500 ms"))
  }

  @Test func sessionReadsGiveTheMedianAndTheWorst() {
    var log = SyntheticLog()
    log.add("phase sessionReads")
    for read in [50_000, 10_000, 900_000, 30_000, 70_000] { log.add("read \(read)", after: 10) }

    let summary = log.summary
    #expect(summary.reads.count == 5)
    #expect(
      summary.lines.contains("session reads on the main actor: 5, median 0.050 ms, worst 0.900 ms"))
    #expect(SyntheticLog().summary.lines.contains("session reads on the main actor: none"))
  }

  /// The reviewer logged 500 reads of 10,000 ns and 500 of 90,000 ns and got a median of 0.090 ms.
  @Test func anEvenCountTakesTheMedianHalfwayBetweenTheMiddleTwo() {
    var log = SyntheticLog()
    log.add("phase sessionReads")
    for read in [10_000, 90_000] {
      for _ in 0..<500 { log.add("read \(read)", after: 10) }
    }
    #expect(
      log.summary.lines.contains(
        "session reads on the main actor: 1000, median 0.050 ms, worst 0.090 ms"))
  }

  @Test func eachMarkOpensAWindowUntilTheNextMark() {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase watch")
    log.add("tick \(granted) 0 1")
    for _ in 0..<3 { log.add("deliver camera", after: 100) }
    log.add("mark revoke-camera", after: 1000)
    log.add("deliver camera", after: 1000)
    log.add("tick denied granted granted granted 0 1", after: 1000)
    log.add("tick denied granted granted granted 0 1", after: 100)
    log.add("deliver screenRecording", after: 900)
    log.add("failure inputMonitoring systemError 1", after: 1000)
    log.add("mark revoke-screenRecording", after: 1000)

    let windows = log.summary.windows
    #expect(windows.map(\.mark) == ["watch", "revoke-camera", "revoke-screenRecording"])
    #expect(windows[0].deliveries == [.camera: 3])
    #expect(windows[0].statusChange.isEmpty)
    #expect(windows[1].deliveries == [.camera: 1, .screenRecording: 1])
    #expect(windows[1].lastDelivery == [.camera: 1_000_000_000, .screenRecording: 3_000_000_000])
    #expect(windows[1].failures == [.inputMonitoring: 1])
    #expect(windows[1].statusChange == [.camera: .init(after: 2_000_000_000, state: .denied)])
    #expect(windows[2].deliveries.isEmpty)
    #expect(
      log.summary.lines.contains(
        "  camera: 1 deliveries, last 1.0 s after, 0 failures, status reads denied after 2.0 s"))
  }

  /// The reviewer spent 15 seconds in System Settings before turning Camera off, and the
  /// deliveries of those seconds counted toward the revocation.
  @Test func whatArrivesBeforeTheConfirmationCountsApart() {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase watch")
    log.add("tick \(granted) 0 1")
    log.add("deliver camera", after: 100)
    log.add("mark revoke-camera", after: 1000)
    for _ in 0..<15 { log.add("deliver camera", after: 1000) }
    log.add("tick denied granted granted granted 0 1", after: 100)
    log.add("confirm revoke-camera", after: 900)
    log.add("deliver camera", after: 400)

    let summary = log.summary
    let windows = summary.windows
    #expect(windows.map(\.mark) == ["watch", "revoke-camera"])
    #expect(windows[0].deliveries == [.camera: 1])
    #expect(windows[1].confirmed == 16_000_000_000)
    #expect(windows[1].deliveriesBeforeConfirmation == [.camera: 15])
    #expect(windows[1].deliveries == [.camera: 1])
    #expect(windows[1].lastDelivery == [.camera: 400_000_000])
    #expect(windows[1].statusChange == [.camera: .init(after: 15_100_000_000, state: .denied)])
    #expect(summary.lines.contains("after revoke-camera at 1.1 s, confirmed 16.0 s later:"))
    #expect(
      summary.lines.contains(
        "  camera: 1 deliveries, last 0.4 s after the confirmation, 0 failures, status reads "
          + "denied after 15.1 s, 15 deliveries and 0 failures before the confirmation"))
    #expect(summary.timeline.map(\.text).contains("confirm revoke-camera"))
  }

  /// The reviewer's delivery taken at 300 ms was appended after a mark taken at 500 ms, and the
  /// summary put it 0.2 seconds before the revocation in the revocation's window.
  @Test func recordsCountInTheOrderOfTheirClocks() {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase watch")
    log.add("mark revoke-camera", after: 500)
    log.addLate("deliver camera", takenBefore: 200)

    let windows = log.summary.windows
    #expect(windows[0].deliveries == [.camera: 1])
    #expect(windows[0].lastDelivery == [.camera: 300_000_000])
    #expect(windows[1].deliveries.isEmpty)
  }

  @Test func recordsWithEqualClocksKeepTheirOrderInTheFile() {
    var first = SyntheticLog()
    first.add("phase watch")
    first.add("mark lock", after: 100)
    first.add("deliver camera")
    #expect(first.summary.windows.map(\.deliveries) == [[:], [.camera: 1]])
    var second = SyntheticLog()
    second.add("phase watch")
    second.add("deliver camera", after: 100)
    second.add("mark lock")
    #expect(second.summary.windows.map(\.deliveries) == [[.camera: 1], [:]])
  }

  /// The reviewer logged a granted status, marked a revocation, restarted the probe and read a
  /// denied status. The summary showed no change for the killed process and a change in the new
  /// one.
  @Test(arguments: ["watch", "full"])
  func aRestartedProbeStartsWithoutBaselines(mode: String) {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase watch")
    log.add("tick \(granted) 0 1")
    log.add("mark revoke-camera", after: 100)
    log.add("start \(mode)", after: 5000)
    if mode == "full" {
      log.add("phase ticksIdle")
      log.add("tick denied granted granted granted 1 1", after: 100)
    }
    log.add("phase watch")
    log.add("tick denied granted granted granted 1 1", after: 100)

    let summary = log.summary
    #expect(summary.windows.map(\.mark) == ["watch", "revoke-camera", "watch"])
    #expect(summary.windows.map(\.statusChange) == [[:], [:], [:]])
    #expect(summary.windows[1].statusReads == 0)
    #expect(
      summary.lines.contains(
        "  camera: 0 deliveries, 0 failures, status not read after the mark"))
    #expect(
      summary.lines.contains(
        "  camera: 0 deliveries, 0 failures, status not read before the mark"))
    let texts = summary.timeline.map(\.text)
    #expect(texts.filter { $0 == "lock key reads 0" || $0 == "lock key reads 1" }.count == 2)
    #expect(texts.filter { $0.hasPrefix("console key") }.count == 2)
  }

  /// The reviewer logged a granted tick, a revocation mark, a granted tick, the confirmation, a
  /// restart and a denied tick, and the revocation's status read as unchanged.
  @Test(arguments: [false, true])
  func aStatusNotReadAfterTheConfirmationIsNotUnchanged(newWatch: Bool) {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase watch")
    log.add("tick \(granted) 0 1")
    log.add("mark revoke-camera", after: 100)
    log.add("tick \(granted) 0 1", after: 100)
    log.add("confirm revoke-camera", after: 100)
    log.add("start watch", after: 5000)
    if newWatch { log.add("phase watch") }
    log.add("tick denied granted granted granted 0 1", after: 100)

    let summary = log.summary
    #expect(summary.windows[1].statusReadsBeforeConfirmation == 1)
    #expect(summary.windows[1].statusReads == 0)
    #expect(
      summary.lines.contains(
        "  camera: 0 deliveries, 0 failures, status not read after the confirmation, "
          + "0 deliveries and 0 failures before the confirmation"))
  }

  @Test func aStatusReadAfterTheConfirmationCanBeUnchanged() {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase watch")
    log.add("tick \(granted) 0 1")
    log.add("mark revoke-camera", after: 100)
    log.add("confirm revoke-camera", after: 100)
    log.add("tick \(granted) 0 1", after: 100)

    let summary = log.summary
    #expect(summary.windows[1].statusReadsBeforeConfirmation == 0)
    #expect(summary.windows[1].statusReads == 1)
    #expect(
      summary.lines.contains(
        "  camera: 0 deliveries, 0 failures, status unchanged, "
          + "0 deliveries and 0 failures before the confirmation"))
  }

  /// The reviewer's unterminated `2 2 span 1234` counted as a sample with no unreadable line.
  @Test func onlyLinesEndingInANewlineCount() {
    let unterminated = ProbeSummary(log: "1 1 phase clockIdle\n2 2 span 1234")
    #expect(unterminated.spans["clockIdle"] == nil)
    #expect(unterminated.unreadable == 1)
    let repaired = ProbeSummary(log: "1 1 phase clockIdle\n2 2 span 12 torn\n3 3 start watch\n")
    #expect(repaired.spans["clockIdle"] == nil)
    #expect(repaired.unreadable == 1)
    #expect(repaired.timeline.map(\.text) == ["phase clockIdle", "start watch"])
  }

  /// The reviewer appended a mark after an unfinished `2 2 failure accessibility
  /// permissionMissing`, and the repaired line counted as a failure with no unreadable line.
  @Test func aRepairedLineIsUnreadableWhateverItReadsAs() {
    let summary = ProbeSummary(
      log: """
        1 1 start watch
        1 1 phase watch
        2 2 failure accessibility permissionMissing torn
        3 3 mark lock

        """)
    #expect(summary.windows.map(\.failures) == [[:], [:]])
    #expect(summary.unreadable == 1)
  }

  /// The reviewer logged start, watch, a revocation and its confirmation at continuous times 10
  /// to 13, then the start, watch and camera delivery of a new boot at 1, 2 and 14. The delivery
  /// entered the revocation's window.
  @Test func aNewBootCountsAfterItsStartLine() {
    let summary = ProbeSummary(
      log: """
        10 10 start full
        11 11 phase watch
        12 12 mark revoke-camera
        13 13 confirm revoke-camera
        1 1 start watch
        2 2 phase watch
        14 14 deliver camera

        """)
    #expect(summary.windows.map(\.mark) == ["watch", "revoke-camera", "watch"])
    #expect(summary.windows.map(\.deliveries) == [[:], [:], [.camera: 1]])
    // The new boot's clock reads less than the old one's, so its times count from its start.
    #expect(summary.timeline.map(\.at) == [0, 1, 2, 3, 0, 0, 1])
    #expect(
      summary.timeline[4].text == "the continuous clock went back, times count from the next line")
  }

  /// Two reads of 4,611,686,018,427,387,904 ns stopped the summary with an overflow.
  @Test func theMedianOfTwoLongReadsDoesNotOverflow() {
    let read = Int64(1) << 62
    let summary = ProbeSummary(log: "1 1 phase sessionReads\n2 2 read \(read)\n3 3 read \(read)\n")
    let time = ProbeSummary.milliseconds(read)
    #expect(
      summary.lines.contains("session reads on the main actor: 2, median \(time), worst \(time)"))
  }

  /// Clocks this far apart stopped the summary with an overflow when it subtracted them.
  @Test func clocksOutsideTheirRangeAreUnreadable() {
    let summary = ProbeSummary(
      log: "\(Int64.min) \(Int64.min) start full\n\(Int64.max) \(Int64.max) end\n-1 0 end\n")
    #expect(summary.unreadable == 3)
    #expect(summary.timeline.isEmpty)
  }

  @Test func anAbsentLockKeyIsNotAFalseOne() {
    var log = SyntheticLog()
    log.add("phase watch")
    log.add("tick \(granted) absent 1")
    log.add("tick \(granted) 0 1", after: 100)
    log.add("tick \(granted) maybe 1", after: 100)

    let summary = log.summary
    #expect(
      summary.timeline.map(\.text).filter { $0.hasPrefix("lock key") } == [
        "lock key reads absent", "lock key reads 0",
      ])
    #expect(summary.unreadable == 1)
  }

  @Test func aWindowOpenedBeforeAnyStatusRecordsNoChange() {
    var log = SyntheticLog()
    log.add("start watch")
    log.add("phase watch")
    log.add("tick denied granted granted granted 0 1", after: 100)

    #expect(log.summary.windows[0].statusChange.isEmpty)
  }

  @Test func theTimelineHoldsSessionKeysNoticesAndStatusChanges() {
    var log = SyntheticLog()
    log.add("start full")
    log.add("phase watch")
    log.add("tick \(granted) 0 1")
    log.add("mark lock", after: 100)
    log.add("notice locked", after: 400)
    log.add("tick \(granted) 1 1", after: 100)
    log.add("notice unlocked", after: 9000)
    log.add("tick \(granted) 0 1", after: 100)
    log.add("tick \(granted) - -", after: 100)
    log.add("skip camera")
    log.add("end", after: 100)

    let texts = log.summary.timeline.map(\.text)
    #expect(
      texts == [
        "start full", "phase watch", "camera status reads granted",
        "screenRecording status reads granted", "accessibility status reads granted",
        "inputMonitoring status reads granted", "lock key reads 0", "console key reads 1",
        "mark lock", "notice locked", "lock key reads 1", "notice unlocked", "lock key reads 0",
        "lock key reads -", "console key reads -", "skip camera", "end",
      ])
    #expect(log.summary.timeline.first { $0.text == "notice locked" }?.at == 500_000_000)
    #expect(log.summary.lines.contains("  0.5 s  notice locked"))
  }

  @Test func linesThatDoNotFitAreCounted() {
    let log = """
      garbage
      x 2 start full
      1 2 tick granted
      1 2 deliver camera
      1 2 phase watch
      1 2 deliver nope
      1 2 tick granted granted granted maybe 1 1
      1 2 span long
      1 2 wobble

      """
    let summary = ProbeSummary(log: log)
    #expect(summary.unreadable == 8)
    #expect(summary.lines.last == "unreadable lines: 8")
  }
}

struct ProbeLaunchModeTests {
  @Test func probeMarkAndSummarizeTakeTheirOptions() {
    #expect(
      LaunchMode(arguments: ["--probe", "/p.log"]) == .probe(log: "/p.log", watchOnly: false))
    #expect(
      LaunchMode(arguments: ["--probe", "/p.log", "--watch-only"])
        == .probe(log: "/p.log", watchOnly: true))
    #expect(
      LaunchMode(arguments: ["--mark", "/p.log", "--name", "revoke-camera"])
        == .mark(log: "/p.log", name: "revoke-camera", confirmed: false))
    #expect(
      LaunchMode(arguments: ["--mark", "/p.log", "--confirmed", "--name", "revoke-camera"])
        == .mark(log: "/p.log", name: "revoke-camera", confirmed: true))
    #expect(LaunchMode(arguments: ["--summarize", "/p.log"]) == .summarize(log: "/p.log"))
  }

  @Test(arguments: [
    ["--probe"], ["--probe", "/p.log", "--watch-only", "--watch-only"], ["--mark", "/p.log"],
    ["--mark", "/p.log", "--name", ""], ["--mark", "/p.log", "--name", "two words"],
    ["--mark", "/p.log", "--name", "café"], ["--mark", "/p.log", "--name", "torn"],
    ["--mark", "/p.log", "--name", "lock", "--confirmed", "--confirmed"], ["--summarize"],
    ["--summarize", "/p.log", "--x"],
  ])
  func badProbeArgumentsAreRefused(arguments: [String]) {
    #expect(LaunchMode(arguments: arguments) == nil)
  }
}

struct ProbeLineTests {
  /// The tick took its time after four status reads and a session read, so a slow read moved it.
  @Test func aTickTakesItsTimeBeforeItsReads() {
    var now: Int64 = 1_000
    let line = ProbeLine.tick(
      clocks: { (now, now + 5) },
      states: {
        now += 50_000_000
        return [.granted, .denied, .notAsked, .granted]
      },
      keys: {
        now += 50_000_000
        return (nil, true)
      })
    #expect(line == "1000 1005 tick granted denied notAsked granted absent 1\n")
    #expect(ProbeLine.tick(clocks: { (1, 2) }, states: { [] }, keys: { nil }).hasSuffix("- -\n"))
  }
}

struct ProbeFolderTests {
  /// The reviewer's `--mark "/tmp/heyo review.…" --name lock` wrote outside `.local/probe/`.
  @Test(arguments: ["/tmp/heyo review.log", "/r/.local/verify/p.log", "/r/.local/probe"])
  func aLogOutsideTheProbeFolderHasNoCheckout(path: String) {
    #expect(LocalFolder.probe.checkout(holding: path) == nil)
  }

  @Test func aLogInTheProbeFolderNamesItsCheckout() {
    #expect(LocalFolder.probe.checkout(holding: "/r/.local/probe/20261215.log") == "/r")
    #expect(LocalFolder.verify.checkout(holding: "/r/.local/probe/20261215.log") == nil)
  }
}
