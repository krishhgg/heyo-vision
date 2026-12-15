import AppKit
import Core

/// Starts the menu-bar app, or the launch mode that the first argument names.
@main
enum Main {
  @MainActor static func main() {
    switch LaunchMode(arguments: Array(CommandLine.arguments.dropFirst())) {
    case .menuBar:
      MenuBarApp.main()
    case .verify(let evidence, let fixture, let screenLock):
      runWithoutWindows {
        await verify(writingTo: evidence, fixture: fixture, screenLock: screenLock)
      }
    case .evaluate(let options):
      exit(evaluate(options))
    case nil:
      let usage = """
        usage: --verify EVIDENCE [--fixture STEP|broken] [--screen-lock]
               --evaluate EVIDENCE --hosts FILE --step STEP [--no-camera]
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
