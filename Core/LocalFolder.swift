/// A folder under `.local/` at the top of a checkout, which git ignores. The scripts keep their
/// files there, and the launch modes refuse a path anywhere else.
public enum LocalFolder: String, Sendable {
  /// `.local/verify/`, for evidence.
  case verify
  /// `.local/probe/`, for probe logs.
  case probe

  /// The checkout whose folder holds `path` at some depth, or nil when the path lies elsewhere.
  /// The path must be absolute and resolved, with no symlink, `.`, `..` or empty component, as
  /// `realpath` returns it. The nearest such folder above the path counts.
  public func checkout(holding path: String) -> String? {
    let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard parts.count > 1, parts[0].isEmpty,
      !parts.dropFirst().contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
    else { return nil }
    // The folder needs at least one component beneath it, so it never holds itself.
    for index in stride(from: parts.count - 3, through: 1, by: -1)
    where parts[index] == ".local" && parts[index + 1] == rawValue {
      return index == 1 ? "/" : parts[..<index].joined(separator: "/")
    }
    return nil
  }
}
