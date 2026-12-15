import AVFoundation
import Core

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

/// Owns one capture session. Every use of it runs on `queue`.
private final class CameraSession: NSObject, CapabilitySession,
  AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable
{
  private let report: @Sendable (CapabilityEvent) -> Void
  private let queue = DispatchQueue(label: "capability.camera")
  private let session = AVCaptureSession()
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
      session.startRunning()
    }
  }

  func stop() {
    queue.async { [self] in
      session.stopRunning()
      if let observer { NotificationCenter.default.removeObserver(observer) }
    }
  }

  func captureOutput(
    _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
    from connection: AVCaptureConnection
  ) {
    report(.delivered)
  }
}
