import Core
import Foundation

/// Keeps the app's record logs under one root folder that belongs to the store alone.
///
/// The root is the folder the store opens at the path it is given. The store holds that folder
/// open and locked until it is released, so a second store on it, in this process or another,
/// fails with `rootInUse`, and a root moved away while the store runs stays the store's root
/// until then. The logs live in a generation folder under the root, which `deleteAll` empties and
/// renumbers. Every method runs on the actor without suspending, so two calls from different tasks
/// run one after the other and disk work stays off the main actor.
public actor DiskStore {
  /// The longest line a log may hold, in bytes, not counting its newline. An append refuses a
  /// longer record and a read skips a longer line as damaged.
  static let lineLimit = 65_536
  /// The most bytes the deletion marker may hold. A longer marker is not valid.
  static let metadataLimit = 4_096
  /// The name of the deletion marker, a file directly under the root that names the generation a
  /// delete-all is removing.
  static let marker = "deleting"
  /// The greatest sequence number a generation's name can carry.
  static let lastSequence: UInt64 = 9_999_999_999_999_999_999

  let boundary: DayBoundary
  /// The payload kinds the store holds, by kind name.
  let kinds: [String: Kind]
  /// The root folder, held open and locked until the store is released.
  let top: Folder
  /// The name of the current generation folder.
  var generation: String
  /// The generation that the deletion marker names, from the moment a `deleteAll` publishes the
  /// marker until one removes it. While it is the current generation, appends are refused.
  var marked: String?
  /// Whether the open found a folder at the deletion marker's name that it could not remove, for
  /// example because the folder is not empty. The store leaves it as it is and never reads it,
  /// and the next `deleteAll` removes it.
  public nonisolated let foundFolderAtMarker: Bool

  /// One payload kind: its type and a check that a log line reads back as one of its records.
  struct Kind: Sendable {
    let type: ObjectIdentifier
    let isReadable: @Sendable (Data) -> Bool
  }

  /// Opens the store at `root`, creating the folder and its missing parents. Days in the logs end
  /// at midnight in `boundary`. `kinds` lists every payload type the store holds, and their kind
  /// names must differ even when case is ignored. The kinds are checked before anything on disk
  /// changes.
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
    let top = try Folder.open(root.path)
    guard flock(top.descriptor, LOCK_EX | LOCK_NB) == 0 else {
      throw errno == EWOULDBLOCK ? StoreError.rootInUse : top.failure("")
    }
    try top.settle()
    try Self.excludeFromBackup(top)
    self.boundary = boundary
    self.kinds = registry
    self.top = top
    (generation, foundFolderAtMarker) = try Self.openGeneration(in: top)
  }

  private static func entry<Payload: RecordPayload>(_ type: Payload.Type) -> (String, Kind) {
    let isReadable: @Sendable (Data) -> Bool = {
      (try? RecordCoding.decode(Payload.self, from: $0)) != nil
    }
    return (Payload.kind, Kind(type: ObjectIdentifier(type), isReadable: isReadable))
  }

  /// Marks the root excluded from Time Machine through its descriptor, with the same extended
  /// attribute that `URLResourceValues.isExcludedFromBackup` sets.
  static func excludeFromBackup(_ top: Folder) throws {
    let value = try PropertyListSerialization.data(
      fromPropertyList: "com.apple.backupd", format: .binary, options: 0)
    let name = "com.apple.metadata:com_apple_backup_excludeItem"
    let set = value.withUnsafeBytes {
      fsetxattr(top.descriptor, name, $0.baseAddress, $0.count, 0, 0)
    }
    guard set == 0 else { throw top.failure("") }
  }

  /// Finds the current generation, settles a deletion marker and makes the first generation if
  /// there is none. The current generation is the folder whose name has the greatest sequence
  /// number, and of two with the same number, the one whose whole name sorts last. A marker that
  /// names it finishes the deletion. Anything else at the marker's name loses that name, except a
  /// folder that cannot be removed, which stays and is reported. If another entry there cannot be
  /// removed, the open fails. Every other entry under the root is left as it is and never read or
  /// written.
  static func openGeneration(in top: Folder) throws -> (String, Bool) {
    var current: String?
    var marked = false
    try top.forEachName { name in
      if name == marker {
        marked = true
      } else if isGeneration(name), current.map({ name > $0 }) ?? true,
        try top.status(of: name)?.isFolder == true
      {
        current = name
      }
    }
    var folderAtMarker = false
    if marked {
      if var named = current, try readMarker(top) == named {
        try finishDeletion(of: &named, in: top)
        current = named
      } else if let entry = try top.status(of: marker), !entry.isFolder {
        // The user's flags on a regular file would stop the removal, and opening it clears them.
        if entry.isPlain, entry.st_flags & Folder.lockFlags != 0 {
          _ = try top.file(marker, writing: false)
        }
        try top.unlink(marker)
      } else {
        folderAtMarker = unlinkat(top.descriptor, marker, AT_REMOVEDIR) != 0
      }
    }
    if let current { return (current, folderAtMarker) }
    let first = generationName(sequence: 1)
    guard mkdirat(top.descriptor, first, 0o700) == 0 else { throw top.failure(first) }
    return (first, folderAtMarker)
  }

  /// The generation the marker names, or nil when the marker is not a regular file with one link
  /// holding a single line within `metadataLimit`. The size is checked before the file is read.
  static func readMarker(_ top: Folder) throws -> String? {
    guard let entry = try top.status(of: marker), entry.isPlain,
      entry.st_size <= off_t(metadataLimit)
    else { return nil }
    let handle: FileHandle?
    do {
      handle = try top.file(marker, writing: false)
    } catch StoreError.unsupportedEntry {
      return nil
    }
    guard let handle, try handle.seekToEnd() <= UInt64(metadataLimit) else { return nil }
    var lines: [Data?] = []
    try readLines(handle, limit: metadataLimit) { if lines.count < 2 { lines.append($0) } }
    guard lines.count == 1, let line = lines[0] else { return nil }
    return String(decoding: line, as: UTF8.self)
  }

  /// Deletes every record, and everything else under the root, and leaves an empty generation so
  /// the store works again. The root, its lock and its backup exclusion stay.
  ///
  /// It first removes every entry under the root but the current generation, without following a
  /// link. It then publishes the marker, which names the current generation, empties that
  /// generation, renames it to the next sequence number and removes the marker. If the app stops
  /// after the marker is published, the next open finishes the deletion. If the call fails after
  /// the marker is published and before the generation is renamed, the marker still names the
  /// current generation. Appends are then refused with `deletionPending`, and the next call keeps
  /// the marker and goes on from there.
  public func deleteAll() throws {
    let resuming = marked == generation
    var strayError: (any Error)?
    do {
      try top.removeAll(except: resuming ? [generation, Self.marker] : [generation], top: top)
    } catch {
      strayError = error
    }
    try top.hook?("removed the rest")
    if !resuming {
      let draft = "draft-\(UUID().uuidString)"
      try top.append(Data((generation + "\n").utf8), to: draft)
      do {
        try top.move(draft, to: top, as: Self.marker)
      } catch {
        try? top.unlink(draft)
        throw error
      }
      marked = generation
    }
    try top.hook?("published the marker")
    try Self.finishDeletion(of: &generation, in: top)
    marked = nil
    if let strayError { throw strayError }
  }

  /// Empties the generation `name`, renames it to the next sequence number and removes the
  /// marker. `name` holds the new name from the moment of the rename.
  static func finishDeletion(of name: inout String, in top: Folder) throws {
    let generation = try top.folder(name)
    try generation.removeAll(top: generation)
    try top.hook?("emptied the generation")
    let sequence = min(UInt64(name.prefix(19)) ?? lastSequence, lastSequence - 1) + 1
    let next = generationName(sequence: sequence)
    try top.move(name, to: top, as: next)
    name = next
    try top.hook?("renumbered the generation")
    try top.unlink(marker)
  }

  /// A generation's name: a sequence number of 19 digits, a hyphen and 19 random digits.
  static func isGeneration(_ name: String) -> Bool {
    name.wholeMatch(of: /[0-9]{19}-[0-9]{19}/) != nil
  }

  static func generationName(sequence: UInt64) -> String {
    String(format: "%019llu-%019llu", sequence, UInt64.random(in: 0...lastSequence))
  }

  /// Sets the hook that every folder the store opens calls, for tests.
  func setHook(_ hook: @escaping @Sendable (String) throws -> Void) {
    top.hook = hook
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
  /// It is torn, blank, too long or does not parse, for example because the app was killed while
  /// writing, or it is an entry the store cannot use.
  case damaged
}

public enum StoreError: Error, Equatable {
  /// A kind that cannot be used as a file name.
  case badName(String)
  /// Two kinds whose names differ only in case, or the same kind twice. It carries the later one.
  case duplicateKind(String)
  /// A payload type the store was not opened with.
  case unknownKind(String)
  /// A record whose version stamp does not carry the schema this build writes.
  case notCurrentSchema(Int)
  /// A record whose encoding does not read back as a record of its kind.
  case unreadableRecord(String)
  /// A record whose encoding is longer than `DiskStore.lineLimit`.
  case recordTooLong(String)
  /// Another store holds the root open.
  case rootInUse
  /// A delete-all failed and its marker still names the current generation, so the next open
  /// would remove whatever the store wrote now. The store takes no record while that holds.
  case deletionPending
  /// A link, a special file, a file with more than one link, a file where a folder belongs or a
  /// folder where a file belongs, at this path under the root. The store never follows, writes
  /// or changes one.
  case unsupportedEntry(String)
}

/// Kinds become file names, so a kind must start with a letter or a digit and hold only letters,
/// digits, dots, hyphens and underscores, up to 128 characters.
func checkedName(_ name: String) throws -> String {
  guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,127}/) != nil else {
    throw StoreError.badName(name)
  }
  return name
}
