import Foundation

/// Summarizes a probe log. Each line holds the uptime and continuous clocks in nanoseconds, then a
/// kind and its fields, as the probe mode writes them. The uptime clock stops while the Mac
/// sleeps, and the continuous clock does not.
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
  /// watch phase opens the first window.
  public struct Window: Equatable, Sendable {
    public var mark: String
    /// Nanoseconds since the log's first line, on the continuous clock.
    public var start: Int64
    public var deliveries: [Permission: Int] = [:]
    /// Nanoseconds from the mark to the last delivery.
    public var lastDelivery: [Permission: Int64] = [:]
    public var failures: [Permission: Int] = [:]
    /// The first status that differs from the one read before the mark. A window opened before
    /// any status was read records none.
    public var statusChange: [Permission: StatusChange] = [:]
    fileprivate var statesAtMark: [Permission: PermissionState] = [:]
  }

  /// Ticks by phase: `ticksIdle`, `ticksActivity` and `watch`.
  public private(set) var ticks: [String: Ticks] = [:]
  /// Clock sample spans by phase: `clockIdle` and `clockLoad`.
  public private(set) var spans: [String: Spans] = [:]
  /// The cost of each session dictionary read, in nanoseconds, in log order.
  public private(set) var reads: [Int64] = []
  public private(set) var windows: [Window] = []
  /// Notices, marks, phases, status and session key changes and sleep, as nanoseconds since the
  /// log's first line on the continuous clock, with a description.
  public private(set) var timeline: [(at: Int64, text: String)] = []
  public private(set) var unreadable = 0

  public init(log: String) {
    var origin: Int64?
    var phase = ""
    var lastTick: (uptime: Int64, continuous: Int64)?
    var states: [Permission: PermissionState] = [:]
    var keys: [String] = ["", ""]
    for line in log.split(whereSeparator: \.isNewline) {
      let parts = line.split(separator: " ").map(String.init)
      guard parts.count >= 3, let uptime = Int64(parts[0]), let continuous = Int64(parts[1]) else {
        unreadable += 1
        continue
      }
      let at = continuous - (origin ?? continuous)
      origin = origin ?? continuous
      let fields = Array(parts.dropFirst(3))
      switch (parts[2], fields.count) {
      case ("start", 1), ("phase", 1):
        phase = parts[2] == "phase" ? fields[0] : ""
        lastTick = nil
        timeline.append((at, "\(parts[2]) \(fields[0])"))
        if phase == "watch" {
          windows.append(Window(mark: "watch", start: at, statesAtMark: states))
        }
      case ("mark", 1):
        windows.append(Window(mark: fields[0], start: at, statesAtMark: states))
        timeline.append((at, "mark \(fields[0])"))
      case ("notice", 1), ("skip", 1), ("end", 0):
        timeline.append((at, ([parts[2]] + fields).joined(separator: " ")))
      case ("span", 1) where Int64(fields[0]) != nil:
        spans[phase, default: Spans()].add(Int64(fields[0])!)
      case ("read", 1) where Int64(fields[0]) != nil:
        reads.append(Int64(fields[0])!)
      case ("deliver", 1), ("failure", 3):
        guard let permission = Permission(rawValue: fields[0]), !windows.isEmpty else {
          unreadable += 1
          continue
        }
        let since = at - windows[windows.count - 1].start
        if parts[2] == "deliver" {
          windows[windows.count - 1].deliveries[permission, default: 0] += 1
          windows[windows.count - 1].lastDelivery[permission] = since
        } else {
          windows[windows.count - 1].failures[permission, default: 0] += 1
        }
      case ("tick", 6):
        let read = fields.prefix(4).compactMap(PermissionState.init(rawValue:))
        guard read.count == 4 else {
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
        for (permission, state) in zip(Permission.allCases, read) where states[permission] != state
        {
          states[permission] = state
          timeline.append((at, "\(permission.rawValue) status reads \(state.rawValue)"))
          if let last = windows.indices.last, windows[last].statusChange[permission] == nil,
            let before = windows[last].statesAtMark[permission], before != state
          {
            windows[last].statusChange[permission] = StatusChange(
              after: at - windows[last].start, state: state)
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
      out.append(
        "session reads on the main actor: \(sorted.count), median "
          + "\(Self.milliseconds(sorted[sorted.count / 2])), worst \(Self.milliseconds(worst))")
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
      out.append("after \(window.mark) at \(Self.seconds(window.start)):")
      for permission in Permission.allCases {
        let count = window.deliveries[permission] ?? 0
        let last = window.lastDelivery[permission].map { ", last \(Self.seconds($0)) after" } ?? ""
        let status =
          window.statusChange[permission].map {
            "status reads \($0.state.rawValue) after \(Self.seconds($0.after))"
          } ?? "status unchanged"
        out.append(
          "  \(permission.rawValue): \(count) deliveries\(last), "
            + "\(window.failures[permission] ?? 0) failures, \(status)")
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
