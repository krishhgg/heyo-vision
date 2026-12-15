import Core
import Observation
import SwiftUI

/// The state the permission screen shows: each permission's status in this process and the
/// result of its last capability test.
@MainActor @Observable final class PermissionModel {
  let capabilities: [any Capability]
  private(set) var states: [Permission: PermissionState] = [:]
  private(set) var results: [Permission: CapabilityResult] = [:]
  private(set) var testing: Set<Permission> = []

  init(capabilities: [any Capability]) { self.capabilities = capabilities }

  func refresh() {
    for capability in capabilities { states[capability.permission] = capability.status() }
  }

  func test(_ capability: any Capability) async {
    testing.insert(capability.permission)
    results[capability.permission] = await capability.test()
    testing.remove(capability.permission)
  }
}

struct PermissionScreen: View {
  let model: PermissionModel

  var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      ForEach(model.capabilities, id: \.permission) { capability in
        row(capability)
      }
      Divider()
      Text(
        """
        What stays visible: everything in an app you have not excluded, including a private \
        browser window and a web page that shows a password in plain text. The app cannot \
        tell these apart from other pages.
        """)
      Text(
        """
        Capture stops while an excluded app, such as a password manager, is in front, while a \
        password field has focus, and while secure input is on.
        """)
    }
    .padding(20)
    .frame(width: 520)
    .fixedSize(horizontal: false, vertical: true)
    .task {
      while !Task.isCancelled {
        model.refresh()
        try? await Task.sleep(for: .seconds(1))
      }
    }
  }

  private func row(_ capability: any Capability) -> some View {
    let permission = capability.permission
    let state = model.states[permission] ?? .unknown
    return VStack(alignment: .leading, spacing: 4) {
      HStack {
        Text(permission.title).font(.headline)
        Text(state.title).foregroundStyle(state == .granted ? .green : .secondary)
        Spacer()
        if state == .granted {
          Button("Test") { Task { await model.test(capability) } }
            .disabled(model.testing.contains(permission))
        } else {
          Button(state == .notAsked ? "Ask macOS" : "Open System Settings") {
            capability.ask(current: state)
          }
        }
      }
      Text(permission.purpose).foregroundStyle(.secondary)
      if let result = model.results[permission] { Text(result.title).font(.caption) }
    }
  }
}

extension Permission {
  var title: String {
    switch self {
    case .camera: "Camera"
    case .screenRecording: "Screen Recording"
    case .accessibility: "Accessibility"
    case .inputMonitoring: "Input Monitoring"
    }
  }

  var purpose: String {
    switch self {
    case .camera:
      "Estimates where you look from camera frames, which stay in memory and are never saved or sent."
    case .screenRecording:
      "Reads the screen of the apps you have not excluded, so a question can include what you are working on."
    case .accessibility:
      "Reads the role of the focused element, such as text field or password field, and never its text or label."
    case .inputMonitoring:
      "Reads cursor movement, clicks, scrolling and key categories such as undo, never the characters you type."
    }
  }
}

extension PermissionState {
  var title: String {
    switch self {
    case .granted: "Granted"
    case .denied: "Not granted"
    case .notAsked: "Not asked yet"
    case .unknown: "Unknown"
    }
  }
}

extension CapabilityResult {
  var title: String {
    switch outcome {
    case .works: "Test passed."
    case .notTested: "Not tested, because the permission is not granted."
    case .unavailable: "Not tested, because this Mac has no such device."
    case .failed:
      "Test failed: \(failure?.rawValue ?? "unknown")" + (code.map { ", code \($0)." } ?? ".")
    }
  }
}
