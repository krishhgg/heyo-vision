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
  /// Where the last flush closed the gaps. Nothing in the same boot is placed before it.
  private var flushed: RecordTime?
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
  /// clock when it was made. A decision with no boot, made before the gate had any time, changes
  /// nothing. The last decision applied, and any the gate made before it, are ignored until a
  /// flush or a decision from another boot, and so is a decision the gate made no later than one
  /// that waits. A stream that the previous decision allowed and whose `validUntil` this one came
  /// at or after first stops as `unconfirmed`, at the host time the decision gives for it, when
  /// that is before the decision's own. That moment takes a wall clock counted forward on the
  /// host clock from the newest decision applied in the same boot or the last flush in it,
  /// whichever is later, and never past `date`. When there is neither, the wall clock is counted
  /// back from `date`.
  ///
  /// A decision whose clock sample failed gives a host time that is late by any time the Mac
  /// slept since the last time the gate counted. So it waits, and returns nothing, until a
  /// decision made at a time that counted, or a flush. Decisions that come while one waits wait
  /// behind it. When a decision made at a time that counted comes in the same boot, each waiting
  /// failed decision is placed at that decision's host time less the time between the two
  /// continuous reads. A decision from another boot leaves it at its host time. A stream's
  /// `unconfirmed` moment moves with its decision and never before the decision the gate made
  /// before it. Nothing is placed before boot, before the newest decision applied in the same
  /// boot or before the last flush in it. `open` and `latest` do not show a waiting decision.
  public mutating func apply(_ decision: GateDecision, date: Date) -> [CaptureGap] {
    guard let boot = decision.boot, let host = decision.host else { return [] }
    let placed = latest?.boot == boot ? applied : nil
    if let newest = waiting.last?.decision.serial ?? placed, decision.serial <= newest {
      return []
    }
    let counted = decision.time != nil && decision.read != nil
    guard counted || (decision.time != nil && waiting.isEmpty) else {
      waiting.append(Waiting(decision: decision, date: date))
      return []
    }
    let before = settle(boot: boot, host: host, read: counted ? decision.read : nil)
    return before + place(decision, date: date, at: host)
  }

  /// Places the waiting decisions in order. `host` is the host time of a later moment in `boot`,
  /// and `read` its continuous read. A flush supplies no continuous read. It caps each failed
  /// estimate in `boot` at the flush time before `place` applies its lower bounds.
  private mutating func settle(boot: UUID, host: MonotonicTime, read: Int64?) -> [CaptureGap] {
    let held = waiting
    waiting = []
    var closed: [CaptureGap] = []
    for entry in held {
      var moment = entry.decision.host ?? host
      if entry.decision.time == nil, entry.decision.boot == boot {
        let passed = read.flatMap { later in entry.decision.read.map { max(0, later - $0) } }
        moment =
          passed.map { MonotonicTime(nanoseconds: host.nanoseconds - $0) } ?? min(moment, host)
      }
      closed += place(entry.decision, date: entry.date, at: moment)
    }
    return closed
  }

  /// Applies `decision` with its own moment at `moment`, or at a lower bound when that is later.
  /// The lower bound is zero, the newest decision applied in the same boot or the last flush in
  /// it, whichever is latest.
  private mutating func place(_ decision: GateDecision, date: Date, at moment: MonotonicTime)
    -> [CaptureGap]
  {
    guard let boot = decision.boot, let host = decision.host else { return [] }
    let known = latest.flatMap { $0.boot == boot ? $0 : nil }
    if known != nil, let applied, decision.serial <= applied { return [] }
    applied = decision.serial
    let last = [known, flushed].compactMap { $0 }.filter { $0.boot == boot }
      .max { $0.monotonic < $1.monotonic }
    let zero = MonotonicTime(nanoseconds: 0)
    let bound = max(last?.monotonic ?? zero, zero)
    let moment = max(moment, bound)
    func at(_ start: MonotonicTime) -> RecordTime {
      var wall = date.addingTimeInterval(-Double(moment.nanoseconds - start.nanoseconds) / 1e9)
      if let last {
        // In whole milliseconds, which a record keeps exactly, so counting forward loses nothing.
        // A bound before boot is not a time the app gave a record, so the count can overflow.
        let base = (last.date.timeIntervalSinceReferenceDate * 1000).rounded()
        let (passed, overflow) = start.nanoseconds.subtractingReportingOverflow(
          last.monotonic.nanoseconds)
        let ahead = Double((overflow ? Int64.max : passed) / 1_000_000)
        wall = min(date, Date(timeIntervalSinceReferenceDate: (base + ahead) / 1000))
      }
      return RecordTime(boot: boot, monotonic: start, date: wall)
    }
    var closed: [CaptureGap] = []
    var stops = known == nil ? [:] : open.mapValues(\.reason)
    let floor = max(decision.lapseFloor ?? zero, bound)
    // A lapse keeps its distance before the decision. One that is not before it is left out.
    let lapses = decision.lapses.filter { $0.value < host }
      .mapValues { lapse in
        let before = host.nanoseconds - lapse.nanoseconds
        return max(MonotonicTime(nanoseconds: moment.nanoseconds - before), floor)
      }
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
  /// A waiting failed decision is placed first, at its host time or at `time` when `time` is
  /// earlier and in its boot, and not before the newest decision applied in that boot. A decision
  /// of `GateReadings` that comes afterward in the boot of the flush is placed no earlier than
  /// the time the flush closed the gaps at.
  public mutating func flush(at time: RecordTime) -> [CaptureGap] {
    var closed = settle(boot: time.boot, host: time.monotonic, read: nil)
    var end = time
    if let latest {
      if time.boot != latest.boot || time.monotonic < latest.monotonic { end = latest }
      closed += CaptureStream.allCases.compactMap { stream in
        open[stream].map {
          CaptureGap(stream: stream, reason: $0.reason, start: $0.start, end: end)
        }
      }
    } else if let flushed, flushed.boot == end.boot, flushed.monotonic > end.monotonic {
      end = flushed
    }
    flushed = end
    open = [:]
    latest = nil
    return closed
  }
}
