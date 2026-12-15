import Foundation

let newline = UInt8(ascii: "\n")

/// A folder the store holds open. Each operation names one entry directly inside it and never
/// follows a symlink, so the store reaches only folders it opened itself. The descriptor closes
/// when the value is released.
final class Folder {
  /// How many levels of folders a walk opens below the folder it starts from. The store's own
  /// layout is two levels deep, so a deeper folder is one the store did not make.
  static let depthLimit = 8

  let descriptor: Int32
  /// The folder's path under the store's root, or a full path outside it, for error messages.
  let path: String

  private init(descriptor: Int32, path: String) {
    self.descriptor = descriptor
    self.path = path
  }

  deinit { close(descriptor) }

  /// Opens the folder at a full path. Unless `followingLink` is set, the last component must not
  /// be a symlink. Errors inside the folder name paths under `label`.
  static func open(_ path: String, followingLink: Bool, label: String? = nil) throws -> Folder {
    let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | (followingLink ? 0 : O_NOFOLLOW)
    let descriptor = Darwin.open(path, flags)
    guard descriptor >= 0 else { throw failure(errno, path) }
    return Folder(descriptor: descriptor, path: label ?? path)
  }

  /// Opens the folder `name`, and first creates it at 0700 if `create` is set.
  func folder(_ name: String, create: Bool = false) throws -> Folder {
    if create, mkdirat(descriptor, name, 0o700) != 0, errno != EEXIST { throw failure(name) }
    let child = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard child >= 0 else { throw failure(name) }
    return Folder(descriptor: child, path: subpath(name))
  }

  /// The entry `name` as it is, without following a symlink, or nil when there is none.
  func status(of name: String) throws -> stat? {
    var status = stat()
    if fstatat(descriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 { return status }
    if errno == ENOENT { return nil }
    throw failure(name)
  }

  /// The device and inode numbers of this folder.
  func identity() throws -> [UInt64] {
    try Folder.identity(of: descriptor, path)
  }

  /// The device and inode numbers of an open file or folder.
  static func identity(of descriptor: Int32, _ path: String) throws -> [UInt64] {
    var status = stat()
    guard fstat(descriptor, &status) == 0 else { throw failure(errno, path) }
    return identity(status)
  }

  static func identity(_ status: stat) -> [UInt64] {
    [UInt64(UInt32(bitPattern: status.st_dev)), status.st_ino]
  }

  /// The names of the entries in this folder.
  func names() throws -> [String] {
    let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard copy >= 0 else { throw failure("") }
    guard let stream = fdopendir(copy) else {
      let error = failure("")
      close(copy)
      throw error
    }
    defer { closedir(stream) }
    var names: [String] = []
    while true {
      errno = 0
      guard let entry = readdir(stream) else { break }
      let name = withUnsafeBytes(of: entry.pointee.d_name) {
        String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
      }
      if name != "." && name != ".." { names.append(name) }
    }
    guard errno == 0 else { throw failure("") }
    return names
  }

  /// Opens the plain file `name`. A symlink, a folder, a special file or a file with more than one
  /// link is refused, and opening a special file never blocks.
  func file(_ name: String, _ flags: Int32) throws -> FileHandle {
    let opened = openat(descriptor, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
    guard opened >= 0 else { throw failure(name) }
    let handle = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
    var status = stat()
    guard fstat(opened, &status) == 0 else { throw failure(name) }
    guard status.st_mode & S_IFMT == S_IFREG, status.st_nlink == 1 else {
      throw StoreError.unsupportedEntry(subpath(name))
    }
    return handle
  }

  func read(_ name: String) throws -> Data {
    try file(name, O_RDONLY).readToEnd() ?? Data()
  }

  /// The bytes of the plain file `name`, or nil when there is no entry of that name.
  func readIfPresent(_ name: String) throws -> Data? {
    do {
      return try read(name)
    } catch let error as POSIXError where error.code == .ENOENT {
      return nil
    }
  }

  /// Creates the file `name` at 0600. It must not exist yet.
  func create(_ name: String, contents: Data) throws {
    try file(name, O_WRONLY | O_CREAT | O_EXCL).write(contentsOf: contents)
  }

  /// Appends `line` to the file `name` in one write. If the file ends in a torn line, a newline
  /// goes first, so the new line starts on its own and the torn bytes stay as they are.
  func append(_ line: Data, to name: String) throws {
    let handle = try file(name, O_RDWR | O_APPEND | O_CREAT)
    let size = try handle.seekToEnd()
    var bytes = line
    if size > 0 {
      try handle.seek(toOffset: size - 1)
      if try handle.read(upToCount: 1) != Data([newline]) { bytes.insert(newline, at: 0) }
    }
    try handle.write(contentsOf: bytes)
  }

  /// Renames the entry `name` to `newName` in `target`. With `replacing` unset, an existing
  /// entry of that name makes it fail.
  func move(_ name: String, to target: Folder, as newName: String, replacing: Bool) throws {
    let moved =
      replacing
      ? renameat(descriptor, name, target.descriptor, newName)
      : renameatx_np(descriptor, name, target.descriptor, newName, UInt32(RENAME_EXCL))
    guard moved == 0 else { throw failure(name) }
  }

  /// Removes the entry `name` and everything in it, down to `depth` levels of folders. A deeper
  /// folder is moved into `overflow` under a new name, for a later pass to remove, or refused
  /// when there is no `overflow`. With `made` set, only entries whose identities it holds are
  /// removed, and any other entry stays, so the folder that holds it stays too. A symlink or a
  /// file with more than one link loses this name and is never followed or changed.
  func remove(
    _ name: String, depth: Int = Folder.depthLimit, overflow: Folder? = nil,
    made: Set<[UInt64]>? = nil
  ) throws {
    guard let status = try status(of: name) else { return }
    if let made, !made.contains(Folder.identity(status)) { return }
    let isFolder = status.st_mode & S_IFMT == S_IFDIR
    if isFolder {
      guard depth > 0 else {
        guard let overflow else { throw StoreError.unsupportedEntry(subpath(name)) }
        return try move(name, to: overflow, as: UUID().uuidString, replacing: false)
      }
      if status.st_mode & 0o700 != 0o700 { try setMode(of: name, to: 0o700) }
      let child = try folder(name)
      for entry in try child.names() {
        try child.remove(entry, depth: depth - 1, overflow: overflow, made: made)
      }
    }
    guard unlinkat(descriptor, name, isFolder ? AT_REMOVEDIR : 0) == 0 else {
      throw failure(name)
    }
  }

  /// Sets every folder inside this one to 0700 and every file to 0600, down to `depth` levels of
  /// folders. A symlink, a special file, a file with more than one link or a deeper folder is
  /// refused before its mode changes.
  func restrictModes(depth: Int = Folder.depthLimit) throws {
    for name in try names() {
      guard let status = try status(of: name) else { continue }
      let type = status.st_mode & S_IFMT
      guard type == S_IFDIR ? depth > 0 : type == S_IFREG && status.st_nlink == 1 else {
        throw StoreError.unsupportedEntry(subpath(name))
      }
      let mode: mode_t = type == S_IFDIR ? 0o700 : 0o600
      if status.st_mode & 0o7777 != mode { try setMode(of: name, to: mode) }
      if type == S_IFDIR { try folder(name).restrictModes(depth: depth - 1) }
    }
  }

  /// Copies the entry `name` and everything in it into `target`, down to `depth` levels of
  /// folders, with folders at 0700 and files at 0600 whatever their modes here. It creates every
  /// entry new, adds each one's identity to `made` and copies a file 1 MiB at a time. A symlink, a
  /// special file, a file with more than one link or a deeper folder is refused.
  func copy(
    _ name: String, into target: Folder, made: inout Set<[UInt64]>, depth: Int = Folder.depthLimit
  ) throws {
    guard let status = try status(of: name) else { return }
    switch status.st_mode & S_IFMT {
    case S_IFDIR where depth > 0:
      let source = try folder(name)
      guard mkdirat(target.descriptor, name, 0o700) == 0 else { throw target.failure(name) }
      let copy = try target.folder(name)
      made.insert(try copy.identity())
      for entry in try source.names() {
        try source.copy(entry, into: copy, made: &made, depth: depth - 1)
      }
    case S_IFREG:
      let input = try file(name, O_RDONLY)
      let output = try target.file(name, O_WRONLY | O_CREAT | O_EXCL)
      made.insert(try Folder.identity(of: output.fileDescriptor, target.subpath(name)))
      while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
        try output.write(contentsOf: chunk)
      }
    default:
      throw StoreError.unsupportedEntry(subpath(name))
    }
  }

  func setMode(of name: String, to mode: mode_t) throws {
    guard fchmodat(descriptor, name, mode, AT_SYMLINK_NOFOLLOW) == 0 else { throw failure(name) }
  }

  func subpath(_ name: String) -> String {
    name.isEmpty ? path : path.isEmpty ? name : path + "/" + name
  }

  /// The error for the call on `name` that just failed.
  func failure(_ name: String) -> any Error {
    let code = errno
    return Folder.failure(code, subpath(name))
  }

  /// A symlink where the store expected a file or a folder, a file where it expected a folder, or
  /// a folder where it expected a file, is an unsupported entry. Any other failure is the
  /// system's error.
  static func failure(_ code: Int32, _ path: String) -> any Error {
    if [ELOOP, ENOTDIR, EISDIR].contains(code) { return StoreError.unsupportedEntry(path) }
    return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
  }
}
