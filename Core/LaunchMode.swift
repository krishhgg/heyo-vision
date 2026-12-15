/// How the app was started, read from the arguments that `open --args` passes.
public enum LaunchMode: Equatable, Sendable {
  /// The menu-bar app. Arguments that do not start with a mode name, such as the ones Xcode
  /// adds, are ignored.
  case menuBar
  /// Reads the four permissions, tests each granted capability, writes the evidence with the
  /// script's run identifier and quits.
  case verify(evidence: String, run: String, fixture: Fixture?, screenLock: Bool)
  /// Adds what the script observed to the evidence, prints the verdict and exits with its code.
  case evaluate(EvaluateOptions)
  /// Measures timing and delivery and appends each sample to the log until it is stopped. A probe
  /// started again after it quit skips straight to watching the capabilities.
  case probe(log: String, watchOnly: Bool)
  /// Appends one of the person's step marks to the probe log, on the probe's clocks. A confirmed
  /// mark says that the person has finished the change the step asked for.
  case mark(log: String, name: String, confirmed: Bool)
  /// Prints the summary of a probe log.
  case summarize(log: String)

  /// Returns nil when the arguments start with a mode name but do not fit that mode.
  public init?(arguments: [String]) {
    switch arguments.first {
    case "--verify":
      guard
        let options = Options(
          arguments, values: ["--verify", "--run", "--fixture"], flags: ["--screen-lock"]),
        let evidence = options["--verify"], let run = options["--run"],
        Evidence.isRunIdentifier(run)
      else { return nil }
      var fixture: Fixture?
      if let name = options["--fixture"] {
        guard let named = Fixture(name) else { return nil }
        fixture = named
      }
      self = .verify(
        evidence: evidence, run: run, fixture: fixture, screenLock: options.has("--screen-lock"))
    case "--evaluate":
      let values: Set = [
        "--evaluate", "--hosts", "--run", "--step", "--commit", "--cdhash", "--signature",
      ]
      guard let options = Options(arguments, values: values, flags: ["--no-camera"]),
        let evidence = options["--evaluate"], let hosts = options["--hosts"],
        let run = options["--run"], Evidence.isRunIdentifier(run),
        let step = options["--step"].flatMap(VerifyStep.init(rawValue:))
      else { return nil }
      self = .evaluate(
        EvaluateOptions(
          evidence: evidence, hosts: hosts, run: run, step: step,
          noCamera: options.has("--no-camera"),
          commit: options["--commit"], cdhash: options["--cdhash"],
          signature: options["--signature"]))
    case "--probe":
      guard let options = Options(arguments, values: ["--probe"], flags: ["--watch-only"]),
        let log = options["--probe"]
      else { return nil }
      self = .probe(log: log, watchOnly: options.has("--watch-only"))
    case "--mark":
      // A name is one word, so that it cannot break a log line, and not the repair word, which
      // marks a line as unfinished.
      guard
        let options = Options(arguments, values: ["--mark", "--name"], flags: ["--confirmed"]),
        let log = options["--mark"], let name = options["--name"], !name.isEmpty,
        name != ProbeLine.repair,
        name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
      else { return nil }
      self = .mark(log: log, name: name, confirmed: options.has("--confirmed"))
    case "--summarize":
      guard let options = Options(arguments, values: ["--summarize"], flags: []),
        let log = options["--summarize"]
      else { return nil }
      self = .summarize(log: log)
    default:
      self = .menuBar
    }
  }
}

public struct EvaluateOptions: Equatable, Sendable {
  public var evidence: String
  /// A file with one observed address per line.
  public var hosts: String
  /// The identifier of the run the script started, which the evidence must name.
  public var run: String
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
