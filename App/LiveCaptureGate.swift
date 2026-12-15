import AVFoundation
import AppKit
import Carbon.HIToolbox
import Core
import Observation
import Synchronization

/// Reads the live conditions for the capture gate and keeps its current decision for the menu.
///
/// Every input source asks `mayRecord(_:)` before it records anything. The rules are in `Core`.
/// `GateReadings` decides which readings still count, and `CaptureGate` decides from them. This
/// object only reads the conditions and passes on what notifications report. It reads each
/// permission's status and never asks for one.
@MainActor @Observable
final class LiveCaptureGate {
  private static let pausedKey = "capturePaused"
  /// How many times a focus read is repeated at once when a transition made its result out of date.
  private static let focusAttempts = 3
  /// How many times `now()` reads the clocks before it gives up on measuring the time slept.
  private static let clockAttempts = 3

  private(set) var decision: CaptureDecision
  /// Whether the saved list of excluded apps is not a list of strings, which stops every stream.
  private(set) var exclusionsInvalid = false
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
  @ObservationIgnored private var exclusions: Reading<ExclusionList> = .unconfirmed
  /// Set when the saved exclusions may have changed, on whatever thread key-value observing
  /// reports it.
  @ObservationIgnored private let exclusionsStale = Mutex(true)
  @ObservationIgnored private var exclusionsObservation: NSKeyValueObservation?
  @ObservationIgnored private var readingFocus = false
  @ObservationIgnored private var focusObserver: FocusChangeObserver!
  @ObservationIgnored private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
  @ObservationIgnored private var loops: [Task<Void, Never>] = []

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    paused = defaults.bool(forKey: Self.pausedKey)
    decision = CaptureGate.decide(CaptureConditions())
    focusObserver = FocusChangeObserver { [weak self] in self?.note(.focusChanged) }
    // Observers come first, so a change during the first reads is not missed.
    observeNotifications()
    exclusionsObservation = defaults.observe(\.excludedBundleIDs) { [weak self] _, _ in
      self?.exclusionsStale.withLock { $0 = true }
    }
    refresh()
    // Each tick reads the lock state, so lock reads start no more than one interval apart. A
    // tight tolerance keeps the system from moving a tick later to group it with other timers.
    loops.append(
      Task { [weak self] in
        var deadline = ContinuousClock.now
        while let gate = self {
          gate.refresh(readingSession: true)
          gate.readFocus()
          deadline = max(deadline + GateReadings.readInterval, .now)
          do { try await Task.sleep(until: deadline, tolerance: .milliseconds(1)) } catch { return }
        }
      })
    // Polls start one interval apart, counted from start to start.
    loops.append(
      Task { [weak self] in
        var deadline = ContinuousClock.now
        while await self?.pollPermissions() != nil {
          deadline = max(deadline + GateReadings.permissionInterval, .now)
          do { try await Task.sleep(until: deadline) } catch { return }
        }
      })
  }

  isolated deinit {
    for loop in loops { loop.cancel() }
    for (center, token) in observers { center.removeObserver(token) }
  }

  /// Whether `stream` may record at this moment. The cheap conditions are read again here, so a
  /// source never records on an out-of-date "off".
  func mayRecord(_ stream: CaptureStream) -> Bool {
    refresh().allows(stream)
  }

  /// Reads the lock state when it is due, or whenever `readingSession` is set, and the cheap
  /// conditions, then decides. The frontmost app is taken again after the other reads, and a
  /// change during them refuses the decision. The decision is timed after every read, so a slow
  /// read cannot make the readings look younger than they are.
  @discardableResult
  private func refresh(readingSession: Bool = false) -> CaptureDecision {
    let start = NSWorkspace.shared.frontmostApplication?.processIdentifier
    focusObserver.follow(start)
    if let sessionStart = now(), readingSession || readings.sessionIsDue(at: sessionStart) {
      readings.recordSession(Self.readSession(), at: sessionStart)
    }
    let exclusions = currentExclusions()
    let secureInput = IsSecureEventInputEnabled()
    let trusted = AXIsProcessTrusted()
    let observation = focusObserver.observation
    let front = NSWorkspace.shared.frontmostApplication
    let live = LiveConditions(
      frontmostApp: front?.bundleIdentifier.map(Reading.known) ?? .unreadable,
      exclusions: exclusions, secureInput: secureInput, accessibilityTrusted: trusted,
      focusObservation: observation, paused: paused,
      frontmostProcessIDs: [start, focusObserver.target, front?.processIdentifier])
    let next = readings.decide(live, at: now())
    focusObserver.follow(front?.processIdentifier)
    if next != decision { decision = next }
    if next.shared == .unconfirmed { readFocus() }
    return next
  }

  private func note(_ event: GateEvent) {
    readings.note(event, at: now())
    refresh()
  }

  /// Starts reading the focused element off the main actor, unless a read is running. A result
  /// that a transition made out of date is read again at once.
  private func readFocus() {
    guard !readingFocus else { return }
    readingFocus = true
    Task {
      defer { readingFocus = false }
      for _ in 0..<Self.focusAttempts {
        guard let start = now() else { break }
        let ticket = readings.startFocusRead(frontmostApp: Self.frontmostApp(), at: start)
        let result = await FocusedElementReader.read()
        if readings.finishFocusRead(ticket, result) { break }
      }
      refresh()
    }
  }

  /// Polls the permissions off the main actor. With no usable time the poll does not start.
  private func pollPermissions() async {
    guard let start = now() else { return }
    let ticket = readings.startPermissionRead(at: start)
    readings.finishPermissionRead(ticket, await PermissionReader.read())
    refresh()
  }

  /// The gate's clock, which keeps counting while the Mac sleeps, with the time slept measured
  /// between two reads of the clock that stops during sleep. When the reads are too far apart
  /// every time, there is no usable time, and the result is nil.
  private func now() -> GateTime? {
    for _ in 0..<Self.clockAttempts {
      let before = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
      let continuous = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
      let after = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
      if let time = GateTime(
        boot: boot, continuous: continuous, uptimeBefore: before, uptimeAfter: after)
      {
        return time
      }
    }
    return nil
  }

  /// The defaults with the user's saved entries, built again only after key-value observing
  /// reports that the saved value may have changed. A saved value that is not a list of strings,
  /// or that holds an entry that is not a well-formed name, is unreadable, which stops every
  /// stream while the defaults still apply.
  private func currentExclusions() -> Reading<ExclusionList> {
    let stale = exclusionsStale.withLock { stale in
      defer { stale = false }
      return stale
    }
    if stale {
      exclusions =
        if case .known(let list) = ExclusionList.savedEntries(defaults.excludedBundleIDs) {
          ExclusionList.adding(list)
        } else {
          .unreadable
        }
      let invalid = exclusions == .unreadable
      if exclusionsInvalid != invalid { exclusionsInvalid = invalid }
    }
    return exclusions
  }

  private static func frontmostApp() -> Reading<String> {
    NSWorkspace.shared.frontmostApplication?.bundleIdentifier.map(Reading.known) ?? .unreadable
  }

  /// The two session fields the gate reads, each told apart by type in `Core`. Nil means that the
  /// dictionary could not be copied.
  private static func readSession() -> SessionObservation? {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
    return SessionObservation(
      onConsole: SessionField(session[kCGSessionOnConsoleKey]),
      screenLocked: SessionField(session["CGSSessionScreenIsLocked"]))
  }

  private func observeNotifications() {
    let workspace = NSWorkspace.shared.notificationCenter
    let distributed = DistributedNotificationCenter.default()
    let events: [(NotificationCenter, Notification.Name, GateEvent)] = [
      (workspace, NSWorkspace.didActivateApplicationNotification, .appActivated),
      (workspace, NSWorkspace.willSleepNotification, .willSleep),
      (workspace, NSWorkspace.didWakeNotification, .didWake),
      (workspace, NSWorkspace.sessionDidResignActiveNotification, .sessionResigned),
      (workspace, NSWorkspace.sessionDidBecomeActiveNotification, .sessionActivated),
      (distributed, Notification.Name("com.apple.screenIsLocked"), .locked),
      (distributed, Notification.Name("com.apple.screenIsUnlocked"), .unlocked),
    ]
    for (center, name, event) in events {
      let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.note(event) }
      }
      observers.append((center, token))
    }
  }
}

extension UserDefaults {
  /// The user's saved exclusions under their key, so that key-value observing can report a change,
  /// including one that another process makes.
  @objc dynamic fileprivate var excludedBundleIDs: Any? { object(forKey: "excludedBundleIDs") }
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
