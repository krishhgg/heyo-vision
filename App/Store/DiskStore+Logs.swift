import Core
import Foundation

/// One day's `counts.json`. Capture seconds are in no log, so this file is their only copy.
/// Record counts are not saved, because the logs hold them.
struct SavedCounts: Codable {
  var schema = VersionStamp.currentSchema
  var captureSeconds: [CaptureStream: Double] = [:]
}

private struct SchemaHeader: Decodable {
  let schema: Int
}

/// A day's counts or logs that the store cannot use, and why.
struct Unusable: Error {
  let cause: UnreadCause
}

/// The lines of a log. A blank line inside the log is a line, and the end of the last line is not.
func lines(_ data: Data) -> [Data] {
  var lines = data.split(separator: newline, omittingEmptySubsequences: false)
  if lines.last?.isEmpty == true { lines.removeLast() }
  return lines
}

extension DiskStore {
  /// Appends a record as one line of JSON to its kind's log in the folder of the local day of its
  /// wall-clock time. A record of a type the store was not opened with, or whose version stamp
  /// carries another schema, is refused before anything is written. Once the line is written the
  /// append has succeeded, and nothing after it can fail.
  public func append<Payload: RecordPayload>(_ record: Record<Payload>) throws {
    try refuseWhileDeleting()
    let kind = try registered(Payload.self)
    guard record.version.schema == VersionStamp.currentSchema else {
      throw StoreError.notCurrentSchema(record.version.schema)
    }
    var line = try RecordCoding.encode(record)
    guard kinds[kind]?.isReadable(line) == true else { throw StoreError.unreadableRecord(kind) }
    line.append(newline)
    let day = dayName(record.time.date)
    try layout("logs").folder(day, create: true).append(line, to: kind + ".jsonl")
    counted[day]?[kind, default: 0] += 1
  }

  /// Reads every record of one kind, oldest day first. A line that cannot be read is skipped,
  /// counted by cause and left on disk unchanged. So is a log whose path holds something other
  /// than a plain file with one link, and an entry in the logs that is not a folder named for a
  /// real day. Both count as damaged.
  public func records<Payload: RecordPayload>(
    _ type: Payload.Type
  ) throws -> StoreRead<[Record<Payload>]> {
    try refuseWhileDeleting()
    let file = try registered(type) + ".jsonl"
    let logs = try layout("logs")
    let days = try days(in: logs)
    var read = StoreRead<[Record<Payload>]>(value: [], unread: days.unread)
    for (_, name) in days.value {
      let data: Data?
      do {
        data = try logs.folder(name).readIfPresent(file)
      } catch StoreError.unsupportedEntry {
        read.unread[.damaged, default: 0] += 1
        continue
      }
      for line in lines(data ?? Data()) {
        do {
          read.value.append(try RecordCoding.decode(type, from: line))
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

  /// Adds a stretch of capture on one stream to the counts of each day it covers. A day whose
  /// counts cannot be used keeps its file as it is, and so does a day whose total would not be a
  /// finite number, so that day's part of the stretch is not saved.
  public func addCapture(_ stream: CaptureStream, from start: Date, until end: Date) throws {
    try refuseWhileDeleting()
    let parts = [Day: DailyCounts]()
      .adding(capture: stream, from: start, until: end, boundary: boundary)
    for part in parts.values {
      let folder = try layout("logs").folder(Self.name(of: part.day), create: true)
      do {
        var saved = try savedCounts(in: folder)
        let total = saved.captureSeconds[stream, default: 0] + (part.captureSeconds[stream] ?? 0)
        guard total.isFinite else { continue }
        saved.captureSeconds[stream] = total
        try save(saved, in: folder)
      } catch is Unusable {
        continue
      }
    }
  }

  /// The counts of every day that has a folder in the logs. Each day's record counts equal the
  /// records `records(_:)` returns from that day's folder. A day whose capture seconds or logs
  /// cannot be used is left out and counted as unread by cause, and so is an entry in the logs
  /// that is not a folder named for a real day.
  public func dailyCounts() throws -> StoreRead<[Day: DailyCounts]> {
    try refuseWhileDeleting()
    let logs = try layout("logs")
    let days = try days(in: logs)
    var read = StoreRead<[Day: DailyCounts]>(value: [:], unread: days.unread)
    for (day, name) in days.value {
      do {
        let folder = try logs.folder(name)
        var counts = DailyCounts(day: day)
        counts.captureSeconds = try savedCounts(in: folder).captureSeconds
        counts.records = try recordCounts(of: name, in: folder)
        read.value[day] = counts
      } catch let unusable as Unusable {
        read.unread[unusable.cause, default: 0] += 1
      } catch StoreError.unsupportedEntry {
        read.unread[.damaged, default: 0] += 1
      }
    }
    return read
  }

  /// A day's saved capture seconds, or none when the day has no `counts.json`. Counts with a
  /// newer or an older schema, counts that do not parse or hold capture seconds that are
  /// negative or not finite, and a path that holds something other than a plain file with one
  /// link, throw `Unusable`. Any other failure to read is the system's error.
  func savedCounts(in folder: Folder) throws -> SavedCounts {
    let found: Data?
    do {
      found = try folder.readIfPresent("counts.json")
    } catch StoreError.unsupportedEntry {
      throw Unusable(cause: .damaged)
    }
    guard let data = found else { return SavedCounts() }
    guard let schema = try? JSONDecoder().decode(SchemaHeader.self, from: data).schema else {
      throw Unusable(cause: .damaged)
    }
    guard schema <= VersionStamp.currentSchema else { throw Unusable(cause: .newerSchema) }
    guard schema == VersionStamp.currentSchema else { throw Unusable(cause: .olderSchema) }
    guard let saved = try? JSONDecoder().decode(SavedCounts.self, from: data),
      saved.captureSeconds.values.allSatisfy({ $0.isFinite && $0 >= 0 })
    else { throw Unusable(cause: .damaged) }
    return saved
  }

  /// The records in one day's logs by kind. The store counts them from the logs the first time
  /// the day is needed after it opens, keeps them in memory and adds each append. A log whose
  /// path holds something other than a plain file with one link throws `Unusable`.
  func recordCounts(of day: String, in folder: Folder) throws -> [String: Int] {
    if let known = counted[day] { return known }
    var counts: [String: Int] = [:]
    for (kind, check) in kinds {
      let data: Data?
      do {
        data = try folder.readIfPresent(kind + ".jsonl")
      } catch StoreError.unsupportedEntry {
        throw Unusable(cause: .damaged)
      }
      let readable = lines(data ?? Data()).count(where: check.isReadable)
      if readable > 0 { counts[kind] = readable }
    }
    counted[day] = counts
    return counts
  }

  /// Writes the counts whole into the staging folder and renames them over the day's
  /// `counts.json`, so a reader finds the old counts or the new ones.
  func save(_ saved: SavedCounts, in folder: Folder) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let staging = try layout("staging")
    let name = UUID().uuidString
    try staging.create(name, contents: try encoder.encode(saved))
    do {
      try staging.move(name, to: folder, as: "counts.json", replacing: true)
    } catch {
      try? staging.remove(name)
      throw error
    }
  }

  /// Refuses a log whose name matches a registered kind only when case is ignored. A volume that
  /// ignores case would give both spellings one file, so a kind keeps its spelling for good.
  func refuseRespelledKinds() throws {
    let spellings = Dictionary(uniqueKeysWithValues: kinds.keys.map { ($0.lowercased(), $0) })
    let logs = try layout("logs")
    for (_, name) in try days(in: logs).value {
      for file in try logs.folder(name).names() where file.hasSuffix(".jsonl") {
        let kind = String(file.dropLast(".jsonl".count))
        if let registered = spellings[kind.lowercased()], registered != kind {
          throw StoreError.duplicateKind(kind)
        }
      }
    }
  }

  /// The name of the folder for the local day that holds `date`, such as `2026-12-15`.
  func dayName(_ date: Date) -> String {
    Self.name(of: boundary.day(containing: date))
  }

  static func name(of day: Day) -> String {
    String(format: "%04ld-%02ld-%02ld", day.year, day.month, day.day)
  }

  /// The day folders in the logs, oldest first. A folder's name is the day its records and
  /// counts belong to. An entry that is not a folder named for a real Gregorian day, such as
  /// `2026-02-30`, is left out and counted as damaged.
  func days(in logs: Folder) throws -> StoreRead<[(day: Day, name: String)]> {
    var read = StoreRead<[(day: Day, name: String)]>(value: [])
    for name in try logs.names().sorted() {
      let parts = name.split(separator: "-").compactMap { Int($0) }
      let isFolder = try logs.status(of: name).map { $0.st_mode & S_IFMT == S_IFDIR } ?? false
      guard parts.count == 3, isFolder else {
        read.unread[.damaged, default: 0] += 1
        continue
      }
      let day = Day(year: parts[0], month: parts[1], day: parts[2])
      let leap = day.year % 4 == 0 && (day.year % 100 != 0 || day.year % 400 == 0)
      let lengths = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
      guard Self.name(of: day) == name, (1...12).contains(day.month),
        (1...lengths[day.month - 1]).contains(day.day)
      else {
        read.unread[.damaged, default: 0] += 1
        continue
      }
      read.value.append((day, name))
    }
    return read
  }
}
