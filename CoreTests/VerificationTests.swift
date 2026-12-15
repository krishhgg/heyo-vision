import Foundation
import Testing

@testable import Core

struct VerificationTests {
  let os = Evidence.System(version: "26.2.0", build: "25C56")
  let app = Evidence.Build(version: "0.1.0", build: "1")

  /// Evidence as the app writes it for a fixture, with the hosts the script adds.
  func evidence(_ fixture: Fixture, hosts: String? = "") -> Evidence {
    let lockStep = fixture == .step(.screenLock)
    var states: [Permission: PermissionState] = [:]
    var results: [Permission: CapabilityResult] = [:]
    for permission in Permission.allCases {
      states[permission] = fixture.state(of: permission)
      let tested = states[permission] == .granted && !lockStep
      results[permission] =
        !tested ? .notTested : fixture.delivers(permission) ? .works : .failed(.timedOut)
    }
    var evidence = Evidence(
      run: "run-1", os: os, app: app, permissions: states, capabilities: results,
      screenLock: lockStep ? .works : nil)
    if let hosts {
      evidence.addObserved(hosts: hosts, commit: "abc", cdhash: "123", signature: "adhoc")
    }
    return evidence
  }

  @Test(arguments: VerifyStep.allCases)
  func eachStepsFixturePassesThatStep(step: VerifyStep) {
    #expect(evidence(.step(step)).findings(for: step).isEmpty)
  }

  @Test func theBrokenFixtureFails() {
    let findings = evidence(.broken).findings(for: .granted)
    #expect(findings == [.result(.screenRecording, .failed(.timedOut))])
    #expect(Verdict(findings) == .fail)
  }

  @Test func aFixtureFailsAnotherStep() {
    let findings = evidence(.step(.denial)).findings(for: .granted)
    #expect(findings == [.state(.inputMonitoring, .denied)])
  }

  @Test func theFileHoldsOnlyTheClosedList() throws {
    let json = try Evidence.encoder.encode(evidence(.step(.screenLock)))
    let object = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
    #expect(
      Set(object.keys) == [
        "run", "os", "app", "permissions", "capabilities", "screenLock", "hosts",
      ])
    let app = try #require(object["app"] as? [String: Any])
    #expect(Set(app.keys) == ["version", "build", "commit", "cdhash", "signature"])
    #expect(try JSONDecoder().decode(Evidence.self, from: json) == evidence(.step(.screenLock)))
  }

  @Test func anyHostFailsAndMissingHostsFail() {
    var contacted = evidence(
      .step(.granted), hosts: "17.253.144.10:443\n\n17.253.144.10:443\n*:5353\n")
    #expect(contacted.hosts == ["*:5353", "17.253.144.10:443"])
    #expect(contacted.findings(for: .granted) == [.host("*:5353"), .host("17.253.144.10:443")])
    contacted.hosts = nil
    #expect(contacted.findings(for: .granted) == [.hostsNotObserved])
  }

  @Test func unknownAndMissingStatesFail() {
    var run = evidence(.step(.denial))
    run.permissions[.inputMonitoring] = .unknown
    run.permissions[.camera] = nil
    #expect(
      run.findings(for: .denial) == [.state(.camera, nil), .state(.inputMonitoring, .unknown)])
  }

  @Test func aTestWithoutTheGrantFails() {
    var run = evidence(.step(.revocation))
    run.capabilities[.screenRecording] = .works
    #expect(run.findings(for: .revocation) == [.result(.screenRecording, .works)])
    run.capabilities[.screenRecording] = nil
    #expect(run.findings(for: .revocation) == [.result(.screenRecording, nil)])
  }

  @Test func aMissingDeviceIsInconclusiveUnlessSomethingFails() {
    var run = evidence(.step(.granted))
    run.capabilities[.camera] = .unavailable
    #expect(Verdict(run.findings(for: .granted)) == .inconclusive)
    #expect(run.findings(for: .granted, noCamera: true).isEmpty)
    run.capabilities[.accessibility] = .failed(.permissionRefused, code: -25211)
    #expect(Verdict(run.findings(for: .granted)) == .fail)
  }

  @Test func theLockStepNeedsALockedReading() {
    var run = evidence(.step(.screenLock))
    run.screenLock = .failed(.timedOut)
    #expect(run.findings(for: .screenLock) == [.screenLock(.failed(.timedOut))])
    run.screenLock = nil
    #expect(run.findings(for: .screenLock) == [.screenLock(nil)])
    run.screenLock = .unavailable
    #expect(Verdict(run.findings(for: .screenLock)) == .inconclusive)
  }

  /// The reviewer put an earlier record with OS build `OLD` and app build `9999` in place of the
  /// partial grant's evidence, and replayed a lock record that had passed.
  @Test func evidenceFromAnotherRunOrBuildIsStale() {
    let fresh = evidence(.step(.partial), hosts: nil)
    #expect(fresh.staleFindings(run: "run-1", os: os, app: app).isEmpty)
    var old = fresh
    old.os.build = "OLD"
    old.app.build = "9999"
    #expect(
      old.staleFindings(run: "run-1", os: os, app: app) == [
        .otherSystem(.init(version: "26.2.0", build: "OLD")),
        .otherBuild(.init(version: "0.1.0", build: "9999")),
      ])
    #expect(fresh.staleFindings(run: "run-2", os: os, app: app) == [.otherRun])
    let passedLock = evidence(.step(.screenLock))
    #expect(passedLock.findings(for: .screenLock).isEmpty)
    #expect(
      passedLock.staleFindings(run: "run-2", os: os, app: app) == [.otherRun, .judgedBefore])
    #expect(passedLock.staleFindings(run: "run-1", os: os, app: app) == [.judgedBefore])
    #expect(Verdict([.judgedBefore]) == .fail)
  }

  @Test func evidenceWithoutARunIsStale() throws {
    var json = try #require(
      try JSONSerialization.jsonObject(
        with: Evidence.encoder.encode(evidence(.step(.granted), hosts: nil))) as? [String: Any])
    json["run"] = nil
    let old = try JSONDecoder().decode(
      Evidence.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(old.staleFindings(run: "run-1", os: os, app: app) == [.otherRun])
  }

  @Test(arguments: ["", "has space", "line\nbreak", String(repeating: "a", count: 65)])
  func aRunIdentifierIsAShortWord(run: String) {
    #expect(!Evidence.isRunIdentifier(run))
  }

  /// The reviewer put `127.0.0.1:12345` in the evidence and gave an empty hosts file.
  @Test func observedHostsNeverDropARecordedContact() {
    var run = evidence(.step(.granted), hosts: nil)
    run.hosts = ["127.0.0.1:12345"]
    run.addObserved(hosts: "", commit: "abc", cdhash: "123", signature: "adhoc")
    #expect(run.hosts == ["127.0.0.1:12345"])
    #expect(run.findings(for: .granted) == [.host("127.0.0.1:12345")])
    run.addObserved(hosts: "10.0.0.1:80\n", commit: "abc", cdhash: "123", signature: "adhoc")
    #expect(run.hosts == ["10.0.0.1:80", "127.0.0.1:12345"])
  }

  /// With `--no-camera` the reviewer passed a denied camera that worked and a granted one that
  /// failed.
  @Test func noCameraStillNeedsAResultThatFitsTheState() {
    var run = evidence(.step(.granted))
    run.permissions[.camera] = .denied
    run.capabilities[.camera] = .works
    #expect(run.findings(for: .granted, noCamera: true) == [.result(.camera, .works)])
    run.permissions[.camera] = .granted
    run.capabilities[.camera] = .failed(.timedOut)
    #expect(
      run.findings(for: .granted, noCamera: true) == [.result(.camera, .failed(.timedOut))])
    run.capabilities[.camera] = .notTested
    #expect(run.findings(for: .partial, noCamera: true).contains(.result(.camera, .notTested)))
    run.capabilities[.camera] = nil
    run.permissions[.camera] = nil
    #expect(run.findings(for: .granted, noCamera: true) == [.state(.camera, nil)])
    run.permissions[.camera] = .notAsked
    run.capabilities[.camera] = .notTested
    #expect(run.findings(for: .granted, noCamera: true).isEmpty)
  }

  /// The reviewer passed the lock step with empty permission and capability dictionaries.
  @Test func theLockStepNeedsEveryStateAndNoTest() {
    var run = evidence(.step(.screenLock))
    run.permissions = [:]
    run.capabilities = [:]
    #expect(run.findings(for: .screenLock) == Permission.allCases.map { .state($0, nil) })
    run = evidence(.step(.screenLock))
    run.capabilities = [:]
    #expect(run.findings(for: .screenLock) == Permission.allCases.map { .result($0, nil) })
    run = evidence(.step(.screenLock))
    run.capabilities[.accessibility] = .works
    #expect(run.findings(for: .screenLock) == [.result(.accessibility, .works)])
  }

  @Test func verdictsMapToExitCodes() {
    #expect(Verdict([]).exitCode == 0)
    #expect(Verdict([.host("x")]).exitCode == 1)
    #expect(Verdict([.noSession]).exitCode == 3)
  }

  @Test func theLockCheckNeedsUnlockedThenLocked() {
    var check = ScreenLockCheck()
    #expect(check.record(locked: false) == nil)
    #expect(check.record(locked: false) == nil)
    #expect(check.record(locked: true) == .works)
    var early = ScreenLockCheck()
    #expect(early.record(locked: true) == .failed(.unexpectedReading))
    var noSession = ScreenLockCheck()
    #expect(noSession.record(locked: nil) == .unavailable)
  }

  @Test func resultsDescribeTheirFailure() {
    #expect(CapabilityResult.works.description == "works")
    #expect(CapabilityResult.failed(.timedOut).description == "failed (timedOut)")
    #expect(
      CapabilityResult.failed(.systemError, code: -3801).description
        == "failed (systemError, code -3801)")
  }
}

struct LaunchModeTests {
  @Test func argumentsWithoutAModeStartTheMenuBarApp() {
    #expect(LaunchMode(arguments: []) == .menuBar)
    #expect(LaunchMode(arguments: ["-NSDocumentRevisionsDebugMode", "YES"]) == .menuBar)
  }

  @Test func verifyTakesItsOptions() {
    #expect(
      LaunchMode(arguments: ["--verify", "/e.json", "--run", "r"])
        == .verify(evidence: "/e.json", run: "r", fixture: nil, screenLock: false))
    #expect(
      LaunchMode(arguments: [
        "--verify", "/e.json", "--screen-lock", "--fixture", "partial", "--run", "r",
      ]) == .verify(evidence: "/e.json", run: "r", fixture: .step(.partial), screenLock: true))
    #expect(
      LaunchMode(arguments: ["--verify", "/e.json", "--run", "r", "--fixture", "broken"])
        == .verify(evidence: "/e.json", run: "r", fixture: .broken, screenLock: false))
    #expect(
      LaunchMode(arguments: ["--verify", "/e.json", "--run", "r", "--fixture", "silent"])
        == .verify(evidence: "/e.json", run: "r", fixture: .silent, screenLock: false))
  }

  @Test(arguments: [
    ["--verify"], ["--verify", "/e.json"], ["--verify", "/e.json", "--run", "a b"],
    ["--verify", "/e.json", "--run", "r", "--fixture", "nope"],
    ["--verify", "/e.json", "--run", "r", "--x"],
    ["--verify", "/e.json", "--run", "r", "--screen-lock", "--screen-lock"],
    ["--evaluate", "/e.json"], ["--evaluate", "/e.json", "--hosts", "/h", "--step", "granted"],
    ["--evaluate", "/e.json", "--hosts", "/h", "--run", "r", "--step", "nope"],
  ])
  func badArgumentsForAModeAreRefused(arguments: [String]) {
    #expect(LaunchMode(arguments: arguments) == nil)
  }

  @Test func evaluateTakesItsOptions() {
    let mode = LaunchMode(arguments: [
      "--evaluate", "/e.json", "--hosts", "/h", "--run", "r", "--step", "denial", "--no-camera",
      "--cdhash", "12",
    ])
    let options = EvaluateOptions(
      evidence: "/e.json", hosts: "/h", run: "r", step: .denial, noCamera: true, commit: nil,
      cdhash: "12", signature: nil)
    #expect(mode == .evaluate(options))
  }
}

struct LocalFolderTests {
  /// The reviewer's fixture run wrote evidence under the system temporary folder, and both modes
  /// took any path.
  @Test(arguments: [
    "/tmp/heyo review/evidence.json", "/r/.local/verify", "/r/.local/probe/e.json",
    "/r/.local/verify/../e.json", "/r/.local/verify/./e.json", "/r/.local/verify//e.json",
    "r/.local/verify/e.json", "/r/local/verify/e.json", "",
  ])
  func aPathOutsideTheFolderHasNoCheckout(path: String) {
    #expect(LocalFolder.verify.checkout(holding: path) == nil)
  }

  @Test func aPathBeneathTheFolderNamesItsCheckout() {
    #expect(LocalFolder.verify.checkout(holding: "/r/a/.local/verify/e.json") == "/r/a")
    #expect(LocalFolder.verify.checkout(holding: "/r/.local/verify/w/x/e.json") == "/r")
    #expect(LocalFolder.verify.checkout(holding: "/.local/verify/e.json") == "/")
    #expect(
      LocalFolder.verify.checkout(holding: "/r/.local/verify/s/.local/verify/e.json")
        == "/r/.local/verify/s")
  }
}
