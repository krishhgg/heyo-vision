import Foundation

/// Summarizes a probe log. Each line holds the uptime and continuous clocks in nanoseconds, then a
/// kind and its fields, as the probe mode writes them. The uptime clock stops while the Mac
/// sleeps, and the continuous clock does not. Only lines that end in a newline, do not end in
/// `ProbeLine.repair` and have clocks in `ProbeLine.clocks` count. The summary splits them at each
/// `start` line, because a new process may run in a new boot whose clocks begin again. It then
/// orders each part by the continuous clock before it reads it, because two processes append to
/// the log and one can take its time before the other but write after it. Lines with equal
/// continuous times keep their order in the file.
public struct ProbeSummary: Sendable {
  public struct Ticks: Equatable, Sendable {
    public var count = 0
    /// The longest gap between two ticks of one phase in one process, on the uptime clock, so
    /// time asleep does not count.
    public var longestGap: Int64 = 0
    public var over200ms = 0
    public var over300ms = 0
  }

  public struct Spans: Equatable, Sendable {
    public var count = 0
    public var over1ms = 0
    public var longest: Int64 = 0
  }

  public struct StatusChange: Equatable, Sendable {
    /// Nanoseconds from the mark, on the continuous clock.
    public var after: Int64
    public var state: PermissionState
  }

  /// What arrived from each capability after one of the person's marks, until the next mark. The
  /// watch phase opens the first window. A step that changes a setting marks its start before the
  /// person acts and is confirmed after, and what arrived between the two counts in this window
  /// only as before the confirmation.
  public struct Window: Equatable, Sendable {
    public var mark: String
    /// Nanoseconds on the continuous clock since the log's first line, or since the newest
    /// `start` line whose clock read less than the line before it, as after a reboot.
    public var start: Int64
    /// Nanoseconds from the mark to the person's confirmation, when there was one.
    public var confirmed: Int64?
    public var deliveries: [Permission: Int] = [:]
    /// Nanoseconds from the confirmation, or from the mark without one, to the last delivery.
    public var lastDelivery: [Permission: Int64] = [:]
    public var failures: [Permission: Int] = [:]
    /// Deliveries and failures between the mark and the confirmation.
    public var deliveriesBeforeConfirmation: [Permission: Int] = [:]
    public var failuresBeforeConfirmation: [Permission: Int] = [:]
    /// The first status that differs from the one read before the mark, timed from the mark. A
    /// window opened before any status of this process was read records none.
    public var statusChange: [Permission: StatusChange] = [:]
    /// How many times this process read the statuses after the confirmation, or after the mark
    /// without one.
    public var statusReads = 0
    /// How many times this process read the statuses between the mark and the confirmation.
    public var statusReadsBeforeConfirmation = 0
    fileprivate var statesAtMark: [Permission: PermissionState] = [:]
    /// The probe process the window belongs to. A later process's reads do not count in it.
    fileprivate var process = 0
  }

  /// Ticks by phase: `ticksIdle`, `ticksActivity` and `watch`.
  public private(set) var ticks: [String: Ticks] = [:]
  /// Clock sample spans by phase: `clockIdle` and `clockLoad`.
  public private(set) var spans: [String: Spans] = [:]
  /// The cost of each session dictionary read, in nanoseconds, in log order.
  public private(set) var reads: [Int64] = []
  public private(set) var windows: [Window] = []
  /// Notices, marks, phases, status and session key changes and sleep, with a description, as
  /// nanoseconds on the continuous clock since the log's first line. A `start` line whose clock
  /// read less than the line before it, as after a reboot, adds an entry that says so, and the
  /// times after it count from that line.
  public private(set) var timeline: [(at: Int64, text: String)] = []
  public private(set) var unreadable = 0

  public init(log: String) {
    var records: [(uptime: Int64, continuous: Int64, fields: [String], index: Int)] = []
    var lines = log.split(separator: "\n", omittingEmptySubsequences: false)
    // The last piece has no newline after it, so it is not a record. A probe that quit while it
    // wrote can leave one.
    if let tail = lines.popLast(), !tail.isEmpty { unreadable += 1 }
    for (index, line) in lines.enumerated() where !line.isEmpty {
      let parts = line.split(separator: " ").map(String.init)
      // A line that ends in the repair word was left unfinished, whatever it now reads as.
      guard parts.count >= 3, parts.last != ProbeLine.repair, let uptime = Int64(parts[0]),
        let continuous = Int64(parts[1]), ProbeLine.clocks.contains(uptime),
        ProbeLine.clocks.contains(continuous)
      else {
        unreadable += 1
        continue
      }
      records.append((uptime, continuous, Array(parts.dropFirst(2)), index))
    }
    var processes: [[(uptime: Int64, continuous: Int64, fields: [String], index: Int)]] = [[]]
    for record in records {
      if record.fields[0] == "start" { processes.append([]) }
      processes[processes.count - 1].append(record)
    }
    records = processes.flatMap {
      $0.sorted { ($0.continuous, $0.index) < ($1.continuous, $1.index) }
    }
    var origin = records.first?.continuous ?? 0
    var before = origin
    var phase = ""
    var process = 0
    var lastTick: (uptime: Int64, continuous: Int64)?
    var states: [Permission: PermissionState] = [:]
    var keys: [String] = ["", ""]
    for (uptime, continuous, parts, _) in records {
      let kind = parts[0]
      if kind == "start", continuous < before {
        // The clock of a new boot begins again, so the times after it count from this line.
        origin = continuous
        timeline.append((0, "the continuous clock went back, times count from the next line"))
      }
      before = continuous
      let at = continuous - origin
      let fields = Array(parts.dropFirst())
      switch (kind, fields.count) {
      case ("start", 1), ("phase", 1):
        phase = kind == "phase" ? fields[0] : ""
        lastTick = nil
        if kind == "start" {
          // A new process has read nothing yet, so its first reads are not changes.
          process += 1
          states = [:]
          keys = ["", ""]
        }
        timeline.append((at, "\(kind) \(fields[0])"))
        if phase == "watch" {
          windows.append(
            Window(mark: "watch", start: at, statesAtMark: states, process: process))
        }
      case ("mark", 1):
        windows.append(Window(mark: fields[0], start: at, statesAtMark: states, process: process))
        timeline.append((at, "mark \(fields[0])"))
      case ("confirm", 1):
        timeline.append((at, "confirm \(fields[0])"))
        if let last = windows.indices.last, windows[last].mark == fields[0],
          windows[last].confirmed == nil
        {
          windows[last].confirm(after: at - windows[last].start)
        }
      case ("notice", 1), ("skip", 1), ("end", 0):
        timeline.append((at, ([kind] + fields).joined(separator: " ")))
      case ("span", 1) where Int64(fields[0]) != nil:
        spans[phase, default: Spans()].add(Int64(fields[0])!)
      case ("read", 1) where Int64(fields[0]) != nil:
        reads.append(Int64(fields[0])!)
      case ("deliver", 1), ("failure", 3):
        guard let permission = Permission(rawValue: fields[0]), let last = windows.indices.last
        else {
          unreadable += 1
          continue
        }
        let since = at - windows[last].start - (windows[last].confirmed ?? 0)
        if kind == "deliver" {
          windows[last].deliveries[permission, default: 0] += 1
          windows[last].lastDelivery[permission] = since
        } else {
          windows[last].failures[permission, default: 0] += 1
        }
      case ("tick", 6):
        let read = fields.prefix(4).compactMap(PermissionState.init(rawValue:))
        guard read.count == 4, fields[4...].allSatisfy(["1", "0", "absent", "-"].contains) else {
          unreadable += 1
          continue
        }
        ticks[phase, default: Ticks()].count += 1
        if let last = lastTick {
          let gap = uptime - last.uptime
          ticks[phase]?.add(gap: gap)
          let slept = continuous - last.continuous - gap
          if slept > 1_000_000_000 { timeline.append((at, "slept \(Self.seconds(slept))")) }
        }
        lastTick = (uptime, continuous)
        let window = windows.indices.last.flatMap { windows[$0].process == process ? $0 : nil }
        if let window { windows[window].statusReads += 1 }
        for (permission, state) in zip(Permission.allCases, read) where states[permission] != state
        {
          states[permission] = state
          timeline.append((at, "\(permission.rawValue) status reads \(state.rawValue)"))
          if let window, windows[window].statusChange[permission] == nil,
            let before = windows[window].statesAtMark[permission], before != state
          {
            windows[window].statusChange[permission] = StatusChange(
              after: at - windows[window].start, state: state)
          }
        }
        for (index, name) in ["lock key", "console key"].enumerated()
        where keys[index] != fields[4 + index] {
          keys[index] = fields[4 + index]
          timeline.append((at, "\(name) reads \(fields[4 + index])"))
        }
      default:
        unreadable += 1
      }
    }
  }

  /// The summary as lines of text, for the probe script.
  public var lines: [String] {
    var out: [String] = []
    for phase in ["clockIdle", "clockLoad"] {
      let spans = spans[phase] ?? Spans()
      out.append(
        "clock spans, \(phase): \(spans.over1ms) of \(spans.count) over 1 ms, longest "
          + Self.milliseconds(spans.longest))
    }
    let sorted = reads.sorted()
    if let worst = sorted.last {
      // An even count has two middle reads, and the median lies halfway between them.
      let middle = sorted.count / 2
      // The sum is taken in 128 bits, so two long reads cannot overflow it.
      let median =
        sorted.count.isMultiple(of: 2)
        ? Int64((Int128(sorted[middle - 1]) + Int128(sorted[middle])) / 2) : sorted[middle]
      out.append(
        "session reads on the main actor: \(sorted.count), median "
          + "\(Self.milliseconds(median)), worst \(Self.milliseconds(worst))")
    } else {
      out.append("session reads on the main actor: none")
    }
    for phase in ["ticksIdle", "ticksActivity", "watch"] {
      let ticks = ticks[phase] ?? Ticks()
      out.append(
        "ticks, \(phase): \(ticks.count), longest gap \(Self.milliseconds(ticks.longestGap)), "
          + "\(ticks.over200ms) over 200 ms, \(ticks.over300ms) over 300 ms")
    }
    for window in windows {
      let confirmed = window.confirmed.map { ", confirmed \(Self.seconds($0)) later" } ?? ""
      out.append("after \(window.mark) at \(Self.seconds(window.start))\(confirmed):")
      let from = window.confirmed == nil ? "after" : "after the confirmation"
      for permission in Permission.allCases {
        let count = window.deliveries[permission] ?? 0
        let last =
          window.lastDelivery[permission].map { ", last \(Self.seconds($0)) \(from)" } ?? ""
        var line =
          "  \(permission.rawValue): \(count) deliveries\(last), "
          + "\(window.failures[permission] ?? 0) failures, \(window.status(of: permission))"
        if window.confirmed != nil {
          line +=
            ", \(window.deliveriesBeforeConfirmation[permission] ?? 0) deliveries and "
            + "\(window.failuresBeforeConfirmation[permission] ?? 0) failures before the confirmation"
        }
        out.append(line)
      }
    }
    out.append("timeline:")
    out += timeline.map { "  \(Self.seconds($0.at))  \($0.text)" }
    out.append("unreadable lines: \(unreadable)")
    return out
  }

  static func milliseconds(_ nanoseconds: Int64) -> String {
    String(format: "%.3f ms", Double(nanoseconds) / 1e6)
  }

  static func seconds(_ nanoseconds: Int64) -> String {
    String(format: "%.1f s", Double(nanoseconds) / 1e9)
  }
}

extension ProbeSummary.Window {
  /// Moves what arrived so far, and the status reads so far, to the counts before the
  /// confirmation, which came `nanoseconds` after the mark.
  fileprivate mutating func confirm(after nanoseconds: Int64) {
    confirmed = nanoseconds
    deliveriesBeforeConfirmation = deliveries
    failuresBeforeConfirmation = failures
    statusReadsBeforeConfirmation = statusReads
    deliveries = [:]
    failures = [:]
    lastDelivery = [:]
    statusReads = 0
  }

  /// Status reads before and after confirmation count separately. The summary reports the first
  /// observed change, then gives priority to a missing baseline over a missing subsequent read
  /// when it has no change to report.
  fileprivate func status(of permission: Permission) -> String {
    if let change = statusChange[permission] {
      return "status reads \(change.state.rawValue) after \(ProbeSummary.seconds(change.after))"
    }
    if statesAtMark[permission] == nil { return "status not read before the mark" }
    guard statusReads > 0 else {
      return "status not read after the \(confirmed == nil ? "mark" : "confirmation")"
    }
    return "status unchanged"
  }
}

extension ProbeSummary.Ticks {
  fileprivate mutating func add(gap: Int64) {
    longestGap = max(longestGap, gap)
    if gap > 200_000_000 { over200ms += 1 }
    if gap > 300_000_000 { over300ms += 1 }
  }
}

extension ProbeSummary.Spans {
  fileprivate mutating func add(_ span: Int64) {
    count += 1
    longest = max(longest, span)
    if span > 1_000_000 { over1ms += 1 }
  }
}

/// The lines the probe mode writes. Each holds the uptime and continuous clocks in nanoseconds,
/// then its text, and ends in a newline.
public enum ProbeLine {
  /// The word that ends a line an earlier writer left without a newline. No other line ends in
  /// it, so a mark may not take it as a name.
  public static let repair = "torn"

  /// The clock times a line may hold, from zero to about 146 years in nanoseconds, so that one
  /// time minus another cannot overflow.
  public static let clocks: Range<Int64> = 0..<(1 << 62)

  public static func line(uptime: Int64, continuous: Int64, _ text: String) -> String {
    "\(uptime) \(continuous) \(text)\n"
  }

  /// A tick with the four states in the order of `Permission.allCases` and the session's lock and
  /// console keys. The clocks are read first, so a slow status or session read cannot move the
  /// tick's time. A key reads `1`, `0`, or `absent` when the session dictionary lacks it. Both read
  /// `-` when there is no session.
  public static func tick(
    clocks: () -> (uptime: Int64, continuous: Int64), states: () -> [PermissionState],
    keys: () -> (locked: Bool?, onConsole: Bool?)?
  ) -> String {
    let now = clocks()
    let read = states().map(\.rawValue).joined(separator: " ")
    let flags = keys().map { [$0.locked, $0.onConsole] }.map { session in
      session.map { $0.map { $0 ? "1" : "0" } ?? "absent" }
    }
    let text = "tick \(read) \((flags ?? ["-", "-"]).joined(separator: " "))"
    return line(uptime: now.uptime, continuous: now.continuous, text)
  }
}
