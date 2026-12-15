import Core
import Foundation
import Testing

private let boot = UUID()
private let utc = TimeZone.gmt
private let oneDay: TimeInterval = 86_400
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

/// A kind whose records can be made any length.
private struct Note: DecisionInput {
  static let kind = "note"
  var text: String
}

/// A kind whose name cannot be a file name.
private struct BadKind: DecisionInput {
  static let kind = "../escape"
  var value: Int
}

/// What a test hook throws to stop a call partway, as a crash would.
private struct Stop: Error, Equatable {}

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

private func note(_ id: String, _ text: String, at date: Date) -> Record<Note> {
  Record(
    id: RecordID(rawValue: id), time: time(date), version: VersionStamp(appBuild: "1"),
    payload: Note(text: text))
}

/// A note whose encoding is `length` bytes long.
private func note(_ id: String, length: Int, at date: Date) throws -> Record<Note> {
  let base = try RecordCoding.encode(note(id, "", at: date)).count
  return note(id, String(repeating: "a", count: length - base), at: date)
}

private func noon() throws -> Date {
  try Date("2026-12-15T12:00:00Z", strategy: .iso8601)
}

extension DiskStore {
  /// Every record of one kind, in the order the store reads them.
  fileprivate func records<Payload: RecordPayload>(
    _ type: Payload.Type
  ) throws -> StoreRead<[Record<Payload>]> {
    try records(type, into: []) { $0.append($1) }
  }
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
    #expect(try names(in: folder) == ["Store"])
  }
}

private let standardKinds: [any RecordPayload.Type] = [CaptureGap.self, Probe.self, Note.self]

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
private func withStore(_ body: (DiskStore, URL) async throws -> Void) async throws {
  try await withRoot { root in
    try await reopening(root) { store in try await body(store, root) }
  }
}

/// The names directly inside `url`, sorted.
private func names(in url: URL) throws -> [String] {
  try fileManager.contentsOfDirectory(atPath: url.path).sorted()
}

/// The generation folders under `root`, greatest name first.
private func generations(in root: URL) throws -> [String] {
  try names(in: root).filter {
    $0.wholeMatch(of: /[0-9]{19}-[0-9]{19}/) != nil
      && entryKind(at: root.appending(path: $0)) == "folder"
  }.sorted(by: >)
}

/// The name of the current generation under `root`.
private func current(in root: URL) throws -> String {
  try #require(try generations(in: root).first)
}

private func sequence(of generation: String) -> UInt64? {
  UInt64(generation.prefix(19))
}

/// The path under the root of a day's folder in the current generation.
private func dayPath(_ day: String = "2026-12-15", in root: URL) throws -> String {
  "\(try current(in: root))/\(day)"
}

/// The path under the root of a kind's log in the current generation.
private func logPath(_ kind: String, on day: String = "2026-12-15", in root: URL) throws -> String {
  "\(try dayPath(day, in: root))/\(kind).jsonl"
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

/// The entry at `url` as it is, without following a symlink.
private func entryStatus(_ url: URL) throws -> stat {
  var status = stat()
  guard lstat(url.path, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno)!) }
  return status
}

private func mode(of url: URL) throws -> mode_t {
  try entryStatus(url).st_mode & 0o7777
}

/// The kind of entry at `url`, without following a symlink, or nil when there is none.
private func entryKind(at url: URL) -> String? {
  guard let status = try? entryStatus(url) else { return nil }
  switch status.st_mode & S_IFMT {
  case S_IFDIR: return "folder"
  case S_IFREG: return status.st_nlink > 1 ? "hard link" : "file"
  case S_IFLNK: return "symlink"
  case S_IFIFO: return "fifo"
  case S_IFSOCK: return "socket"
  default: return "other"
  }
}

/// Every entry under `url` with its kind and mode, and the bytes of each regular file.
private func snapshot(_ url: URL) throws -> [String: String] {
  var tree: [String: String] = [:]
  for path in try fileManager.subpathsOfDirectory(atPath: url.path) {
    let entry = url.appending(path: path)
    let kind = entryKind(at: entry) ?? "none"
    let bits = try mode(of: entry)
    tree[path] = "\(kind) \(String(bits, radix: 8))"
    if kind == "file" || kind == "hard link" {
      try tree[path]! += " " + readFile(entry).base64EncodedString()
    }
  }
  return tree
}

/// Checks that every folder from `root` down is 0700 and every file 0600, and returns how many
/// entries it checked.
private func expectPrivateModes(under root: URL) throws -> Int {
  let paths = [""] + (try fileManager.subpathsOfDirectory(atPath: root.path))
  for path in paths {
    let url = root.appending(path: path)
    #expect(try mode(of: url) == (entryKind(at: url) == "folder" ? 0o700 : 0o600), "\(path)")
  }
  return paths.count
}

/// Runs a tool and waits for it to exit.
private func run(_ tool: String, _ arguments: [String]) throws {
  let process = Process()
  process.executableURL = URL(filePath: tool)
  process.arguments = arguments
  process.standardOutput = FileHandle.nullDevice
  try process.run()
  process.waitUntilExit()
  guard process.terminationStatus == 0 else { throw POSIXError(.EIO) }
}

/// Puts an entry of the named kind at `url`. A folder holds one file, a symlink points at
/// `target` and a hard link shares its file.
private func place(_ kind: String, at url: URL, target: URL) throws {
  switch kind {
  case "folder":
    try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
    try Data("kept".utf8).write(to: url.appending(path: "kept.txt"))
  case "empty folder":
    try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
  case "file":
    try Data("kept".utf8).write(to: url)
    try setMode(0o644, of: url)
  case "symlink":
    try fileManager.createSymbolicLink(at: url, withDestinationURL: target)
  case "fifo":
    guard mkfifo(url.path, 0o600) == 0 else { throw POSIXError(.EIO) }
  case "socket":
    // Perl binds the socket, so the test bundle itself calls no networking function. It binds a
    // relative name, because a socket's path has a short length limit.
    let script =
      "chdir $ARGV[0] or die; IO::Socket::UNIX->new(Local => $ARGV[1], Listen => 1) or die"
    try run(
      "/usr/bin/perl",
      [
        "-MIO::Socket::UNIX", "-e", script, url.deletingLastPathComponent().path,
        url.lastPathComponent,
      ])
  default:
    try fileManager.linkItem(at: target, to: url)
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

/// A value that a test and a hook running on the store share.
private final class Shared<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var value: Value

  init(_ value: Value) {
    self.value = value
  }

  func update<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
    try lock.withLock { try body(&value) }
  }
}

/// A store hook that runs `action` the first time the store reaches `point`, which is a path
/// under the root that the store has just looked at or a step of a deletion.
private func at(
  _ point: String, _ action: @escaping @Sendable () throws -> Void
) -> @Sendable (String) throws -> Void {
  let done = Shared(false)
  return { reached in
    guard reached == point else { return }
    let first = done.update { done in
      defer { done = true }
      return !done
    }
    if first { try action() }
  }
}

/// The process's memory footprint now and the greatest it has been, in bytes.
private func footprint() throws -> (current: UInt64, peak: UInt64) {
  var info = rusage_info_v4()
  let result = withUnsafeMutablePointer(to: &info) {
    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
      proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
    }
  }
  guard result == 0 else { throw POSIXError(.EIO) }
  return (info.ri_phys_footprint, info.ri_lifetime_max_phys_footprint)
}

/// Runs `body` with the mount point of a fresh 2 MB HFS+ disk image, whose blocks hold 4,096
/// bytes, and ejects it afterward.
private func withSmallDisk(_ body: (URL) async throws -> Void) async throws {
  try await withTemporaryFolder { folder in
    let image = folder.appending(path: "disk.dmg")
    let mount = folder.appending(path: "mount", directoryHint: .isDirectory)
    try fileManager.createDirectory(at: mount, withIntermediateDirectories: false)
    let hdiutil = "/usr/bin/hdiutil"
    try run(hdiutil, ["create", "-size", "2m", "-fs", "HFS+", "-layout", "NONE", image.path])
    try run(
      hdiutil,
      ["attach", "-nobrowse", "-noverify", "-noautoopen", "-mountpoint", mount.path, image.path])
    defer { try? run(hdiutil, ["detach", "-force", mount.path]) }
    try await body(mount)
  }
}

/// Writes the file at `url` until the disk it is on has no free block left.
private func fillDisk(with url: URL) throws {
  let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
  guard descriptor >= 0 else { throw POSIXError(.EIO) }
  defer { close(descriptor) }
  let block = [UInt8](repeating: 0x7A, count: 4096)
  while block.withUnsafeBytes({ write(descriptor, $0.baseAddress, $0.count) }) > 0 {}
  guard errno == ENOSPC else { throw POSIXError(.EIO) }
}

private let backupAttribute = "com.apple.metadata:com_apple_backup_excludeItem"

/// The bytes of the Time Machine exclusion mark on `url`, or nil when it has none.
private func backupMark(_ url: URL) throws -> Data? {
  let size = getxattr(url.path, backupAttribute, nil, 0, 0, XATTR_NOFOLLOW)
  guard size >= 0 else {
    if errno == ENOATTR { return nil }
    throw POSIXError(.EIO)
  }
  var bytes = Data(count: size)
  let read = bytes.withUnsafeMutableBytes {
    getxattr(url.path, backupAttribute, $0.baseAddress, size, 0, XATTR_NOFOLLOW)
  }
  guard read == size else { throw POSIXError(.EIO) }
  return bytes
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
      let day = root.appending(path: try dayPath(in: root))
      #expect(try names(in: day) == ["captureGap.jsonl", "probe.jsonl"])
    }
  }

  @Test func refusesBadKindsBeforeItTouchesTheDisk() async throws {
    try await withRoot { root in
      await #expect(throws: StoreError.duplicateKind("Probe")) {
        try await makeStore(root, kinds: [Probe.self, CapitalProbe.self])
      }
      await #expect(throws: StoreError.duplicateKind("probe")) {
        try await makeStore(root, kinds: [Probe.self, Probe.self])
      }
      await #expect(throws: StoreError.badName("../escape")) {
        try await makeStore(root, kinds: [BadKind.self])
      }
      #expect(!fileManager.fileExists(atPath: root.path))
      try fileManager.createDirectory(at: root, withIntermediateDirectories: false)
    }
  }

  @Test func refusesATypeItWasNotOpenedWith() async throws {
    try await withRoot { root in
      let store = try await makeStore(root, kinds: [CaptureGap.self])
      await #expect(throws: StoreError.unknownKind("probe")) {
        try await store.append(probe(1, at: try noon()))
      }
      await #expect(throws: StoreError.unknownKind("probe")) {
        try await store.records(Probe.self)
      }
      #expect(try snapshot(root).keys.sorted() == [try current(in: root)])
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
      let file = root.appending(path: try logPath("captureGap", in: root))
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
    }
  }

  @Test func countsABlankInteriorLineAsDamaged() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      try appendBytes(
        Data("\n".utf8), to: root.appending(path: try logPath("captureGap", in: root)))
      try await store.append(gap(2, at: try noon()))
      let read = try await store.records(CaptureGap.self)
      #expect(read.value.map(\.id.rawValue) == ["gap-1", "gap-2"])
      #expect(read.unread == [.damaged: 1])
    }
  }

  @Test func leavesANewerSchemaLineUntouched() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      // A newer build appended this line.
      let encoded = String(decoding: try RecordCoding.encode(gap(2, at: try noon())), as: UTF8.self)
      #expect(encoded.contains("\"schema\":1"))
      let newer = Data((encoded.replacing("\"schema\":1", with: "\"schema\":2") + "\n").utf8)
      let file = root.appending(path: try logPath("captureGap", in: root))
      try appendBytes(newer, to: file)
      try await store.append(gap(3, at: try noon()))

      let read = try await store.records(CaptureGap.self)
      #expect(read.value.map(\.id.rawValue) == ["gap-1", "gap-3"])
      #expect(read.unread == [.newerSchema: 1])
      #expect(try readFile(file).split(separator: UInt8(ascii: "\n"))[1] == newer.dropLast())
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
      #expect(try names(in: root.appending(path: try current(in: root))).isEmpty)
      let read = try await store.records(Probe.self)
      #expect(read.value.isEmpty && read.unread.isEmpty)
    }
  }

  @Test func skipsALineThatDoesNotReadBackAsARecord() async throws {
    try await withStore { store, root in
      try await store.append(probe(1, at: try noon()))
      // The app was killed after writing a line with a kind and a version and nothing else.
      let bare = Data((#"{"kind":"probe","version":{"schema":1}}"# + "\n").utf8)
      try appendBytes(bare, to: root.appending(path: try logPath("probe", in: root)))
      let read = try await store.records(Probe.self)
      #expect(read.value.map(\.payload) == [Probe(value: 1)])
      #expect(read.unread == [.damaged: 1])
    }
  }

  @Test func refusesARecordLongerThanTheLineLimit() async throws {
    try await withStore { store, root in
      let longest = try note("note-1", length: DiskStore.lineLimit, at: try noon())
      try await store.append(longest)
      await #expect(throws: StoreError.recordTooLong("note")) {
        try await store.append(try note("note-2", length: DiskStore.lineLimit + 1, at: try noon()))
      }
      let read = try await store.records(Note.self)
      #expect(read.value == [longest] && read.unread.isEmpty)
      let file = root.appending(path: try logPath("note", in: root))
      #expect(try readFile(file).count == DiskStore.lineLimit + 1)
    }
  }

  @Test func skipsALineLongerThanTheLineLimit() async throws {
    try await withStore { store, root in
      try await store.append(note("note-1", "short", at: try noon()))
      let long = try RecordCoding.encode(
        try note("note-2", length: DiskStore.lineLimit + 1, at: try noon()))
      try appendBytes(
        long + Data("\n".utf8), to: root.appending(path: try logPath("note", in: root)))
      try await store.append(note("note-3", "short", at: try noon()))
      let read = try await store.records(Note.self)
      #expect(read.value.map(\.id.rawValue) == ["note-1", "note-3"])
      #expect(read.unread == [.damaged: 1])
    }
  }

  /// The review measured about 1.08 GB resident for this read before the reader was bounded.
  @Test func readsAHugeLogInBoundedMemory() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      let file = root.appending(path: try logPath("captureGap", in: root))
      // A sparse gigabyte of zeros with no newline, which reads as one damaged line.
      let handle = try FileHandle(forWritingTo: file)
      try handle.truncate(atOffset: 1 << 30)
      try handle.close()
      try await store.append(gap(2, at: try noon()))

      let before = try footprint()
      let clock = ContinuousClock()
      let start = clock.now
      let read = try await store.records(CaptureGap.self, into: [String]()) {
        $0.append($1.id.rawValue)
      }
      let elapsed = clock.now - start
      let after = try footprint()
      #expect(read.value == ["gap-1", "gap-2"])
      #expect(read.unread == [.damaged: 1])
      #expect(after.peak <= max(before.peak, before.current + 64 << 20))
      print(
        "huge log: read in \(elapsed), footprint \(before.current >> 20) MiB before,",
        "peak \(before.peak >> 20) MiB before and \(after.peak >> 20) MiB after")
    }
  }

  /// The disk fills right after the record's last byte, so only its newline is lost. The record
  /// counts as written, and the next append ends the line first.
  @Test func anAppendThatLostOnlyItsNewlineSucceedsOnce() async throws {
    try await withSmallDisk { disk in
      let root = disk.appending(path: "Store", directoryHint: .isDirectory)
      try await reopening(root) { store in
        let second = note("note-2", "x", at: try noon())
        let length = try RecordCoding.encode(second).count
        // The first line leaves room in the log's first block for every byte of the second.
        try await store.append(try note("note-1", length: 4095 - length, at: try noon()))
        try fillDisk(with: disk.appending(path: "filler"))
        try await store.append(second)
        let file = root.appending(path: try logPath("note", in: root))
        #expect(try readFile(file).count == 4096)
        var read = try await store.records(Note.self)
        #expect(read.value.map(\.id.rawValue) == ["note-1", "note-2"] && read.unread.isEmpty)

        try fileManager.removeItem(at: disk.appending(path: "filler"))
        try await store.append(note("note-3", "y", at: try noon()))
        read = try await store.records(Note.self)
        #expect(read.value.map(\.id.rawValue) == ["note-1", "note-2", "note-3"])
        #expect(read.unread.isEmpty)
      }
    }
  }

  /// The disk fills before the record's closing brace. The append throws, the torn line stays
  /// and reads as damaged, and the retry writes the record once.
  @Test func anAppendCutShortByAFullDiskThrowsAndItsRetryWritesItOnce() async throws {
    try await withSmallDisk { disk in
      let root = disk.appending(path: "Store", directoryHint: .isDirectory)
      try await reopening(root) { store in
        let second = note("note-2", "x", at: try noon())
        let encoded = try RecordCoding.encode(second)
        try await store.append(try note("note-1", length: 4096 - encoded.count, at: try noon()))
        try fillDisk(with: disk.appending(path: "filler"))
        let error = await #expect(throws: POSIXError.self) { try await store.append(second) }
        #expect(error?.code == .ENOSPC)
        var read = try await store.records(Note.self)
        #expect(read.value.map(\.id.rawValue) == ["note-1"] && read.unread == [.damaged: 1])

        try fileManager.removeItem(at: disk.appending(path: "filler"))
        try await store.append(second)
        read = try await store.records(Note.self)
        #expect(read.value.map(\.id.rawValue) == ["note-1", "note-2"])
        #expect(read.unread == [.damaged: 1])
        let file = root.appending(path: try logPath("note", in: root))
        let lines = try readFile(file).split(separator: UInt8(ascii: "\n"))
        #expect(lines.count == 3 && lines[2] == encoded && lines[1] == encoded.dropLast())
      }
    }
  }

  @Test(arguments: ["socket", "fifo", "symlink", "hard link"])
  func refusesAnEntryAtALogPathForThatLogOnly(entry: String) async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "notes.txt")
      try Data("outside".utf8).write(to: target)
      try setMode(0o644, of: target)
      let before = try snapshot(outside)
      try await withRoot { root in
        try await reopening(root) { store in
          try await store.append(gap(1, at: try noon()))
          try await store.append(gap(2, at: try noon().addingTimeInterval(oneDay)))
          let path = try logPath("captureGap", in: root)
          try fileManager.removeItem(at: root.appending(path: path))
          try place(entry, at: root.appending(path: path), target: target)
          await #expect(throws: StoreError.unsupportedEntry(path)) {
            try await store.append(gap(3, at: try noon()))
          }
          try await store.append(probe(1, at: try noon()))
          try await store.append(gap(4, at: try noon().addingTimeInterval(oneDay)))
        }
        try await reopening(root) { store in
          let gaps = try await store.records(CaptureGap.self)
          #expect(gaps.value.map(\.id.rawValue) == ["gap-2", "gap-4"])
          #expect(gaps.unread == [.damaged: 1])
          #expect(try await store.records(Probe.self).value.map(\.payload) == [Probe(value: 1)])
        }
        #expect(entryKind(at: root.appending(path: try logPath("captureGap", in: root))) == entry)
      }
      #expect(try snapshot(outside) == before)
    }
  }

  /// A regular file at a day's path keeps its mode, and a symlink there is never followed.
  @Test(arguments: ["socket", "fifo", "symlink", "file"])
  func refusesAnEntryAtADayPathForThatDayOnly(entry: String) async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "day", directoryHint: .isDirectory)
      try fileManager.createDirectory(at: target, withIntermediateDirectories: false)
      let line = try RecordCoding.encode(gap(9, at: try noon())) + Data("\n".utf8)
      try line.write(to: target.appending(path: "captureGap.jsonl"))
      try setMode(0o755, of: target)
      let before = try snapshot(outside)
      try await withRoot { root in
        try await reopening(root) { store in
          try await store.append(gap(1, at: try noon()))
          let path = try dayPath("2026-12-16", in: root)
          try place(entry, at: root.appending(path: path), target: target)
          await #expect(throws: StoreError.unsupportedEntry(path)) {
            try await store.append(gap(2, at: try noon().addingTimeInterval(oneDay)))
          }
          try await store.append(gap(3, at: try noon()))
          let read = try await store.records(CaptureGap.self)
          #expect(read.value.map(\.id.rawValue) == ["gap-1", "gap-3"])
          #expect(read.unread == [.damaged: 1])
          #expect(entryKind(at: root.appending(path: path)) == entry)
          if entry == "file" { #expect(try mode(of: root.appending(path: path)) == 0o644) }
        }
      }
      #expect(try snapshot(outside) == before)
    }
  }

  @Test(arguments: ["hard link", "symlink", "fifo", "socket"])
  func neverChangesALogSwappedAfterTheStoreLookedAtIt(entry: String) async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "notes.txt")
      try Data("outside".utf8).write(to: target)
      try setMode(0o644, of: target)
      let before = try snapshot(outside)
      try await withRoot { root in
        try await reopening(root) { store in
          try await store.append(gap(1, at: try noon()))
          let path = try logPath("captureGap", in: root)
          let log = root.appending(path: path)
          await store.setHook(
            at(path) {
              try fileManager.removeItem(at: log)
              try place(entry, at: log, target: target)
            })
          await #expect(throws: StoreError.unsupportedEntry(path)) {
            try await store.append(gap(2, at: try noon()))
          }
          #expect(entryKind(at: log) == entry)
          let read = try await store.records(CaptureGap.self)
          #expect(read.value.isEmpty && read.unread == [.damaged: 1])
        }
      }
      #expect(try snapshot(outside) == before)
    }
  }

  @Test func neverChangesADayFolderSwappedAfterTheStoreLookedAtIt() async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "day", directoryHint: .isDirectory)
      try fileManager.createDirectory(at: target, withIntermediateDirectories: false)
      try Data("outside".utf8).write(to: target.appending(path: "captureGap.jsonl"))
      try setMode(0o755, of: target)
      let before = try snapshot(outside)
      try await withRoot { root in
        try await reopening(root) { store in
          try await store.append(gap(1, at: try noon()))
          let path = try dayPath(in: root)
          let day = root.appending(path: path)
          await store.setHook(
            at(path) {
              try fileManager.removeItem(at: day)
              try fileManager.createSymbolicLink(at: day, withDestinationURL: target)
            })
          await #expect(throws: StoreError.unsupportedEntry(path)) {
            try await store.append(gap(2, at: try noon()))
          }
          let read = try await store.records(CaptureGap.self)
          #expect(read.value.isEmpty && read.unread == [.damaged: 1])
        }
      }
      #expect(try snapshot(outside) == before)
    }
  }

  @Test(arguments: ["root", "generation", "other day"])
  func refusesALogWithAnotherNameUnderTheRootAndDeletesBoth(at location: String) async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      let path = try logPath("captureGap", in: root)
      let log = root.appending(path: path)
      let other: URL
      switch location {
      case "root": other = root.appending(path: "copy.jsonl")
      case "generation": other = root.appending(path: "\(try current(in: root))/copy.jsonl")
      default:
        let day = root.appending(path: try dayPath("2026-12-16", in: root))
        try fileManager.createDirectory(at: day, withIntermediateDirectories: false)
        other = day.appending(path: "captureGap.jsonl")
      }
      try fileManager.linkItem(at: log, to: other)
      // The store would change both names' mode if it set the mode of a shared file.
      try setMode(0o644, of: log)
      try await reopening(root) { store in
        await #expect(throws: StoreError.unsupportedEntry(path)) {
          try await store.append(gap(2, at: try noon()))
        }
        let read = try await store.records(CaptureGap.self)
        #expect(read.value.isEmpty && read.unread == [.damaged: location == "root" ? 1 : 2])
      }
      #expect(try mode(of: log) == 0o644)
      try await reopening(root) { store in try await store.deleteAll() }
      #expect(try fileManager.subpathsOfDirectory(atPath: root.path) == [try current(in: root)])
    }
  }

  @Test func leavesStraysUnderTheRootAsTheyAreUntilDeleteAll() async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      let generation = try current(in: root)
      // Entries that look like generations but are not folders, or are not in the exact format.
      try place(
        "file", at: root.appending(path: "9999999999999999999-0000000000000000000"), target: root)
      try place(
        "socket", at: root.appending(path: "0000000000000000003-0000000000000000000"), target: root)
      try place("folder", at: root.appending(path: "0000000000000000002-123"), target: root)
      try place("folder", at: root.appending(path: "logs"), target: root)
      try place("fifo", at: root.appending(path: "pipe"), target: root)
      let strays = try snapshot(root).filter { !$0.key.hasPrefix(generation) }
      try await reopening(root) { store in
        try await store.append(gap(2, at: try noon()))
        #expect(try await store.records(CaptureGap.self).value.count == 2)
      }
      #expect(try current(in: root) == generation)
      #expect(try snapshot(root).filter { !$0.key.hasPrefix(generation) } == strays)
      try await reopening(root) { store in try await store.deleteAll() }
      #expect(try fileManager.subpathsOfDirectory(atPath: root.path) == [try current(in: root)])
    }
  }

  @Test func numbersEachNewGenerationOneHigherAndKeepsItAcrossOpens() async throws {
    try await withRoot { root in
      try await reopening(root) { _ in }
      let first = try names(in: root)
      #expect(first.count == 1 && first[0].wholeMatch(of: /0{18}1-[0-9]{19}/) != nil)
      try await reopening(root) { _ in }
      #expect(try names(in: root) == first)
      for expected: UInt64 in 2...3 {
        try await reopening(root) { store in try await store.deleteAll() }
        let listed = try names(in: root)
        #expect(listed.count == 1 && sequence(of: listed[0]) == expected)
        try await reopening(root) { _ in }
        #expect(try names(in: root) == listed)
      }
    }
  }

  @Test func keepsTheGreatestSequenceNumberOnceItIsReached() async throws {
    try await withRoot { root in
      try await reopening(root) { _ in }
      let last = "9999999999999999999-0000000000000000001"
      try fileManager.moveItem(
        at: root.appending(path: try current(in: root)), to: root.appending(path: last))
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        try await store.deleteAll()
        #expect(try await store.records(CaptureGap.self).value.isEmpty)
      }
      let listed = try names(in: root)
      #expect(listed.count == 1 && listed[0].hasPrefix("9999999999999999999-") && listed[0] != last)
    }
  }

  @Test(arguments: [
    ("-9999999999999999999", true), ("-0000000000000000000", false), (" copy", false),
  ])
  func usesOneGenerationWhenThereAreDuplicates(suffix: String, wins: Bool) async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      let original = try current(in: root)
      let duplicate =
        suffix.hasPrefix("-") ? String(original.prefix(19)) + suffix : original + suffix
      try fileManager.copyItem(
        at: root.appending(path: original), to: root.appending(path: duplicate))
      try await reopening(root) { store in try await store.append(gap(2, at: try noon())) }
      let lineCounts = try [original, duplicate].map {
        try readFile(root.appending(path: "\($0)/2026-12-15/captureGap.jsonl"))
          .split(separator: UInt8(ascii: "\n")).count
      }
      #expect(lineCounts == (wins ? [1, 2] : [2, 1]))
      try await reopening(root) { store in
        let ids = try await store.records(CaptureGap.self).value.map(\.id.rawValue)
        #expect(ids == ["gap-1", "gap-2"])
        try await store.deleteAll()
      }
      let listed = try names(in: root)
      #expect(listed.count == 1 && sequence(of: listed[0]) == 2)
    }
  }

  @Test func deletesEverythingUnderTheRootAndWorksAgain() async throws {
    try await withTemporaryFolder { outside in
      let file = outside.appending(path: "notes.txt")
      try place("file", at: file, target: file)
      let folder = outside.appending(path: "folder", directoryHint: .isDirectory)
      try place("folder", at: folder, target: folder)
      let before = try snapshot(outside)
      try await withRoot { root in
        try await reopening(root) { store in
          try await store.append(gap(1, at: try noon()))
          try await store.append(probe(1, at: try noon().addingTimeInterval(oneDay)))
        }
        let day = root.appending(path: try dayPath(in: root))
        for base in [root, day] {
          for entry in ["file", "folder", "symlink", "fifo", "socket", "hard link"] {
            let target = entry == "symlink" ? folder : file
            try place(entry, at: base.appending(path: "stray \(entry)"), target: target)
          }
          try nest(1_200, in: base.appending(path: "stray folder"))
          for (name, mode) in [("read only", 0o500), ("search only", 0o100), ("no read", 0o300)] {
            try place("folder", at: base.appending(path: name), target: base)
            try setMode(mode, of: base.appending(path: name))
          }
          let immutable = base.appending(path: "immutable")
          try place("folder", at: immutable, target: base)
          try #require(
            chflags(immutable.appending(path: "kept.txt").path, UInt32(UF_IMMUTABLE)) == 0)
          try #require(chflags(immutable.path, UInt32(UF_IMMUTABLE)) == 0)
          try place("file", at: base.appending(path: "append only"), target: base)
          try #require(chflags(base.appending(path: "append only").path, UInt32(UF_APPEND)) == 0)
        }
        let log = root.appending(path: try logPath("captureGap", in: root))
        try #require(chflags(log.path, UInt32(UF_IMMUTABLE)) == 0)

        try await reopening(root) { store in
          try await store.deleteAll()
          #expect(try await store.records(CaptureGap.self).value.isEmpty)
          #expect(try await store.records(Probe.self).value.isEmpty)
          try await store.append(gap(2, at: try noon()))
          #expect(try await store.records(CaptureGap.self).value.map(\.id.rawValue) == ["gap-2"])
        }
        let listed = try names(in: root)
        #expect(listed.count == 1 && sequence(of: listed[0]) == 2)
      }
      #expect(try snapshot(outside) == before)
    }
  }

  @Test(arguments: ["closed", "deleting.draft"])
  func deleteAllDeletesTheRecordsAndReportsAnEntryItCannotOpen(name: String) async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      let closed = root.appending(path: name)
      try place("folder", at: closed, target: closed)
      try setMode(0, of: closed)
      defer { try? setMode(0o700, of: closed) }
      try await reopening(root) { store in
        let error = await #expect(throws: POSIXError.self) { try await store.deleteAll() }
        #expect(error?.code == .EACCES)
        let read = try await store.records(CaptureGap.self)
        #expect(read.value.isEmpty)
      }
      #expect(try names(in: root) == [try current(in: root), name])
      #expect(sequence(of: try current(in: root)) == 2)
      try setMode(0o700, of: closed)
      try fileManager.removeItem(at: closed)
    }
  }

  /// A delete-all that fails after its marker is published leaves the marker, so the next open
  /// would remove a record written in between. The store refuses the record instead.
  @Test func refusesAnAppendWhileAFailedDeleteAllIsPending() async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        let closed = root.appending(path: "\(try current(in: root))/closed")
        try place("folder", at: closed, target: closed)
        try setMode(0, of: closed)
        defer { try? setMode(0o700, of: closed) }
        let error = await #expect(throws: POSIXError.self) { try await store.deleteAll() }
        #expect(error?.code == .EACCES)
        try setMode(0o700, of: closed)
        await #expect(throws: StoreError.deletionPending) {
          try await store.append(gap(2, at: try noon()))
        }
        // A record the store would refuse anyway keeps its own error.
        await #expect(throws: StoreError.recordTooLong("note")) {
          try await store.append(try note("long", length: DiskStore.lineLimit + 1, at: try noon()))
        }
        try await store.deleteAll()
        try await store.append(gap(3, at: try noon()))
      }
      try await reopening(root) { store in
        let ids = try await store.records(CaptureGap.self).value.map(\.id.rawValue)
        #expect(ids == ["gap-3"])
      }
      #expect(try names(in: root) == [try current(in: root)])
      #expect(sequence(of: try current(in: root)) == 2)
    }
  }

  /// A delete-all after one that failed keeps the published marker, so a stop during it still
  /// ends with the records deleted at the next open.
  @Test func aRetriedDeleteAllKeepsTheMarkerOfTheOneThatFailed() async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        try await store.append(gap(2, at: try noon().addingTimeInterval(oneDay)))
        let day = root.appending(path: try dayPath(in: root))
        try setMode(0, of: day)
        defer { try? setMode(0o700, of: day) }
        let error = await #expect(throws: POSIXError.self) { try await store.deleteAll() }
        #expect(error?.code == .EACCES)
        try setMode(0o700, of: day)
        try Data("stray".utf8).write(to: root.appending(path: "notes.txt"))
        await store.setHook(at("removed the rest") { throw Stop() })
        await #expect(throws: Stop()) { try await store.deleteAll() }
        #expect(try names(in: root) == [try current(in: root), "deleting"])
      }
      try await reopening(root) { store in
        let read = try await store.records(CaptureGap.self)
        #expect(read.value.isEmpty)
      }
      #expect(try names(in: root) == [try current(in: root)])
      #expect(sequence(of: try current(in: root)) == 2)
    }
  }

  @Test(arguments: [
    "removed the rest", "published the marker", "log", "emptied the generation",
    "renumbered the generation",
  ])
  func recoversFromADeleteAllStoppedAtAnyStep(step: String) async throws {
    try await withRoot { root in
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        try await store.append(probe(1, at: try noon().addingTimeInterval(oneDay)))
      }
      try Data("stray".utf8).write(to: root.appending(path: "notes.txt"))
      let point = step == "log" ? try logPath("captureGap", in: root) : step
      try await reopening(root) { store in
        await store.setHook(at(point) { throw Stop() })
        await #expect(throws: Stop()) { try await store.deleteAll() }
      }
      // A deletion stopped before its marker was published leaves the records, and one stopped
      // after it finishes when the store opens.
      let finished = step != "removed the rest"
      try await reopening(root) { store in
        let gaps = try await store.records(CaptureGap.self).value
        let probes = try await store.records(Probe.self).value
        #expect(gaps.count == (finished ? 0 : 1) && probes.count == (finished ? 0 : 1))
        try await store.append(gap(2, at: try noon()))
      }
      #expect(try names(in: root) == [try current(in: root)])
      #expect(sequence(of: try current(in: root)) == (finished ? 2 : 1))
      try await reopening(root) { store in
        let ids = try await store.records(CaptureGap.self).value.map(\.id.rawValue)
        #expect(ids == (finished ? ["gap-2"] : ["gap-1", "gap-2"]))
      }
    }
  }

  /// A backup taken while a deletion ran brings back its marker, its generation or both after
  /// the store has new records.
  @Test(arguments: [(true, false), (false, true), (true, true)])
  func deletesNothingWhenAnOldMarkerOrGenerationComesBack(
    marker: Bool, generation: Bool
  ) async throws {
    try await withTemporaryFolder { saved in
      try await withRoot { root in
        try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
        let old = try current(in: root)
        try await reopening(root) { store in
          await store.setHook(
            at("published the marker") {
              try fileManager.copyItem(
                at: root.appending(path: "deleting"), to: saved.appending(path: "deleting"))
              try fileManager.copyItem(
                at: root.appending(path: old), to: saved.appending(path: old))
            })
          try await store.deleteAll()
          try await store.append(gap(2, at: try noon()))
        }
        let new = try current(in: root)
        if marker {
          try fileManager.copyItem(
            at: saved.appending(path: "deleting"), to: root.appending(path: "deleting"))
        }
        if generation {
          try fileManager.copyItem(at: saved.appending(path: old), to: root.appending(path: old))
        }
        let restored = try snapshot(root).filter { !$0.key.hasPrefix(new) && $0.key != "deleting" }
        try await reopening(root) { store in
          let ids = try await store.records(CaptureGap.self).value.map(\.id.rawValue)
          #expect(ids == ["gap-2"])
        }
        #expect(try names(in: root) == (generation ? [old, new] : [new]))
        #expect(try snapshot(root).filter { !$0.key.hasPrefix(new) } == restored)
        try await reopening(root) { store in try await store.deleteAll() }
        #expect(try names(in: root).count == 1 && sequence(of: try current(in: root)) == 3)
      }
    }
  }

  @Test(arguments: [
    "socket", "fifo", "symlink", "hard link", "two lines", "too long", "too long and closed",
    "too long and immutable", "too long and append-only", "folder", "empty folder",
    "immutable empty folder",
  ])
  func deletesNothingForAnEntryAtTheMarkersNameThatIsNotAMarker(entry: String) async throws {
    try await withTemporaryFolder { outside in
      let target = outside.appending(path: "marker")
      try await withRoot { root in
        try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
        let generation = try current(in: root)
        // The outside file names the current generation, so only its kind keeps it from being
        // a marker.
        try Data((generation + "\n").utf8).write(to: target)
        try setMode(0o644, of: target)
        let before = try snapshot(outside)
        let marker = root.appending(path: "deleting")
        switch entry {
        case "two lines": try Data((generation + "\n" + generation + "\n").utf8).write(to: marker)
        case "too long", "too long and closed", "too long and immutable",
          "too long and append-only":
          let padding = String(repeating: " ", count: DiskStore.metadataLimit)
          try Data((generation + padding).utf8).write(to: marker)
          if entry == "too long and closed" { try setMode(0, of: marker) }
          let flag = entry.hasSuffix("immutable") ? UF_IMMUTABLE : UF_APPEND
          if entry.hasSuffix("immutable") || entry.hasSuffix("append-only") {
            guard chflags(marker.path, UInt32(flag)) == 0 else { throw POSIXError(.EIO) }
          }
        case "immutable empty folder":
          try place("empty folder", at: marker, target: target)
          guard chflags(marker.path, UInt32(UF_IMMUTABLE)) == 0 else { throw POSIXError(.EIO) }
        default: try place(entry, at: marker, target: target)
        }
        defer { chflags(marker.path, 0) }
        // A folder the open cannot remove stays and is reported.
        let stays = entry == "folder" || entry == "immutable empty folder"
        try await reopening(root) { store in
          let read = try await store.records(CaptureGap.self)
          #expect(read.value.map(\.id.rawValue) == ["gap-1"])
          #expect(store.foundFolderAtMarker == stays)
        }
        #expect(try names(in: root) == (stays ? [generation, "deleting"] : [generation]))
        #expect(try snapshot(outside) == before)
        try await reopening(root) { store in try await store.deleteAll() }
        #expect(try names(in: root).count == 1)
      }
    }
  }

  /// With no generation, nothing at the marker's name can be a marker.
  @Test func removesAFileItCannotOpenAtTheMarkersNameWhenThereIsNoGeneration() async throws {
    try await withRoot { root in
      try fileManager.createDirectory(at: root, withIntermediateDirectories: false)
      let marker = root.appending(path: "deleting")
      try Data(String(repeating: "1", count: 40).utf8).write(to: marker)
      try setMode(0, of: marker)
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      #expect(try names(in: root) == [try current(in: root)])
      #expect(sequence(of: try current(in: root)) == 1)
    }
  }

  /// A file at the marker's name that the store cannot open may be a marker, so the open fails.
  @Test func failsToOpenWhenItCannotReadAFileAtTheMarkersName() async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      let marker = root.appending(path: "deleting")
      try Data((try current(in: root) + "\n").utf8).write(to: marker)
      try setMode(0, of: marker)
      let error = await #expect(throws: POSIXError.self) { _ = try await open(root) }
      #expect(error?.code == .EACCES)
      try setMode(0o600, of: marker)
      try await reopening(root) { store in
        let read = try await store.records(CaptureGap.self)
        #expect(read.value.isEmpty)
      }
      #expect(try names(in: root) == [try current(in: root)])
    }
  }

  @Test(arguments: [
    ("DELETING", "file"), ("DELETING", "folder"), ("Deleting", "file"), ("deleting.draft", "file"),
    ("deleting ", "folder"),
  ])
  func leavesAnotherSpellingOfTheMarkerAloneUntilDeleteAll(name: String, entry: String)
    async throws
  {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      let generation = try current(in: root)
      let url = root.appending(path: name)
      if entry == "file" {
        try Data((generation + "\n").utf8).write(to: url)
      } else {
        try place("folder", at: url, target: url)
        try Data((generation + "\n").utf8).write(to: url.appending(path: "deleting"))
      }
      let before = try snapshot(root)
      try await reopening(root) { store in
        let read = try await store.records(CaptureGap.self)
        #expect(read.value.count == 1 && !store.foundFolderAtMarker)
      }
      #expect(try snapshot(root) == before)
      try await reopening(root) { store in try await store.deleteAll() }
      #expect(try names(in: root).count == 1 && sequence(of: try current(in: root)) == 2)
    }
  }

  @Test func marksTheRootExcludedFromBackupOnEveryOpen() async throws {
    try await withTemporaryFolder { folder in
      // Foundation's own mark on another folder, to compare bytes with.
      var reference = folder.appending(path: "Reference", directoryHint: .isDirectory)
      try fileManager.createDirectory(at: reference, withIntermediateDirectories: false)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try reference.setResourceValues(values)
      let mark = try #require(try backupMark(reference))

      let root = folder.appending(path: "Store", directoryHint: .isDirectory)
      try await reopening(root) { _ in }
      let excluded = try URL(filePath: root.path).resourceValues(forKeys: [.isExcludedFromBackupKey]
      )
      #expect(excluded.isExcludedFromBackup == true)
      #expect(try backupMark(root) == mark)
      #expect(removexattr(root.path, backupAttribute, XATTR_NOFOLLOW) == 0)
      #expect(try backupMark(root) == nil)
      try await reopening(root) { _ in }
      #expect(try backupMark(root) == mark)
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
        let read = try await second.records(CaptureGap.self)
        #expect(read.value.count == 2)
      }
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

  @Test func refusesASymlinkRoot() async throws {
    try await withTemporaryFolder { folder in
      let real = folder.appending(path: "Real", directoryHint: .isDirectory)
      try fileManager.createDirectory(at: real, withIntermediateDirectories: false)
      let link = folder.appending(path: "Store", directoryHint: .isDirectory)
      try fileManager.createSymbolicLink(at: link, withDestinationURL: real)
      await #expect(throws: StoreError.unsupportedEntry(link.path)) { try await makeStore(link) }
      #expect(try names(in: real).isEmpty)
    }
  }

  /// The store keeps the root it opened. A copy moved away while it runs keeps what the store
  /// wrote, and the next open starts a new root at the path and never touches the copy.
  @Test func keepsItsRootWhenTheRootMovesAndStartsAFreshOneAtThePath() async throws {
    try await withTemporaryFolder { folder in
      let root = folder.appending(path: "Store", directoryHint: .isDirectory)
      let moved = folder.appending(path: "Moved", directoryHint: .isDirectory)
      try await reopening(root) { store in
        try await store.append(gap(1, at: try noon()))
        try fileManager.moveItem(at: root, to: moved)
        try await store.append(gap(2, at: try noon()))
        #expect(try await store.records(CaptureGap.self).value.count == 2)
      }
      let copy = try snapshot(moved)
      try await reopening(root) { store in
        #expect(try await store.records(CaptureGap.self).value.isEmpty)
        try await store.deleteAll()
      }
      #expect(try snapshot(moved) == copy)
      #expect(try names(in: folder) == ["Moved", "Store"])
    }
  }

  @Test func makesFoldersAndFilesReadableByTheUserOnly() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      #expect(try expectPrivateModes(under: root) == 4)
    }
  }

  @Test func restoresPrivateModesOnThePathsItOpens() async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      try setMode(0o644, of: root.appending(path: try logPath("captureGap", in: root)))
      try setMode(0o300, of: root.appending(path: try dayPath(in: root)))
      try setMode(0o500, of: root.appending(path: try current(in: root)))
      try setMode(0o755, of: root)
      try await reopening(root) { store in
        #expect(try await store.records(CaptureGap.self).value.count == 1)
        try await store.append(gap(2, at: try noon()))
      }
      #expect(try expectPrivateModes(under: root) == 4)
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
    }
  }

  @Test(arguments: [
    ("2026-02-30", false), ("2025-02-29", false), ("1900-02-29", false), ("2026-13-01", false),
    ("2026-12-00", false), ("2026-12-32", false), ("0000-01-01", false), ("02026-12-15", false),
    ("2028-02-29", true), ("2000-02-29", true), ("1500-02-29", true), ("10000-01-01", true),
  ])
  func readsAFolderOnlyWhenItNamesARealDay(name: String, real: Bool) async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(gap(1, at: try noon())) }
      let generation = root.appending(path: try current(in: root))
      try fileManager.moveItem(
        at: generation.appending(path: "2026-12-15"), to: generation.appending(path: name))
      try await reopening(root) { store in
        let read = try await store.records(CaptureGap.self)
        if real {
          #expect(read.value.map(\.id.rawValue) == ["gap-1"] && read.unread.isEmpty)
        } else {
          #expect(read.value.isEmpty && read.unread == [.damaged: 1])
        }
      }
      #expect(fileManager.fileExists(atPath: generation.appending(path: name).path))
    }
  }

  /// Foundation's Gregorian calendar is Julian before October 1582, so 1500-02-29 is a day. A
  /// record's wall clock runs from Foundation's distant past to its distant future.
  @Test func readsBackARecordFromEveryDayItFiles() async throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = utc
    let leapDay = try #require(
      calendar.date(from: DateComponents(year: 1500, month: 2, day: 29, hour: 12)))
    let dates = [leapDay, Date.distantPast, Date.distantFuture]
    try await withStore { store, root in
      for (number, date) in dates.enumerated() { try await store.append(gap(number, at: date)) }
      let read = try await store.records(CaptureGap.self)
      #expect(read.value.map(\.id.rawValue) == ["gap-1", "gap-0", "gap-2"] && read.unread.isEmpty)
      let days = try names(in: root.appending(path: try current(in: root)))
      #expect(days == ["0001-01-01", "1500-02-29", "4001-01-01"])
    }
  }

  @Test func skipsEntriesInTheGenerationThatAreNotDayFolders() async throws {
    try await withStore { store, root in
      try await store.append(gap(1, at: try noon()))
      let generation = root.appending(path: try current(in: root))
      try Data().write(to: generation.appending(path: "2026-12-16"))
      try place("folder", at: generation.appending(path: "backup"), target: generation)
      let read = try await store.records(CaptureGap.self)
      #expect(read.value.map(\.id.rawValue) == ["gap-1"] && read.unread == [.damaged: 2])
    }
  }

  @Test func filesRecordsUnderTheTimeZoneOfEachOpen() async throws {
    let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
    try await withRoot { root in
      // 08:00 on December 15 in UTC is midnight starting December 15 in Los Angeles.
      let midnight = try Date("2026-12-15T08:00:00Z", strategy: .iso8601)
      try await reopening(root) { store in try await store.append(gap(1, at: midnight)) }
      try await reopening(root, zone: losAngeles) { store in
        try await store.append(gap(2, at: midnight.addingTimeInterval(-0.001)))
        try await store.append(gap(3, at: midnight))
        let ids = try await store.records(CaptureGap.self).value.map(\.id.rawValue)
        #expect(ids == ["gap-2", "gap-1", "gap-3"])
      }
      let days = try names(in: root.appending(path: try current(in: root)))
      #expect(days == ["2026-12-14", "2026-12-15"])
    }
  }

  /// Samoa skipped December 30, 2011, so no date has that name under its calendar.
  @Test func readsADayFromAZoneThatSkippedItsDate() async throws {
    let apia = try #require(TimeZone(identifier: "Pacific/Apia"))
    try await withRoot { root in
      let date = try Date("2011-12-30T12:00:00Z", strategy: .iso8601)
      try await reopening(root) { store in try await store.append(gap(1, at: date)) }
      try await reopening(root, zone: apia) { store in
        let read = try await store.records(CaptureGap.self)
        #expect(read.value.map(\.id.rawValue) == ["gap-1"] && read.unread.isEmpty)
      }
    }
  }

  /// On a volume that ignores case, the log of `Probe` is the log of `probe`, and its lines read
  /// as another kind.
  @Test func readsALogOfAKindSpelledOtherwiseAsAnotherKind() async throws {
    try await withRoot { root in
      try await reopening(root) { store in try await store.append(probe(1, at: try noon())) }
      let before = try snapshot(root)
      let ignoresCase = fileManager.fileExists(
        atPath: root.appending(path: try logPath("PROBE", in: root)).path)
      try await reopening(root, kinds: [CaptureGap.self, CapitalProbe.self]) { store in
        let read = try await store.records(CapitalProbe.self)
        #expect(read.value.isEmpty && read.unread == (ignoresCase ? [.otherKind: 1] : [:]))
      }
      #expect(try snapshot(root) == before)
    }
  }
}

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
