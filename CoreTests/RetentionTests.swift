import Foundation
import Testing

@testable import Core

struct RetentionTests {
  // 2026-03-01 15:00 UTC, one week before New York's clocks move forward.
  private let created = Date(timeIntervalSince1970: 1_772_377_200)

  @Test func expiresFourteenDaysAfterCreation() {
    let expiry = created.addingTimeInterval(14 * 86_400)
    #expect(Retention.expiry(ofItemCreatedAt: created) == expiry)
    #expect(!Retention.isExpired(createdAt: created, now: expiry.addingTimeInterval(-0.001)))
    #expect(Retention.isExpired(createdAt: created, now: expiry))
    #expect(Retention.isExpired(createdAt: created, now: expiry.addingTimeInterval(1)))
  }

  @Test func keepsAnItemCreatedAfterNow() {
    #expect(!Retention.isExpired(createdAt: created, now: created.addingTimeInterval(-60)))
  }

  @Test func countsElapsedTimeAcrossADaylightSavingChange() throws {
    // Created at 10:00 in New York. After the change, 14 days later reads 11:00 on the clock.
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
    let expiry = Retention.expiry(ofItemCreatedAt: created)
    #expect(calendar.component(.hour, from: created) == 10)
    #expect(calendar.component(.hour, from: expiry) == 11)
    #expect(calendar.component(.day, from: expiry) == 15)
  }
}
