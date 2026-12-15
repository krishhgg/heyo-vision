import Foundation
import Synchronization

/// Where one stream stands at a decision.
public struct StreamSpan: Equatable, Sendable {
  /// The stream's stop counter. It goes up once for each allowed span of the stream that ends, so
  /// two decisions with the same counter that both allow the stream lie in one allowed span. It
  /// counts only in the `GateReadings` value that made it.
  public let counter: Int
  /// When the stream's allowed span began, on the host clock. It is the newest host time the gate
  /// had seen in this boot when the first decision of the span was made. Nil when the decision
  /// stops the stream.
  public let allowedSince: MonotonicTime?
  /// When the earliest of the readings the decision used for the stream stops counting, on the
  /// clock of `GateTime.nanoseconds`, capped at `Int64.max`. Nil when the decision stops the
  /// stream.
  public let validUntil: Int64?
  /// When the earlier of the focus read and the console read that the decision used started, on
  /// the host clock. Nil when the decision stops the stream.
  public let readsStarted: MonotonicTime?
}

/// A decision of `GateReadings`, with what a capture source needs to check its samples. Only
/// `GateReadings` makes one.
public struct GateDecision: Equatable, Sendable {
  /// Each stream's answer.
  public let answer: CaptureDecision
  /// The time the decision was made at. Nil when the clock sample for it failed.
  public let time: GateTime?
  /// The boot the gate is in. Nil when the gate has had no time yet.
  public let boot: UUID?
  /// The newest host time the gate has seen in this boot. A decision that allows any stream was
  /// made at a time that counted, and this is that time's host time. A decision whose clock
  /// sample failed has its `read` less the time slept at the last time that counted instead, when
  /// that is later. Nil when `boot` is nil.
  public let host: MonotonicTime?
  /// Every stream's counter, allowed span and validity.
  public let spans: [CaptureStream: StreamSpan]
  /// The streams the previous decision allowed and that this one came at or after the
  /// `validUntil` of, each with the host time a gap starts at. That is `validUntil` less the time
  /// slept at the last time that counted, and never before the previous decision.
  let lapses: [CaptureStream: MonotonicTime]
  /// The host time of the previous decision, which no gap in `lapses` starts before.
  let lapseFloor: MonotonicTime?
  /// Orders decisions of one `GateReadings` value.
  let serial: Int
  /// The continuous clock read of the decision's sample. That is the read of a time that counted.
  /// For a failed sample, it is the later of the sample's one read and the newest continuous read
  /// the gate was given in the boot, capped at `Int64.max`, because the decision was made after
  /// every time the gate has seen. Nil for a time that did not count.
  let read: Int64?
}

/// A sample a capture source holds before it commits it, and the rule for keeping it.
///
/// A source keeps a sample only when five things hold. The decision that admitted it and a later
/// decision are both from the boot the sample was taken in, because host times compare only within
/// one boot. The sample's host time is after `allowedSince` of the decision that admitted it. The
/// later decision allows the stream with the counter from admission, so no event ended the
/// stream's allowed span in between. That decision's host time is at least `holdingPeriod` after
/// the sample's. And the focus and console reads that decision used both started after the
/// sample's host time.
public struct HeldSample: Equatable, Sendable {
  /// The least time a sample is held, on the host clock.
  public static let holdingPeriod = GateReadings.maximumAge + GateTime.measurementLimit

  public enum Verdict: Equatable, Sendable {
    /// No decision has confirmed the sample yet.
    case hold
    /// A decision has confirmed the sample, and the source may commit it.
    case keep
    /// The source must drop the sample.
    case drop
  }

  public let stream: CaptureStream
  /// The boot the sample was taken in.
  let boot: UUID
  /// When the sample was taken, on the host clock.
  public let host: MonotonicTime
  /// The stream's counter in the decision that admitted the sample.
  let counter: Int

  /// Admits a sample of `stream` taken at `host` on the host clock in `boot`. Returns nil, which
  /// means the source drops the sample, when `decision` is nil, is from another boot or stops the
  /// stream, or when the sample was taken at or before `allowedSince`. The host clock stops during
  /// sleep, so a sample at exactly `allowedSince` can come from the stop before the span.
  public init?(
    _ stream: CaptureStream, takenAt host: MonotonicTime, in boot: UUID,
    admittedBy decision: GateDecision?
  ) {
    guard let decision, decision.boot == boot, decision.answer.allows(stream),
      let span = decision.spans[stream], let since = span.allowedSince, host > since
    else { return nil }
    self.stream = stream
    self.boot = boot
    self.host = host
    counter = span.counter
  }

  /// What to do with the sample under `decision`, which is nil when the source was told to stop. A
  /// decision from another boot, one that stops the stream and one that allows it with another
  /// counter drop the sample. One in the same span keeps it once its host time is at least
  /// `holdingPeriod` after the sample's and its focus and console reads both started after the
  /// sample.
  public func verdict(under decision: GateDecision?) -> Verdict {
    guard let decision, decision.boot == boot, decision.answer.allows(stream),
      let span = decision.spans[stream], span.counter == counter, let made = decision.host,
      let reads = span.readsStarted
    else { return .drop }
    // A decision that allows a stream has a host time of zero or more, so this cannot overflow.
    let held = host.nanoseconds <= made.nanoseconds - Self.holdingPeriod.nanoseconds
    return held && reads > host ? .keep : .hold
  }
}

/// The last decision, for capture sources that run on other queues. The actor that makes the
/// decisions publishes each one, and a source asks for it when a sample arrives. One lock guards
/// the decision.
public final class PublishedDecision: Sendable {
  private let last = Mutex<GateDecision?>(nil)

  public init() {}

  /// Publishes `decision`, unless a later decision of the same `GateReadings` value is already
  /// published.
  public func publish(_ decision: GateDecision) {
    last.withLock { last in
      if last.map({ $0.serial < decision.serial }) ?? true { last = decision }
    }
  }

  /// Reads the published decision and then calls `sample` for the caller's clock sample, which is
  /// nil when the sample failed. Returns the decision, or nil, which means stop. It is nil when the
  /// decision stops `stream`, when the sample failed or is from another boot, when either clock
  /// shows a time before the decision's, when the time slept grew by `GateReadings.wakeEvidence`
  /// or shrank by more than `GateTime.measurementLimit` since the decision, and when the sample is
  /// at or after the stream's `validUntil`.
  public func decision(for stream: CaptureStream, sampling sample: () -> GateTime?)
    -> GateDecision?
  {
    guard let decision = last.withLock({ $0 }), decision.answer.allows(stream),
      let made = decision.time, let until = decision.spans[stream]?.validUntil, let now = sample()
    else { return nil }
    // Both times are at least zero, so neither difference can overflow.
    let passed = now.nanoseconds - made.nanoseconds
    let growth = now.sleptNanoseconds - made.sleptNanoseconds
    guard now.boot == made.boot, passed >= 0, growth <= passed,
      growth < GateReadings.wakeEvidence.nanoseconds,
      growth >= -GateTime.measurementLimit.nanoseconds, now.nanoseconds < until
    else { return nil }
    return decision
  }
}
