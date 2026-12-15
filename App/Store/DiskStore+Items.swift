import Core
import Foundation

/// A captured context or answer that the store holds: its identifier and when it was created.
public struct StoredItem: Hashable, Sendable {
  public let id: String
  public let created: RecordTime
}

/// What a sweep did. Identifiers name items, and `failed` holds paths under the root.
public struct SweepReport: Equatable, Sendable {
  /// Items deleted because they had expired.
  public var expired: [String] = []
  /// Items deleted without a known age, because their creation time is missing or does not
  /// parse, so they may be younger than 14 days.
  public var deletedEarly: [String] = []
  /// Items kept because their creation time could not be read this time, for example because of
  /// a permission or input-output error. The next sweep tries again.
  public var unreadable: [String] = []
  /// Entries the sweep meant to delete and could not, such as an item or a draft left in the
  /// staging folder. The next sweep tries again.
  public var failed: [String] = []
}

/// An item's creation time as the store finds it.
private enum CreationTime {
  case known(RecordTime)
  case corrupt
  case unreadable
}

extension DiskStore {
  /// Stores bytes, such as an image or a model answer, under an identifier that is not in use.
  /// The store does not read the bytes. The item's folder holds the bytes in a file named by the
  /// identifier and the creation time in `created.json`. Both are written in a draft folder in
  /// staging, and the draft is renamed into place, so an item is either whole or absent. If what
  /// then has the item's name is not the draft, `put` throws `unsupportedEntry`. A draft that
  /// fails is removed at once, and if that fails too, `put` throws `draftNotRemoved`. Staging is
  /// emptied again on every open and every sweep.
  public func put(_ content: Data, id: String, created: RecordTime) throws {
    try refuseWhileDeleting()
    let id = try checkedItemID(id)
    let captured = try layout("captured")
    guard try captured.status(of: id) == nil else { throw StoreError.itemExists(id) }
    let staging = try layout("staging")
    let draft = UUID().uuidString
    do {
      let folder = try staging.folder(draft, create: true)
      try folder.create(id, contents: content)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      try folder.create("created.json", contents: try encoder.encode(created))
      try staging.move(draft, to: captured, as: id, replacing: false)
      guard try captured.status(of: id).map(Folder.identity) == folder.identity() else {
        throw StoreError.unsupportedEntry("captured/" + id)
      }
    } catch let failure {
      do { try staging.remove(draft) } catch {
        throw StoreError.draftNotRemoved("staging/" + draft, cause: "\(failure)")
      }
      throw failure
    }
  }

  /// The bytes stored under `id`. Throws if there is no such item.
  public func content(of id: String) throws -> Data {
    try refuseWhileDeleting()
    let id = try checkedItemID(id)
    return try layout("captured").folder(id).read(id)
  }

  /// Every item, oldest first. An entry whose creation time is missing or does not parse, or whose
  /// bytes are missing or are not a plain file with one link, counts as damaged, and one whose
  /// creation time could not be read this time as unavailable.
  public func items() throws -> StoreRead<[StoredItem]> {
    try refuseWhileDeleting()
    var read = StoreRead<[StoredItem]>(value: [])
    let captured = try layout("captured")
    for id in try captured.names() {
      switch creationTime(of: id, in: captured) {
      case .known(let created):
        guard let bytes = try? captured.folder(id).status(of: id),
          bytes.st_mode & S_IFMT == S_IFREG, bytes.st_nlink == 1
        else {
          read.unread[.damaged, default: 0] += 1
          continue
        }
        read.value.append(StoredItem(id: id, created: created))
      case .corrupt: read.unread[.damaged, default: 0] += 1
      case .unreadable: read.unread[.unavailable, default: 0] += 1
      }
    }
    read.value.sort { ($0.created.wallMilliseconds, $0.id) < ($1.created.wallMilliseconds, $1.id) }
    return read
  }

  /// Empties the staging folder, then deletes every item that has expired at `now` under
  /// `Retention`, and every item whose creation time is missing or does not parse, because
  /// nothing shows it is younger than 14 days. An item whose creation time could not be read this
  /// time is kept. A removal that fails does not stop the sweep, and neither does a staging
  /// folder that cannot be opened or listed, which is reported as `staging`. Record logs and
  /// counts are never swept.
  public func sweepExpired(now: Date) throws -> SweepReport {
    try refuseWhileDeleting()
    var report = SweepReport()
    do {
      let staging = try layout("staging")
      for name in try staging.names() {
        do { try staging.remove(name) } catch { report.failed.append("staging/" + name) }
      }
    } catch {
      report.failed.append("staging")
    }
    let captured = try layout("captured")
    for id in try captured.names().sorted() {
      let early: Bool
      switch creationTime(of: id, in: captured) {
      case .known(let created):
        guard Retention.isExpired(createdAt: created.date, now: now) else { continue }
        early = false
      case .corrupt:
        early = true
      case .unreadable:
        report.unreadable.append(id)
        continue
      }
      do {
        // The creation time goes last, so an item that cannot be removed whole keeps it.
        if !early {
          try captured.setMode(of: id, to: 0o700)
          let item = try captured.folder(id)
          for name in try item.names() where name != "created.json" { try item.remove(name) }
        }
        try captured.remove(id)
        if early { report.deletedEarly.append(id) } else { report.expired.append(id) }
      } catch {
        report.failed.append("captured/" + id)
      }
    }
    return report
  }

  /// Reads an item's creation time. A missing or malformed `created.json`, an entry that is not a
  /// folder, or a name that is not an identifier is corrupt. Any other failure to read is not.
  private func creationTime(of id: String, in captured: Folder) -> CreationTime {
    do {
      _ = try checkedItemID(id)
      let data = try captured.folder(id).read("created.json")
      guard let created = try? JSONDecoder().decode(RecordTime.self, from: data) else {
        return .corrupt
      }
      return .known(created)
    } catch StoreError.badName, StoreError.unsupportedEntry {
      return .corrupt
    } catch let error as POSIXError where error.code == .ENOENT {
      return .corrupt
    } catch {
      return .unreadable
    }
  }
}
