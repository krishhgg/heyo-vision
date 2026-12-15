import Core
import Foundation

/// Resolves every symlink in `path` and returns the result when it lies beneath `folder` at the
/// top of a git checkout, or nil. The last component need not exist yet, so a file can be named
/// before it is made. A last component that is a dangling symlink stays in the result unresolved,
/// so a caller that creates the file must not follow it.
func localPath(_ path: String, in folder: LocalFolder) -> String? {
  let absolute =
    path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
  var resolved = realPath(absolute)
  if resolved == nil, let slash = absolute.lastIndex(of: "/") {
    let name = absolute[absolute.index(after: slash)...]
    if !["", ".", ".."].contains(name), let parent = realPath(String(absolute[..<slash])) {
      resolved = (parent == "/" ? "" : parent) + "/" + name
    }
  }
  guard let resolved, let checkout = folder.checkout(holding: resolved),
    FileManager.default.fileExists(atPath: (checkout == "/" ? "" : checkout) + "/.git")
  else { return nil }
  return resolved
}

private func realPath(_ path: String) -> String? {
  guard let resolved = realpath(path.isEmpty ? "/" : path, nil) else { return nil }
  defer { free(resolved) }
  return String(cString: resolved)
}
