import Core
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// Screen capture. A delivery is a complete frame of the built-in display, or of the main display
/// on a Mac without one, through a filter that includes only the running apps that
/// `ExclusionList` admits, never this app. The filter is built once from the apps running when
/// the test starts. The frame is dropped as it arrives.
struct ScreenCapability: Capability {
  let permission = Permission.screenRecording
  var exclusions = ExclusionList()

  func status() -> PermissionState { PermissionState(trusted: CGPreflightScreenCaptureAccess()) }

  /// macOS answers only yes or no, so this asks, which the header says may prompt, and opens the
  /// pane.
  @MainActor func ask(current: PermissionState) {
    _ = CGRequestScreenCaptureAccess()
    openPrivacySettings("Privacy_ScreenCapture")
  }

  func start(_ report: @escaping @Sendable (CapabilityEvent) -> Void) -> any CapabilitySession {
    ScreenSession(report: report, exclusions: exclusions)
  }
}

private final class ScreenSession: NSObject, CapabilitySession, SCStreamOutput, SCStreamDelegate,
  @unchecked Sendable
{
  private let report: @Sendable (CapabilityEvent) -> Void
  private let queue = DispatchQueue(label: "capability.screen")
  private let lock = NSLock()
  private var stream: SCStream?
  private var lifecycle = SessionLifecycle()
  private var startup: Task<Void, Never>?

  init(report: @escaping @Sendable (CapabilityEvent) -> Void, exclusions: ExclusionList) {
    self.report = report
    super.init()
    let startup = Task { await start(exclusions: exclusions) }
    lock.withLock { self.startup = startup }
  }

  private func start(exclusions: ExclusionList) async {
    do {
      let content = try await SCShareableContent.excludingDesktopWindows(
        false, onScreenWindowsOnly: true)
      let display =
        content.displays.first { CGDisplayIsBuiltin($0.displayID) != 0 }
        ?? content.displays.first { $0.displayID == CGMainDisplayID() }
      guard let display else { return report(.failure(.unavailable)) }
      let own = Bundle.main.bundleIdentifier ?? ""
      let apps = content.applications.filter {
        exclusions.admitsToScreenFilter($0.bundleIdentifier, ownBundleID: own)
      }
      let filter = SCContentFilter(display: display, including: apps, exceptingWindows: [])
      let configuration = SCStreamConfiguration()
      configuration.width = 160
      configuration.height = 100
      configuration.showsCursor = false
      configuration.minimumFrameInterval = CMTime(value: 1, timescale: 10)
      let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
      try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
      let mayStart = lock.withLock {
        self.stream = stream
        return lifecycle.mayStart()
      }
      guard mayStart else { return }
      try await stream.startCapture()
      // A stop that came while the stream started found nothing running, so this task stops it.
      if lock.withLock({ lifecycle.started() }) { try? await stream.stopCapture() }
    } catch {
      report(.failure(Self.result(error)))
    }
  }

  /// Stops a running stream, then waits for a start under way, which stops its own stream. A stream
  /// that never started is not stopped, so no stop error reaches the test.
  func stop() async {
    let (running, startup) = lock.withLock { (lifecycle.stop() ? stream : nil, self.startup) }
    try? await running?.stopCapture()
    await startup?.value
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
    of type: SCStreamOutputType
  ) {
    guard type == .screen,
      let attachments = CMSampleBufferGetSampleAttachmentsArray(
        sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
      let raw = attachments.first?[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete
    else { return }
    report(.delivered)
  }

  func stream(_ stream: SCStream, didStopWithError error: any Error) {
    report(.failure(Self.result(error)))
  }

  private static func result(_ error: any Error) -> CapabilityResult {
    let declined = (error as? SCStreamError)?.code == .userDeclined
    return .failed(declined ? .permissionRefused : .systemError, code: (error as NSError).code)
  }
}
