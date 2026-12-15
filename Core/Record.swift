import Foundation

/// Identifies one record. The app makes it from a fresh UUID. `Core` never makes one.
public struct RecordID: RawRepresentable, Codable, Hashable, Sendable {
  public var rawValue: String

  public init(rawValue: String) {
    self.rawValue = rawValue
  }
}

/// The detector or rule that produced a record. A changed detector or rule gets a new version,
/// and results from different versions are never pooled.
public struct Producer: Codable, Hashable, Sendable {
  public var name: String
  public var version: Int

  public init(name: String, version: Int) {
    self.name = name
    self.version = version
  }
}

/// The versions behind a record.
public struct VersionStamp: Codable, Hashable, Sendable {
  /// The schema version this build writes and reads.
  public static let currentSchema = 1

  public let schema: Int
  /// The app's `CFBundleVersion`.
  public var appBuild: String
  /// Nil for a record that no detector or rule made.
  public var producer: Producer?

  public init(appBuild: String, producer: Producer? = nil) {
    schema = Self.currentSchema
    self.appBuild = appBuild
    self.producer = producer
  }
}

/// What a record holds. Each payload type has a kind name that is written into its records.
///
/// A `Codable` payload gets the two coding hooks for free. `Mark` writes them by hand, because it
/// is deliberately not `Codable`.
public protocol RecordPayload: Equatable, Sendable {
  static var kind: String { get }
  init(payloadFrom decoder: any Decoder) throws
  func encodePayload(to encoder: any Encoder) throws
}

extension RecordPayload where Self: Codable {
  public init(payloadFrom decoder: any Decoder) throws {
    try self.init(from: decoder)
  }

  public func encodePayload(to encoder: any Encoder) throws {
    try encode(to: encoder)
  }
}

/// The data a decision was made from, such as a signal or a trigger firing.
///
/// It must be `Codable`. `Mark`, its verdict and `Record` are not, so a decision input with a
/// field of one of those types does not compile. Hand-written coding can still get around this,
/// so review has to catch a verdict copied into a decision input as a plain value.
public protocol DecisionInput: RecordPayload, Codable {}

/// One record. It never changes after it is written, and a mark added later is a record of its own.
///
/// A record is not `Codable`, so a decision input cannot hold one either. Only `RecordCoding`
/// reads and writes records.
public struct Record<Payload: RecordPayload>: Equatable, Sendable {
  public let id: RecordID
  public let time: RecordTime
  public let version: VersionStamp
  public let payload: Payload

  public init(id: RecordID, time: RecordTime, version: VersionStamp, payload: Payload) {
    self.id = id
    self.time = time
    self.version = version
    self.payload = payload
  }
}

/// Why a record could not be read.
public enum RecordReadError: Error, Equatable {
  /// A newer build wrote the record. The reader leaves it untouched and reports it as unread.
  case newerSchema(found: Int, supported: Int)
  /// The record claims a schema older than any this build reads.
  case unsupportedSchema(found: Int)
  case wrongKind(found: String, expected: String)
}

/// The one encoding for records: JSON with sorted keys, so the same record gives the same bytes.
public enum RecordCoding {
  public static func encode<Payload: RecordPayload>(_ record: Record<Payload>) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(Envelope(record: record))
  }

  public static func decode<Payload: RecordPayload>(
    _ type: Payload.Type, from data: Data
  ) throws -> Record<Payload> {
    try JSONDecoder().decode(Envelope<Payload>.self, from: data).record
  }
}

/// Carries one record through `Codable`. It is private, so no other type can encode a record.
private struct Envelope<Payload: RecordPayload>: Codable {
  let record: Record<Payload>

  init(record: Record<Payload>) {
    self.record = record
  }

  private enum Keys: String, CodingKey {
    case id, kind, time, version, payload, schema
  }

  /// Reads the schema version first and stops if this build cannot read it, then checks the kind.
  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Keys.self)
    let schema = try container.nestedContainer(keyedBy: Keys.self, forKey: .version)
      .decode(Int.self, forKey: .schema)
    let current = VersionStamp.currentSchema
    guard schema == current else {
      throw schema > current
        ? RecordReadError.newerSchema(found: schema, supported: current)
        : RecordReadError.unsupportedSchema(found: schema)
    }
    let kind = try container.decode(String.self, forKey: .kind)
    guard kind == Payload.kind else {
      throw RecordReadError.wrongKind(found: kind, expected: Payload.kind)
    }
    record = Record(
      id: try container.decode(RecordID.self, forKey: .id),
      time: try container.decode(RecordTime.self, forKey: .time),
      version: try container.decode(VersionStamp.self, forKey: .version),
      payload: try Payload(payloadFrom: container.superDecoder(forKey: .payload)))
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Keys.self)
    try container.encode(record.id, forKey: .id)
    try container.encode(Payload.kind, forKey: .kind)
    try container.encode(record.time, forKey: .time)
    try container.encode(record.version, forKey: .version)
    try record.payload.encodePayload(to: container.superEncoder(forKey: .payload))
  }
}
