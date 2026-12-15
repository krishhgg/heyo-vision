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

  // A revocation after a delivery, or while the session stops, still ends the test as not tested.
  @Test(arguments: [SessionStop.stopped, .failed(code: -3808), nil])
  func aCancellationWinsOverTheStopAndTheResult(_ stop: SessionStop?) {
    #expect(CapabilityTest.reported(.works, stop: stop, cancelled: true) == .notTested)
  }

  @Test func aStopThatDidNotFinishFailsTheTest() {
    #expect(CapabilityTest.reported(.works, stop: nil, cancelled: false) == .failed(.didNotStop))
  }

  @Test func aFailedStopFailsTheTestWithItsCode() {
    let reported = CapabilityTest.reported(.works, stop: .failed(code: -3808), cancelled: false)
    #expect(reported == .failed(.systemError, code: -3808))
  }

  @Test func aSessionThatStoppedKeepsTheRecordedResult() {
    let reported = CapabilityTest.reported(.failed(.timedOut), stop: .stopped, cancelled: false)
    #expect(reported == .failed(.timedOut))
  }
}

struct SessionLifecycleTests {
  @Test func aStopBeforeTheStartKeepsTheSessionOff() {
    var session = SessionLifecycle()
    let stop = session.stop()
    #expect(stop == .nothingToStop)
    let mayStart = session.mayStart()
    #expect(!mayStart)
  }

  // The timeout lands after the start was allowed but before it returned. The stop finds nothing
  // running, and the start that returns later must stop the session itself.
  @Test func aStopDuringTheStartStopsTheSessionOnceItRuns() {
    var session = SessionLifecycle()
    let mayStart = session.mayStart()
    #expect(mayStart)
    let stop = session.stop()
    #expect(stop == .startUnderWay)
    let stopAfterStart = session.started()
    #expect(stopAfterStart)
    let stopAgain = session.stop()
    #expect(stopAgain == .nothingToStop)
  }

  @Test func aStopAfterTheStartStopsTheSessionOnce() {
    var session = SessionLifecycle()
    let mayStart = session.mayStart()
    #expect(mayStart)
    let stopAfterStart = session.started()
    #expect(!stopAfterStart)
    let stop = session.stop()
    #expect(stop == .stopNow)
    let stopAgain = session.stop()
    #expect(stopAgain == .nothingToStop)
  }

  // A start that throws never ran, so the stop leaves it to the start, which stops nothing, and no
  // stop can be reported as a failure.
  @Test func aStartThatFailedNeedsNoStop() {
    var session = SessionLifecycle()
    let mayStart = session.mayStart()
    #expect(mayStart)
    let stop = session.stop()
    #expect(stop == .startUnderWay)
  }

  @Test func aSessionThatStoppedOnItsOwnNeedsNoStop() {
    var session = SessionLifecycle()
    _ = session.mayStart()
    _ = session.started()
    session.stoppedOnItsOwn()
    let stop = session.stop()
    #expect(stop == .nothingToStop)
  }

  // The stream reports an error while it starts, after a stop came. The start then stops nothing.
  @Test func aSessionThatStoppedOnItsOwnWhileStartingIsNotStopped() {
    var session = SessionLifecycle()
    _ = session.mayStart()
    _ = session.stop()
    session.stoppedOnItsOwn()
    let stopAfterStart = session.started()
    #expect(!stopAfterStart)
  }

  @Test func aFailedStopIsReported() {
    var session = SessionLifecycle()
    _ = session.mayStart()
    _ = session.started()
    _ = session.stop()
    #expect(session.failedStop(code: -3808) == .failed(code: -3808))
  }

  // The stream reports an error while its stop call runs, and the stop call then fails because the
  // stream has already stopped.
  @Test func aFailedStopAfterTheSessionStoppedOnItsOwnIsNotReported() {
    var session = SessionLifecycle()
    _ = session.mayStart()
    _ = session.started()
    _ = session.stop()
    session.stoppedOnItsOwn()
    #expect(session.failedStop(code: -3808) == .stopped)
  }

  @Test func aSessionStartsOnlyOnce() {
    var session = SessionLifecycle()
    let first = session.mayStart()
    let second = session.mayStart()
    #expect(first)
    #expect(!second)
  }
}
