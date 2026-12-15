import Core
import Foundation

/// Keeps the app's numeric logs, daily counts and captured contexts and answers under one root
/// folder that belongs to the store alone.
///
/// The store holds the root open and locked for its whole life, so a second store on the same
/// root, in this process or another, fails to open until the first is released. Each open marks
/// the root excluded from Time Machine, refuses an entry it does not support anywhere under it,
/// and sets every folder to 0700 and every file to 0600. Under the root, the store does all its
/// file work inside folders it opened itself and never follows a symlink. Every method runs on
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

  /// Marks the root excluded from Time Machine, finishes a delete-all that a crash interrupted,
  /// empties the staging folder, sets private modes on everything under the root and creates
  /// missing folders. Staging holds only drafts, so whatever entry is at its path goes before
  /// anything else is checked, and a symlink there is removed without being followed. Anywhere
  /// else under the root, an unsupported entry stops the open.
  func prepare() throws {
    var url = root
    url.removeAllCachedResourceValues()
    if try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try url.setResourceValues(values)
    }
    if try top.status(of: "deleting") != nil { try finishDeleteAll() }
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

  /// Refuses every call but `deleteAll` while a delete-all has begun and not finished.
  func refuseWhileDeleting() throws {
    if try top.status(of: "deleting") != nil { throw StoreError.deleteAllUnfinished }
  }

  /// Copies the logs, the counts and the captured items into `destination`, a new folder in the
  /// store's own layout, with folders at 0700 and files at 0600. The folder that will hold
  /// `destination` must exist and must not be the root or inside it, which is decided by
  /// identity, so a symlink or a different spelling of the root's path is refused too. The store
  /// is only read. The copy is built in a new folder with a random name beside `destination` and
  /// renamed to `destination` only if nothing has that name yet, so export never replaces an
  /// entry. If the copy fails, export removes what it made and nothing else, and if it cannot, it
  /// throws `exportNotRemoved` with the path where it built the copy.
  public func export(to destination: URL) throws {
    try refuseWhileDeleting()
    let name = destination.lastPathComponent
    guard !name.isEmpty, name != ".", name != "..", name != "/" else {
      throw StoreError.badName(name)
    }
    let place = destination.deletingLastPathComponent()
    let parent = try Folder.open(place.path, followingLink: true)
    try refuseInsideStore(parent)
    guard try parent.status(of: name) == nil else { throw POSIXError(.EEXIST) }
    let draft = ".export-" + UUID().uuidString
    let path = place.appending(path: draft).path
    guard mkdirat(parent.descriptor, draft, 0o700) == 0 else { throw parent.failure(draft) }
    var made = Set<[UInt64]>()
    let built: Folder
    do {
      built = try parent.folder(draft)
      made.insert(try built.identity())
    } catch {
      throw StoreError.exportNotRemoved(path)
    }
    let holdsDraft = { (name: String) in
      try parent.status(of: name).map(Folder.identity) == built.identity()
    }
    do {
      for source in ["logs", "captured"] { try top.copy(source, into: built, made: &made) }
      try refuseInsideStore(parent)
      guard try holdsDraft(draft) else { throw StoreError.exportNotRemoved(path) }
      try parent.move(draft, to: parent, as: name, replacing: false)
      guard try holdsDraft(name) else { throw StoreError.exportNotRemoved(path) }
    } catch {
      // Removes only what export made, through the folder it holds, and then that folder if the
      // draft's name still holds it.
      do {
        for entry in try built.names() { try built.remove(entry, made: made) }
        guard try holdsDraft(draft) else { throw StoreError.exportNotRemoved(path) }
        try parent.remove(draft, made: made)
      } catch {
        throw StoreError.exportNotRemoved(path)
      }
      throw error
    }
  }

  /// Throws `destinationInsideStore` if `folder` is the root or inside it. It walks up through
  /// each parent folder to the top of the file system, whose parent is itself.
  private func refuseInsideStore(_ folder: Folder) throws {
    let store = try top.identity()
    var folder = folder
    var identity = try folder.identity()
    while identity != store {
      let up = try folder.folder("..")
      let above = try up.identity()
      if above == identity { return }
      (folder, identity) = (up, above)
    }
    throw StoreError.destinationInsideStore
  }

  /// Deletes everything under the root, including entries the store did not make, and leaves
  /// empty folders so the store works again. The root, its backup exclusion and its lock stay.
  /// Once `deleting` exists, the delete-all has begun, and every call but `deleteAll` throws
  /// `deleteAllUnfinished` until this call, a later one or the next open finishes it.
  public func deleteAll() throws {
    counted = [:]
    _ = try layout("deleting")
    try finishDeleteAll()
    try prepare()
  }

  /// Renames every entry under the root but `deleting` into `deleting` under a fresh name, so an
  /// entry left by an earlier attempt is never in the way, and then removes each one with a walk
  /// of its own. A folder deeper than a walk goes is moved to the top of `deleting` and removed in
  /// a later pass, so a deep tree cannot stop a delete-all. Then `deleting` is removed.
  func finishDeleteAll() throws {
    try top.setMode(of: "deleting", to: 0o700)
    let doomed = try top.folder("deleting")
    for name in try top.names() where name != "deleting" {
      try top.move(name, to: doomed, as: UUID().uuidString, replacing: false)
    }
    var names = try doomed.names()
    while !names.isEmpty {
      for name in names { try doomed.remove(name, overflow: doomed) }
      names = try doomed.names()
    }
    try top.remove("deleting")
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
  /// It could not be read this time, for example because of a permission or input-output error.
  case unavailable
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
  /// A failed export could not confirm or remove the folder it built. The path is where it built
  /// it, and anything there may hold a copy of the store's data.
  case exportNotRemoved(String)
  /// A failed `put` could not remove its draft. The path is the draft under the root, which every
  /// open and every sweep tries to remove again, and the cause describes the error that stopped
  /// the `put`.
  case draftNotRemoved(String, cause: String)
  /// A delete-all has begun and not finished. Every call but `deleteAll` throws this until a
  /// `deleteAll` call or the next open finishes it.
  case deleteAllUnfinished
  /// Another store holds the root open.
  case rootInUse
  /// A symlink, a special file, a file with more than one link, a file where a folder belongs, or
  /// a folder too deep for any walk the store makes, at this path under the root. The store never
  /// follows, reads or changes one.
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

/// Item identifiers follow the same rule in lowercase only, so two identifiers never name one
/// folder on a volume that ignores case. `created.json` is taken.
func checkedItemID(_ id: String) throws -> String {
  guard id.wholeMatch(of: /[a-z0-9][a-z0-9._-]{0,127}/) != nil, id != "created.json" else {
    throw StoreError.badName(id)
  }
  return id
}
