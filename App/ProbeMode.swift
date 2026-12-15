import AppKit
import Core
import Synchronization

/// The probe launch mode, started through `open`. It measures what `docs/decisions.md` lists for
/// the probe and appends one line per sample to the log as it arrives. A line holds the uptime and
/// continuous clocks in nanoseconds, then a kind, and after that only states, durations and fixed
/// names. No frame, event content, element value or label, or window title goes in.
@MainActor final class Probe {
  private let log: ProbeLog
  private let capabilities = systemCapabilities()
  private var kept: [Any] = []

  init(log: ProbeLog) { self.log = log }

  func run(watchOnly: Bool) async -> Int32 {
    log.write("start \(watchOnly ? "watch" : "full")")
    observeNotices()
    endOnTerminate()
    if !watchOnly {
      log.write("phase clockIdle")
      await sampleClockSpans()
      log.write("phase clockLoad")
      let load = Load()
      await sampleClockSpans()
      load.stop()
      log.write("phase sessionReads")
      await timeSessionReads()
      log.write("phase ticksIdle")
      startTicks()
      try? await Task.sleep(for: .seconds(120))
      log.write("phase ticksActivity")
      let activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "Measuring timer ticks")
      try? await Task.sleep(for: .seconds(120))
      ProcessInfo.processInfo.endActivity(activity)
    } else {
      startTicks()
    }
    log.write("phase watch")
    startCapabilities()
    while true { try? await Task.sleep(for: .seconds(3600)) }
  }

  /// For 10 seconds, takes about one clock sample a millisecond on the main actor: two uptime reads
  /// around one continuous read, as the gate takes them. Logs the span of each.
  private func sampleClockSpans() async {
    let end = ProbeClock.uptime() + 10_000_000_000
    while ProbeClock.uptime() < end {
      let before = ProbeClock.uptime()
      _ = ProbeClock.continuous()
      log.write("span \(ProbeClock.uptime() - before)")
      try? await Task.sleep(for: .milliseconds(1))
    }
  }

  /// Times 1,000 reads of the session's lock and console keys on the main actor, 10 ms apart.
  private func timeSessionReads() async {
    for _ in 0..<1000 {
      let before = ProbeClock.uptime()
      _ = sessionKeys()
      log.write("read \(ProbeClock.uptime() - before)")
      try? await Task.sleep(for: .milliseconds(10))
    }
  }

  /// Every 100 ms on the main run loop, logs the four statuses as this process reads them and the
  /// session's lock and console keys, as `ProbeLine.tick` writes them. The tick's time is taken
  /// when the timer fires, before any read.
  private func startTicks() {
    let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.tick() }
    }
    RunLoop.main.add(timer, forMode: .common)
    kept.append(timer)
  }

  private func tick() {
    log.write(
      line: ProbeLine.tick(
        clocks: ProbeClock.now, states: { capabilities.map { $0.status() } }, keys: sessionKeys))
  }

  /// Starts each capability whose permission reads as granted now, because using one without its
  /// permission could make macOS ask, and logs each delivery and failure by its kind alone.
  private func startCapabilities() {
    for capability in capabilities {
      let name = capability.permission.rawValue
      guard capability.status() == .granted else {
        log.write("skip \(name)")
        continue
      }
      let log = self.log
      kept.append(
        capability.start { event in
          switch event {
          case .delivered:
            log.write("deliver \(name)")
          case .failure(let result):
            let failure = result.failure?.rawValue ?? result.outcome.rawValue
            log.write("failure \(name) \(failure) \(result.code.map(String.init) ?? "-")")
          case .permissionMissing:
            // The Accessibility capability reads nothing while its status is not granted.
            log.write("failure \(name) permissionMissing -")
          }
        })
    }
  }

  /// Logs session, sleep and wake notices as they arrive, on the posting thread.
  private func observeNotices() {
    let log = self.log
    let names: [(Notification.Name, String)] = [
      (NSWorkspace.sessionDidResignActiveNotification, "sessionResign"),
      (NSWorkspace.sessionDidBecomeActiveNotification, "sessionActive"),
      (NSWorkspace.willSleepNotification, "willSleep"),
      (NSWorkspace.didWakeNotification, "didWake"),
      (NSWorkspace.screensDidSleepNotification, "screensSleep"),
      (NSWorkspace.screensDidWakeNotification, "screensWake"),
    ]
    for (name, label) in names {
      kept.append(
        NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: nil) {
          _ in log.write("notice \(label)")
        })
    }
    kept.append(LockNotices(log: log))
  }

  /// The script stops the probe with SIGTERM, and the last line says so.
  private func endOnTerminate() {
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    let log = self.log
    source.setEventHandler {
      log.write("end")
      exit(0)
    }
    source.activate()
    kept.append(source)
  }
}

/// The lock and unlock notices. AppKit holds distributed notices back from an inactive app unless
/// the observer asks for them at once. Apple does not document these two names.
private final class LockNotices: NSObject, Sendable {
  private let log: ProbeLog

  init(log: ProbeLog) {
    self.log = log
    super.init()
    let center = DistributedNotificationCenter.default()
    for (name, selector) in [
      ("com.apple.screenIsLocked", #selector(locked)),
      ("com.apple.screenIsUnlocked", #selector(unlocked)),
    ] {
      center.addObserver(
        self, selector: selector, name: .init(name), object: nil,
        suspensionBehavior: .deliverImmediately)
    }
  }

  @objc private func locked(_ notice: Notification) { log.write("notice locked") }
  @objc private func unlocked(_ notice: Notification) { log.write("notice unlocked") }
}

/// Keeps every active processor busy until stopped.
private final class Load: Sendable {
  private let running = Atomic(true)

  init() {
    for _ in 0..<ProcessInfo.processInfo.activeProcessorCount {
      Thread { [self] in
        var spins: UInt64 = 0
        while running.load(ordering: .relaxed) { spins &+= 1 }
        _ = spins
      }.start()
    }
  }

  func stop() { running.store(false, ordering: .relaxed) }
}

/// Appends lines to the probe log, one `write` call per line, so that lines from different
/// queues do not mix.
final class ProbeLog: Sendable {
  private let file: Int32

  /// Opens `path` without following a symlink and requires a regular file with exactly one link
  /// when it opens it. It does not detect links added afterward. When an earlier writer quit in
  /// the middle of a line, that line gets a space, `ProbeLine.repair` and a newline, so that the
  /// summary counts it as unreadable and this writer starts on a fresh line.
  init?(path: String) {
    file = open(path, O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else { return nil }
    var info = stat()
    var last = UInt8(ascii: "\n")
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
      close(file)
      return nil
    }
    if info.st_size > 0, pread(file, &last, 1, info.st_size - 1) != 1 || last != UInt8(ascii: "\n")
    {
      write(line: " \(ProbeLine.repair)\n")
    }
  }

  func write(_ text: String) {
    let now = ProbeClock.now()
    write(line: ProbeLine.line(uptime: now.uptime, continuous: now.continuous, text))
  }

  func write(line: String) {
    let bytes = Array(line.utf8)
    _ = bytes.withUnsafeBufferPointer { Darwin.write(file, $0.baseAddress, $0.count) }
  }
}

enum ProbeClock {
  /// Nanoseconds that stop while the Mac sleeps, the same clock as `mach_absolute_time`.
  static func uptime() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }
  /// Nanoseconds that keep counting while the Mac sleeps.
  static func continuous() -> Int64 { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) }
  static func now() -> (uptime: Int64, continuous: Int64) { (uptime(), continuous()) }
}
