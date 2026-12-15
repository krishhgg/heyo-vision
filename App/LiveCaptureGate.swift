import AVFoundation
import AppKit
import Carbon.HIToolbox
import Core
import Observation

/// Reads the live conditions for the capture gate and keeps its current decision for the menu.
///
/// Every input source asks `mayRecord(_:)` before it records anything. The rules are in `Core`.
/// `GateReadings` decides which readings still count, and `CaptureGate` decides from them. This
/// object only reads the conditions and passes on what notifications report. It reads each
/// permission's status and never asks for one.
@MainActor @Observable
final class LiveCaptureGate {
  private static let pausedKey = "capturePaused"
  private static let exclusionsKey = "excludedBundleIDs"
  /// How often the status of the Input Monitoring, Camera and Screen Recording permissions is read
  /// again. Each status read takes several milliseconds, so it runs off the main actor.
  private static let permissionInterval = Duration.seconds(1)
  /// How many times a focus read is repeated at once when a transition made its result out of date.
  private static let focusAttempts = 3

  private(set) var decision: CaptureDecision
  /// The pause switch. It is saved, so a user who paused stays paused after a relaunch.
  var paused: Bool {
    didSet {
      defaults.set(paused, forKey: Self.pausedKey)
      refresh()
    }
  }

  @ObservationIgnored private let defaults: UserDefaults
  /// The process never outlives a boot, so one identifier for each launch tells boots apart.
  @ObservationIgnored private let boot = UUID()
  @ObservationIgnored private var readings = GateReadings()
  @ObservationIgnored private var permissions: [CaptureStream: StreamAvailability] = [:]
  @ObservationIgnored private var exclusionEntries: [String]?
  @ObservationIgnored private var exclusions = ExclusionList()
  @ObservationIgnored private var readingFocus = false
  @ObservationIgnored private var observers: [any NSObjectProtocol] = []

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    paused = defaults.bool(forKey: Self.pausedKey)
    decision = CaptureGate.decide(CaptureConditions())
    // Observers come first, so a change during the first reads is not missed.
    observeNotifications()
    refresh()
    Task { [weak self] in
      var deadline = ContinuousClock.now
      while let gate = self {
        await gate.readFocus()?.value
        gate.refresh()
        deadline = max(deadline + GateReadings.readInterval, .now)
        try? await Task.sleep(until: deadline)
      }
    }
    Task { [weak self] in
      while true {
        let permissions = await PermissionReader.read()
        guard let gate = self else { return }
        gate.permissions = permissions
        gate.refresh()
        try? await Task.sleep(for: Self.permissionInterval)
      }
    }
  }

  /// Whether `stream` may record at this moment. The cheap conditions are read again here, so a
  /// source never records on an out-of-date "off".
  func mayRecord(_ stream: CaptureStream) -> Bool {
    refresh().allows(stream)
  }

  @discardableResult
  private func refresh() -> CaptureDecision {
    let time = now()
    if readings.sessionIsDue(at: time) { readings.recordSession(Self.readSession(), at: time) }
    let trusted = AXIsProcessTrusted()
    var streams = permissions
    streams[.focusedElement] = trusted ? .available : .permissionMissing
    let live = LiveConditions(
      frontmostApp: Self.frontmostApp(), exclusions: currentExclusions(),
      secureInput: IsSecureEventInputEnabled(), accessibilityTrusted: trusted, paused: paused,
      streams: streams)
    let next = readings.decide(live, at: time)
    if next != decision { decision = next }
    if next.shared == .unconfirmed { readFocus() }
    return next
  }

  /// Starts reading the focused element off the main actor, unless a read is running. A result
  /// that a transition made out of date is read again at once.
  @discardableResult
  private func readFocus() -> Task<Void, Never>? {
    guard !readingFocus else { return nil }
    readingFocus = true
    return Task {
      defer { readingFocus = false }
      for _ in 0..<Self.focusAttempts {
        let ticket = readings.startFocusRead(frontmostApp: Self.frontmostApp(), at: now())
        let result = await FocusedElementReader.read()
        if readings.finishFocusRead(ticket, result) { break }
      }
      refresh()
    }
  }

  /// The gate's clock, which keeps counting while the Mac sleeps.
  private func now() -> GateTime {
    GateTime(boot: boot, nanoseconds: Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)))
  }

  private func currentExclusions() -> ExclusionList {
    let entries = defaults.stringArray(forKey: Self.exclusionsKey) ?? []
    if entries != exclusionEntries {
      exclusions = ExclusionList(adding: entries)
      exclusionEntries = entries
    }
    return exclusions
  }

  private static func frontmostApp() -> Reading<String> {
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier.map(Reading.known) ?? .unreadable
  }

  /// Whether the screen is locked or this user's session is off the console. The lock key is absent
  /// while the screen is unlocked. Session data that is missing or of the wrong type is a fault.
  private static func readSession() -> Reading<Bool> {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
      let onConsole = session[kCGSessionOnConsoleKey] as? Bool
    else { return .unreadable }
    guard let lockValue = session["CGSSessionScreenIsLocked"] else { return .known(!onConsole) }
    guard let locked = lockValue as? Bool else { return .unreadable }
    return .known(locked || !onConsole)
  }

  private func observeNotifications() {
    let workspace = NSWorkspace.shared.notificationCenter
    let distributed = DistributedNotificationCenter.default()
    let events: [(NotificationCenter, Notification.Name, GateEvent)] = [
      (workspace, NSWorkspace.didActivateApplicationNotification, .appActivated),
      (workspace, NSWorkspace.willSleepNotification, .willSleep),
      (workspace, NSWorkspace.didWakeNotification, .didWake),
      (workspace, NSWorkspace.sessionDidResignActiveNotification, .locked),
      (workspace, NSWorkspace.sessionDidBecomeActiveNotification, .unlocked),
      (distributed, Notification.Name("com.apple.screenIsLocked"), .locked),
      (distributed, Notification.Name("com.apple.screenIsUnlocked"), .unlocked),
    ]
    for (center, name, event) in events {
      let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self else { return }
          self.readings.note(event, at: self.now())
          self.refresh()
        }
      }
      observers.append(token)
    }
  }
}

/// Reads the status of the permissions that are slow to read, and never asks for one.
private enum PermissionReader {
  @concurrent static func read() async -> [CaptureStream: StreamAvailability] {
    let granted: [CaptureStream: Bool] = [
      .input: CGPreflightListenEventAccess(),
      .gaze: AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
      .screen: CGPreflightScreenCaptureAccess(),
    ]
    return granted.mapValues { $0 ? .available : .permissionMissing }
  }
}
