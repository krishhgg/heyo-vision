import Core
import Foundation

/// One day's `counts.json`. Capture seconds are in no log, so this file is their only copy. The
/// tallies are a cache of what the day's logs hold.
struct SavedCounts: Codable {
  var schema = VersionStamp.currentSchema
  var captureSeconds: [CaptureStream: Double] = [:]
  var logs: [String: Tally] = [:]

  init() {}

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    schema = try container.decode(Int.self, forKey: .schema)
    captureSeconds = try container.decode([CaptureStream: Double].self, forKey: .captureSeconds)
    // Tallies that do not parse are counted again from the logs, so they lose nothing.
    logs = (try? container.decode([String: Tally].self, forKey: .logs)) ?? [:]
  }
}

/// How many lines of one kind's log read back as records, and the log's size and modification
/// time in nanoseconds when they were counted.
struct Tally: Codable, Equatable {
  var records: Int
  var bytes: Int64
  var modified: Int64

  init(records: Int, of status: stat) {
    self.records = records
    bytes = Int64(status.st_size)
    let time = status.st_mtimespec
    modified = Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
  }
}

private struct SchemaHeader: Decodable {
  let schema: Int
}

/// A day's counts as loaded, or why the store cannot use them.
enum DayCounts {
  case usable(SavedCounts, changed: Bool)
  case unusable(UnreadCause)
}

/// The lines of a log. A blank line inside the log is a line, and the end of the last line is not.
func lines(_ data: Data) -> [Data] {
  var lines = data.split(separator: newline, omittingEmptySubsequences: false)
  if lines.last?.isEmpty == true { lines.removeLast() }
  return lines
}

extension DiskStore {
  /// Appends a record as one line of JSON to its kind's log in the folder of the local day of its
  /// wall-clock time, then adds it to that day's counts. A record of a type the store was not
  /// opened with, or whose version stamp carries another schema, is refused before anything is
  /// written.
  public func append<Payload: RecordPayload>(_ record: Record<Payload>) throws {
    let kind = try registered(Payload.self)
    guard record.version.schema == VersionStamp.currentSchema else {
      throw StoreError.notCurrentSchema(record.version.schema)
    }
    var line = try RecordCoding.encode(record)
    guard kinds[kind]?.isReadable(line) == true else { throw StoreError.unreadableRecord(kind) }
    line.append(newline)
    let folder = try layout("logs").folder(dayName(record.time.date), create: true)
    let loaded = try loadCounts(in: folder)
    let tornEnd = try folder.append(line, to: kind + ".jsonl")
    // Counts that a newer build wrote, or that are damaged, stay as they are.
    guard case .usable(var saved, _) = loaded else { return }
    if !tornEnd, let before = saved.logs[kind], let after = try folder.status(of: kind + ".jsonl") {
      saved.logs[kind] = Tally(records: before.records + 1, of: after)
    } else {
      saved.logs[kind] = try tally(kind, in: folder)
    }
    try save(saved, in: folder)
  }

  /// Reads every record of one kind, oldest day first. A line that cannot be read is skipped,
  /// counted by cause and left on disk unchanged.
  public func records<Payload: RecordPayload>(
    _ type: Payload.Type
  ) throws -> StoreRead<[Record<Payload>]> {
    let file = try registered(type) + ".jsonl"
    var read = StoreRead<[Record<Payload>]>(value: [])
    let logs = try layout("logs")
    for (_, name) in try days(in: logs) {
      let folder = try logs.folder(name)
      guard try folder.status(of: file) != nil else { continue }
      for line in lines(try folder.read(file)) {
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
  /// counts a newer build wrote, or whose counts are damaged, keeps its file as it is, so that
  /// day's part of the stretch is not saved.
  public func addCapture(_ stream: CaptureStream, from start: Date, until end: Date) throws {
    let parts = [Day: DailyCounts]()
      .adding(capture: stream, from: start, until: end, boundary: boundary)
    for part in parts.values {
      let folder = try layout("logs").folder(Self.name(of: part.day), create: true)
      guard case .usable(var saved, _) = try loadCounts(in: folder) else { continue }
      saved.captureSeconds[stream, default: 0] += part.captureSeconds[stream] ?? 0
      try save(saved, in: folder)
    }
  }

  /// The counts of every day that has a folder in the logs. Each day's record counts equal the
  /// records `records(_:)` returns from that day's folder. A day whose counts cannot be used is
  /// left out and counted as unread by cause.
  public func dailyCounts() throws -> StoreRead<[Day: DailyCounts]> {
    var read = StoreRead<[Day: DailyCounts]>(value: [:])
    let logs = try layout("logs")
    for (day, name) in try days(in: logs) {
      let folder = try logs.folder(name)
      switch try loadCounts(in: folder) {
      case .usable(let saved, let changed):
        if changed { try save(saved, in: folder) }
        var counts = DailyCounts(day: day)
        counts.captureSeconds = saved.captureSeconds
        counts.records = saved.logs.compactMapValues { $0.records > 0 ? $0.records : nil }
        read.value[day] = counts
      case .unusable(let cause):
        read.unread[cause, default: 0] += 1
      }
    }
    return read
  }

  /// Loads a day's counts and checks each tally against its log. A tally whose log is missing,
  /// has another size or modification time, or whose count is negative, is counted again from
  /// the log, and tallies of kinds the store was not opened with are dropped. A counts file that
  /// does not parse, or holds capture seconds that are negative or not finite, is damaged.
  func loadCounts(in folder: Folder) throws -> DayCounts {
    var saved = SavedCounts()
    if try folder.status(of: "counts.json") != nil {
      let data = try folder.read("counts.json")
      let current = VersionStamp.currentSchema
      guard let schema = try? JSONDecoder().decode(SchemaHeader.self, from: data).schema else {
        return .unusable(.damaged)
      }
      guard schema <= current else { return .unusable(.newerSchema) }
      guard schema == current else { return .unusable(.olderSchema) }
      guard let parsed = try? JSONDecoder().decode(SavedCounts.self, from: data),
        parsed.captureSeconds.values.allSatisfy({ $0.isFinite && $0 >= 0 })
      else { return .unusable(.damaged) }
      saved = parsed
    }
    var changed = false
    for kind in saved.logs.keys where kinds[kind] == nil {
      saved.logs[kind] = nil
      changed = true
    }
    for kind in kinds.keys {
      let found = try folder.status(of: kind + ".jsonl")
      let cached = saved.logs[kind]
      if let found, let cached, cached.records >= 0,
        Tally(records: cached.records, of: found) == cached
      {
        continue
      }
      if found == nil && cached == nil { continue }
      saved.logs[kind] = try tally(kind, in: folder)
      changed = true
    }
    return .usable(saved, changed: changed)
  }

  /// Counts the lines of a kind's log in one day's folder that read back as records of that kind.
  func tally(_ kind: String, in folder: Folder) throws -> Tally? {
    let file = kind + ".jsonl"
    guard let status = try folder.status(of: file), let check = kinds[kind] else { return nil }
    return Tally(records: lines(try folder.read(file)).filter(check.isReadable).count, of: status)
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

  /// The name of the folder for the local day that holds `date`, such as `2026-12-15`.
  func dayName(_ date: Date) -> String {
    Self.name(of: boundary.day(containing: date))
  }

  static func name(of day: Day) -> String {
    String(format: "%04ld-%02ld-%02ld", day.year, day.month, day.day)
  }

  /// The day folders in the logs, oldest first. A folder's name is the day its records and
  /// counts belong to.
  func days(in logs: Folder) throws -> [(day: Day, name: String)] {
    try logs.names().sorted().compactMap { name in
      let parts = name.split(separator: "-").compactMap { Int($0) }
      guard parts.count == 3 else { return nil }
      let day = Day(year: parts[0], month: parts[1], day: parts[2])
      return Self.name(of: day) == name ? (day, name) : nil
    }
  }
}
