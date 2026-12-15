import Core
import Foundation

/// Keeps the app's numeric logs, daily counts and captured contexts and answers under one root
/// folder that belongs to the store alone.
///
/// The store holds the root open and locked for its whole life, so a second store on the same
/// root, in this process or another, fails to open until the first is released. Each open marks
/// the root excluded from Time Machine, refuses an entry it does not support anywhere under it,
/// and sets every folder to 0700 and every file to 0600. The logs and counts are read and
/// written inside folders the store opened itself, never through a symlink. Every method runs on
/// the actor without suspending, so two calls from different tasks run one after the other and
/// disk work stays off the main actor.
public actor DiskStore {
  public nonisolated let root: URL
  let boundary: DayBoundary
  /// The payload kinds the store holds, by kind name.
  let kinds: [String: Kind]
  /// The root folder, held open and locked until the store is released.
  let top: Folder
  /// Record counts by kind for each day folder that has been counted since the store opened.
  var counted: [String: [String: Int]] = [:]

  var logs: URL { root.appending(path: "logs", directoryHint: .isDirectory) }
  var captured: URL { root.appending(path: "captured", directoryHint: .isDirectory) }
  /// Holds whole files and item folders until they are renamed into place, and folders that
  /// delete-all is removing. The store empties it when it opens.
  var staging: URL { root.appending(path: "staging", directoryHint: .isDirectory) }
  var files: FileManager { .default }

  /// One payload kind: its type and a check that a log line reads back as one of its records.
  struct Kind: Sendable {
    let type: ObjectIdentifier
    let isReadable: @Sendable (Data) -> Bool
  }

  /// Opens the store at `root`, a folder only the store uses, such as one inside the app's
  /// Application Support folder. Days in the logs and counts end at midnight in `boundary`.
  /// `kinds` lists every payload type the store holds. Their kind names must be distinct even
  /// when case is ignored, and a log already on disk under another capitalization of a kind's
  /// name stops the open with `duplicateKind`.
  public init(root: URL, boundary: DayBoundary, kinds: [any RecordPayload.Type]) async throws {
    var registry: [String: Kind] = [:]
    var folded = Set<String>()
    for type in kinds {
      let (name, kind) = Self.entry(type)
      guard folded.insert(try checkedName(name).lowercased()).inserted else {
        throw StoreError.duplicateKind(name)
      }
      registry[name] = kind
    }
    try FileManager.default.createDirectory(
      at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
    if mkdir(root.path, 0o700) != 0, errno != EEXIST { throw Folder.failure(errno, root.path) }
    let top = try Folder.open(root.path, followingLink: false, label: "")
    guard flock(top.descriptor, LOCK_EX | LOCK_NB) == 0 else {
      throw errno == EWOULDBLOCK ? StoreError.rootInUse : top.failure("")
    }
    self.root = root
    self.boundary = boundary
    self.kinds = registry
    self.top = top
    try prepare()
    try refuseRespelledKinds()
  }

  private static func entry<Payload: RecordPayload>(_ type: Payload.Type) -> (String, Kind) {
    let isReadable: @Sendable (Data) -> Bool = {
      (try? RecordCoding.decode(Payload.self, from: $0)) != nil
    }
    return (Payload.kind, Kind(type: ObjectIdentifier(type), isReadable: isReadable))
  }

  /// Marks the root excluded from Time Machine, empties the staging folder, which also finishes a
  /// delete-all that a crash interrupted, sets private modes on everything under the root and
  /// creates missing folders. Staging holds only drafts, so whatever entry is at its path goes
  /// first, before anything is checked, and a symlink there is removed without being followed.
  /// Anywhere else under the root, an unsupported entry stops the open.
  func prepare() throws {
    var url = root
    url.removeAllCachedResourceValues()
    if try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try url.setResourceValues(values)
    }
    try top.remove("staging")
    guard fchmod(top.descriptor, 0o700) == 0 else { throw top.failure("") }
    try top.restrictModes()
    for name in ["logs", "captured", "staging"] { _ = try layout(name) }
  }

  /// One of the store's folders directly under the root, created if it is missing. `staging`
  /// holds whole files and item folders until they are renamed into place.
  func layout(_ name: String) throws -> Folder {
    try top.folder(name, create: true)
  }

  /// The type's kind name, if the store was opened with that type.
  func registered<Payload: RecordPayload>(_ type: Payload.Type) throws -> String {
    guard kinds[Payload.kind]?.type == ObjectIdentifier(type) else {
      throw StoreError.unknownKind(Payload.kind)
    }
    return Payload.kind
  }

  /// Copies the logs, the counts and the captured items into `destination`, a folder that must
  /// not exist yet, in the store's own layout. A destination whose path, with symlinks resolved,
  /// starts with the root's path is refused. If the copy fails, it tries to remove the partial
  /// copy.
  public func export(to destination: URL) throws {
    let store = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
    guard !destination.standardizedFileURL.resolvingSymlinksInPath().path.hasPrefix(store) else {
      throw StoreError.destinationInsideStore
    }
    try files.createDirectory(
      at: destination, withIntermediateDirectories: false,
      attributes: [.posixPermissions: 0o700])
    do {
      for folder in [logs, captured] {
        try files.copyItem(at: folder, to: destination.appending(path: folder.lastPathComponent))
      }
    } catch {
      try? files.removeItem(at: destination)
      throw error
    }
  }

  /// Deletes the logs, the counts and the captured items, and leaves empty folders so the store
  /// works again. Each folder is first renamed into the staging folder, which every open empties,
  /// so a folder renamed before a crash is removed on the next open. A folder not yet renamed
  /// survives the crash. The root and its backup exclusion stay.
  public func deleteAll() throws {
    counted = [:]
    for folder in [logs, captured] {
      try files.moveItem(at: folder, to: staging.appending(path: UUID().uuidString))
    }
    try files.removeItem(at: staging)
    try prepare()
  }

  func makeFolder(_ url: URL) throws {
    try files.createDirectory(
      at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

  /// Creates a file that does not exist yet, readable by the user only, and writes it through its
  /// own descriptor, so no temporary file is made anywhere else.
  func makeFile(_ url: URL, contents: Data) throws {
    let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    try handle.write(contentsOf: contents)
  }

  func readFile(_ url: URL) throws -> Data {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    return try handle.readToEnd() ?? Data()
  }
}

/// What a read returned, and how many entries it skipped, by cause.
public struct StoreRead<Value: Sendable>: Sendable {
  public var value: Value
  public var unread: [UnreadCause: Int] = [:]
}

/// Why a read skipped an entry. A skipped entry stays on disk as it is.
public enum UnreadCause: Hashable, Sendable {
  /// A newer build wrote it.
  case newerSchema
  /// It claims a schema older than any this build reads.
  case olderSchema
  /// It holds a record of another kind.
  case otherKind
  /// It is torn, blank or does not parse, for example because the app was killed while writing.
  case damaged
}

public enum StoreError: Error, Equatable {
  /// A kind or an item identifier that cannot be used as a file name.
  case badName(String)
  /// Two kinds whose names differ only in case, the same kind twice, or a log on disk whose name
  /// differs from a kind's only in case. It carries the clashing spelling, which is the later one
  /// in the list or the one on disk.
  case duplicateKind(String)
  /// A payload type the store was not opened with.
  case unknownKind(String)
  /// A record whose version stamp does not carry the schema this build writes.
  case notCurrentSchema(Int)
  /// A record whose encoding does not read back as a record of its kind.
  case unreadableRecord(String)
  case itemExists(String)
  case destinationInsideStore
  /// Another store holds the root open.
  case rootInUse
  /// A symlink, a special file, a file with more than one link, a file where a folder belongs, or
  /// a folder too deep for any walk the store makes, at this path under the root. The store never
  /// follows, reads or changes one.
  case unsupportedEntry(String)
}

/// Kinds and item identifiers become file names, so a name must start with a letter or a digit
/// and hold only letters, digits, dots, hyphens and underscores. `created.json` is taken.
func checkedName(_ name: String) throws -> String {
  guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,127}/) != nil, name != "created.json"
  else { throw StoreError.badName(name) }
  return name
}
