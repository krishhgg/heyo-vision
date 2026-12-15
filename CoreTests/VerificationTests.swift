import Foundation
import Testing

@testable import Core

struct VerificationTests {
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
      os: .init(version: "26.2.0", build: "25C56"), app: .init(version: "0.1.0", build: "1"),
      permissions: states, capabilities: results, screenLock: lockStep ? .works : nil)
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
      Set(object.keys) == ["os", "app", "permissions", "capabilities", "screenLock", "hosts"])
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
      LaunchMode(arguments: ["--verify", "/e.json"])
        == .verify(evidence: "/e.json", fixture: nil, screenLock: false))
    #expect(
      LaunchMode(arguments: ["--verify", "/e.json", "--screen-lock", "--fixture", "partial"])
        == .verify(evidence: "/e.json", fixture: .step(.partial), screenLock: true))
    #expect(
      LaunchMode(arguments: ["--verify", "/e.json", "--fixture", "broken"])
        == .verify(evidence: "/e.json", fixture: .broken, screenLock: false))
  }

  @Test(arguments: [
    ["--verify"], ["--verify", "/e.json", "--fixture", "nope"], ["--verify", "/e.json", "--x"],
    ["--verify", "/e.json", "--screen-lock", "--screen-lock"], ["--evaluate", "/e.json"],
    ["--evaluate", "/e.json", "--hosts", "/h", "--step", "nope"],
  ])
  func badArgumentsForAModeAreRefused(arguments: [String]) {
    #expect(LaunchMode(arguments: arguments) == nil)
  }

  @Test func evaluateTakesItsOptions() {
    let mode = LaunchMode(arguments: [
      "--evaluate", "/e.json", "--hosts", "/h", "--step", "denial", "--no-camera", "--cdhash", "12",
    ])
    let options = EvaluateOptions(
      evidence: "/e.json", hosts: "/h", step: .denial, noCamera: true, commit: nil, cdhash: "12",
      signature: nil)
    #expect(mode == .evaluate(options))
  }
}
