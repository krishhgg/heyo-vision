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
  public var wallMilliseconds: Int64

  /// Milliseconds from 1970 to Foundation's reference date, the start of 2001.
  private static let referenceDate: Int64 = 978_307_200_000

  /// Keeps the last whole millisecond that is not after `date`. The sum is done from the
  /// reference date, where `Date` is exact, and corrected by one where the multiplication rounds,
  /// so an instant just before midnight stays on its day and `date` reads back to the same value.
  public init(boot: UUID, monotonic: MonotonicTime, date: Date) {
    self.boot = boot
    self.monotonic = monotonic
    let seconds = date.timeIntervalSinceReferenceDate
    var milliseconds = Int64((seconds * 1000).rounded(.down))
    if Double(milliseconds) / 1000 > seconds {
      milliseconds -= 1
    } else if Double(milliseconds + 1) / 1000 <= seconds {
      milliseconds += 1
    }
    wallMilliseconds = milliseconds + Self.referenceDate
  }

  public var date: Date {
    Date(timeIntervalSinceReferenceDate: Double(wallMilliseconds - Self.referenceDate) / 1000)
  }
}
