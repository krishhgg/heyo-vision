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
/// once, so a setup still on the queue never starts the camera after it.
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
      observer = NotificationCenter.default.addObserver(
        forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
      ) { [report] note in
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
        report(.failure(.failed(.systemError, code: error?.code)))
      }
      guard lifecycle.withLock({ $0.mayStart() }) else { return }
      // startRunning blocks, so a stop can arrive while it runs. That stop finds the camera not
      // yet running, so this block stops it.
      session.startRunning()
      if lifecycle.withLock({ $0.started() }) { session.stopRunning() }
    }
  }

  /// Returns after the queued cleanup has run. It runs after any setup already on the queue, so
  /// the camera cannot come on after the test reports its result.
  func stop() async {
    let stopNow = lifecycle.withLock { $0.stop() }
    await withCheckedContinuation { done in
      queue.async { [self] in
        if stopNow { session.stopRunning() }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        done.resume()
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
