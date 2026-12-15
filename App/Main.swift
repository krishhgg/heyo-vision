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
      // The run makes its evidence file before anything else and only where nothing is, so an
      // earlier record at the path can never stand in for this run's.
      let file = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
      guard file >= 0 else {
        let reason =
          errno == EEXIST
          ? "a file is already at the evidence path" : "cannot make the evidence file"
        FileHandle.standardError.write(Data("\(reason)\n".utf8))
        exit(2)
      }
      let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
      runWithoutWindows {
        await verify(writingTo: handle, run: run, fixture: fixture, screenLock: screenLock)
      }
    case .evaluate(let options):
      exit(evaluate(options))
    case .probe(let path, let watchOnly):
      guard let log = ProbeLog(path: path) else { fail("cannot open the probe log at \(path)") }
      runWithoutWindows { await Probe(log: log).run(watchOnly: watchOnly) }
    case .mark(let path, let name):
      guard let log = ProbeLog(path: path) else { fail("cannot open the probe log at \(path)") }
      log.write("mark \(name)")
      exit(0)
    case .summarize(let path):
      guard let data = FileManager.default.contents(atPath: path) else {
        fail("cannot read the probe log at \(path)")
      }
      print(ProbeSummary(log: String(decoding: data, as: UTF8.self)).lines.joined(separator: "\n"))
      exit(0)
    case nil:
      fail(
        """
        usage: --verify EVIDENCE --run ID [--fixture STEP|broken|silent] [--screen-lock]
               --evaluate EVIDENCE --hosts FILE --run ID --step STEP [--no-camera]
                 [--commit ID] [--cdhash HASH] [--signature TEAM]
               --probe LOG [--watch-only]
               --mark LOG --name NAME
               --summarize LOG
        """)
    }
  }

  private static func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(2)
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
