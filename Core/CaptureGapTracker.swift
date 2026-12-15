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
