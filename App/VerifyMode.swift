import AppKit
import Core

/// The verify launch mode, started through `open`. It reads each permission in this fresh
/// process, tests each granted capability unless this is the screen lock step, and writes the
/// evidence file with the run identifier. A capability that is not granted is not used, because
/// using it could make macOS ask. `file` is the empty evidence file the launch made beneath
/// `.local/verify/`.
@MainActor func verify(
  writingTo file: FileHandle, run: String, fixture: Fixture?, screenLock: Bool
) async -> Int32 {
  let capabilities = fixture.map(FixtureCapability.all) ?? systemCapabilities()
  let screenIsLocked: () -> Bool?
  if fixture == nil {
    screenIsLocked = { sessionKeys().map { $0.locked ?? false } }
  } else {
    // The fake screen reads as unlocked three times, then as locked.
    var reads = 0
    screenIsLocked = {
      reads += 1
      return reads > 3
    }
  }
  // The script watches the app's sockets from outside. The pause lets it find the process first.
  try? await Task.sleep(for: .seconds(1))
  if fixture == .silent { return 0 }
  var permissions: [Permission: PermissionState] = [:]
  var results: [Permission: CapabilityResult] = [:]
  for capability in capabilities {
    let state = capability.status()
    permissions[capability.permission] = state
    let tested = state == .granted && !screenLock
    results[capability.permission] = tested ? await capability.test() : .notTested
  }
  var evidence = Evidence(
    run: run, os: .current, app: .current, permissions: permissions, capabilities: results)
  if screenLock { evidence.screenLock = await checkScreenLock(screenIsLocked) }
  do {
    try file.write(contentsOf: Evidence.encoder.encode(evidence))
    try file.close()
  } catch {
    return 2
  }
  try? await Task.sleep(for: .seconds(0.5))
  return 0
}

/// Reads the lock key every 100 ms for up to 30 seconds while the person locks the screen.
@MainActor private func checkScreenLock(_ screenIsLocked: () -> Bool?) async -> CapabilityResult {
  var check = ScreenLockCheck()
  for _ in 0..<300 {
    if let result = check.record(locked: screenIsLocked()) { return result }
    try? await Task.sleep(for: .milliseconds(100))
  }
  return .failed(.timedOut)
}

/// The evaluate launch mode. The script runs the executable directly, and this mode uses no
/// capability. It first checks that the evidence comes from the run the script started, from this
/// executable on this system, and has not been judged. Only then does it add what the script
/// observed to the evidence and print the verdict. Both files must lie beneath `.local/verify/`.
func evaluate(_ options: EvaluateOptions) -> Int32 {
  func fail(_ message: String) -> Int32 {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    return 2
  }
  guard let path = localPath(options.evidence, in: .verify),
    let hostsPath = localPath(options.hosts, in: .verify)
  else { return fail("evidence and hosts must lie beneath .local/verify/ in a checkout") }
  guard let data = FileManager.default.contents(atPath: path),
    var evidence = try? JSONDecoder().decode(Evidence.self, from: data)
  else { return fail("cannot read evidence at \(path)") }
  guard let hosts = FileManager.default.contents(atPath: hostsPath) else {
    return fail("cannot read hosts at \(hostsPath)")
  }
  let stale = evidence.staleFindings(run: options.run, os: .current, app: .current)
  guard stale.isEmpty else {
    print("\(options.step.rawValue): \(Verdict.fail.rawValue)")
    for finding in stale { print("  finding: \(finding)") }
    return Verdict.fail.exitCode
  }
  evidence.addObserved(
    hosts: String(decoding: hosts, as: UTF8.self), commit: options.commit,
    cdhash: options.cdhash, signature: options.signature)
  do {
    let url = URL(fileURLWithPath: path)
    try Evidence.encoder.encode(evidence).write(to: url, options: .atomic)
  } catch {
    return fail("cannot write evidence: \(error)")
  }
  let findings = evidence.findings(for: options.step, noCamera: options.noCamera)
  let verdict = Verdict(findings)
  let (os, app) = (evidence.os, evidence.app)
  print("\(options.step.rawValue): \(verdict.rawValue)")
  print("  macOS \(os.version) (\(os.build)), app \(app.version) (\(app.build))")
  for permission in Permission.allCases {
    let state = evidence.permissions[permission]?.rawValue ?? "missing"
    print(
      "  \(permission.rawValue): \(state), \(evidence.capabilities[permission]?.description ?? "missing")"
    )
  }
  if let result = evidence.screenLock { print("  screen lock check: \(result)") }
  let contacted = evidence.hosts.map { $0.isEmpty ? "none" : $0.joined(separator: ", ") }
  print("  hosts: \(contacted ?? "not observed")")
  for finding in findings { print("  finding: \(finding)") }
  return verdict.exitCode
}

extension Evidence.System {
  /// The running macOS version and build, such as 26.2.0 and 25C56.
  static var current: Self {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    var size = 0
    sysctlbyname("kern.osversion", nil, &size, nil, 0)
    var build = [CChar](repeating: 0, count: size)
    sysctlbyname("kern.osversion", &build, &size, nil, 0)
    return Self(
      version: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)",
      build: String(decoding: build.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    )
  }
}

extension Evidence.Build {
  /// The app's version and build number from its Info.plist.
  static var current: Self {
    let info = Bundle.main.infoDictionary ?? [:]
    return Self(
      version: info["CFBundleShortVersionString"] as? String ?? "unknown",
      build: info["CFBundleVersion"] as? String ?? "unknown")
  }
}

/// Reads the login session's lock and console keys, or nil when the process has no window server
/// session. Apple documents `kCGSessionOnConsoleKey` but not the lock key,
/// `CGSSessionScreenIsLocked`. A key the dictionary lacks reads as nil. The verify mode reads a
/// missing lock key as unlocked.
func sessionKeys() -> (locked: Bool?, onConsole: Bool?)? {
  guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
  return (session["CGSSessionScreenIsLocked"] as? Bool, session[kCGSessionOnConsoleKey] as? Bool)
}

/// A fake capability for fixture mode. It never uses the camera, the screen, Accessibility or the
/// event system, and never makes macOS ask.
struct FixtureCapability: Capability {
  let permission: Permission
  let fixture: Fixture

  static func all(_ fixture: Fixture) -> [any Capability] {
    Permission.allCases.map { FixtureCapability(permission: $0, fixture: fixture) }
  }

  func status() -> PermissionState { fixture.state(of: permission) }

  func ask(current: PermissionState) {}

  func start(_ report: @escaping @Sendable (CapabilityEvent) -> Void) -> any CapabilitySession {
    if fixture.delivers(permission) {
      DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { report(.delivered) }
    }
    return FixtureSession()
  }
}

private struct FixtureSession: CapabilitySession {
  func stop() async -> SessionStop { .stopped }
}
