/// How the app was started, read from the arguments that `open --args` passes.
public enum LaunchMode: Equatable, Sendable {
  /// The menu-bar app. Arguments that do not start with a mode name, such as the ones Xcode
  /// adds, are ignored.
  case menuBar
  /// Reads the four permissions, tests each granted capability, writes the evidence and quits.
  case verify(evidence: String, fixture: Fixture?, screenLock: Bool)
  /// Adds what the script observed to the evidence, prints the verdict and exits with its code.
  case evaluate(EvaluateOptions)

  /// Returns nil when the arguments start with a mode name but do not fit that mode.
  public init?(arguments: [String]) {
    switch arguments.first {
    case "--verify":
      guard
        let options = Options(
          arguments, values: ["--verify", "--fixture"], flags: ["--screen-lock"]),
        let evidence = options["--verify"]
      else { return nil }
      var fixture: Fixture?
      if let name = options["--fixture"] {
        guard let named = Fixture(name) else { return nil }
        fixture = named
      }
      self = .verify(evidence: evidence, fixture: fixture, screenLock: options.has("--screen-lock"))
    case "--evaluate":
      let values: Set = ["--evaluate", "--hosts", "--step", "--commit", "--cdhash", "--signature"]
      guard let options = Options(arguments, values: values, flags: ["--no-camera"]),
        let evidence = options["--evaluate"], let hosts = options["--hosts"],
        let step = options["--step"].flatMap(VerifyStep.init(rawValue:))
      else { return nil }
      self = .evaluate(
        EvaluateOptions(
          evidence: evidence, hosts: hosts, step: step, noCamera: options.has("--no-camera"),
          commit: options["--commit"], cdhash: options["--cdhash"],
          signature: options["--signature"]))
    default:
      self = .menuBar
    }
  }
}

public struct EvaluateOptions: Equatable, Sendable {
  public var evidence: String
  /// A file with one observed address per line.
  public var hosts: String
  public var step: VerifyStep
  public var noCamera: Bool
  public var commit: String?
  public var cdhash: String?
  public var signature: String?
}

/// `--name value` pairs and bare `--name` flags, each named at most once.
private struct Options {
  private var found: [String: String] = [:]

  init?(_ arguments: [String], values: Set<String>, flags: Set<String>) {
    var rest = arguments[...]
    while let name = rest.popFirst() {
      guard found[name] == nil else { return nil }
      if flags.contains(name) {
        found[name] = ""
      } else if values.contains(name), let value = rest.popFirst() {
        found[name] = value
      } else {
        return nil
      }
    }
  }

  subscript(name: String) -> String? { found[name] }
  func has(_ name: String) -> Bool { found[name] != nil }
}
