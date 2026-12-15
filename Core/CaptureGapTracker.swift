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

  /// Applies a decision of `GateReadings` at its boot and host time, with `date` read from the
  /// wall clock when it was made. A stream that the previous decision allowed and whose
  /// `validUntil` this one came at or after first stops as `unconfirmed`, at the host time the
  /// decision gives for it, when that is before the decision's own. A decision whose clock sample
  /// failed has no host time of its own, so it is placed at the newest host time the gate had
  /// seen. Each of these two moments takes a wall clock counted forward on the host clock from
  /// the newest decision applied in the same boot, and never past `date`. When there is none, or
  /// it is later than the moment, the wall clock is counted back from `date`. A decision with no
  /// boot, made before the gate had any time, changes nothing.
  public mutating func apply(_ decision: GateDecision, date: Date) -> [CaptureGap] {
    guard let boot = decision.boot, let host = decision.host else { return [] }
    let known = latest.flatMap { $0.boot == boot ? $0 : nil }
    func at(_ moment: MonotonicTime) -> RecordTime {
      var wall = date.addingTimeInterval(-Double(host.nanoseconds - moment.nanoseconds) / 1e9)
      if let known, known.monotonic <= moment {
        // In whole milliseconds, which a record keeps exactly, so counting forward loses nothing.
        let base = (known.date.timeIntervalSinceReferenceDate * 1000).rounded()
        let ahead = Double((moment.nanoseconds - known.monotonic.nanoseconds) / 1_000_000)
        wall = min(date, Date(timeIntervalSinceReferenceDate: (base + ahead) / 1000))
      }
      return RecordTime(boot: boot, monotonic: moment, date: wall)
    }
    var closed: [CaptureGap] = []
    var stops = known == nil ? [:] : open.mapValues(\.reason)
    let lapses = decision.lapses.filter { $0.value < host }.sorted { $0.value < $1.value }
    for (stream, start) in lapses {
      stops[stream] = stops[stream] ?? .unconfirmed
      closed += apply(CaptureDecision(shared: nil, stops: stops), at: at(start))
    }
    let time = decision.time == nil ? at(host) : RecordTime(boot: boot, monotonic: host, date: date)
    return closed + apply(decision.answer, at: time)
  }

  /// Closes every open gap, as at quit, and returns them. The next decision counts as a first.
  /// A time before the newest decision, or in another boot, closes them at the newest decision.
  public mutating func flush(at time: RecordTime) -> [CaptureGap] {
    guard let latest else { return [] }
    let end = time.boot == latest.boot && time.monotonic >= latest.monotonic ? time : latest
    let closed = CaptureStream.allCases.compactMap { stream in
      open[stream].map { CaptureGap(stream: stream, reason: $0.reason, start: $0.start, end: end) }
    }
    open = [:]
    self.latest = nil
    return closed
  }
}
