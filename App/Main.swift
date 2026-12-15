import AppKit
import Core

/// Starts the menu-bar app, or the launch mode that the first argument names.
@main
enum Main {
  @MainActor static func main() {
    switch LaunchMode(arguments: Array(CommandLine.arguments.dropFirst())) {
    case .menuBar:
      MenuBarApp.main()
    case .verify(let evidence, let run, let fixture, let screenLock):
      guard let path = localPath(evidence, in: .verify) else {
        FileHandle.standardError.write(Data("evidence must lie beneath .local/verify/\n".utf8))
        exit(2)
      }
      runWithoutWindows {
        await verify(writingTo: path, run: run, fixture: fixture, screenLock: screenLock)
      }
    case .evaluate(let options):
      exit(evaluate(options))
    case nil:
      let usage = """
        usage: --verify EVIDENCE --run ID [--fixture STEP|broken|silent] [--screen-lock]
               --evaluate EVIDENCE --hosts FILE --run ID --step STEP [--no-camera]
                 [--commit ID] [--cdhash HASH] [--signature TEAM]

        """
      FileHandle.standardError.write(Data(usage.utf8))
      exit(2)
    }
  }
}

/// The four system capabilities. Fixture mode replaces every one of them.
func systemCapabilities() -> [any Capability] {
  [CameraCapability(), ScreenCapability(), AccessibilityCapability(), InputMonitoringCapability()]
}

/// Runs `work` in the app's event loop, with no window or menu-bar item, and quits with the
/// status it returns.
@MainActor private func runWithoutWindows(_ work: @escaping @MainActor () async -> Int32) -> Never {
  let app = NSApplication.shared
  Task { exit(await work()) }
  app.run()
  exit(0)
}
