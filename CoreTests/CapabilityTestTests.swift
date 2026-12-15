import Testing

@testable import Core

struct CapabilityTestTests {
  @Test(arguments: [PermissionState.denied, .notAsked, .unknown])
  func aTestWithoutThePermissionEndsAtOnce(_ status: PermissionState) {
    var test = CapabilityTest(status: status)
    #expect(test.result == .notTested)
    test.delivered()
    #expect(test.result == .notTested)
  }

  @Test func aGrantedTestWaitsForItsFirstDelivery() {
    var test = CapabilityTest(status: .granted)
    #expect(test.result == nil)
    test.failed(.failed(.systemError, code: -1))
    #expect(test.result == nil)
    test.delivered()
    #expect(test.result == .works)
  }

  @Test func theTimeoutReportsTheLastFailure() {
    var test = CapabilityTest(status: .granted)
    test.failed(.failed(.systemError, code: -1))
    test.failed(.failed(.permissionRefused, code: -25211))
    test.timedOut()
    #expect(test.result == .failed(.permissionRefused, code: -25211))
  }

  @Test func theTimeoutWithoutAFailureIsATimeout() {
    var test = CapabilityTest(status: .granted)
    test.timedOut()
    #expect(test.result == .failed(.timedOut))
  }

  // A revocation during a retry ends the test as not tested, not with the failure it caused.
  @Test func aRevocationDuringTheTestEndsItAsNotTested() {
    var test = CapabilityTest(status: .granted)
    test.failed(.failed(.permissionRefused, code: -25211))
    test.permissionMissing()
    #expect(test.result == .notTested)
    test.delivered()
    test.timedOut()
    #expect(test.result == .notTested)
  }

  @Test func theFirstResultStands() {
    var test = CapabilityTest(status: .granted)
    test.delivered()
    test.permissionMissing()
    test.timedOut()
    test.failed(.failed(.systemError))
    #expect(test.result == .works)
  }
}

struct SessionLifecycleTests {
  @Test func aStopBeforeTheStartKeepsTheSessionOff() {
    var session = SessionLifecycle()
    let stopNow = session.stop()
    #expect(!stopNow)
    let mayStart = session.mayStart()
    #expect(!mayStart)
  }

  // The timeout lands after the start was allowed but before it returned. The stop finds nothing
  // running, and the start that returns later must stop the session itself.
  @Test func aStopDuringTheStartStopsTheSessionOnceItRuns() {
    var session = SessionLifecycle()
    let mayStart = session.mayStart()
    #expect(mayStart)
    let stopNow = session.stop()
    #expect(!stopNow)
    let stopAfterStart = session.started()
    #expect(stopAfterStart)
    let stopAgain = session.stop()
    #expect(!stopAgain)
  }

  @Test func aStopAfterTheStartStopsTheSessionOnce() {
    var session = SessionLifecycle()
    let mayStart = session.mayStart()
    #expect(mayStart)
    let stopAfterStart = session.started()
    #expect(!stopAfterStart)
    let stopNow = session.stop()
    #expect(stopNow)
    let stopAgain = session.stop()
    #expect(!stopAgain)
  }

  // A start that throws never ran, so no stop is made and none can be reported as a failure.
  @Test func aStartThatFailedNeedsNoStop() {
    var session = SessionLifecycle()
    let mayStart = session.mayStart()
    #expect(mayStart)
    let stopNow = session.stop()
    #expect(!stopNow)
  }

  @Test func aSessionStartsOnlyOnce() {
    var session = SessionLifecycle()
    let first = session.mayStart()
    let second = session.mayStart()
    #expect(first)
    #expect(!second)
  }
}
