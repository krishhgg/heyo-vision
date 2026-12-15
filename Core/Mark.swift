/// A person's answer about one decision record: yes, no or unsure.
///
/// A mark is a record of its own and points to the decision record by identifier, so it can come
/// later and never changes that record. The mark record's time is when the mark was given.
/// Neither `Mark` nor `Verdict` is `Codable`, and nor is `Record`, so none of them can be a field
/// of a decision input.
public struct Mark: RecordPayload {
  public static let kind = "mark"

  /// The raw values are written to disk and never change.
  public enum Verdict: String, CaseIterable, Sendable {
    case yes
    case no
    case unsure
  }

  public let record: RecordID
  public let verdict: Verdict

  /// Only a record that holds a decision input can be marked.
  public init<Input: DecisionInput>(marking record: Record<Input>, verdict: Verdict) {
    self.record = record.id
    self.verdict = verdict
  }

  private enum Keys: String, CodingKey {
    case record, verdict
  }

  public init(payloadFrom decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Keys.self)
    record = try container.decode(RecordID.self, forKey: .record)
    let raw = try container.decode(String.self, forKey: .verdict)
    guard let verdict = Verdict(rawValue: raw) else {
      throw DecodingError.dataCorruptedError(
        forKey: .verdict, in: container, debugDescription: "Unknown verdict \(raw)")
    }
    self.verdict = verdict
  }

  public func encodePayload(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Keys.self)
    try container.encode(record, forKey: .record)
    try container.encode(verdict.rawValue, forKey: .verdict)
  }
}
