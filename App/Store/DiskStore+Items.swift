import Core
import Foundation

/// A captured context or answer that the store holds: its identifier and when it was created.
public struct StoredItem: Hashable, Sendable {
  public let id: String
  public let created: RecordTime
}

extension DiskStore {
  /// Stores bytes, such as an image or a model answer, under an identifier that is not in use.
  /// The store does not read the bytes. The item's folder holds the bytes in a file named by the
  /// identifier and the creation time in `created.json`. Both are written in the staging folder
  /// and the folder is renamed into place, so an item is either whole or absent.
  public func put(_ content: Data, id: String, created: RecordTime) throws {
    let id = try checkedName(id)
    let folder = captured.appending(path: id, directoryHint: .isDirectory)
    guard !files.fileExists(atPath: folder.path) else { throw StoreError.itemExists(id) }
    let draft = staging.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try makeFolder(draft)
    try makeFile(draft.appending(path: id), contents: content)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try makeFile(draft.appending(path: "created.json"), contents: try encoder.encode(created))
    try files.moveItem(at: draft, to: folder)
  }

  /// The bytes stored under `id`. Throws if there is no such item.
  public func content(of id: String) throws -> Data {
    let id = try checkedName(id)
    return try readFile(captured.appending(path: id).appending(path: id))
  }

  /// Every item, oldest first. An item whose creation time cannot be read is counted as damaged.
  public func items() throws -> StoreRead<[StoredItem]> {
    var read = StoreRead<[StoredItem]>(value: [])
    for id in try files.contentsOfDirectory(atPath: captured.path) {
      if let created = try? created(of: id) {
        read.value.append(StoredItem(id: id, created: created))
      } else {
        read.unread[.damaged, default: 0] += 1
      }
    }
    read.value.sort { ($0.created.wallMilliseconds, $0.id) < ($1.created.wallMilliseconds, $1.id) }
    return read
  }

  /// Deletes every item that has expired at `now` under `Retention`, and every item whose
  /// creation time cannot be read, because nothing shows it is younger than 14 days. Returns the
  /// identifiers it deleted. Record logs and counts are never swept.
  public func sweepExpired(now: Date) throws -> [String] {
    var deleted: [String] = []
    for id in try files.contentsOfDirectory(atPath: captured.path).sorted() {
      if let created = try? created(of: id),
        !Retention.isExpired(createdAt: created.date, now: now)
      {
        continue
      }
      try files.removeItem(at: captured.appending(path: id))
      deleted.append(id)
    }
    return deleted
  }

  private func created(of id: String) throws -> RecordTime {
    let file = captured.appending(path: id).appending(path: "created.json")
    return try JSONDecoder().decode(RecordTime.self, from: readFile(file))
  }
}
