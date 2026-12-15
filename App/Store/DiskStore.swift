import Core
import Foundation

/// Keeps the app's numeric logs, daily counts and captured contexts and answers under one root
/// folder that belongs to the store alone.
///
/// The root is marked excluded from Time Machine, and the mark is restored each time the store
/// opens. Folders are 0700 and files 0600. Every method runs on the actor, so disk work stays off
/// the main actor and two calls from different tasks run one after the other. Only one store at a
/// time may use a root folder.
public actor DiskStore {
  public nonisolated let root: URL
  let boundary: DayBoundary

  var logs: URL { root.appending(path: "logs", directoryHint: .isDirectory) }
  var captured: URL { root.appending(path: "captured", directoryHint: .isDirectory) }
  /// Holds whole files and item folders until they are renamed into place, and folders that
  /// delete-all is removing. The store empties it when it opens.
  var staging: URL { root.appending(path: "staging", directoryHint: .isDirectory) }
  var files: FileManager { .default }

  /// Opens the store at `root`, a folder only the store uses, such as one inside the app's
  /// Application Support folder. Days in the logs and counts end at midnight in `boundary`.
  public init(root: URL, boundary: DayBoundary) async throws {
    self.root = root
    self.boundary = boundary
    try prepare()
  }

  /// Creates the folders, restores their modes and the backup exclusion, and finishes any write
  /// or delete-all that a crash interrupted by emptying the staging folder.
  func prepare() throws {
    try makeFolder(root)
    var url = root
    url.removeAllCachedResourceValues()
    if try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try url.setResourceValues(values)
    }
    if files.fileExists(atPath: staging.path) {
      try files.removeItem(at: staging)
    }
    for folder in [root, logs, captured, staging] {
      try makeFolder(folder)
      try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }
  }

  /// Copies the logs, the counts and the captured items into `destination`, a folder that must
  /// not exist yet, in the store's own layout. The store is only read. If the copy fails, the
  /// partial copy is removed.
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
  /// works again. Each folder is first renamed into the staging folder, so a delete-all that a
  /// crash interrupts finishes the next time the store opens. The root and its backup exclusion
  /// stay.
  public func deleteAll() throws {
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

  /// Writes a whole file into the staging folder and renames it over `url`, so a reader finds the
  /// old file or the new one and never part of either.
  func replaceFile(_ url: URL, contents: Data) throws {
    let staged = staging.appending(path: UUID().uuidString)
    try makeFile(staged, contents: contents)
    guard rename(staged.path, url.path) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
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
  /// It is torn or does not parse, for example because the app was killed while writing it.
  case damaged
}

public enum StoreError: Error, Equatable {
  /// A kind or an item identifier that cannot be used as a file name.
  case badName(String)
  case itemExists(String)
  case destinationInsideStore
}

/// Kinds and item identifiers become file names, so a name must start with a letter or a digit
/// and hold only letters, digits, dots, hyphens and underscores. `created.json` is taken.
func checkedName(_ name: String) throws -> String {
  guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9._-]{0,127}/) != nil, name != "created.json"
  else { throw StoreError.badName(name) }
  return name
}
