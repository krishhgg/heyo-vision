import Foundation

/// What one `verify` run found. The fields are a closed list in `docs/privacy.md`: the run
/// identifier, OS and build identifiers, permission states, capability results and contacted
/// hosts. Nothing else goes in.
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

  /// The identifier the script made for this run and passed to the app. Evidence written before
  /// the identifier existed has none.
  public var run: String?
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
    run: String, os: System, app: Build, permissions: [Permission: PermissionState],
    capabilities: [Permission: CapabilityResult], screenLock: CapabilityResult? = nil
  ) {
    self.run = run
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

  /// Whether `run` can be a run identifier, which is 1 to 64 ASCII letters, digits and hyphens,
  /// as `uuidgen` prints.
  public static func isRunIdentifier(_ run: String) -> Bool {
    (1...64).contains(run.count)
      && run.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
  }

  /// Why this evidence cannot be judged as the run `run` that the script just started, of the app
  /// `app` on the system `os`. It may name another run or build, or the script may have added its
  /// observations already. Empty when it can be judged. The evaluation checks this first.
  public func staleFindings(run: String, os: System, app: Build) -> [Finding] {
    var found: [Finding] = []
    if self.run != run { found.append(.otherRun) }
    if self.os != os { found.append(.otherSystem(self.os)) }
    if self.app.version != app.version || self.app.build != app.build {
      found.append(.otherBuild(self.app))
    }
    if hosts != nil || self.app.commit != nil || self.app.cdhash != nil
      || self.app.signature != nil
    {
      found.append(.judgedBefore)
    }
    return found
  }

  /// Adds what the script saw from outside the app. `hosts` holds one address per line. A host
  /// already in the evidence stays, so the list only grows.
  public mutating func addObserved(
    hosts text: String, commit: String?, cdhash: String?, signature: String?
  ) {
    let seen = text.split(whereSeparator: \.isNewline).map(String.init)
    hosts = Set((hosts ?? []) + seen).sorted()
    app.commit = commit
    app.cdhash = cdhash
    app.signature = signature
  }

  /// Everything that keeps the run from passing `step`. Every permission needs a state and a
  /// result that fits it, whatever the step. A granted permission was tested, except in the screen
  /// lock step, and any other was not. Only then does the step's expectation apply. A Mac without
  /// a camera exempts the camera from the expectation and lets its device be missing.
  public func findings(for step: VerifyStep, noCamera: Bool = false) -> [Finding] {
    var found: [Finding] = []
    for permission in Permission.allCases {
      guard let state = permissions[permission], state != .unknown else {
        found.append(.state(permission, permissions[permission]))
        continue
      }
      let exempt = noCamera && permission == .camera
      let result = capabilities[permission]
      if state == .granted && step != .screenLock {
        switch result?.outcome {
        case .works: break
        case .unavailable: if !exempt { found.append(.unavailable(permission)) }
        default: found.append(.result(permission, result))
        }
      } else if result != .notTested {
        found.append(.result(permission, result))
      }
      switch (exempt ? .skipped : step.expectation(for: permission), state) {
      case (.granted, .granted), (.notGranted, .denied), (.notGranted, .notAsked), (.skipped, _):
        break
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
  /// The evidence names another run than the one the script started.
  case otherRun
  /// The evidence names another macOS version or build than the one that judges it.
  case otherSystem(Evidence.System)
  /// The evidence names another app version or build than the executable that judges it.
  case otherBuild(Evidence.Build)
  /// The script has already added its observations to the evidence.
  case judgedBefore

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
    case .otherRun: "the evidence is from another run"
    case .otherSystem(let os): "the evidence is from macOS \(os.version) (\(os.build))"
    case .otherBuild(let app): "the evidence is from app \(app.version) (\(app.build))"
    case .judgedBefore: "the evidence was judged before"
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
  /// The app writes no evidence, so the script cannot judge the run.
  case silent

  public init?(_ name: String) {
    if name == "broken" {
      self = .broken
    } else if name == "silent" {
      self = .silent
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
