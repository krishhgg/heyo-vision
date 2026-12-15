import Foundation
import Testing

@testable import Core

private let gregorian = Calendar(identifier: .gregorian)

/// Midnight at the start of a day in a time zone.
private func midnight(_ zone: TimeZone, _ year: Int, _ month: Int, _ day: Int) throws -> Date {
  var calendar = gregorian
  calendar.timeZone = zone
  return try #require(calendar.date(from: DateComponents(year: year, month: month, day: day)))
}

private func gapRecord(at date: Date) -> Record<CaptureGap> {
  let time = RecordTime(boot: UUID(), monotonic: MonotonicTime(nanoseconds: 0), date: date)
  return Record(
    id: RecordID(rawValue: "gap"), time: time, version: VersionStamp(appBuild: "1"),
    payload: CaptureGap(stream: .input, reason: .userPaused, start: time, end: time))
}

struct DailyCountsTests {
  @Test func countsARecordOnTheDayOfItsLocalTime() throws {
    // At 23:59:59.999 in Los Angeles it is already the next day in UTC.
    let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let boundary = DayBoundary(timeZone: zone)
    let start = try midnight(zone, 2026, 12, 15)
    let days = [Day: DailyCounts]()
      .adding(gapRecord(at: start.addingTimeInterval(-0.001)), boundary: boundary)
      .adding(gapRecord(at: start), boundary: boundary)
      .adding(gapRecord(at: start.addingTimeInterval(60)), boundary: boundary)
    #expect(days[Day(year: 2026, month: 12, day: 14)]?.records == ["captureGap": 1])
    #expect(days[Day(year: 2026, month: 12, day: 15)]?.records == ["captureGap": 2])
  }

  @Test func splitsCaptureAtMidnight() throws {
    let zone = try #require(TimeZone(identifier: "Europe/Berlin"))
    let boundary = DayBoundary(timeZone: zone)
    let start = try midnight(zone, 2026, 12, 15)
    let days = [Day: DailyCounts]()
      .adding(
        capture: .input, from: start.addingTimeInterval(-1800),
        until: start.addingTimeInterval(600),
        boundary: boundary
      )
      .adding(capture: .gaze, from: start, until: start.addingTimeInterval(-5), boundary: boundary)
    #expect(days[Day(year: 2026, month: 12, day: 14)]?.captureSeconds == [.input: 1800])
    #expect(days[Day(year: 2026, month: 12, day: 15)]?.captureSeconds == [.input: 600])
    #expect(days.count == 2)
  }

  // In New York, 2026-03-08 is 23 hours long and 2026-11-01 is 25 hours long.
  @Test(arguments: [(3, 8, 23.0), (11, 1, 25.0)])
  func countsTheHoursOfADaylightSavingDay(month: Int, day: Int, hours: Double) throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    let boundary = DayBoundary(timeZone: zone)
    let start = try midnight(zone, 2026, month, day)
    let end = try midnight(zone, 2026, month, day + 1)
    let days = [Day: DailyCounts]().adding(
      capture: .screen, from: start.addingTimeInterval(-3600), until: end.addingTimeInterval(3600),
      boundary: boundary)
    #expect(days[Day(year: 2026, month: month, day: day)]?.captureSeconds[.screen] == hours * 3600)
    #expect(days[Day(year: 2026, month: month, day: day + 1)]?.captureSeconds[.screen] == 3600)
    #expect(days.count == 3)
  }

  @Test func splitsCaptureAcrossSeveralMidnights() throws {
    let zone = try #require(TimeZone(identifier: "Asia/Kolkata"))
    let boundary = DayBoundary(timeZone: zone)
    #expect(boundary.calendar.identifier == .gregorian)
    let start = try midnight(zone, 2026, 12, 30)
    let days = [Day: DailyCounts]()
      .adding(
        capture: .input, from: start.addingTimeInterval(-60),
        until: start.addingTimeInterval(3 * 86_400 + 30), boundary: boundary
      )
      .adding(capture: .gaze, from: start, until: start, boundary: boundary)
    #expect(days[Day(year: 2026, month: 12, day: 29)]?.captureSeconds == [.input: 60])
    #expect(days[Day(year: 2026, month: 12, day: 30)]?.captureSeconds == [.input: 86_400])
    #expect(days[Day(year: 2026, month: 12, day: 31)]?.captureSeconds == [.input: 86_400])
    #expect(days[Day(year: 2027, month: 1, day: 1)]?.captureSeconds == [.input: 86_400])
    #expect(days[Day(year: 2027, month: 1, day: 2)]?.captureSeconds == [.input: 30])
    #expect(days.count == 5)
  }
}
