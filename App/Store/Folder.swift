import Foundation

let newline = UInt8(ascii: "\n")

/// A folder the store holds open. Each operation names one entry directly inside it, looks at
/// that entry with `fstatat` without following a link before it opens or changes anything, and
/// checks the entry again through the descriptor it opened. The descriptor closes when the value
/// is released.
final class Folder {
  /// How many levels of folders a removal walks down. A folder found deeper is moved up and
  /// removed by a later pass, so a deep tree cannot exhaust the stack.
  static let depthLimit = 16
  /// The user's flags that stop the store from changing or removing an entry.
  static let lockFlags = UInt32(UF_IMMUTABLE | UF_APPEND)

  let descriptor: Int32
  /// The folder's path under the store's root, for error messages.
  let path: String
  /// Called with an entry's path under the root each time the store has looked at the entry and
  /// before it opens or changes it, so a test can change the entry in between or stop the call.
  var hook: (@Sendable (String) throws -> Void)?

  init(descriptor: Int32, path: String) {
    self.descriptor = descriptor
    self.path = path
  }

  deinit { close(descriptor) }

  /// Opens the folder at a full path. Its last component must not be a link.
  static func open(_ path: String) throws -> Folder {
    let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw failure(errno, path) }
    return Folder(descriptor: descriptor, path: "")
  }

  /// The entry `name` as it is, without following a link, or nil when there is none.
  func status(of name: String) throws -> stat? {
    var status = stat()
    guard fstatat(descriptor, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else {
      if errno == ENOENT { return nil }
      throw failure(name)
    }
    try hook?(subpath(name))
    return status
  }

  /// Opens the folder `name` and sets it to 0700, after creating it if `create` is set. A folder
  /// its owner cannot read but can search is opened for search to restore its mode first.
  func folder(_ name: String, create: Bool = false) throws -> Folder {
    if create, mkdirat(descriptor, name, 0o700) != 0, errno != EEXIST { throw failure(name) }
    guard let entry = try status(of: name) else { throw POSIXError(.ENOENT) }
    guard entry.isFolder else { throw StoreError.unsupportedEntry(subpath(name)) }
    let flags = O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    var opened = openat(descriptor, name, O_RDONLY | flags)
    if opened < 0, errno == EACCES {
      let search = openat(descriptor, name, O_SEARCH | flags)
      if search >= 0 {
        defer { close(search) }
        try settle(search, name, mode: 0o700)
      }
      opened = openat(descriptor, name, O_RDONLY | flags)
    }
    guard opened >= 0 else { throw failure(name) }
    let folder = Folder(descriptor: opened, path: subpath(name))
    folder.hook = hook
    try settle(opened, name, mode: 0o700)
    return folder
  }

  /// Opens the file `name` for reading, or with `writing` for appending, creating it at 0600 if
  /// it is missing, and sets it to 0600. Anything but a regular file with one link is refused
  /// before it is opened and again through the descriptor, and opening a special file never
  /// blocks. Returns nil when there is nothing to read.
  func file(_ name: String, writing: Bool) throws -> FileHandle? {
    if let entry = try status(of: name) {
      guard entry.isPlain else { throw StoreError.unsupportedEntry(subpath(name)) }
    } else if !writing {
      return nil
    }
    let access = writing ? O_RDWR | O_APPEND | O_CREAT : O_RDONLY
    let opened = openat(descriptor, name, access | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
    guard opened >= 0 else { throw failure(name) }
    let handle = FileHandle(fileDescriptor: opened, closeOnDealloc: true)
    try settle(opened, name, mode: 0o600)
    return handle
  }

  /// Checks the entry `name` open at `opened`, clears the user's immutable and append-only flags
  /// and sets `mode`. A file must be a regular file with one link.
  private func settle(_ opened: Int32, _ name: String, mode: mode_t) throws {
    var status = stat()
    guard fstat(opened, &status) == 0 else { throw failure(name) }
    guard status.isFolder ? mode == 0o700 : status.isPlain && mode == 0o600 else {
      throw StoreError.unsupportedEntry(subpath(name))
    }
    let locks = status.st_flags & Folder.lockFlags
    guard locks == 0 || fchflags(opened, status.st_flags & ~locks) == 0,
      status.st_mode & 0o7777 == mode || fchmod(opened, mode) == 0
    else { throw failure(name) }
  }

  /// Sets this folder to 0700 through its own descriptor.
  func settle() throws {
    try settle(descriptor, "", mode: 0o700)
  }

  /// Calls `body` with the name of each entry in this folder, one at a time, so a folder with
  /// many entries never has all their names in memory.
  func forEachName(_ body: (String) throws -> Void) throws {
    let copy = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard copy >= 0 else { throw failure("") }
    guard let stream = fdopendir(copy) else {
      let error = failure("")
      close(copy)
      throw error
    }
    defer { closedir(stream) }
    while true {
      errno = 0
      guard let entry = readdir(stream) else { break }
      let name = withUnsafeBytes(of: entry.pointee.d_name) {
        String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
      }
      if name != "." && name != ".." { try body(name) }
    }
    guard errno == 0 else { throw failure("") }
  }

  /// Appends `line`, which ends in a newline, to the file `name`. If the file ends in a torn
  /// line, a newline goes first, so the new line starts on its own and the torn bytes stay as
  /// they are. Once every byte but the final newline is in the file, the line counts as written
  /// even if that newline fails, because a reader takes a last line without one and the next
  /// append writes the newline first. So a caller that sees an error knows the record is not in
  /// the log, and a retry cannot write it twice.
  func append(_ line: Data, to name: String) throws {
    guard let handle = try file(name, writing: true) else { return }
    let opened = handle.fileDescriptor
    var status = stat()
    var last = newline
    guard fstat(opened, &status) == 0,
      status.st_size == 0 || pread(opened, &last, 1, status.st_size - 1) == 1
    else { throw failure(name) }
    let bytes = last == newline ? line : Data([newline]) + line
    var written = 0
    while written < bytes.count {
      let count = bytes.withUnsafeBytes {
        write(opened, $0.baseAddress! + written, $0.count - written)
      }
      if count > 0 {
        written += count
      } else if count < 0, errno == EINTR {
        continue
      } else if written == bytes.count - 1 {
        return
      } else {
        throw count == 0 ? POSIXError(.EIO) : failure(name)
      }
    }
  }

  /// Renames the entry `name` to `newName` in `target`. An entry already at `newName` makes it
  /// fail, so a rename never replaces anything.
  func move(_ name: String, to target: Folder, as newName: String) throws {
    guard renameatx_np(descriptor, name, target.descriptor, newName, UInt32(RENAME_EXCL)) == 0
    else { throw failure(name) }
  }

  /// Removes the name `name`. A link, a special file or a file with more than one link loses
  /// this name and nothing else changes.
  func unlink(_ name: String) throws {
    guard unlinkat(descriptor, name, 0) == 0 || errno == ENOENT else { throw failure(name) }
  }

  /// Removes every entry in this folder but those in `keeping`, without following a link. A folder is
  /// emptied first, down to `depth` levels, and a folder found at that depth is moved into `top`
  /// under a new name for a later pass. Each pass lists the folder again, until a pass removes
  /// nothing, so neither a deep tree nor a folder with many entries exhausts memory. An entry it
  /// cannot remove does not stop it from removing the others, and its error is thrown at the end.
  func removeAll(except keeping: Set<String> = [], top: Folder, depth: Int = depthLimit) throws {
    var firstError: (any Error)?
    var removed = true
    while removed {
      removed = false
      try forEachName { name in
        guard !keeping.contains(name) else { return }
        do {
          try remove(name, top: top, depth: depth)
          removed = true
        } catch {
          firstError = firstError ?? error
        }
      }
    }
    if let firstError { throw firstError }
  }

  private func remove(_ name: String, top: Folder, depth: Int) throws {
    guard let entry = try status(of: name) else { return }
    if entry.isFolder {
      let child = try folder(name)
      guard depth > 0 else { return try move(name, to: top, as: "removing-\(UUID())") }
      try child.removeAll(top: top, depth: depth - 1)
    } else if entry.st_flags & Folder.lockFlags != 0 {
      _ = try file(name, writing: false)
    }
    guard unlinkat(descriptor, name, entry.isFolder ? AT_REMOVEDIR : 0) == 0 else {
      throw failure(name)
    }
  }

  func subpath(_ name: String) -> String {
    name.isEmpty ? path : path.isEmpty ? name : path + "/" + name
  }

  /// The error for the call on `name` that just failed.
  func failure(_ name: String) -> any Error {
    let code = errno
    return Folder.failure(code, subpath(name))
  }

  /// A link where the store expected a file or a folder, a file where it expected a folder, a
  /// folder where it expected a file, or a socket, is an unsupported entry. Any other failure is
  /// the system's error.
  static func failure(_ code: Int32, _ path: String) -> any Error {
    if [ELOOP, ENOTDIR, EISDIR, EOPNOTSUPP].contains(code) {
      return StoreError.unsupportedEntry(path)
    }
    return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
  }
}

extension stat {
  var isFolder: Bool { st_mode & S_IFMT == S_IFDIR }
  /// A regular file with one link, the only kind of file the store reads or writes.
  var isPlain: Bool { st_mode & S_IFMT == S_IFREG && st_nlink == 1 }
}

/// Reads the open file `handle` from its start, 64 KiB at a time, and calls `body` with each line
/// without its newline, or with nil for a line longer than `limit` bytes, which is skipped to its
/// end. A last line without a newline still counts. The memory it uses stays under `limit` plus
/// one chunk, whatever the size of the file.
func readLines(_ handle: FileHandle, limit: Int, _ body: (Data?) throws -> Void) throws {
  var chunk = [UInt8](repeating: 0, count: 65_536)
  var line = Data()
  var tooLong = false
  var offset: off_t = 0
  while true {
    let count = chunk.withUnsafeMutableBytes {
      pread(handle.fileDescriptor, $0.baseAddress, $0.count, offset)
    }
    if count < 0, errno == EINTR { continue }
    guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    if count == 0 { break }
    offset += off_t(count)
    try chunk.withUnsafeBufferPointer { buffer in
      let base = buffer.baseAddress!
      var start = 0
      while start < count {
        let found = memchr(base + start, Int32(newline), count - start)
        let end = found.map { UnsafeRawPointer(base).distance(to: $0) } ?? count
        if !tooLong {
          tooLong = line.count + end - start > limit
          if tooLong { line = Data() } else { line.append(base + start, count: end - start) }
        }
        guard end < count else { break }
        try body(tooLong ? nil : line)
        line.removeAll(keepingCapacity: true)
        tooLong = false
        start = end + 1
      }
    }
  }
  if tooLong || !line.isEmpty { try body(tooLong ? nil : line) }
}
