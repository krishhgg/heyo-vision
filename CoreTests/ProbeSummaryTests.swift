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
        == .mark(log: "/p.log", name: "revoke-camera"))
    #expect(LaunchMode(arguments: ["--summarize", "/p.log"]) == .summarize(log: "/p.log"))
  }

  @Test(arguments: [
    ["--probe"], ["--probe", "/p.log", "--watch-only", "--watch-only"], ["--mark", "/p.log"],
    ["--mark", "/p.log", "--name", ""], ["--mark", "/p.log", "--name", "two words"],
    ["--mark", "/p.log", "--name", "café"], ["--summarize"], ["--summarize", "/p.log", "--x"],
  ])
  func badProbeArgumentsAreRefused(arguments: [String]) {
    #expect(LaunchMode(arguments: arguments) == nil)
  }
}
