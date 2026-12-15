import AVFoundation
import Core
import Synchronization

/// The camera. A delivery is a frame from the default video device. The frame is dropped as it
/// arrives, and nothing from it is kept.
struct CameraCapability: Capability {
  let permission = Permission.camera

  func status() -> PermissionState {
    PermissionState(cameraAuthorization: AVCaptureDevice.authorizationStatus(for: .video).rawValue)
  }

  @MainActor func ask(current: PermissionState) {
    if current == .notAsked {
      AVCaptureDevice.requestAccess(for: .video) { _ in }
    } else {
      openPrivacySettings("Privacy_Camera")
    }
  }

  func start(_ report: @escaping @Sendable (CapabilityEvent) -> Void) -> any CapabilitySession {
    let session = CameraSession(report: report)
    session.start()
    return session
  }
}

/// Owns one capture session. Every use of it runs on `queue`. A stop is recorded in `lifecycle` at
/// once, so a setup that has not reached `startRunning` never starts the camera after it.
private final class CameraSession: NSObject, CapabilitySession,
  AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable
{
  private let report: @Sendable (CapabilityEvent) -> Void
  private let queue = DispatchQueue(label: "capability.camera")
  private let session = AVCaptureSession()
  private let lifecycle = Mutex(SessionLifecycle())
  private var observer: (any NSObjectProtocol)?

  init(report: @escaping @Sendable (CapabilityEvent) -> Void) { self.report = report }

  func start() {
    queue.async { [self] in
      guard let device = AVCaptureDevice.default(for: .video) else {
        return report(.failure(.unavailable))
      }
      do {
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        session.sessionPreset = .low
        guard session.canAddInput(input), session.canAddOutput(output) else {
          return report(.failure(.failed(.systemError)))
        }
        session.addInput(input)
        session.addOutput(output)
      } catch {
        return report(.failure(.failed(.systemError, code: (error as NSError).code)))
      }
      guard lifecycle.withLock({ $0.mayStart() }) else { return }
      observer = NotificationCenter.default.addObserver(
        forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
      ) { [report] note in
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
        report(.failure(.failed(.systemError, code: error?.code)))
      }
      // startRunning blocks, so a stop can arrive while it runs. That stop finds the camera not
      // yet running, so this block stops it.
      session.startRunning()
      if lifecycle.withLock({ $0.started() }) { session.stopRunning() }
    }
  }

  /// Returns at once while setup has not reached `startRunning`, because the camera can then no
  /// longer start. Otherwise it returns after the queued cleanup, which follows a start under way,
  /// so the camera is off when this returns. A test whose stop deadline passes first reports
  /// before that, and a start under way can then still turn the camera on until the cleanup runs.
  func stop() async -> SessionStop {
    let stop = lifecycle.withLock { $0.stop() }
    guard stop != .nothingToStop else { return .stopped }
    return await withCheckedContinuation { done in
      queue.async { [self] in
        if stop == .stopNow { session.stopRunning() }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        done.resume(returning: .stopped)
      }
    }
  }

  func captureOutput(
    _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    report(.delivered)
  }
}
