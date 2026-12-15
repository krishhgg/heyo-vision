import Core
import Foundation

private let newline = UInt8(ascii: "\n")

/// One day's counts as saved in `counts.json`.
struct SavedCounts: Codable {
  var schema = VersionStamp.currentSchema
  var counts: DailyCounts
  /// The bytes of each kind's log for the day that `counts` already includes.
  var counted: [String: Int] = [:]
}

/// The two fields a counts file or a log line is checked by before it is used. Neither builds a
/// record. `RecordCoding` stays the only way to read one.
private struct SchemaHeader: Decodable {
  let schema: Int
}

private struct LineHeader: Decodable {
  let kind: String
  let version: SchemaHeader
}

extension DiskStore {
  /// Appends a record as one line of JSON to its kind's log for the local day of its wall-clock
  /// time, then adds it to that day's counts. A record of a type the store was not opened with,
  /// or whose version stamp carries another schema, is refused before anything is written.
  public func append<Payload: RecordPayload>(_ record: Record<Payload>) throws {
    let kind = try registered(Payload.self)
    guard record.version.schema == VersionStamp.currentSchema else {
      throw StoreError.notCurrentSchema(record.version.schema)
    }
    var line = try RecordCoding.encode(record)
    guard kinds[kind]?.isReadable(line) == true else { throw StoreError.unreadableRecord(kind) }
    line.append(newline)
    let day = boundary.day(containing: record.time.date)
    let loaded = try counts(on: day)
    let end = try appendLine(
      line, to: try dayFolder(day, create: true).appending(path: kind + ".jsonl"))
    // A newer build wrote this day's counts, so they stay as they are.
    guard var saved = loaded else { return }
    saved.counts = [day: saved.counts].adding(record, boundary: boundary)[day] ?? saved.counts
    saved.counted[kind] = end
    try save(saved, on: day)
  }

  /// Reads every record of one kind, oldest day first. A line that cannot be read is skipped,
  /// counted by cause and left on disk unchanged.
  public func records<Payload: RecordPayload>(
    _ type: Payload.Type
  ) throws -> StoreRead<[Record<Payload>]> {
    let kind = try registered(type)
    var read = StoreRead<[Record<Payload>]>(value: [])
    for day in try days() {
      let log = try dayFolder(day).appending(path: kind + ".jsonl")
      guard files.fileExists(atPath: log.path) else { continue }
      for line in try readFile(log).split(separator: newline) {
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

  /// Adds a stretch of capture on one stream to the counts of each day it covers.
  public func addCapture(_ stream: CaptureStream, from start: Date, until end: Date) throws {
    let covered = [Day: DailyCounts]()
      .adding(capture: stream, from: start, until: end, boundary: boundary).keys
    for day in covered {
      guard var saved = try counts(on: day) else { continue }
      saved.counts =
        [day: saved.counts]
        .adding(capture: stream, from: start, until: end, boundary: boundary)[day] ?? saved.counts
      try save(saved, on: day)
    }
  }

  /// The counts of every day that has a log or a counts file, brought up to date with the logs.
  /// A day whose counts a newer build wrote is skipped and counted as unread.
  public func dailyCounts() throws -> StoreRead<[Day: DailyCounts]> {
    var read = StoreRead<[Day: DailyCounts]>(value: [:])
    for day in try days() {
      if let saved = try counts(on: day) {
        read.value[day] = saved.counts
      } else {
        read.unread[.newerSchema, default: 0] += 1
      }
    }
    return read
  }

  /// Loads a day's counts, then counts the log lines past the bytes they include. Those lines
  /// belong to an append that stopped before it saved the counts. A counts file that does not
  /// parse is rebuilt from the logs and loses its capture seconds. Returns nil when a newer build
  /// wrote the counts.
  func counts(on day: Day) throws -> SavedCounts? {
    let folder = try dayFolder(day)
    let current = VersionStamp.currentSchema
    var saved = SavedCounts(counts: DailyCounts(day: day))
    let file = folder.appending(path: "counts.json")
    if files.fileExists(atPath: file.path) {
      let data = try readFile(file)
      let schema = try? JSONDecoder().decode(SchemaHeader.self, from: data).schema
      if let schema, schema > current { return nil }
      if schema == current, let parsed = try? JSONDecoder().decode(SavedCounts.self, from: data) {
        saved = parsed
      }
    }
    guard files.fileExists(atPath: folder.path) else { return saved }
    for name in try files.contentsOfDirectory(atPath: folder.path) where name.hasSuffix(".jsonl") {
      let kind = String(name.dropLast(".jsonl".count))
      let handle = try FileHandle(forReadingFrom: folder.appending(path: name))
      defer { try? handle.close() }
      let start = saved.counted[kind] ?? 0
      try handle.seek(toOffset: UInt64(start))
      let tail = try handle.readToEnd() ?? Data()
      guard !tail.isEmpty else { continue }
      let complete = tail.split(separator: newline).filter { line in
        let header = try? JSONDecoder().decode(LineHeader.self, from: line)
        return header?.kind == kind && header?.version.schema == current
      }
      if !complete.isEmpty {
        saved.counts.records[kind, default: 0] += complete.count
      }
      saved.counted[kind] = start + tail.count
    }
    return saved
  }

  func save(_ saved: SavedCounts, on day: Day) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let file = try dayFolder(day, create: true).appending(path: "counts.json")
    try replaceFile(file, contents: try encoder.encode(saved))
  }

  /// Appends one line in a single write and returns the file's new size. If the file ends in a
  /// torn line, the new line starts on a line of its own and the torn bytes stay as they are.
  func appendLine(_ line: Data, to url: URL) throws -> Int {
    if !files.fileExists(atPath: url.path) {
      try makeFile(url, contents: Data())
    }
    let handle = try FileHandle(forUpdating: url)
    defer { try? handle.close() }
    var bytes = line
    let size = try handle.seekToEnd()
    if size > 0 {
      try handle.seek(toOffset: size - 1)
      if try handle.read(upToCount: 1) != Data([newline]) {
        bytes.insert(newline, at: 0)
      }
    }
    try handle.write(contentsOf: bytes)
    return Int(size) + bytes.count
  }

  /// A day's folder in the logs, named like `2026-12-15`.
  func dayFolder(_ day: Day, create: Bool = false) throws -> URL {
    let name = String(format: "%04ld-%02ld-%02ld", day.year, day.month, day.day)
    let folder = logs.appending(path: name, directoryHint: .isDirectory)
    if create {
      try makeFolder(folder)
    }
    return folder
  }

  /// Every day that has a folder in the logs, oldest first.
  func days() throws -> [Day] {
    try files.contentsOfDirectory(atPath: logs.path).sorted().compactMap { name in
      let parts = name.split(separator: "-").compactMap { Int($0) }
      guard parts.count == 3 else { return nil }
      let day = Day(year: parts[0], month: parts[1], day: parts[2])
      return try dayFolder(day).lastPathComponent == name ? day : nil
    }
  }
}
