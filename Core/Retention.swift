import Foundation

/// How long captured contexts and answers are kept: full screenshots, crops, typed questions and
/// model answers. An item expires 14 days of elapsed time after it was created, so a
/// daylight-saving change does not move the moment, and it counts as expired from then on.
public enum Retention {
  public static let capturedContextLifetime: TimeInterval = 14 * 24 * 60 * 60

  public static func expiry(ofItemCreatedAt created: Date) -> Date {
    created.addingTimeInterval(capturedContextLifetime)
  }

  /// An item created after `now`, because the clock moved back, has not expired.
  public static func isExpired(createdAt created: Date, now: Date) -> Bool {
    now >= expiry(ofItemCreatedAt: created)
  }
}
