/// A stretch of time when capture of one stream stopped, and why, so a gap in the data reads as a
/// stop and not as inactivity. A stop that covers several streams writes one gap for each.
///
/// The dates of `start` and `end` are labels from the wall clock. When the wall clock was set back
/// during the gap, the end date can be before the start date, and the host times give the order.
public struct CaptureGap: RecordPayload, Codable {
  public static let kind = "captureGap"

  /// Why capture stopped. The raw values are written to disk and never change.
  public enum Reason: String, Codable, CaseIterable, Sendable {
    case excludedApp  // An excluded app was frontmost or owned the focused element.
    case secureInput  // Secure event input was on.
    case secureTextField  // The focused element was a secure text field.
    case userPaused  // The user paused the app from the menu.
    case sleep  // The Mac was asleep.
    case screenLocked
    case cameraInUse  // Another app took the camera.
    case permissionMissing  // The stream's permission was missing.
    case captureFault  // The stream stopped with an error.
    case unconfirmed  // The gate had no current reading of a condition, as after an app switch.
  }

  public var stream: CaptureStream
  public var reason: Reason
  public var start: RecordTime
  public var end: RecordTime

  public init(stream: CaptureStream, reason: Reason, start: RecordTime, end: RecordTime) {
    self.stream = stream
    self.reason = reason
    self.start = start
    self.end = end
  }
}

/// An input stream that starts and stops on its own, with the permission it needs. The raw values
/// are written to disk and never change.
public enum CaptureStream: String, Codable, CodingKeyRepresentable, CaseIterable, Sendable {
  case input  // Cursor, clicks, scroll and key categories. Input Monitoring.
  case focusedElement  // The focused element's role and subrole. Accessibility.
  case gaze  // Gaze estimates from camera frames. Camera.
  case screen  // Screen frames. Screen Recording.
}
