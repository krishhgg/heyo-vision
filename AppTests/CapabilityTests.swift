import Core
import Darwin
import Synchronization
import Testing

/// A capability whose start and stop are closures, so a test can make it deliver during its start,
/// hang in its stop or fail to stop. It never touches the system.
private struct FakeCapability: Capability {
  let permission = Permission.camera
  var state: @Sendable () -> PermissionState = { .granted }
  var onStart: @Sendable (@escaping @Sendable (CapabilityEvent) -> Void) -> Void = { _ in }
  var onStop: @Sendable () async -> SessionStop = { .stopped }

  func status() -> PermissionState { state() }
  @MainActor func ask(current: PermissionState) {}

  func start(_ report: @escaping @Sendable (CapabilityEvent) -> Void) -> any CapabilitySession {
    onStart(report)
    return FakeSession(onStop: onStop)
  }
}

private struct FakeSession: CapabilitySession {
  let onStop: @Sendable () async -> SessionStop
  func stop() async -> SessionStop { await onStop() }
}

/// A one-shot signal. `wait` returns once `fire` has been called, also when `fire` came first.
private final class Signal: Sendable {
  private let state = Mutex<(fired: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

  var fired: Bool { state.withLock { $0.fired } }

  func fire() {
    let waiters = state.withLock { state in
      state.fired = true
      defer { state.waiters = [] }
      return state.waiters
    }
    for waiter in waiters { waiter.resume() }
  }

  func wait() async {
    await withCheckedContinuation { waiter in
      let fired = state.withLock { state in
        if !state.fired { state.waiters.append(waiter) }
        return state.fired
      }
      if fired { waiter.resume() }
    }
  }
}

/// Runs a test in a task that the fake can cancel. The task is stored under the lock it was made
/// in, so a cancel from the fake waits until the task is stored.
private final class CancellableTest: Sendable {
  private let task = Mutex<Task<CapabilityResult, Never>?>(nil)

  func run(_ body: @escaping @Sendable () async -> CapabilityResult) async -> CapabilityResult {
    let task = task.withLock { stored in
      let task = Task(operation: body)
      stored = task
      return task
    }
    return await task.value
  }

  func cancel() { task.withLock { $0?.cancel() } }
}

struct CapabilityTests {
  @Test func aSessionThatStopsInTimeKeepsTheResult() async {
    let fake = FakeCapability(onStart: { $0(.delivered) })
    let result = await fake.test()
    #expect(result == .works)
  }

  // A stop that waits for a start that never returns. The test still ends, and the stop goes on.
  @Test(.timeLimit(.minutes(1))) func aStopThatHangsEndsTheTestAsDidNotStop() async {
    let release = Signal()
    let finished = Signal()
    let fake = FakeCapability(
      onStart: { $0(.delivered) },
      onStop: {
        await release.wait()
        finished.fire()
        return .stopped
      })
    let result = await fake.test(stopDeadline: 0.05)
    #expect(result == .failed(.didNotStop))
    #expect(!finished.fired)
    release.fire()
    await finished.wait()
  }

  @Test func aCancelledTestNeverStarts() async {
    let started = Signal()
    let fake = FakeCapability(onStart: { _ in started.fire() })
    let result = await Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return await fake.test()
    }.value
    #expect(result == .notTested)
    #expect(!started.fired)
  }

  // The permission screen cancels the test while a synchronous start runs, and the start then
  // delivers.
  @Test func aCancellationDuringTheStartEndsTheTestAsNotTested() async {
    let fake = FakeCapability(onStart: { report in
      withUnsafeCurrentTask { $0?.cancel() }
      report(.delivered)
    })
    let result = await Task { await fake.test() }.value
    #expect(result == .notTested)
  }

  @Test func aCancellationDuringTheStopEndsTheTestAsNotTested() async {
    let test = CancellableTest()
    let fake = FakeCapability(
      onStart: { $0(.delivered) },
      onStop: {
        test.cancel()
        return .stopped
      })
    let result = await test.run { await fake.test() }
    #expect(result == .notTested)
  }

  @Test func aFailedStopFailsTheTestWithItsCode() async {
    let fake = FakeCapability(onStart: { $0(.delivered) }, onStop: { .failed(code: -3808) })
    let result = await fake.test()
    #expect(result == .failed(.systemError, code: -3808))
  }

  // The capability works and its session stops, and the permission is then revoked before the
  // model shows the result. The main actor is held from the stop to the refresh, so the model
  // cannot show the result first.
  @MainActor @Test(.timeLimit(.minutes(1)))
  func aRevocationSeenBeforeTheResultIsShownEndsTheTestAsNotTested() async {
    let granted = Mutex(true)
    let stopping = Signal()
    let release = Signal()
    let fake = FakeCapability(
      state: { granted.withLock { $0 } ? .granted : .denied },
      onStart: { $0(.delivered) },
      onStop: {
        stopping.fire()
        await release.wait()
        return .stopped
      })
    let model = PermissionModel(capabilities: [fake])
    let run = Task { await model.test(fake) }
    await stopping.wait()
    release.fire()
    holdTheMainActor()
    granted.withLock { $0 = false }
    model.refresh()
    await run.value
    #expect(model.results[.camera] == .notTested)
    #expect(model.states[.camera] == .denied)
  }
}

/// Blocks the calling thread long enough for a test's task to finish what it can off the main
/// actor.
private func holdTheMainActor() { usleep(200_000) }
