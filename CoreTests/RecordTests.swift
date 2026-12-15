import Foundation
import Testing

@testable import Core

/// A stand-in decision input. Real ones arrive with the sections that own them.
private struct Probe: DecisionInput {
  static let kind = "probe"
  var region: DisplayRect
  var start: MonotonicTime
}

private let boot = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

/// A record time `seconds` after 2026-12-15 00:00 UTC on both clocks.
private func time(_ seconds: Int64) -> RecordTime {
  RecordTime(
    boot: boot, monotonic: MonotonicTime(nanoseconds: seconds * 1_000_000_000),
    date: Date(timeIntervalSince1970: Double(1_797_292_800 + seconds)))
}

private func record<Payload>(_ id: String, _ payload: Payload) -> Record<Payload> {
  Record(
    id: RecordID(rawValue: id), time: time(5), version: VersionStamp(appBuild: "7"),
    payload: payload)
}

private let probe = Record(
  id: RecordID(rawValue: "probe-1"), time: time(5),
  version: VersionStamp(appBuild: "7", producer: Producer(name: "probe", version: 2)),
  payload: Probe(
    region: DisplayRect(x: 10, y: 20, width: 400, height: 300, scale: 2),
    start: MonotonicTime(nanoseconds: 4_000_000_000)))

private func roundTrip<Payload>(_ record: Record<Payload>) throws -> Record<Payload> {
  try RecordCoding.decode(Payload.self, from: RecordCoding.encode(record))
}

struct RecordTests {
  @Test func roundTripsEveryKind() throws {
    #expect(try roundTrip(probe) == probe)
    let gap = record(
      "gap-1", CaptureGap(stream: .gaze, reason: .cameraInUse, start: time(1), end: time(5)))
    #expect(try roundTrip(gap) == gap)
    let mark = record("mark-1", Mark(marking: probe, verdict: .unsure))
    #expect(try roundTrip(mark) == mark)
    var counts = DailyCounts(day: Day(year: 2026, month: 12, day: 15))
    counts.captureSeconds = [.input: 3600.5, .screen: 12]
    counts.records = ["probe": 3, "mark": 1]
    #expect(try roundTrip(record("counts-1", counts)) == record("counts-1", counts))
  }

  // The bytes of a schema 1 record. A later schema keeps this test and still reads them.
  @Test func writesAndReadsAMarkAsFixedJSON() throws {
    let mark = record("mark-1", Mark(marking: probe, verdict: .yes))
    let json = String(decoding: try RecordCoding.encode(mark), as: UTF8.self)
    let expected =
      #"{"id":"mark-1","kind":"mark","payload":{"record":"probe-1","verdict":"yes"},"#
      + #""time":{"boot":"00000000-0000-0000-0000-000000000001","#
      + #""monotonic":{"nanoseconds":5000000000},"wallMilliseconds":1797292805000},"#
      + #""version":{"appBuild":"7","schema":1}}"#
    #expect(json == expected)
    #expect(try RecordCoding.decode(Mark.self, from: Data(expected.utf8)) == mark)
  }

  @Test func keepsTheLastMillisecondNotAfterADate() {
    // 2026-12-15 00:00 UTC, counted from Foundation's reference date.
    let midnight = 818_985_600.0
    let wall = { (seconds: Double) in
      RecordTime(
        boot: boot, monotonic: MonotonicTime(nanoseconds: 0),
        date: Date(timeIntervalSinceReferenceDate: seconds))
    }
    #expect(wall(midnight).wallMilliseconds == 1_797_292_800_000)
    #expect(wall(midnight.nextDown).wallMilliseconds == 1_797_292_799_999)
    #expect(wall(-0.0005).wallMilliseconds == 978_307_199_999)
    // Reading a record's date and writing it again gives the same millisecond.
    let ends = RecordTime.supportedDates
    let starts = [ends.lowerBound.timeIntervalSinceReferenceDate, -86_400, midnight]
    for start in starts {
      for step in 0..<3000 {
        let time = wall(start + Double(step) * 7.919)
        #expect(wall(time.date.timeIntervalSinceReferenceDate) == time)
      }
    }
    #expect(wall(ends.upperBound.timeIntervalSinceReferenceDate).date == ends.upperBound)
  }

  @Test func keepsTheWallClockInsideTheSupportedRange() throws {
    let wall = { (seconds: Double) in
      RecordTime(
        boot: boot, monotonic: MonotonicTime(nanoseconds: 0),
        date: Date(timeIntervalSinceReferenceDate: seconds))
    }
    #expect(wall(1e15).date == Date.distantFuture)
    #expect(wall(.infinity).date == Date.distantFuture)
    #expect(wall(-1e15).date == Date.distantPast)
    #expect(wall(.nan).date == Date.distantPast)

    // A record on disk with a wall clock outside the range is refused, not read and trapped on.
    let json = { (milliseconds: Int64) in
      Data(
        (#"{"id":"probe-1","kind":"mark","payload":{"record":"probe-1","verdict":"yes"},"#
          + #""time":{"boot":"00000000-0000-0000-0000-000000000001","#
          + #""monotonic":{"nanoseconds":0},"wallMilliseconds":\#(milliseconds)},"#
          + #""version":{"appBuild":"7","schema":1}}"#).utf8)
    }
    let last = wall(.infinity).wallMilliseconds
    #expect(try RecordCoding.decode(Mark.self, from: json(last)).time.date == Date.distantFuture)
    for outside in [Int64.min, wall(-.infinity).wallMilliseconds - 1, last + 1, Int64.max] {
      #expect(throws: DecodingError.self) {
        try RecordCoding.decode(Mark.self, from: json(outside))
      }
    }
  }

  @Test func stopsAtASchemaItCannotRead() {
    // A newer build may change any other field, so the reader must stop at the version.
    let newer = #"{"id":1,"kind":"mark","payload":[],"time":"later","version":{"schema":2}}"#
    #expect(throws: RecordReadError.newerSchema(found: 2, supported: 1)) {
      try RecordCoding.decode(Mark.self, from: Data(newer.utf8))
    }
    let older = #"{"version":{"schema":0}}"#
    #expect(throws: RecordReadError.unsupportedSchema(found: 0)) {
      try RecordCoding.decode(Mark.self, from: Data(older.utf8))
    }
  }

  @Test func refusesToReadAMarkAsADecision() throws {
    let data = try RecordCoding.encode(record("mark-1", Mark(marking: probe, verdict: .no)))
    #expect(throws: RecordReadError.wrongKind(found: "mark", expected: "probe")) {
      try RecordCoding.decode(Probe.self, from: data)
    }
  }

  @Test func keepsMarksOutOfDecisionInputs() {
    // A decision input must be Codable. If one of these types became Codable, a decision input
    // could hold a mark, or a record that carries one, and still compile.
    let types: [Any.Type] = [
      Mark.self, Mark.Verdict.self, Record<Mark>.self, Record<Probe>.self,
    ]
    for type in types {
      #expect(!(type is any Encodable.Type))
      #expect(!(type is any Decodable.Type))
    }
  }

  @Test func writesFixedStringsForVerdictsStreamsAndGapReasons() throws {
    #expect(Mark.Verdict.allCases.map(\.rawValue) == ["yes", "no", "unsure"])
    let streams = ["input", "focusedElement", "gaze", "screen"]
    #expect(try streams.map(decode) == CaptureStream.allCases)
    let reasons = [
      "excludedApp", "secureInput", "secureTextField", "userPaused", "sleep", "screenLocked",
      "cameraInUse", "permissionMissing", "captureFault", "unconfirmed",
    ]
    #expect(try reasons.map(decode) == CaptureGap.Reason.allCases)
    for reason in CaptureGap.Reason.allCases {
      let json = String(decoding: try JSONEncoder().encode(reason), as: UTF8.self)
      #expect(json == "\"\(reason.rawValue)\"")
    }
  }
}

private func decode<Value: Decodable>(_ string: String) throws -> Value {
  try JSONDecoder().decode(Value.self, from: Data("\"\(string)\"".utf8))
}
