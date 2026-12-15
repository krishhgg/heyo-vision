import Core
import Foundation

extension DiskStore {
  /// Appends a record as one line of JSON to its kind's log in the folder of the local day of its
  /// wall-clock time. A record of a type the store was not opened with, one whose version stamp
  /// carries another schema, and one longer than `lineLimit` are refused before anything is
  /// written, and so is every record while the marker of a failed `deleteAll` names the current
  /// generation. The record counts as written once its JSON is in the log, even if the newline
  /// after it failed, so the call throws only when the record is not in the log.
  public func append<Payload: RecordPayload>(_ record: Record<Payload>) throws {
    let kind = try registered(Payload.self)
    guard record.version.schema == VersionStamp.currentSchema else {
      throw StoreError.notCurrentSchema(record.version.schema)
    }
    var line = try RecordCoding.encode(record)
    guard line.count <= Self.lineLimit else { throw StoreError.recordTooLong(kind) }
    guard kinds[kind]?.isReadable(line) == true else { throw StoreError.unreadableRecord(kind) }
    line.append(newline)
    guard marked != generation else { throw StoreError.deletionPending }
    let day = Self.dayName(record.time.date, boundary)
    try top.folder(generation).folder(day, create: true).append(line, to: kind + ".jsonl")
  }

  /// Reads every record of one kind, oldest day first, and hands each one to `add` with `value`,
  /// so the store holds one line at a time, whatever the size of the logs. A line that cannot be
  /// read is skipped, counted by cause and left on disk unchanged. So is a log or a day whose path
  /// holds something the store does not use, such as a link, a special file or a file with more
  /// than one link, and an entry in the generation that is not a folder named for a real day.
  /// Both count as damaged, and the other days and kinds read as usual.
  public func records<Payload: RecordPayload, Value: Sendable>(
    _ type: Payload.Type, into value: Value,
    _ add: @Sendable (inout Value, Record<Payload>) -> Void
  ) throws -> StoreRead<Value> {
    let file = try registered(type) + ".jsonl"
    let logs = try top.folder(generation)
    var read = StoreRead(value: value)
    var days: [String] = []
    try logs.forEachName { name in
      if isDay(name), try logs.status(of: name)?.isFolder == true {
        days.append(name)
      } else {
        read.unread[.damaged, default: 0] += 1
      }
    }
    for day in days.sorted(by: { ($0.count, $0) < ($1.count, $1) }) {
      let log: FileHandle?
      do {
        log = try logs.folder(day).file(file, writing: false)
      } catch StoreError.unsupportedEntry {
        read.unread[.damaged, default: 0] += 1
        continue
      }
      guard let log else { continue }
      try readLines(log, limit: Self.lineLimit) { line in
        do {
          add(&read.value, try RecordCoding.decode(type, from: line ?? Data()))
        } catch RecordReadError.newerSchema {
          read.unread[.newerSchema, default: 0] += 1
        } catch RecordReadError.unsupportedSchema {
          read.unread[.olderSchema, default: 0] += 1
        } catch RecordReadError.wrongKind {
          read.unread[.otherKind, default: 0] += 1
        } catch {
          read.unread[.damaged, default: 0] += 1
        }
      }
    }
    return read
  }

  /// The type's kind name, if the store was opened with that type.
  func registered<Payload: RecordPayload>(_ type: Payload.Type) throws -> String {
    guard kinds[Payload.kind]?.type == ObjectIdentifier(type) else {
      throw StoreError.unknownKind(Payload.kind)
    }
    return Payload.kind
  }

  /// The name of the folder for the day that holds `date` under `boundary`, such as `2026-12-15`.
  static func dayName(_ date: Date, _ boundary: DayBoundary) -> String {
    let day = boundary.day(containing: date)
    return String(format: "%04ld-%02ld-%02ld", day.year, day.month, day.day)
  }

  /// Whether `name` is the folder name that `dayName` gives some date under the Gregorian calendar
  /// in UTC, so a name such as `2026-02-30` is not a day. Every name an append writes is one under
  /// any time zone, and a day filed under one zone still reads under a zone that skipped its date.
  func isDay(_ name: String) -> Bool {
    let utc = DayBoundary(timeZone: .gmt)
    guard let parts = name.wholeMatch(of: /([0-9]{4,})-([0-9]{2})-([0-9]{2})/)?.output,
      let date = utc.calendar.date(
        from: DateComponents(year: Int(parts.1), month: Int(parts.2), day: Int(parts.3), hour: 12))
    else { return false }
    return Self.dayName(date, utc) == name
  }
}
