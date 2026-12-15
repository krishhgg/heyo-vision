import Core
import Observation

/// The state the permission screen shows: each permission's status in this process and the
/// result of its last capability test.
@MainActor @Observable final class PermissionModel {
  let capabilities: [any Capability]
  private(set) var states: [Permission: PermissionState] = [:]
  private(set) var results: [Permission: CapabilityResult] = [:]
  private(set) var testing: Set<Permission> = []
  @ObservationIgnored private var running: [Permission: Task<CapabilityResult, Never>] = [:]
  @ObservationIgnored private var revoked: Set<Permission> = []

  init(capabilities: [any Capability]) { self.capabilities = capabilities }

  /// Reads every status. A test under way whose permission no longer reads as granted is
  /// cancelled, which stops its session, and it is marked as revoked, so it ends as not tested even
  /// when its task had already finished with another result that `test` has not yet shown.
  func refresh() {
    for capability in capabilities {
      let state = capability.status()
      states[capability.permission] = state
      guard state != .granted, testing.contains(capability.permission) else { continue }
      revoked.insert(capability.permission)
      running[capability.permission]?.cancel()
    }
  }

  func test(_ capability: any Capability) async {
    let permission = capability.permission
    guard testing.insert(permission).inserted else { return }
    let task = Task { await capability.test() }
    running[permission] = task
    let result = await task.value
    results[permission] = revoked.remove(permission) == nil ? result : .notTested
    running[permission] = nil
    testing.remove(permission)
  }
}
