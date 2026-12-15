import Foundation

/// Turns the gate's decisions into the capture gaps to write. It writes nothing itself.
///
/// A gap opens when a stream stops and closes when the stream may record again. A change of
/// reason closes one gap and opens the next at the same instant. Capture counts as stopped until
/// the first decision, but no gap covers that time, because the app was not yet watching. A gap
/// never spans a boot.
public struct CaptureGapTracker: Equatable, Sendable {
  public struct OpenGap: Equatable, Sendable {
    public var reason: CaptureGap.Reason
    public var start: RecordTime
  }

  public private(set) var open: [CaptureStream: OpenGap] = [:]
  /// The time of the newest decision. Nil before the first decision and after a flush.
  public private(set) var latest: RecordTime?
  /// The serial of the last `GateDecision` applied.
  private var applied: Int?
  /// The decisions that wait for a clock sample to bound the moment of a failed one, in order.
  private var waiting: [Waiting] = []

  private struct Waiting: Equatable, Sendable {
    var decision: GateDecision
    var date: Date
  }

  public init() {}

  /// Applies the decision that holds from `time` on and returns the gaps it closed.
  ///
  /// A decision older than the newest one in the same boot is ignored, because the newer one
  /// already describes the present. A decision from another boot first closes every open gap at
  /// the newest time of the old boot, the last moment known, then counts as a first decision.
  /// Feeding an unchanged decision moves that last moment forward.
  public mutating func apply(_ decision: CaptureDecision, at time: RecordTime) -> [CaptureGap] {
    var closed: [CaptureGap] = []
    if let latest, latest.boot != time.boot {
      closed = flush(at: latest)
    } else if let latest, time.monotonic < latest.monotonic {
      return []
    }
    latest = time
    for stream in CaptureStream.allCases {
      let reason = decision.stops[stream]
      if let gap = open[stream], gap.reason != reason {
        closed.append(CaptureGap(stream: stream, reason: gap.reason, start: gap.start, end: time))
        open[stream] = nil
      }
      if let reason, open[stream] == nil {
        open[stream] = OpenGap(reason: reason, start: time)
      }
    }
    return closed
  }

  /// Applies a decision of `GateReadings` at its boot and host time, with `date` read from the wall
  /// clock when it was made. The last decision applied, and any the gate made before it, are
  /// ignored until a flush or a decision from another boot. A stream that the previous decision
  /// allowed and whose `validUntil` this one came at or after first stops as `unconfirmed`, at the
  /// host time the decision gives for it, when that is before the decision's own. That moment
  /// takes a wall clock counted forward on the host clock from the newest decision applied in the
  /// same boot, and never past `date`. When there is none, the wall clock is counted back from
  /// `date`. A decision with no boot, made before the gate had any time, changes nothing.
  ///
  /// A decision whose clock sample failed gives a host time that is late by any time the Mac
  /// slept since the last time the gate counted. So it waits, and returns nothing, until a decision
  /// made at a time that counted, or a flush. Decisions that come while one waits wait behind it.
  /// When its host time is not after that later decision's, or that decision is from another
  /// boot, it is placed there. When it is after, the Mac slept before the failed read, and it is
  /// placed at the later decision's host time less the time between the two continuous reads. A
  /// stream's `unconfirmed` moment moves back with it. `open` and `latest` do not show a waiting
  /// decision. No moment is placed before the newest decision applied in the same boot.
  public mutating func apply(_ decision: GateDecision, date: Date) -> [CaptureGap] {
    guard let boot = decision.boot, let host = decision.host else { return [] }
    let counted = decision.time != nil && decision.read != nil
    guard counted || (decision.time != nil && waiting.isEmpty) else {
      waiting.append(Waiting(decision: decision, date: date))
      return []
    }
    let before = settle(boot: boot, host: host, read: counted ? decision.read : nil)
    return before + place(decision, date: date, at: host)
  }

  /// Places every waiting decision. `host` and `read` are those of a later moment in `boot`.
  private mutating func settle(boot: UUID, host: MonotonicTime, read: Int64?) -> [CaptureGap] {
    var closed: [CaptureGap] = []
    for entry in waiting {
      var moment = entry.decision.host ?? host
      if entry.decision.time == nil, entry.decision.boot == boot, host < moment {
        let passed = read.flatMap { later in entry.decision.read.map { later - $0 } } ?? 0
        moment = MonotonicTime(nanoseconds: max(0, host.nanoseconds - max(0, passed)))
      }
      closed += place(entry.decision, date: entry.date, at: moment)
    }
    waiting = []
    return closed
  }

  /// Applies `decision` with its own moment at `moment`, which is its host time or earlier.
  private mutating func place(_ decision: GateDecision, date: Date, at moment: MonotonicTime)
    -> [CaptureGap]
  {
    guard let boot = decision.boot, let host = decision.host else { return [] }
    let known = latest.flatMap { $0.boot == boot ? $0 : nil }
    if known != nil, let applied, decision.serial <= applied { return [] }
    applied = decision.serial
    let moment = max(moment, known?.monotonic ?? moment)
    func at(_ start: MonotonicTime) -> RecordTime {
      let start = max(start, known?.monotonic ?? start)
      var wall = date.addingTimeInterval(-Double(moment.nanoseconds - start.nanoseconds) / 1e9)
      if let known {
        // In whole milliseconds, which a record keeps exactly, so counting forward loses nothing.
        let base = (known.date.timeIntervalSinceReferenceDate * 1000).rounded()
        let ahead = Double((start.nanoseconds - known.monotonic.nanoseconds) / 1_000_000)
        wall = min(date, Date(timeIntervalSinceReferenceDate: (base + ahead) / 1000))
      }
      return RecordTime(boot: boot, monotonic: start, date: wall)
    }
    var closed: [CaptureGap] = []
    var stops = known == nil ? [:] : open.mapValues(\.reason)
    let back = host.nanoseconds - moment.nanoseconds
    let lapses = decision.lapses.mapValues { MonotonicTime(nanoseconds: $0.nanoseconds - back) }
      .filter { $0.value < moment }.sorted { $0.value < $1.value }
    for (stream, start) in lapses {
      stops[stream] = stops[stream] ?? .unconfirmed
      closed += apply(CaptureDecision(shared: nil, stops: stops), at: at(start))
    }
    let time = RecordTime(boot: boot, monotonic: moment, date: date)
    return closed + apply(decision.answer, at: time)
  }

  /// Closes every open gap, as at quit, and returns them. The next decision counts as a first.
  /// A time before the newest decision, or in another boot, closes them at the newest decision.
  /// A waiting decision is placed first, no later than `time` when `time` is in its boot.
  public mutating func flush(at time: RecordTime) -> [CaptureGap] {
    var closed = settle(boot: time.boot, host: time.monotonic, read: nil)
    guard let latest else { return closed }
    let end = time.boot == latest.boot && time.monotonic >= latest.monotonic ? time : latest
    closed += CaptureStream.allCases.compactMap { stream in
      open[stream].map { CaptureGap(stream: stream, reason: $0.reason, start: $0.start, end: end) }
    }
    open = [:]
    self.latest = nil
    return closed
  }
}
