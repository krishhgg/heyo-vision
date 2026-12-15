import Foundation

/// A moment on the shared monotonic clock, in nanoseconds since the Mac booted.
///
/// Camera frames, input events, screen frames and questions all carry this type. The clock is the
/// host clock behind `mach_absolute_time`. It stops while the Mac sleeps and restarts at zero on
/// every boot, so readings compare only within one boot. The app converts each source's
/// timestamps to it. `Core` never reads the clock.
public struct MonotonicTime: Codable, Hashable, Comparable, Sendable {
  public var nanoseconds: Int64

  public init(nanoseconds: Int64) {
    self.nanoseconds = nanoseconds
  }

  public static func < (lhs: MonotonicTime, rhs: MonotonicTime) -> Bool {
    lhs.nanoseconds < rhs.nanoseconds
  }
}

/// When a record was written, on the monotonic clock and on the wall clock.
///
/// Monotonic times inside a payload belong to the record's boot. The wall clock, kept in whole
/// milliseconds since 1970, decides the day a record counts toward and when it expires.
public struct RecordTime: Codable, Hashable, Sendable {
  /// Identifies the boot, such as the kernel's boot session UUID.
  public var boot: UUID
  public var monotonic: MonotonicTime
  /// Always inside `supportedDates`. It is set only by the two initializers.
  public let wallMilliseconds: Int64

  /// The wall-clock range a record can hold: Foundation's distant past, in year 1, to its distant
  /// future, in year 4001. Inside it every whole millisecond reads back from a `Date` unchanged.
  public static let supportedDates = Date.distantPast...Date.distantFuture

  /// Milliseconds from 1970 to Foundation's reference date, the start of 2001.
  private static let referenceDate: Int64 = 978_307_200_000

  /// Keeps the last whole millisecond that is not after `date`. The sum is done from the
  /// reference date, where `Date` is exact, and corrected by one where the multiplication rounds,
  /// so an instant just before midnight stays on its day and `date` reads back to the same value.
  /// A date outside `supportedDates` is moved to the nearest end, and one that is not a number to
  /// the start.
  public init(boot: UUID, monotonic: MonotonicTime, date: Date) {
    self.boot = boot
    self.monotonic = monotonic
    let first = Self.supportedDates.lowerBound.timeIntervalSinceReferenceDate
    let last = Self.supportedDates.upperBound.timeIntervalSinceReferenceDate
    // The comparison is on the raw seconds, because a `Date` that is not a number compares as
    // later than every other date.
    let given = date.timeIntervalSinceReferenceDate
    let seconds = given >= first ? min(given, last) : first
    var milliseconds = Int64((seconds * 1000).rounded(.down))
    if Double(milliseconds) / 1000 > seconds {
      milliseconds -= 1
    } else if Double(milliseconds + 1) / 1000 <= seconds {
      milliseconds += 1
    }
    wallMilliseconds = milliseconds + Self.referenceDate
  }

  /// Refuses a wall clock outside `supportedDates`, so `date` is safe for every record read.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    boot = try container.decode(UUID.self, forKey: .boot)
    monotonic = try container.decode(MonotonicTime.self, forKey: .monotonic)
    wallMilliseconds = try container.decode(Int64.self, forKey: .wallMilliseconds)
    let range = Self.supportedDates
    let first = RecordTime(boot: boot, monotonic: monotonic, date: range.lowerBound)
    let last = RecordTime(boot: boot, monotonic: monotonic, date: range.upperBound)
    guard (first.wallMilliseconds...last.wallMilliseconds).contains(wallMilliseconds) else {
      throw DecodingError.dataCorruptedError(
        forKey: .wallMilliseconds, in: container,
        debugDescription: "The wall clock is outside the supported range.")
    }
  }

  public var date: Date {
    Date(timeIntervalSinceReferenceDate: Double(wallMilliseconds - Self.referenceDate) / 1000)
  }
}
