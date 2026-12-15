import Foundation

/// A day of the Gregorian calendar, such as 2026-12-15, in the time zone of the `DayBoundary`
/// that named it.
public struct Day: Codable, Hashable, Sendable {
  public var year: Int
  public var month: Int
  public var day: Int

  public init(year: Int, month: Int, day: Int) {
    self.year = year
    self.month = month
    self.day = day
  }
}

/// Where one day ends and the next begins: midnight in a time zone.
///
/// The calendar is always Gregorian. A `Day` keeps only a year, a month and a day, and other
/// calendars have leap months that would give two different days the same three numbers.
public struct DayBoundary: Sendable {
  public let calendar: Calendar

  public init(timeZone: TimeZone) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    self.calendar = calendar
  }

  public func day(containing date: Date) -> Day {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return Day(year: parts.year ?? 0, month: parts.month ?? 0, day: parts.day ?? 0)
  }
}

/// What was captured and written on one day. Gates divide by these counts.
public struct DailyCounts: RecordPayload, Codable {
  public static let kind = "dailyCounts"

  public var day: Day
  public var captureSeconds: [CaptureStream: Double] = [:]
  /// Records written that day, by payload kind.
  public var records: [String: Int] = [:]

  /// A day with nothing counted yet.
  public init(day: Day) {
    self.day = day
  }
}

extension [Day: DailyCounts] {
  /// Counts a written record on the day that holds its wall-clock time.
  public func adding<Payload: RecordPayload>(
    _ record: Record<Payload>, boundary: DayBoundary
  ) -> Self {
    var days = self
    let day = boundary.day(containing: record.time.date)
    days[day, default: DailyCounts(day: day)].records[Payload.kind, default: 0] += 1
    return days
  }

  /// Adds a stretch of capture on one stream, split at each midnight it crosses, so a day with a
  /// daylight-saving change holds 23 or 25 hours. A stretch that ends before it starts adds nothing.
  public func adding(
    capture stream: CaptureStream, from start: Date, until end: Date, boundary: DayBoundary
  ) -> Self {
    var days = self
    var cursor = start
    while cursor < end {
      let day = boundary.day(containing: cursor)
      let midnight = boundary.calendar.dateInterval(of: .day, for: cursor)?.end ?? end
      let next = Swift.min(end, midnight)
      days[day, default: DailyCounts(day: day)].captureSeconds[stream, default: 0] +=
        next.timeIntervalSince(cursor)
      cursor = next
    }
    return days
  }
}
