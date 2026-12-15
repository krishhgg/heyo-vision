import Foundation

/// What one `verify` run found. The fields are a closed list in `docs/privacy.md`: OS and build
/// identifiers, permission states, capability results and contacted hosts. Nothing else goes in.
public struct Evidence: Codable, Equatable, Sendable {
  public struct System: Codable, Equatable, Sendable {
    /// Such as `26.2.0`.
    public var version: String
    /// Such as `25C56`.
    public var build: String

    public init(version: String, build: String) {
      self.version = version
      self.build = build
    }
  }

  public struct Build: Codable, Equatable, Sendable {
    public var version: String
    public var build: String
    /// The checkout's commit, with `-dirty` when it has changes. The script adds it.
    public var commit: String?
    /// The code directory hash of the app that ran. The script adds it.
    public var cdhash: String?
    /// The signing team, or `adhoc`. The script adds it.
    public var signature: String?

    public init(version: String, build: String) {
      self.version = version
      self.build = build
    }
  }

  public var os: System
  public var app: Build
  public var permissions: [Permission: PermissionState]
  public var capabilities: [Permission: CapabilityResult]
  /// Whether the app read the screen as locked after the person locked it. Only the screen lock
  /// step checks this.
  public var screenLock: CapabilityResult?
  /// The address of each internet socket the script saw the app hold, or nil until it adds them.
  public var hosts: [String]?

  public init(
    os: System, app: Build, permissions: [Permission: PermissionState],
    capabilities: [Permission: CapabilityResult], screenLock: CapabilityResult? = nil
  ) {
    self.os = os
    self.app = app
    self.permissions = permissions
    self.capabilities = capabilities
    self.screenLock = screenLock
  }

  public static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    return encoder
  }()

  /// Adds what the script saw from outside the app. `hosts` holds one address per line.
  public mutating func addObserved(
    hosts text: String, commit: String?, cdhash: String?, signature: String?
  ) {
    hosts = Set(text.split(whereSeparator: \.isNewline).map(String.init)).sorted()
    app.commit = commit
    app.cdhash = cdhash
    app.signature = signature
  }

  /// Everything that keeps the run from passing `step`. A Mac without a camera skips the camera.
  public func findings(for step: VerifyStep, noCamera: Bool = false) -> [Finding] {
    var found: [Finding] = []
    for permission in Permission.allCases {
      let expected =
        noCamera && permission == .camera ? .skipped : step.expectation(for: permission)
      let state = permissions[permission]
      let result = capabilities[permission]
      switch (expected, state) {
      case (.skipped, _): continue
      case (.granted, .granted):
        if result == .unavailable {
          found.append(.unavailable(permission))
        } else if result != .works {
          found.append(.result(permission, result))
        }
      case (.notGranted, .denied), (.notGranted, .notAsked):
        if result != .notTested { found.append(.result(permission, result)) }
      default: found.append(.state(permission, state))
      }
    }
    if step == .screenLock {
      if screenLock == .unavailable {
        found.append(.noSession)
      } else if screenLock != .works {
        found.append(.screenLock(screenLock))
      }
    }
    if let hosts { found += hosts.map(Finding.host) } else { found.append(.hostsNotObserved) }
    return found
  }
}

/// A step of the scripted hardware run. Each says what the person has granted by then.
public enum VerifyStep: String, CaseIterable, Sendable {
  /// All four permissions are granted.
  case granted
  /// The person locks the screen while the app reads the lock key. No capability test runs.
  case screenLock
  /// The person reset Input Monitoring and refused it when macOS asked.
  case denial
  /// Camera and Accessibility are off, and the other two are on.
  case partial
  /// Screen Recording was turned off after it had been granted.
  case revocation

  public func expectation(for permission: Permission) -> Expectation {
    switch (self, permission) {
    case (.screenLock, _): .skipped
    case (.denial, .inputMonitoring), (.partial, .camera), (.partial, .accessibility),
      (.revocation, .screenRecording):
      .notGranted
    default: .granted
    }
  }
}

public enum Expectation: Sendable {
  /// The permission reads as granted and its capability works.
  case granted
  /// The permission reads as denied or not asked, and no test ran.
  case notGranted
  case skipped
}

/// One reason a run did not pass.
public enum Finding: Equatable, Sendable, CustomStringConvertible {
  /// The permission is missing, unknown or not in the state the step expects.
  case state(Permission, PermissionState?)
  /// The capability result is missing or does not fit the state.
  case result(Permission, CapabilityResult?)
  /// The Mac has no camera or no display to test.
  case unavailable(Permission)
  /// The screen lock check did not work.
  case screenLock(CapabilityResult?)
  /// The app had no login session whose lock key it could read.
  case noSession
  case host(String)
  /// The script added no host list, so contacts are unknown.
  case hostsNotObserved

  /// Inconclusive findings cannot show a pass or a fail, and never count as a pass.
  public var isInconclusive: Bool {
    switch self {
    case .unavailable, .noSession: true
    default: false
    }
  }

  public var description: String {
    switch self {
    case .state(let permission, let state):
      "\(permission.rawValue) reads as \(state?.rawValue ?? "missing"), which the step does not expect"
    case .result(let permission, let result):
      "\(permission.rawValue) test result is \(result?.description ?? "missing")"
    case .unavailable(let permission): "\(permission.rawValue) has no device to test on this Mac"
    case .screenLock(let result): "screen lock check result is \(result?.description ?? "missing")"
    case .noSession: "screen lock check found no session to read"
    case .host(let host): "the app contacted \(host)"
    case .hostsNotObserved: "the evidence has no observed hosts"
    }
  }
}

public enum Verdict: String, Sendable {
  case pass
  case fail
  case inconclusive

  public init(_ findings: [Finding]) {
    if findings.isEmpty {
      self = .pass
    } else {
      self = findings.allSatisfy(\.isInconclusive) ? .inconclusive : .fail
    }
  }

  /// The script's exit status. Inconclusive is not 0, because it never counts as a pass.
  public var exitCode: Int32 {
    switch self {
    case .pass: 0
    case .fail: 1
    case .inconclusive: 3
    }
  }
}

/// Decides the screen lock check from lock key readings taken while the person locks the screen.
/// The screen must first read as unlocked and then as locked.
public struct ScreenLockCheck: Sendable {
  private var sawUnlocked = false

  public init() {}

  /// Takes one reading, or nil when there is no session to read. Returns the result once the
  /// readings decide it. When the timeout passes first, the result is `failed(.timedOut)`.
  public mutating func record(locked: Bool?) -> CapabilityResult? {
    guard let locked else { return .unavailable }
    guard locked else {
      sawUnlocked = true
      return nil
    }
    return sawUnlocked ? .works : .failed(.unexpectedReading)
  }
}

/// A fake run for fixture mode, which replaces every capability and the lock key with fakes.
public enum Fixture: Equatable, Sendable {
  /// Fakes the states that the person sets up for this step.
  case step(VerifyStep)
  /// Every permission reads as granted, and the screen capture test never gets a frame, so the
  /// run must fail.
  case broken

  public init?(_ name: String) {
    if name == "broken" {
      self = .broken
    } else if let step = VerifyStep(rawValue: name) {
      self = .step(step)
    } else {
      return nil
    }
  }

  /// The state the fake permission reads as. A refused camera reads as not asked, so that fixture
  /// mode covers both ways a permission can be missing.
  public func state(of permission: Permission) -> PermissionState {
    guard case .step(let step) = self, step.expectation(for: permission) == .notGranted else {
      return .granted
    }
    return permission == .camera ? .notAsked : .denied
  }

  /// Whether the fake capability delivers once it starts.
  public func delivers(_ permission: Permission) -> Bool {
    !(self == .broken && permission == .screenRecording)
  }
}

extension CapabilityResult: CustomStringConvertible {
  public var description: String {
    guard let failure else { return outcome.rawValue }
    return code.map { "failed (\(failure.rawValue), code \($0))" } ?? "failed (\(failure.rawValue))"
  }
}
