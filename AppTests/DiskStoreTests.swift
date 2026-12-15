import Core
import Foundation
import Testing

private let boot = UUID()
private let utc = TimeZone.gmt
private var fileManager: FileManager { .default }

/// A synthetic decision input, so the tests have a second kind of record.
private struct Probe: DecisionInput {
  static let kind = "probe"
  var value: Int
}

/// A kind whose name differs from `Probe`'s only in case.
private struct CapitalProbe: DecisionInput {
  static let kind = "Probe"
  var value: Int
}

/// Another type that claims `Probe`'s kind name.
private struct ImpostorProbe: DecisionInput {
  static let kind = "probe"
  var other: String
}

private func time(_ date: Date) -> RecordTime {
  RecordTime(boot: boot, monotonic: MonotonicTime(nanoseconds: 1), date: date)
}

private func gap(_ number: Int, at date: Date) -> Record<CaptureGap> {
  Record(
    id: RecordID(rawValue: "gap-\(number)"), time: time(date), version: VersionStamp(appBuild: "1"),
    payload: CaptureGap(stream: .input, reason: .userPaused, start: time(date), end: time(date)))
}

private func probe(_ value: Int, at date: Date) -> Record<Probe> {
  Record(
    id: RecordID(rawValue: "probe-\(value)"), time: time(date),
    version: VersionStamp(appBuild: "1"), payload: Probe(value: value))
}

private func noon() throws -> Date {
  try Date("2026-12-15T12:00:00Z", strategy: .iso8601)
}

private let december15 = Day(year: 2026, month: 12, day: 15)

/// Bytes that stand in for a screenshot. They are made here, so no image is committed.
private func syntheticImage(_ seed: UInt8) -> Data {
  Data((0..<4096).map { UInt8(truncatingIfNeeded: $0) ^ seed })
}

/// Runs `body` with a fresh temporary folder, and removes the folder afterward.
private func withTemporaryFolder(_ body: (URL) async throws -> Void) async throws {
  let folder = fileManager.temporaryDirectory.appending(
    path: "DiskStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  try fileManager.createDirectory(at: folder, withIntermediateDirectories: false)
  defer { try? fileManager.removeItem(at: folder) }
  try await body(folder)
}

/// Runs `body` with the path of a store root in a fresh temporary folder, and checks that nothing
/// was written next to the root.
private func withRoot(_ body: (URL) async throws -> Void) async throws {
  try await withTemporaryFolder { folder in
    let root = folder.appending(path: "Store", directoryHint: .isDirectory)
    try await body(root)
    #expect(try fileManager.contentsOfDirectory(atPath: folder.path) == ["Store"])
  }
}

private let standardKinds: [any RecordPayload.Type] = [CaptureGap.self, Probe.self]

private func makeStore(
  _ root: URL, zone: TimeZone = utc, kinds: [any RecordPayload.Type] = standardKinds
) async throws -> DiskStore {
  try await DiskStore(root: root, boundary: DayBoundary(timeZone: zone), kinds: kinds)
}

/// Opens a store at `root`. A store released just before can hold the root for a moment longer,
/// until the runtime drops its last reference, so this waits up to two seconds for the lock.
private func open(
  _ root: URL, zone: TimeZone = utc, kinds: [any RecordPayload.Type] = standardKinds
) async throws -> DiskStore {
  for _ in 0..<200 {
    do {
      return try await makeStore(root, zone: zone, kinds: kinds)
    } catch StoreError.rootInUse {
      try await Task.sleep(for: .milliseconds(10))
    }
  }
  return try await makeStore(root, zone: zone, kinds: kinds)
}

/// Opens a store at `root`, runs `body` with it and releases it.
private func reopening(
  _ root: URL, zone: TimeZone = utc, kinds: [any RecordPayload.Type] = standardKinds,
  _ body: (DiskStore) async throws -> Void
) async throws {
  try await body(try await open(root, zone: zone, kinds: kinds))
}

/// Runs `body` with a store in a fresh temporary folder.
private func withStore(
  zone: TimeZone = utc, _ body: (DiskStore, URL) async throws -> Void
) async throws {
  try await withRoot { root in
    try await reopening(root, zone: zone) { store in try await body(store, root) }
  }
}

private func log(_ kind: String, on day: String, in root: URL) -> URL {
  root.appending(path: "logs/\(day)/\(kind).jsonl")
}

private func appendBytes(_ data: Data, to url: URL) throws {
  let handle = try FileHandle(forWritingTo: url)
  defer { try? handle.close() }
  try handle.seekToEnd()
  try handle.write(contentsOf: data)
}

private func readFile(_ url: URL) throws -> Data {
  let handle = try FileHandle(forReadingFrom: url)
  defer { try? handle.close() }
  return try handle.readToEnd() ?? Data()
}

private func setMode(_ mode: Int, of url: URL) throws {
  try fileManager.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
}

/// Every path under `root` with its bytes, or nil for a folder.
private func snapshot(_ root: URL) throws -> [String: Data?] {
  var tree: [String: Data?] = [:]
  for path in try fileManager.subpathsOfDirectory(atPath: root.path) {
    var isFolder: ObjCBool = false
    let url = root.appending(path: path)
    _ = fileManager.fileExists(atPath: url.path, isDirectory: &isFolder)
    tree[path] = isFolder.boolValue ? .some(nil) : try readFile(url)
  }
  return tree
}

/// Checks that every folder from `root` down is 0700 and every file 0600, and returns how many
/// entries it checked.
private func expectPrivateModes(under root: URL) throws -> Int {
  let paths = [""] + (try fileManager.subpathsOfDirectory(atPath: root.path))
  for path in paths {
    let attributes = try fileManager.attributesOfItem(atPath: root.appending(path: path).path)
    let mode = try #require(attributes[.posixPermissions] as? Int)
    let isFolder = attributes[.type] as? FileAttributeType == .typeDirectory
    #expect(mode == (isFolder ? 0o700 : 0o600), "\(path)")
  }
  return paths.count
}

private func isExcludedFromBackup(_ root: URL) throws -> Bool? {
  try URL(filePath: root.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
    .isExcludedFromBackup
}

/// The entry at `url` as it is, without following a symlink.
private func entryStatus(_ url: URL) throws -> stat {
  var status = stat()
  guard lstat(url.path, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
  return status
}

/// Puts an entry of the named type at `url`. A link points at, or shares the file of, `target`.
private func place(_ type: String, at url: URL, target: URL) throws {
  switch type {
  case "folder": try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
  case "symlink": try fileManager.createSymbolicLink(at: url, withDestinationURL: target)
  case "fifo": guard mkfifo(url.path, 0o600) == 0 else { throw POSIXError(.EIO) }
  default: try fileManager.linkItem(at: target, to: url)
  }
}

/// Creates a chain of `depth` folders named `a` inside `folder`, through descriptors, because the
/// chain's path is longer than a path may be.
private func nest(_ depth: Int, in folder: URL) throws {
  var descriptor = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY)
  for _ in 0..<depth {
    guard descriptor >= 0, mkdirat(descriptor, "a", 0o700) == 0 else { throw POSIXError(.EIO) }
    let child = openat(descriptor, "a", O_RDONLY | O_DIRECTORY)
    close(descriptor)
    descriptor = child
  }
  close(descriptor)
}

/// Removes a chain that `nest` made, one level at a time from the top, since `FileManager` cannot
/// reach its bottom.
private func removeNest(in folder: URL) throws {
  let base = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY)
  defer { close(base) }
  while true {
    let first = openat(base, "a", O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard first >= 0 else { return }
    let deeper = renameat(first, "a", base, "next") == 0
    close(first)
    guard unlinkat(base, "a", AT_REMOVEDIR) == 0 else { throw POSIXError(.EIO) }
    if !deeper { return }
    guard renameat(base, "next", base, "a") == 0 else { throw POSIXError(.EIO) }
  }
}

/// Sets or clears the user immutable flag, which stops even the owner from changing, renaming or
/// removing the entry.
private func setImmutable(_ on: Bool, _ url: URL) throws {
  try fileManager.setAttributes([.immutable: on], ofItemAtPath: url.path)
}

/// Sets or clears the user append-only flag. A folder with it gains entries and loses none, so
/// nothing in it can be renamed or removed.
private func setAppendOnly(_ on: Bool, _ url: URL) throws {
  try fileManager.setAttributes([.appendOnly: on], ofItemAtPath: url.path)
}

/// Checks `found` over and over for up to ten seconds, while a store call runs in another task,
/// and returns its first value.
private func poll<Value>(_ found: () -> Value?) throws -> Value {
  let clock = ContinuousClock()
  let deadline = clock.now + .seconds(10)
  while clock.now < deadline {
    if let value = found() { return value }
  }
  throw POSIXError(.ETIMEDOUT)
}

/// The first entry in `folder` that holds an entry named `inner`.
private func entry(holding inner: String, in folder: URL) -> String? {
  let names = (try? fileManager.contentsOfDirectory(atPath: folder.path)) ?? []
  return names.first {
    fileManager.fileExists(atPath: folder.appending(path: "\($0)/\(inner)").path)
  }
}

private let emptyLayout = ["captured", "logs", "staging"]

/// Ways another program can change an export while it runs.
enum ExportChange: CaseIterable, Sendable {
  /// Moves the folder export is building elsewhere and puts a folder of its own at that name.
  case replacesTheDraft
  /// Moves the folder export is building into the store.
  case movesTheDraftIntoTheStore
  /// Moves the folder that holds the destination into the store.
  case movesTheParentIntoTheStore
}

/// The steps of a delete-all, each one a point where the app can be killed.
enum DeleteAllStep: CaseIterable, Sendable {
  case committed, movedLogs, movedCaptured, movedStaging, removedPartway, removedAll
}

struct DiskStoreTests {
  @Test func readsBackWhatItAppended() async throws {
    try await withStore { store, _ in
      let written = try (1...3).map { gap($0, at: try noon().addingTimeInterval(Double($0))) }
      for record in written { try await store.append(record) }
      let read = try await store.records(CaptureGap.self)
      #expect(read.value == written)
      #expect(read.unread.isEmpty)
    }
  }

  @Test func keepsKindsApart() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      try await store.append(probe(7, at: try noon()))
      try await store.append(gap(2, at: try noon()))
      let gaps = try await store.records(CaptureGap.self)
      let probes = try await store.records(Probe.self)
      #expect(gaps.value.map(\.id.rawValue) == ["gap-1", "gap-2"])
      #expect(probes.value.map(\.payload) == [Probe(value: 7)])
      #expect(gaps.unread.isEmpty && probes.unread.isEmpty)
      let folder = root.appending(path: "logs/2026-12-15").path
      let names = try fileManager.contentsOfDirectory(atPath: folder).sorted()
      #expect(names == ["captureGap.jsonl", "probe.jsonl"])
      let counts = try await store.dailyCounts().value[december15]
      #expect(counts?.records == ["captureGap": 2, "probe": 1])
    }
  }

  @Test func refusesKindsThatDifferOnlyInCase() async throws {
    try await withRoot { root in
      await #expect(throws: StoreError.duplicateKind("Probe")) {
        try await DiskStore(
          root: root, boundary: DayBoundary(timeZone: utc),
          kinds: [Probe.self, CapitalProbe.self])
      }
      await #expect(throws: StoreError.duplicateKind("probe")) {
        try await DiskStore(
          root: root, boundary: DayBoundary(timeZone: utc), kinds: [Probe.self, Probe.self])
      }
      await #expect(throws: StoreError.badName("../escape")) {
        try await DiskStore(
          root: root, boundary: DayBoundary(timeZone: utc), kinds: [BadKind.self])
      }
      #expect(!fileManager.fileExists(atPath: root.path))
      try fileManager.createDirectory(at: root, withIntermediateDirectories: false)
    }
  }

  @Test func refusesATypeItWasNotOpenedWith() async throws {
    try await withRoot { root in
      let store = try await DiskStore(
        root: root, boundary: DayBoundary(timeZone: utc), kinds: [CaptureGap.self])
      await #expect(throws: StoreError.unknownKind("probe")) {
        try await store.append(probe(1, at: try noon()))
      }
      await #expect(throws: StoreError.unknownKind("probe")) {
        try await store.records(Probe.self)
      }
      #expect(try snapshot(root).keys.sorted() == emptyLayout)
    }
  }

  @Test func refusesAnotherTypeWithARegisteredKindName() async throws {
    try await withStore { store, _ in
      let record = Record(
        id: RecordID(rawValue: "impostor"), time: time(try noon()),
        version: VersionStamp(appBuild: "1"), payload: ImpostorProbe(other: "x"))
      await #expect(throws: StoreError.unknownKind("probe")) { try await store.append(record) }
    }
  }

  @Test func skipsATornLastLineAndNeverRewritesIt() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      let file = log("captureGap", on: "2026-12-15", in: root)
      let whole = try RecordCoding.encode(gap(2, at: try noon()))
      try appendBytes(whole.prefix(whole.count / 2), to: file)
      let torn = try readFile(file)

      var read = try await store.records(CaptureGap.self)
      #expect(read.value.map(\.id.rawValue) == ["gap-1"])
      #expect(read.unread == [.damaged: 1])

      try await store.append(gap(3, at: try noon()))
      read = try await store.records(CaptureGap.self)
      #expect(read.value.map(\.id.rawValue) == ["gap-1", "gap-3"])
      #expect(read.unread == [.damaged: 1])
      #expect(try readFile(file).prefix(torn.count) == torn)
      let counts = try await store.dailyCounts().value[december15]
      #expect(counts?.records == ["captureGap": 2])
    }
  }

  @Test func countsABlankInteriorLineAsDamaged() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      try appendBytes(Data("\n".utf8), to: log("captureGap", on: "2026-12-15", in: root))
      try await store.append(gap(2, at: try noon()))
      let read = try await store.records(CaptureGap.self)
      #expect(read.value.map(\.id.rawValue) == ["gap-1", "gap-2"])
      #expect(read.unread == [.damaged: 1])
      #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 2])
    }
  }

  @Test func leavesANewerSchemaLineUntouchedAndUncounted() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      // A newer build appended this line and its counts are not ours to read.
      let encoded = String(decoding: try RecordCoding.encode(gap(2, at: try noon())), as: UTF8.self)
      #expect(encoded.contains("\"schema\":1"))
      let newer = Data((encoded.replacing("\"schema\":1", with: "\"schema\":2") + "\n").utf8)
      let file = log("captureGap", on: "2026-12-15", in: root)
      try appendBytes(newer, to: file)
      try await store.append(gap(3, at: try noon()))

      let read = try await store.records(CaptureGap.self)
      #expect(read.value.map(\.id.rawValue) == ["gap-1", "gap-3"])
      #expect(read.unread == [.newerSchema: 1])
      let bytes = try readFile(file)
      #expect(bytes.split(separator: UInt8(ascii: "\n"))[1] == newer.dropLast())
      let counts = try await store.dailyCounts().value[december15]
      #expect(counts?.records == ["captureGap": 2])
    }
  }

  @Test func refusesARecordWithAnotherSchema() async throws {
    try await withStore { store, root in
      let stamp = try JSONDecoder().decode(
        VersionStamp.self, from: Data(#"{"schema":2,"appBuild":"1"}"#.utf8))
      let newer = Record(
        id: RecordID(rawValue: "probe-2"), time: time(try noon()), version: stamp,
        payload: Probe(value: 2))
      await #expect(throws: StoreError.notCurrentSchema(2)) { try await store.append(newer) }
      #expect(!fileManager.fileExists(atPath: log("probe", on: "2026-12-15", in: root).path))
      let read = try await store.records(Probe.self)
      #expect(read.value.isEmpty && read.unread.isEmpty)
      #expect(try await store.dailyCounts().value[december15]?.records ?? [:] == [:])
    }
  }

  @Test func countsOnlyLinesThatReadBackAsRecords() async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(probe(1, at: try noon())) }
      // The app was killed after writing a line with a kind and a version and nothing else.
      let bare = Data((#"{"kind":"probe","version":{"schema":1}}"# + "\n").utf8)
      try appendBytes(bare, to: log("probe", on: "2026-12-15", in: root))
      try await reopening(root) { store in
        let read = try await store.records(Probe.self)
        #expect(read.value.map(\.payload) == [Probe(value: 1)])
        #expect(read.unread == [.damaged: 1])
        #expect(try await store.dailyCounts().value[december15]?.records == ["probe": 1])
      }
    }
  }

  @Test func leavesNewerCountsAlone() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      try await store.addCapture(.input, from: try noon(), until: try noon().addingTimeInterval(5))
      let file = root.appending(path: "logs/2026-12-15/counts.json")
      let newer = Data(#"{"schema":2,"future":true}"#.utf8)
      try fileManager.removeItem(at: file)
      try newer.write(to: file)
      try await store.append(gap(2, at: try noon()))
      #expect(try readFile(file) == newer)
      let counts = try await store.dailyCounts()
      #expect(counts.value.isEmpty)
      #expect(counts.unread == [.newerSchema: 1])
      #expect(try await store.records(CaptureGap.self).value.count == 2)
    }
  }

  @Test(arguments: [
    #"{"schema":1,"captureSeconds":{"input":"#, #"{"schema":1,"captureSeconds":{"input":-5}}"#,
  ])
  func reportsDamagedCountsAndKeepsThem(contents: String) async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      try await store.addCapture(.input, from: try noon(), until: try noon().addingTimeInterval(5))
      let file = root.appending(path: "logs/2026-12-15/counts.json")
      let damaged = Data(contents.utf8)
      try fileManager.removeItem(at: file)
      try damaged.write(to: file)

      var counts = try await store.dailyCounts()
      #expect(counts.value.isEmpty)
      #expect(counts.unread == [.damaged: 1])
      try await store.append(gap(2, at: try noon()))
      try await store.addCapture(.input, from: try noon(), until: try noon().addingTimeInterval(5))
      #expect(try readFile(file) == damaged)
      counts = try await store.dailyCounts()
      #expect(counts.unread == [.damaged: 1])
      #expect(try await store.records(CaptureGap.self).value.count == 2)
    }
  }

  @Test func countsEachRecordOnItsLocalDay() async throws {
    let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    try await withStore(zone: zone) { store, root in
      // Midnight starting 2026-12-15 in Los Angeles.
      let midnight = try Date("2026-12-15T08:00:00Z", strategy: .iso8601)
      try await store.append(gap(1, at: midnight.addingTimeInterval(-0.001)))
      try await store.append(gap(2, at: midnight))
      try await store.append(gap(3, at: midnight.addingTimeInterval(60)))
      try await store.addCapture(
        .gaze, from: midnight.addingTimeInterval(-1800), until: midnight.addingTimeInterval(600))

      let counts = try await store.dailyCounts().value
      #expect(counts[december14]?.records == ["captureGap": 1])
      #expect(counts[december15]?.records == ["captureGap": 2])
      #expect(counts[december14]?.captureSeconds == [.gaze: 1800])
      #expect(counts[december15]?.captureSeconds == [.gaze: 600])
      #expect(
        try await store.records(CaptureGap.self).value.map(\.id.rawValue) == [
          "gap-1", "gap-2", "gap-3",
        ])
      let folders = try fileManager.contentsOfDirectory(atPath: root.appending(path: "logs").path)
      #expect(folders.sorted() == ["2026-12-14", "2026-12-15"])
    }
  }

  @Test func filesCountsUnderTheirFoldersDay() async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        try await store.addCapture(
          .input, from: try noon(), until: try noon().addingTimeInterval(9))
      }
      let logs = root.appending(path: "logs")
      try fileManager.moveItem(
        at: logs.appending(path: "2026-12-15"), to: logs.appending(path: "2026-12-16"))
      try await reopening(root) { store in
        let december16 = Day(year: 2026, month: 12, day: 16)
        let counts = try await store.dailyCounts().value
        #expect(Array(counts.keys) == [december16])
        #expect(counts[december16]?.day == december16)
        #expect(counts[december16]?.records == ["captureGap": 1])
        #expect(counts[december16]?.captureSeconds == [.input: 9])
      }
    }
  }

  @Test func countsLinesTheLogsGainedWhileTheStoreWasClosed() async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        try await store.addCapture(
          .input, from: try noon(), until: try noon().addingTimeInterval(30))
      }
      // An earlier build was killed after the log write of an append and before it saved counts.
      var line = try RecordCoding.encode(gap(2, at: try noon()))
      line.append(UInt8(ascii: "\n"))
      try appendBytes(line, to: log("captureGap", on: "2026-12-15", in: root))
      // On a day with no counts file yet, the first append was killed the same way.
      let nextDay = root.appending(path: "logs/2026-12-16")
      try fileManager.createDirectory(at: nextDay, withIntermediateDirectories: false)
      var nextLine = try RecordCoding.encode(gap(3, at: try noon().addingTimeInterval(86_400)))
      nextLine.append(UInt8(ascii: "\n"))
      try nextLine.write(to: nextDay.appending(path: "captureGap.jsonl"))

      try await reopening(root) { reopened in
        var counts = try await reopened.dailyCounts().value
        #expect(counts[december15]?.records == ["captureGap": 2])
        #expect(counts[december15]?.captureSeconds == [.input: 30])
        #expect(counts[Day(year: 2026, month: 12, day: 16)]?.records == ["captureGap": 1])

        try await reopened.append(gap(4, at: try noon()))
        counts = try await reopened.dailyCounts().value
        #expect(counts[december15]?.records == ["captureGap": 3])
        #expect(counts[december15]?.captureSeconds == [.input: 30])
        #expect(try await reopened.records(CaptureGap.self).value.count == 4)
      }
    }
  }

  @Test(arguments: ["truncated", "removed"])
  func recountsALogThatShrankOrDisappeared(change: String) async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        for number in 1...3 { try await store.append(gap(number, at: try noon())) }
        try await store.addCapture(.gaze, from: try noon(), until: try noon().addingTimeInterval(4))
      }
      let file = log("captureGap", on: "2026-12-15", in: root)
      if change == "truncated" {
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.close()
      } else {
        try fileManager.removeItem(at: file)
      }
      try await reopening(root) { store in
        var counts = try await store.dailyCounts().value[december15]
        #expect(counts?.records == [:])
        #expect(counts?.captureSeconds == [.gaze: 4])
        try await store.append(gap(4, at: try noon()))
        counts = try await store.dailyCounts().value[december15]
        #expect(counts?.records == ["captureGap": 1])
        #expect(try await store.records(CaptureGap.self).value.map(\.id.rawValue) == ["gap-4"])
      }
    }
  }

  @Test(arguments: [2, 0, -1, Int.max])
  func ignoresRecordCountsAnEarlierBuildSaved(saved: Int) async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      // An earlier build saved each log's record count with the log's size and modification
      // time. This one matches the log on both and claims another count.
      let status = try entryStatus(log("captureGap", on: "2026-12-15", in: root))
      let time = status.st_mtimespec
      let modified = Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec)
      let counts =
        #"{"captureSeconds":{},"logs":{"captureGap":{"bytes":\#(status.st_size),"#
        + #""modified":\#(modified),"records":\#(saved)}},"schema":1}"#
      try Data(counts.utf8).write(to: root.appending(path: "logs/2026-12-15/counts.json"))
      #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 1])
      try await store.append(gap(2, at: try noon()))
      #expect(try await store.records(CaptureGap.self).value.count == 2)
      #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 2])
    }
  }

  @Test func recountsAfterAnEditThatKeepsTheLength() async throws {
    try await withRoot { root in
      let file = log("captureGap", on: "2026-12-15", in: root)
      try await reopening(root) { store in
        for number in 1...2 { try await store.append(gap(number, at: try noon())) }
      }
      let before = try fileManager.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
      let text = String(decoding: try readFile(file), as: UTF8.self)
      let edited = try #require(text.firstRange(of: "\"schema\":1"))
      let handle = try FileHandle(forWritingTo: file)
      try handle.seek(
        toOffset: UInt64(text.utf8.distance(from: text.startIndex, to: edited.lowerBound)))
      try handle.write(contentsOf: Data("\"schema\":2".utf8))
      try handle.close()
      #expect(try readFile(file).count == text.utf8.count)
      let after = try fileManager.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
      try #require(before != after)
      try await reopening(root) { store in
        let read = try await store.records(CaptureGap.self)
        #expect(read.value.map(\.id.rawValue) == ["gap-2"])
        #expect(read.unread == [.newerSchema: 1])
        #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 1])
      }
    }
  }

  @Test(arguments: [(-0.001, false), (0, true), (3600, true)])
  func sweepsAnItemFrom336Hours(offset: Double, swept: Bool) async throws {
    try await withStore { store, _ in
      let created = try noon()
      try await store.put(syntheticImage(1), id: "crop-1.png", created: time(created))
      let now = created.addingTimeInterval(336 * 3600 + offset)
      let report = try await store.sweepExpired(now: now)
      #expect(report == SweepReport(expired: swept ? ["crop-1.png"] : []))
      #expect(try await store.items().value.map(\.id) == (swept ? [] : ["crop-1.png"]))
    }
  }

  @Test func sweepLeavesLogsAndCountsAlone() async throws {
    try await withStore { store, _ in
      try await store.append(gap(1, at: try noon()))
      try await store.addCapture(.screen, from: try noon(), until: try noon().addingTimeInterval(5))
      try await store.put(Data("an answer".utf8), id: "answer-1.txt", created: time(try noon()))
      let counts = try await store.dailyCounts()
      let years = try noon().addingTimeInterval(3 * 365 * 86_400)
      #expect(try await store.sweepExpired(now: years).expired == ["answer-1.txt"])
      #expect(try await store.records(CaptureGap.self).value == [gap(1, at: try noon())])
      #expect(try await store.dailyCounts().value == counts.value)
    }
  }

  @Test func deletesAnItemWhoseCreationTimeIsDamagedAndSaysSo() async throws {
    try await withStore { store, root in
      try await store.put(Data("text".utf8), id: "answer-2.txt", created: time(try noon()))
      try await store.put(Data("text".utf8), id: "answer-3.txt", created: time(try noon()))
      try Data("{}".utf8).write(to: root.appending(path: "captured/answer-2.txt/created.json"))
      try fileManager.removeItem(at: root.appending(path: "captured/answer-3.txt/created.json"))
      #expect(try await store.items().unread == [.damaged: 2])
      let report = try await store.sweepExpired(now: try noon())
      #expect(report == SweepReport(deletedEarly: ["answer-2.txt", "answer-3.txt"]))
      #expect(
        try fileManager.contentsOfDirectory(atPath: root.appending(path: "captured").path) == [])
    }
  }

  @Test func keepsAnItemWhoseCreationTimeCannotBeReadForNow() async throws {
    try await withStore { store, root in
      try await store.put(Data("text".utf8), id: "answer-4.txt", created: time(try noon()))
      let created = root.appending(path: "captured/answer-4.txt/created.json")
      try setMode(0o000, of: created)
      defer { try? setMode(0o600, of: created) }
      let years = try noon().addingTimeInterval(3 * 365 * 86_400)
      #expect(try await store.items().unread == [.unavailable: 1])
      #expect(try await store.sweepExpired(now: years) == SweepReport(unreadable: ["answer-4.txt"]))
      try setMode(0o600, of: created)
      #expect(try await store.sweepExpired(now: years) == SweepReport(expired: ["answer-4.txt"]))
    }
  }

  @Test func keepsSweepingPastAnItemItCannotDelete() async throws {
    try await withStore { store, root in
      for number in 1...3 {
        try await store.put(
          syntheticImage(UInt8(number)), id: "crop-\(number).png", created: time(try noon()))
      }
      let stuck = root.appending(path: "captured/crop-1.png/crop-1.png")
      try fileManager.setAttributes([.immutable: true], ofItemAtPath: stuck.path)
      defer { try? fileManager.setAttributes([.immutable: false], ofItemAtPath: stuck.path) }
      let years = try noon().addingTimeInterval(3 * 365 * 86_400)
      var report = try await store.sweepExpired(now: years)
      #expect(
        report
          == SweepReport(expired: ["crop-2.png", "crop-3.png"], failed: ["captured/crop-1.png"]))
      #expect(try await store.items().value.map(\.id) == ["crop-1.png"])
      try fileManager.setAttributes([.immutable: false], ofItemAtPath: stuck.path)
      report = try await store.sweepExpired(now: years)
      #expect(report == SweepReport(expired: ["crop-1.png"]))
    }
  }

  @Test func storesItemsUnderCheckedIdentifiers() async throws {
    try await withStore { store, root in
      let image = syntheticImage(2)
      try await store.put(image, id: "crop-2.png", created: time(try noon()))
      #expect(try await store.content(of: "crop-2.png") == image)
      #expect(
        try await store.items().value == [StoredItem(id: "crop-2.png", created: time(try noon()))])
      await #expect(throws: StoreError.itemExists("crop-2.png")) {
        try await store.put(Data(), id: "crop-2.png", created: time(try noon()))
      }
      let bad = [
        "../escape", ".hidden", "a/b", "", "created.json", "CREATED.JSON", "Crop-2.png",
        "crop-\u{e9}.png", String(repeating: "a", count: 129),
      ]
      for id in bad {
        await #expect(throws: StoreError.badName(id)) {
          try await store.put(syntheticImage(9), id: id, created: time(try noon()))
        }
      }
      #expect(
        try fileManager.contentsOfDirectory(atPath: root.appending(path: "staging").path) == [])
      #expect(try await store.content(of: "crop-2.png") == image)
    }
  }

  @Test func removesAFailedDraftAtOnceAndSweepsLeftovers() async throws {
    try await withStore { store, root in
      let captured = root.appending(path: "captured")
      let staging = root.appending(path: "staging")
      try setMode(0o500, of: captured)
      defer { try? setMode(0o700, of: captured) }
      await #expect(throws: (any Error).self) {
        try await store.put(syntheticImage(8), id: "crop-8.png", created: time(try noon()))
      }
      #expect(try fileManager.contentsOfDirectory(atPath: staging.path) == [])
      try setMode(0o700, of: captured)

      // A draft whose cleanup failed earlier.
      let leftover = staging.appending(path: "draft")
      try fileManager.createDirectory(at: leftover, withIntermediateDirectories: false)
      try syntheticImage(8).write(to: leftover.appending(path: "crop-8.png"))
      #expect(try await store.sweepExpired(now: try noon()) == SweepReport())
      #expect(try fileManager.contentsOfDirectory(atPath: staging.path) == [])
    }
  }

  @Test func marksTheRootExcludedFromBackupOnEveryOpen() async throws {
    try await withRoot { root in
      try await reopening(root) { _ in }
      #expect(try isExcludedFromBackup(root) == true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = false
      var url = root
      try url.setResourceValues(values)
      #expect(try isExcludedFromBackup(root) == false)
      try await reopening(root) { _ in }
      #expect(try isExcludedFromBackup(root) == true)
    }
  }

  @Test func refusesASecondStoreOnTheSameRoot() async throws {
    try await withRoot { root in
      try await reopening(root) { first in
        try await first.append(gap(1, at: try noon()))
        await #expect(throws: StoreError.rootInUse) { try await makeStore(root) }
        try await first.append(gap(2, at: try noon()))
      }
      try await reopening(root) { second in
        let counts = try await second.dailyCounts().value[december15]
        #expect(try await second.records(CaptureGap.self).value.count == 2)
        #expect(counts?.records == ["captureGap": 2])
      }
    }
  }

  @Test func refusesASymlinkRoot() async throws {
    try await withTemporaryFolder { folder in
      let real = folder.appending(path: "Real", directoryHint: .isDirectory)
      try fileManager.createDirectory(at: real, withIntermediateDirectories: false)
      let link = folder.appending(path: "Store", directoryHint: .isDirectory)
      try fileManager.createSymbolicLink(at: link, withDestinationURL: real)
      await #expect(throws: StoreError.unsupportedEntry(link.path)) { try await makeStore(link) }
      #expect(try fileManager.contentsOfDirectory(atPath: real.path) == [])
    }
  }

  @Test func neverWritesThroughASymlinkUnderTheRoot() async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "target.jsonl")
      try Data().write(to: target)
      try await withRoot { root in
        let captured = root.appending(path: "captured")
        try await reopening(root) { store in
          try await store.append(gap(1, at: try noon()))
          try fileManager.removeItem(at: captured)
          try fileManager.createSymbolicLink(at: captured, withDestinationURL: outside)
          await #expect(throws: StoreError.unsupportedEntry("captured")) {
            try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
          }
          let file = log("captureGap", on: "2026-12-15", in: root)
          try fileManager.removeItem(at: file)
          try fileManager.createSymbolicLink(at: file, withDestinationURL: target)
          await #expect(throws: StoreError.unsupportedEntry("logs/2026-12-15/captureGap.jsonl")) {
            try await store.append(gap(2, at: try noon()))
          }
          let read = try await store.records(CaptureGap.self)
          #expect(read.value.isEmpty && read.unread == [.damaged: 1])
          // Delete-all removes the symlinks themselves and nothing they point to.
          try await store.deleteAll()
          #expect(try snapshot(root).keys.sorted() == emptyLayout)
        }
        try fileManager.removeItem(at: captured)
        try fileManager.createSymbolicLink(at: captured, withDestinationURL: outside)
        await #expect(throws: StoreError.unsupportedEntry("captured")) { try await open(root) }
        try fileManager.removeItem(at: captured)
        try await reopening(root) { _ in }
      }
      #expect(try fileManager.contentsOfDirectory(atPath: outside.path) == ["target.jsonl"])
      #expect(try readFile(target).isEmpty)
    }
  }

  @Test func exportsACopyAndLeavesTheStoreAsItWas() async throws {
    try await withTemporaryFolder { outside in
      try await withStore { store, root in
        try await store.append(gap(1, at: try noon()))
        try await store.put(syntheticImage(3), id: "crop-3.png", created: time(try noon()))
        let before = try snapshot(root)
        let destination = outside.appending(path: "Export")

        try await store.export(to: destination)
        #expect(try snapshot(root) == before)
        let exported = try snapshot(destination)
        #expect(exported.keys.sorted() == before.keys.filter { $0 != "staging" }.sorted())
        #expect(
          exported["logs/2026-12-15/captureGap.jsonl"]
            == before["logs/2026-12-15/captureGap.jsonl"])
        #expect(exported["captured/crop-3.png/crop-3.png"] == .some(.some(syntheticImage(3))))
        await #expect(throws: POSIXError(.EEXIST)) { try await store.export(to: destination) }
        await #expect(throws: StoreError.destinationInsideStore) {
          try await store.export(to: root.appending(path: "captured/export"))
        }
        await #expect(throws: POSIXError(.EEXIST)) {
          try await store.export(to: root.deletingLastPathComponent())
        }
        #expect(try snapshot(root) == before)
      }
    }
  }

  @Test func exportsCopiesWithPrivateModes() async throws {
    try await withTemporaryFolder { outside in
      try await withStore { store, root in
        try await store.append(gap(1, at: try noon()))
        try await store.put(syntheticImage(3), id: "crop-3.png", created: time(try noon()))
        try setMode(0o644, of: log("captureGap", on: "2026-12-15", in: root))
        try setMode(0o755, of: root.appending(path: "captured/crop-3.png"))
        try setMode(0o755, of: root.appending(path: "logs"))
        let destination = outside.appending(path: "Export")
        try await store.export(to: destination)
        #expect(try expectPrivateModes(under: destination) == 8)
      }
    }
  }

  @Test func refusesAnExportIntoTheStoreThroughAnotherPath() async throws {
    try await withTemporaryFolder { outside in
      try await withStore { store, root in
        try await store.put(syntheticImage(3), id: "crop-3.png", created: time(try noon()))
        let before = try snapshot(root)
        let link = outside.appending(path: "link")
        try fileManager.createSymbolicLink(at: link, withDestinationURL: root)
        let capitalized = root.deletingLastPathComponent().appending(path: "STORE")
        var aliases = [link.appending(path: "backup"), link.appending(path: "captured/backup")]
        // A volume that ignores case finds the root under another spelling.
        if fileManager.fileExists(atPath: capitalized.path) {
          aliases.append(capitalized.appending(path: "backup"))
        }
        for alias in aliases {
          await #expect(throws: StoreError.destinationInsideStore) {
            try await store.export(to: alias)
          }
        }
        #expect(try snapshot(root) == before)
        try await store.deleteAll()
        #expect(try snapshot(root).keys.sorted() == emptyLayout)

        // A folder next to the root whose name starts with the root's name is outside the store.
        let sibling = root.deletingLastPathComponent().appending(path: "Store2")
        try fileManager.createDirectory(at: sibling, withIntermediateDirectories: false)
        try await store.export(to: sibling.appending(path: "backup"))
        try fileManager.removeItem(at: sibling)
      }
    }
  }

  @Test func aFailedExportLeavesTheStoreAsItWas() async throws {
    try await withTemporaryFolder { outside in
      try await withStore { store, root in
        try await store.append(gap(1, at: try noon()))
        let before = try snapshot(root)
        let locked = outside.appending(path: "Locked")
        try fileManager.createDirectory(
          at: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        defer { try? setMode(0o700, of: locked) }
        let destination = locked.appending(path: "Export")
        await #expect(throws: POSIXError(.EACCES)) { try await store.export(to: destination) }
        #expect(!fileManager.fileExists(atPath: destination.path))
        #expect(try snapshot(root) == before)
      }
    }
  }

  @Test func aFailedExportRemovesEverythingItCopied() async throws {
    try await withTemporaryFolder { outside in
      try await withStore { store, root in
        try await store.append(gap(1, at: try noon()))
        try await store.put(syntheticImage(5), id: "crop-5.png", created: time(try noon()))
        let day = root.appending(path: "logs/2026-12-15")
        let capture = root.appending(path: "captured/crop-5.png/crop-5.png")
        try setMode(0o500, of: day)
        try setMode(0o000, of: capture)
        defer {
          try? setMode(0o700, of: day)
          try? setMode(0o600, of: capture)
        }
        let destination = outside.appending(path: "Export")
        await #expect(throws: POSIXError(.EACCES)) { try await store.export(to: destination) }
        #expect(try fileManager.contentsOfDirectory(atPath: outside.path) == [])
      }
    }
  }

  @Test func deletesEverythingAndWorksAgain() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      try await store.addCapture(.input, from: try noon(), until: try noon().addingTimeInterval(9))
      try await store.put(syntheticImage(4), id: "crop-4.png", created: time(try noon()))
      try await store.deleteAll()

      #expect(try snapshot(root).keys.sorted() == emptyLayout)
      #expect(try await store.records(CaptureGap.self).value.isEmpty)
      #expect(try await store.dailyCounts().value.isEmpty)
      #expect(try await store.items().value.isEmpty)
      #expect(try isExcludedFromBackup(root) == true)

      try await store.append(gap(2, at: try noon()))
      try await store.put(syntheticImage(5), id: "crop-4.png", created: time(try noon()))
      #expect(try await store.records(CaptureGap.self).value.map(\.id.rawValue) == ["gap-2"])
      #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 1])
      #expect(try await store.content(of: "crop-4.png") == syntheticImage(5))
    }
  }

  @Test(arguments: DeleteAllStep.allCases)
  func finishesADeleteAllKilledAtAnyStep(step: DeleteAllStep) async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        try await store.addCapture(
          .input, from: try noon(), until: try noon().addingTimeInterval(9))
        try await store.put(syntheticImage(7), id: "crop-7.png", created: time(try noon()))
      }
      // A draft that was being written when the app was killed.
      try syntheticImage(7).write(to: root.appending(path: "staging/draft"))
      // The app was killed after this step of a delete-all.
      let deleting = root.appending(path: "deleting")
      try fileManager.createDirectory(at: deleting, withIntermediateDirectories: false)
      let moves = ["logs", "captured", "staging"]
      let moved = DeleteAllStep.allCases.firstIndex(of: step) ?? 0
      for name in moves.prefix(moved) {
        try fileManager.moveItem(
          at: root.appending(path: name), to: deleting.appending(path: "\(name)-1"))
      }
      if step == .removedPartway {
        try fileManager.removeItem(at: deleting.appending(path: "logs-1"))
      }
      if step == .removedAll { try fileManager.removeItem(at: deleting) }

      try await reopening(root) { reopened in
        #expect(try snapshot(root).keys.sorted() == emptyLayout)
        #expect(try await reopened.records(CaptureGap.self).value.isEmpty)
        #expect(try await reopened.dailyCounts().value.isEmpty)
        #expect(try await reopened.items().value.isEmpty)
        try await reopened.append(gap(2, at: try noon()))
        #expect(try await reopened.dailyCounts().value[december15]?.records == ["captureGap": 1])
      }
    }
  }

  @Test func makesFoldersAndFilesReadableByTheUserOnly() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      try await store.addCapture(.gaze, from: try noon(), until: try noon().addingTimeInterval(1))
      try await store.put(syntheticImage(6), id: "crop-6.png", created: time(try noon()))
      #expect(try expectPrivateModes(under: root) == 10)
    }
  }

  @Test func restoresPrivateModesWhenItOpens() async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        try await store.addCapture(.gaze, from: try noon(), until: try noon().addingTimeInterval(1))
        try await store.put(syntheticImage(6), id: "crop-6.png", created: time(try noon()))
      }
      try setMode(0o755, of: root)
      try setMode(0o644, of: log("captureGap", on: "2026-12-15", in: root))
      try setMode(0o644, of: root.appending(path: "logs/2026-12-15/counts.json"))
      try setMode(0o755, of: root.appending(path: "captured/crop-6.png"))
      try setMode(0o000, of: root.appending(path: "captured/crop-6.png/crop-6.png"))
      try setMode(0o000, of: root.appending(path: "logs"))
      try await reopening(root) { store in
        let content = try await store.content(of: "crop-6.png")
        #expect(try expectPrivateModes(under: root) == 10)
        #expect(content == syntheticImage(6))
      }
    }
  }

  @Test func appendsFromManyTasksAtOnce() async throws {
    try await withStore { store, _ in
      let start = try noon()
      try await withThrowingTaskGroup { group in
        for number in 0..<200 {
          group.addTask { try await store.append(gap(number, at: start)) }
        }
        try await group.waitForAll()
      }
      let read = try await store.records(CaptureGap.self)
      #expect(Set(read.value.map(\.id.rawValue)).count == 200)
      #expect(read.unread.isEmpty)
      #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 200])
    }
  }

  @Test func countsALogWithAModificationTimeFarInThePast() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      let file = log("captureGap", on: "2026-12-15", in: root)
      // 9223372036000000001 nanoseconds before 1970, which no 64-bit count of nanoseconds holds.
      var times = [timespec](
        repeating: timespec(tv_sec: -9_223_372_037, tv_nsec: 999_999_999), count: 2)
      try #require(utimensat(AT_FDCWD, file.path, &times, 0) == 0)
      try #require(try entryStatus(file).st_mtimespec.tv_sec == -9_223_372_037)
      #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 1])
      try await store.append(gap(2, at: try noon()))
      #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 2])
    }
  }

  @Test(arguments: ["folder", "symlink", "fifo", "hard link"])
  func keepsCountingOtherDaysPastADamagedCountsPath(entry: String) async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "counts.json")
      let outsideCounts = Data(#"{"captureSeconds":{},"schema":1}"#.utf8)
      try outsideCounts.write(to: target)
      try await withStore { store, root in
        let dayBefore = try noon().addingTimeInterval(-86_400)
        try await store.append(gap(1, at: dayBefore))
        try await store.addCapture(.input, from: dayBefore, until: dayBefore.addingTimeInterval(5))
        try await store.append(gap(2, at: try noon()))
        try await store.addCapture(
          .input, from: try noon(), until: try noon().addingTimeInterval(5))
        let counts = root.appending(path: "logs/2026-12-15/counts.json")
        try fileManager.removeItem(at: counts)
        try place(entry, at: counts, target: target)
        let placed = try entryStatus(counts)

        var read = try await store.dailyCounts()
        #expect(Array(read.value.keys) == [december14])
        #expect(read.value[december14]?.records == ["captureGap": 1])
        #expect(read.unread == [.damaged: 1])
        try await store.append(gap(3, at: try noon()))
        try await store.addCapture(
          .input, from: try noon(), until: try noon().addingTimeInterval(5))
        let ids = try await store.records(CaptureGap.self).value.map(\.id.rawValue)
        #expect(ids == ["gap-1", "gap-2", "gap-3"])
        read = try await store.dailyCounts()
        #expect(Array(read.value.keys) == [december14])
        #expect(read.unread == [.damaged: 1])
        let kept = try entryStatus(counts)
        #expect(kept.st_mode == placed.st_mode && kept.st_ino == placed.st_ino)
      }
      #expect(try readFile(target) == outsideCounts)
    }
  }

  @Test func throwsWhenCountsCannotBeReadForNow() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      try await store.addCapture(.input, from: try noon(), until: try noon().addingTimeInterval(5))
      let counts = root.appending(path: "logs/2026-12-15/counts.json")
      try setMode(0o000, of: counts)
      defer { try? setMode(0o600, of: counts) }
      await #expect(throws: POSIXError(.EACCES)) { try await store.dailyCounts() }
      await #expect(throws: POSIXError(.EACCES)) {
        try await store.addCapture(
          .input, from: try noon(), until: try noon().addingTimeInterval(5))
      }
      try await store.append(gap(2, at: try noon()))
      try setMode(0o600, of: counts)
      let read = try await store.dailyCounts().value[december15]
      #expect(read?.records == ["captureGap": 2])
      #expect(read?.captureSeconds == [.input: 5])
    }
  }

  @Test func anAppendThatWroteItsLineSucceeds() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      let staging = root.appending(path: "staging")
      try setMode(0o500, of: staging)
      defer { try? setMode(0o700, of: staging) }
      try await store.append(gap(2, at: try noon()))
      #expect(
        try await store.records(CaptureGap.self).value.map(\.id.rawValue) == ["gap-1", "gap-2"])
      #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 2])
    }
  }

  @Test(arguments: [
    ("2026-02-30", false), ("2025-02-29", false), ("1900-02-29", false), ("2026-13-01", false),
    ("2026-12-00", false), ("2026-12-32", false), ("2028-02-29", true), ("2000-02-29", true),
  ])
  func countsAFolderOnlyWhenItNamesARealDay(name: String, real: Bool) async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        try await store.addCapture(
          .input, from: try noon(), until: try noon().addingTimeInterval(5))
      }
      let logs = root.appending(path: "logs")
      try fileManager.moveItem(
        at: logs.appending(path: "2026-12-15"), to: logs.appending(path: name))
      try await reopening(root) { store in
        let read = try await store.records(CaptureGap.self)
        let counts = try await store.dailyCounts()
        if real {
          #expect(read.value.map(\.id.rawValue) == ["gap-1"] && read.unread.isEmpty)
          #expect(counts.value.values.map(\.records) == [["captureGap": 1]])
          #expect(counts.unread.isEmpty)
        } else {
          #expect(read.value.isEmpty && read.unread == [.damaged: 1])
          #expect(counts.value.isEmpty && counts.unread == [.damaged: 1])
        }
      }
      #expect(fileManager.fileExists(atPath: logs.appending(path: name).path))
    }
  }

  @Test func skipsEntriesInTheLogsThatAreNotDayFolders() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      let logs = root.appending(path: "logs")
      try Data().write(to: logs.appending(path: "2026-12-16"))
      try fileManager.createDirectory(
        at: logs.appending(path: "backup"), withIntermediateDirectories: false)
      let read = try await store.records(CaptureGap.self)
      #expect(read.value.map(\.id.rawValue) == ["gap-1"] && read.unread == [.damaged: 2])
      let counts = try await store.dailyCounts()
      #expect(counts.value[december15]?.records == ["captureGap": 1])
      #expect(counts.unread == [.damaged: 2])
    }
  }

  @Test func refusesALogSpelledWithOtherCapitalization() async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(probe(1, at: try noon())) }
      await #expect(throws: StoreError.duplicateKind("probe")) {
        try await open(root, kinds: [CaptureGap.self, CapitalProbe.self])
      }
      try await reopening(root) { store in
        let read = try await store.records(Probe.self)
        #expect(read.value.map(\.payload) == [Probe(value: 1)])
      }
      let names = try fileManager.contentsOfDirectory(
        atPath: root.appending(path: "logs/2026-12-15").path)
      #expect(names == ["probe.jsonl"])
    }
  }

  @Test func countsAKindAgainWhenItsDecoderChanges() async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        try await store.append(probe(1, at: try noon()))
        #expect(try await store.dailyCounts().value[december15]?.records == ["probe": 1])
      }
      try await reopening(root, kinds: [CaptureGap.self, ImpostorProbe.self]) { store in
        #expect(try await store.dailyCounts().value[december15]?.records == [:])
        let read = try await store.records(ImpostorProbe.self)
        #expect(read.value.isEmpty && read.unread == [.damaged: 1])
      }
    }
  }

  @Test func keepsCountsUpToDateAfterTheFirstCount() async throws {
    try await withRoot { root in
      let december16 = Day(year: 2026, month: 12, day: 16)
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      // A torn line, as a session killed partway through a write leaves one.
      let whole = try RecordCoding.encode(gap(9, at: try noon()))
      try appendBytes(whole.prefix(10), to: log("captureGap", on: "2026-12-15", in: root))
      var counted: [Day: DailyCounts] = [:]
      try await reopening(root) { store in
        #expect(try await store.dailyCounts().value[december15]?.records == ["captureGap": 1])
        try await store.append(gap(2, at: try noon()))
        try await store.append(probe(1, at: try noon()))
        try await store.append(gap(3, at: try noon().addingTimeInterval(86_400)))
        try await store.append(gap(4, at: try noon()))
        counted = try await store.dailyCounts().value
        #expect(counted[december15]?.records == ["captureGap": 3, "probe": 1])
        #expect(counted[december16]?.records == ["captureGap": 1])
      }
      try await reopening(root) { store in
        let read = try await store.dailyCounts()
        #expect(read.value == counted)
      }
    }
  }

  @Test(arguments: ["folder", "fifo", "hard link"])
  func skipsALogThatIsNotAPlainFile(entry: String) async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "target.jsonl")
      let outsideLine = try RecordCoding.encode(gap(9, at: try noon())) + Data("\n".utf8)
      try outsideLine.write(to: target)
      try await withStore { store, root in
        let dayBefore = try noon().addingTimeInterval(-86_400)
        try await store.append(gap(1, at: dayBefore))
        try await store.append(gap(2, at: try noon()))
        let file = log("captureGap", on: "2026-12-15", in: root)
        try fileManager.removeItem(at: file)
        try place(entry, at: file, target: target)

        let read = try await store.records(CaptureGap.self)
        #expect(read.value.map(\.id.rawValue) == ["gap-1"] && read.unread == [.damaged: 1])
        let counts = try await store.dailyCounts()
        #expect(Array(counts.value.keys) == [december14] && counts.unread == [.damaged: 1])
        await #expect(throws: StoreError.unsupportedEntry("logs/2026-12-15/captureGap.jsonl")) {
          try await store.append(gap(3, at: try noon()))
        }
        try await store.append(gap(4, at: dayBefore))
        #expect(try await store.dailyCounts().value[december14]?.records == ["captureGap": 2])
      }
      #expect(try readFile(target) == outsideLine)
    }
  }

  @Test(arguments: ["symlink", "fifo", "hard link"])
  func removesWhateverIsAtStagingWithoutFollowingIt(entry: String) async throws {
    try await withTemporaryFolder { outside in
      let folder = outside.appending(path: "folder")
      try fileManager.createDirectory(at: folder, withIntermediateDirectories: false)
      try Data("keep".utf8).write(to: folder.appending(path: "keep"))
      let file = outside.appending(path: "file")
      try Data("keep".utf8).write(to: file)
      try setMode(0o644, of: file)
      try await withRoot { root in
        try await reopening(root) { _ in }
        let staging = root.appending(path: "staging")
        try fileManager.removeItem(at: staging)
        try place(entry, at: staging, target: entry == "hard link" ? file : folder)
        try await reopening(root) { _ in }
        #expect(try entryStatus(staging).st_mode & S_IFMT == S_IFDIR)
        #expect(try fileManager.contentsOfDirectory(atPath: staging.path) == [])
      }
      #expect(try readFile(folder.appending(path: "keep")) == Data("keep".utf8))
      #expect(try readFile(file) == Data("keep".utf8))
      #expect(try entryStatus(file).st_mode & 0o777 == 0o644)
    }
  }

  @Test(arguments: ["captured", "logs", "staging"])
  func refusesAFolderTreeDeeperThanItsLayout(under name: String) async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      let folder = root.appending(path: name)
      try nest(1_200, in: folder)
      let deepest = name + String(repeating: "/a", count: 8)
      await #expect(throws: StoreError.unsupportedEntry(deepest)) { try await open(root) }
      try removeNest(in: folder)
      try await reopening(root) { store in
        let read = try await store.records(CaptureGap.self)
        #expect(read.value.count == 1)
      }
    }
  }

  @Test func refusesAFileWithAnotherLinkAndLeavesItAlone() async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "notes.txt")
      try Data("outside".utf8).write(to: target)
      try setMode(0o644, of: target)
      try await withRoot { root in
        try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
        let link = root.appending(path: "logs/2026-12-15/notes.txt")
        try fileManager.linkItem(at: target, to: link)
        await #expect(throws: StoreError.unsupportedEntry("logs/2026-12-15/notes.txt")) {
          try await open(root)
        }
        try fileManager.removeItem(at: link)
        try await reopening(root) { _ in }
      }
      #expect(try entryStatus(target).st_mode & 0o777 == 0o644)
      #expect(try readFile(target) == Data("outside".utf8))
    }
  }

  @Test func refusesAFIFOUnderTheRoot() async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      let pipe = root.appending(path: "logs/2026-12-15/pipe")
      try #require(mkfifo(pipe.path, 0o600) == 0)
      await #expect(throws: StoreError.unsupportedEntry("logs/2026-12-15/pipe")) {
        try await open(root)
      }
      try fileManager.removeItem(at: pipe)
      try await reopening(root) { store in
        let read = try await store.records(CaptureGap.self)
        #expect(read.value.count == 1)
      }
    }
  }

  @Test func filesRecordsUnderTheTimeZoneOfEachOpen() async throws {
    let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
    try await withRoot { root in
      // 05:00 on December 15 in UTC is 21:00 on December 14 in Los Angeles.
      let instant = try Date("2026-12-15T05:00:00Z", strategy: .iso8601)
      try await reopening(root) { store in
        try await store.append(gap(1, at: instant))
        try await store.addCapture(.input, from: instant, until: instant.addingTimeInterval(60))
      }
      try await reopening(root, zone: losAngeles) { store in
        try await store.append(gap(2, at: instant))
        try await store.addCapture(.input, from: instant, until: instant.addingTimeInterval(30))
        let counts = try await store.dailyCounts().value
        #expect(counts[december14]?.records == ["captureGap": 1])
        #expect(counts[december14]?.captureSeconds == [.input: 30])
        #expect(counts[december15]?.records == ["captureGap": 1])
        #expect(counts[december15]?.captureSeconds == [.input: 60])
        let ids = try await store.records(CaptureGap.self).value.map(\.id.rawValue)
        #expect(ids == ["gap-2", "gap-1"])
      }
      let folders = try fileManager.contentsOfDirectory(atPath: root.appending(path: "logs").path)
      #expect(folders.sorted() == ["2026-12-14", "2026-12-15"])
    }
  }

  @Test func refusesARootThatAnotherProcessHolds() async throws {
    try await withRoot { root in
      try fileManager.createDirectory(at: root, withIntermediateDirectories: false)
      let holder = try LockingProcess(root: root, waiting: true)
      #expect(holder.answer() == "locked")
      await #expect(throws: StoreError.rootInUse) { try await makeStore(root) }
      try holder.release()
      try await reopening(root) { _ in
        let other = try LockingProcess(root: root, waiting: false)
        #expect(other.answer() == "busy")
      }
    }
  }

  @Test(arguments: ExportChange.allCases)
  func neverRemovesWhatItDidNotMakeWhenAnExportChanges(by change: ExportChange) async throws {
    try await withTemporaryFolder { outside in
      try await withStore { store, root in
        try await store.append(gap(1, at: try noon()))
        try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
        // A large file in the logs, which export copies first, gives this test time to act.
        try Data(count: 128 << 20).write(to: root.appending(path: "logs/2026-12-15/padding"))
        let capture = root.appending(path: "captured/crop-1.png/crop-1.png")
        if change == .replacesTheDraft { try setMode(0o000, of: capture) }
        defer { try? setMode(0o600, of: capture) }
        let parent = outside.appending(path: "Exports")
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: false)
        let export = Task { try await store.export(to: parent.appending(path: "Export")) }
        let building = try poll { entry(holding: "logs", in: parent) }
        let extra = root.appending(path: "extra")
        let moved = outside.appending(path: "Moved")
        switch change {
        case .replacesTheDraft:
          try fileManager.moveItem(at: parent.appending(path: building), to: moved)
          try fileManager.createDirectory(
            at: parent.appending(path: building), withIntermediateDirectories: false)
          try Data("keep".utf8).write(to: parent.appending(path: "\(building)/keep"))
        case .movesTheDraftIntoTheStore:
          try fileManager.moveItem(at: parent.appending(path: building), to: extra)
        case .movesTheParentIntoTheStore:
          try fileManager.moveItem(at: parent, to: extra)
        }
        let expected =
          change == .movesTheParentIntoTheStore
          ? StoreError.destinationInsideStore
          : StoreError.exportNotRemoved(parent.appending(path: building).path)
        await #expect(throws: expected) { try await export.value }
        switch change {
        case .replacesTheDraft:
          #expect(try fileManager.contentsOfDirectory(atPath: parent.path) == [building])
          #expect(try readFile(parent.appending(path: "\(building)/keep")) == Data("keep".utf8))
          #expect(try fileManager.contentsOfDirectory(atPath: moved.path) == [])
        case .movesTheDraftIntoTheStore:
          #expect(try fileManager.contentsOfDirectory(atPath: parent.path) == [])
          #expect(try fileManager.contentsOfDirectory(atPath: extra.path) == [])
        case .movesTheParentIntoTheStore:
          #expect(try fileManager.contentsOfDirectory(atPath: extra.path) == [])
        }
        try await store.deleteAll()
        #expect(try fileManager.subpathsOfDirectory(atPath: root.path).sorted() == emptyLayout)
      }
    }
  }

  @Test func saysWhereAnExportItCouldNotRemoveIs() async throws {
    try await withTemporaryFolder { outside in
      try await withStore { store, _ in
        try await store.append(gap(1, at: try noon()))
        try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
        // Nothing in an append-only folder can be renamed or removed.
        try setAppendOnly(true, outside)
        defer { try? setAppendOnly(false, outside) }
        var thrown: (any Error)?
        do { try await store.export(to: outside.appending(path: "Export")) } catch {
          thrown = error
        }
        let left = try fileManager.contentsOfDirectory(atPath: outside.path)
        try #require(left.count == 1)
        #expect(thrown as? StoreError == .exportNotRemoved(outside.appending(path: left[0]).path))
        #expect(
          try fileManager.contentsOfDirectory(atPath: outside.appending(path: left[0]).path) == [])
      }
    }
  }

  @Test func exportsAFileLargerThanOneCopyStep() async throws {
    try await withTemporaryFolder { outside in
      try await withStore { store, _ in
        let large = Data((0..<(3 << 20) + 17).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try await store.put(large, id: "screen.png", created: time(try noon()))
        try await store.export(to: outside.appending(path: "Export"))
        #expect(
          try readFile(outside.appending(path: "Export/captured/screen.png/screen.png")) == large)
      }
    }
  }

  @Test func refusesEveryOtherCallUntilADeleteAllFinishes() async throws {
    try await withTemporaryFolder { outside in
      try await withRoot { root in
        let logs = root.appending(path: "logs")
        defer { try? setImmutable(false, logs) }
        try await reopening(root) { store in
          try await store.append(gap(1, at: try noon()))
          try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
          try setImmutable(true, logs)
          await #expect(throws: POSIXError(.EPERM)) { try await store.deleteAll() }
          let unfinished = StoreError.deleteAllUnfinished
          await #expect(throws: unfinished) {
            try await store.put(syntheticImage(2), id: "crop-2.png", created: time(try noon()))
          }
          await #expect(throws: unfinished) { try await store.append(gap(2, at: try noon())) }
          await #expect(throws: unfinished) {
            try await store.addCapture(
              .input, from: try noon(), until: try noon().addingTimeInterval(1))
          }
          await #expect(throws: unfinished) { try await store.records(CaptureGap.self) }
          await #expect(throws: unfinished) { try await store.dailyCounts() }
          await #expect(throws: unfinished) { try await store.items() }
          await #expect(throws: unfinished) { try await store.content(of: "crop-1.png") }
          await #expect(throws: unfinished) { try await store.sweepExpired(now: try noon()) }
          await #expect(throws: unfinished) {
            try await store.export(to: outside.appending(path: "Export"))
          }
          #expect(try fileManager.contentsOfDirectory(atPath: outside.path) == [])

          // A delete-all called again finishes the first one.
          try setImmutable(false, logs)
          try await store.deleteAll()
          #expect(try fileManager.subpathsOfDirectory(atPath: root.path).sorted() == emptyLayout)
          try await store.append(gap(3, at: try noon()))
          #expect(try await store.records(CaptureGap.self).value.map(\.id.rawValue) == ["gap-3"])
          #expect(try await store.items().value.isEmpty)

          // So does the next open.
          try setImmutable(true, logs)
          await #expect(throws: POSIXError(.EPERM)) { try await store.deleteAll() }
        }
        await #expect(throws: POSIXError(.EPERM)) { try await open(root) }
        try setImmutable(false, logs)
        try await reopening(root) { store in
          let read = try await store.records(CaptureGap.self)
          let paths = try fileManager.subpathsOfDirectory(atPath: root.path)
          #expect(read.value.isEmpty)
          #expect(paths.sorted() == emptyLayout)
        }
      }
    }
  }

  @Test func deleteAllRemovesEntriesItDidNotMake() async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "notes.txt")
      try Data("outside".utf8).write(to: target)
      try setMode(0o644, of: target)
      try await withStore { store, root in
        try await store.append(gap(1, at: try noon()))
        try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
        let extra = root.appending(path: "extra/captured/crop-1.png")
        try fileManager.createDirectory(at: extra, withIntermediateDirectories: true)
        try syntheticImage(1).write(to: extra.appending(path: "crop-1.png"))
        try fileManager.linkItem(
          at: root.appending(path: "captured/crop-1.png/crop-1.png"),
          to: root.appending(path: "copy.png"))
        try fileManager.linkItem(at: target, to: root.appending(path: "notes.txt"))
        try fileManager.createSymbolicLink(
          at: root.appending(path: "link"), withDestinationURL: outside)
        try #require(mkfifo(root.appending(path: "pipe").path, 0o600) == 0)
        try await store.deleteAll()
        #expect(try fileManager.contentsOfDirectory(atPath: root.path).sorted() == emptyLayout)
        #expect(try fileManager.subpathsOfDirectory(atPath: root.path).sorted() == emptyLayout)
      }
      #expect(try fileManager.contentsOfDirectory(atPath: outside.path) == ["notes.txt"])
      #expect(try readFile(target) == Data("outside".utf8))
      #expect(try entryStatus(target).st_mode & 0o777 == 0o644)
    }
  }

  @Test func handlesAFolderTreeTooDeepForItsWalks() async throws {
    try await withTemporaryFolder { outside in
      try await withStore { store, root in
        let captured = root.appending(path: "captured")
        try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
        try nest(1_200, in: captured)
        defer { try? removeNest(in: captured) }
        let deepest = "captured" + String(repeating: "/a", count: 8)
        await #expect(throws: StoreError.unsupportedEntry(deepest)) {
          try await store.export(to: outside.appending(path: "Export"))
        }
        #expect(try fileManager.contentsOfDirectory(atPath: outside.path) == [])
        #expect(try await store.items().unread == [.damaged: 1])
        let years = try noon().addingTimeInterval(3 * 365 * 86_400)
        let report = try await store.sweepExpired(now: years)
        #expect(report == SweepReport(expired: ["crop-1.png"], failed: ["captured/a"]))
        try await store.deleteAll()
        #expect(try fileManager.subpathsOfDirectory(atPath: root.path).sorted() == emptyLayout)
      }
    }
  }

  @Test(arguments: ["unreadable", "symlink"])
  func sweepsItemsWhenItCannotOpenStaging(staging change: String) async throws {
    try await withTemporaryFolder { outside in
      try Data("keep".utf8).write(to: outside.appending(path: "keep"))
      try await withStore { store, root in
        let staging = root.appending(path: "staging")
        try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
        if change == "unreadable" {
          try setMode(0o000, of: staging)
        } else {
          try fileManager.removeItem(at: staging)
          try fileManager.createSymbolicLink(at: staging, withDestinationURL: outside)
        }
        defer { if change == "unreadable" { try? setMode(0o700, of: staging) } }
        let report = try await store.sweepExpired(now: try noon().addingTimeInterval(336 * 3600))
        #expect(report == SweepReport(expired: ["crop-1.png"], failed: ["staging"]))
      }
      #expect(try fileManager.contentsOfDirectory(atPath: outside.path) == ["keep"])
    }
  }

  @Test func saysWhichDraftItCouldNotRemove() async throws {
    try await withStore { store, root in
      let staging = root.appending(path: "staging")
      try setAppendOnly(true, staging)
      defer { try? setAppendOnly(false, staging) }
      var thrown: (any Error)?
      do {
        try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
      } catch {
        thrown = error
      }
      let drafts = try fileManager.contentsOfDirectory(atPath: staging.path)
      try #require(drafts.count == 1)
      let cause = "\(POSIXError(.EPERM) as any Error)"
      #expect(thrown as? StoreError == .draftNotRemoved("staging/" + drafts[0], cause: cause))
      #expect(
        try fileManager.contentsOfDirectory(atPath: staging.appending(path: drafts[0]).path) == [])
      try setAppendOnly(false, staging)
      #expect(try await store.sweepExpired(now: try noon()) == SweepReport())
      #expect(try fileManager.contentsOfDirectory(atPath: staging.path) == [])
      #expect(try await store.items().value.isEmpty)
    }
  }

  @Test func reportsADraftItCannotRemoveAndOpensOnceItGoes() async throws {
    try await withRoot { root in
      let stuck = root.appending(path: "staging/stuck")
      defer { try? setImmutable(false, stuck) }
      try await reopening(root) { store in
        try syntheticImage(1).write(to: stuck)
        try setImmutable(true, stuck)
        let report = try await store.sweepExpired(now: try noon())
        #expect(report == SweepReport(failed: ["staging/stuck"]))
      }
      await #expect(throws: POSIXError(.EPERM)) { try await open(root) }
      try setImmutable(false, stuck)
      try await reopening(root) { _ in }
      #expect(
        try fileManager.contentsOfDirectory(atPath: root.appending(path: "staging").path) == [])
    }
  }

  @Test func refusesToPublishAnythingButItsOwnDraft() async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "target")
      try fileManager.createDirectory(at: target, withIntermediateDirectories: false)
      try await withStore { store, root in
        let staging = root.appending(path: "staging")
        // A large item gives this test time to act while `put` writes it.
        let put = Task {
          try await store.put(Data(count: 128 << 20), id: "crop-1.png", created: time(try noon()))
        }
        let draft = try poll { entry(holding: "crop-1.png", in: staging) }
        try fileManager.moveItem(
          at: staging.appending(path: draft), to: outside.appending(path: "Moved"))
        try fileManager.createSymbolicLink(
          at: staging.appending(path: draft), withDestinationURL: target)
        await #expect(throws: StoreError.unsupportedEntry("captured/crop-1.png")) {
          try await put.value
        }
        #expect(try await store.items().unread == [.damaged: 1])
        let report = try await store.sweepExpired(now: try noon())
        #expect(report == SweepReport(deletedEarly: ["crop-1.png"]))
      }
      #expect(try fileManager.contentsOfDirectory(atPath: target.path) == [])
    }
  }

  @Test func keepsAnItemsCreationTimeUntilEverythingElseInItIsGone() async throws {
    try await withStore { store, root in
      try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
      let extra = root.appending(path: "captured/crop-1.png/zzz")
      try Data("extra".utf8).write(to: extra)
      try setImmutable(true, extra)
      defer { try? setImmutable(false, extra) }
      let years = try noon().addingTimeInterval(3 * 365 * 86_400)
      #expect(
        try await store.sweepExpired(now: years) == SweepReport(failed: ["captured/crop-1.png"]))
      #expect(
        fileManager.fileExists(
          atPath: root.appending(path: "captured/crop-1.png/created.json").path))
      try setImmutable(false, extra)
      #expect(try await store.sweepExpired(now: years) == SweepReport(expired: ["crop-1.png"]))
    }
  }

  @Test(arguments: ["missing", "folder"])
  func countsAnItemWithoutItsBytesAsDamaged(bytes change: String) async throws {
    try await withStore { store, root in
      try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
      try await store.put(syntheticImage(2), id: "crop-2.png", created: time(try noon()))
      let bytes = root.appending(path: "captured/crop-1.png/crop-1.png")
      try fileManager.removeItem(at: bytes)
      if change == "folder" {
        try fileManager.createDirectory(at: bytes, withIntermediateDirectories: false)
      }
      let read = try await store.items()
      #expect(read.value.map(\.id) == ["crop-2.png"])
      #expect(read.unread == [.damaged: 1])
    }
  }

  @Test func refusesAnItemFileWithAnotherLinkAndLeavesItAlone() async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "notes.txt")
      try Data("outside".utf8).write(to: target)
      try setMode(0o644, of: target)
      let refused = StoreError.unsupportedEntry("captured/crop-1.png/crop-1.png")
      try await withRoot { root in
        let bytes = root.appending(path: "captured/crop-1.png/crop-1.png")
        try await reopening(root) { store in
          try await store.put(syntheticImage(1), id: "crop-1.png", created: time(try noon()))
          try fileManager.removeItem(at: bytes)
          try fileManager.linkItem(at: target, to: bytes)
          await #expect(throws: refused) { try await store.content(of: "crop-1.png") }
          await #expect(throws: refused) {
            try await store.export(to: outside.appending(path: "Export"))
          }
          #expect(try await store.items().unread == [.damaged: 1])
        }
        await #expect(throws: refused) { try await open(root) }
        try fileManager.removeItem(at: bytes)
        try await reopening(root) { _ in }
      }
      #expect(try fileManager.contentsOfDirectory(atPath: outside.path) == ["notes.txt"])
      #expect(try readFile(target) == Data("outside".utf8))
      #expect(try entryStatus(target).st_mode & 0o777 == 0o644)
    }
  }
}

/// A kind whose name cannot be a file name.
private struct BadKind: DecisionInput {
  static let kind = "../escape"
  var value: Int
}

/// The day before `december15`.
private let december14 = Day(year: 2026, month: 12, day: 14)

/// A Perl process that takes the same `flock` on a root as the store. Waiting, it blocks until it
/// has the lock, answers `locked` and holds the lock until its input closes. Not waiting, it tries
/// once, answers `locked` or `busy` and exits.
private struct LockingProcess {
  let process = Process()
  let input = Pipe()
  let output = Pipe()

  init(root: URL, waiting: Bool) throws {
    let script = """
      use Fcntl qw(:flock O_RDONLY);
      $| = 1;
      sysopen(my $root, $ARGV[0], O_RDONLY) or die "open: $!";
      if ($ARGV[1] eq "try") { print flock($root, LOCK_EX | LOCK_NB) ? "locked\\n" : "busy\\n"; exit; }
      flock($root, LOCK_EX) or die "flock: $!";
      print "locked\\n";
      <STDIN>;
      """
    process.executableURL = URL(filePath: "/usr/bin/perl")
    process.arguments = ["-e", script, root.path, waiting ? "wait" : "try"]
    process.standardInput = input
    process.standardOutput = output
    try process.run()
  }

  /// The first line the process writes. It waits for that line, or for the process to exit.
  func answer() -> String {
    var bytes = Data()
    while !bytes.contains(UInt8(ascii: "\n")) {
      let more = output.fileHandleForReading.availableData
      if more.isEmpty { break }
      bytes += more
    }
    return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .newlines)
  }

  /// Closes the process's input, so it lets go of the lock, and waits for it to exit.
  func release() throws {
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
  }
}
