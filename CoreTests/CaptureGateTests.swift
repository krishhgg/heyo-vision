import Foundation
import Testing

@testable import Core

let editor = "com.example.editor"

extension FocusedElement {
  /// An element owned by the editor, made without the checks in `reading`, so that a test can
  /// also make a malformed one.
  init(role: String, subrole: String?) { self.init(role: role, subrole: subrole, owner: editor) }
}

/// Conditions under which every stream may record.
func clearConditions() -> CaptureConditions {
  CaptureConditions(
    frontmostApp: .known(editor), exclusions: .known(ExclusionList()), secureInput: .known(false),
    focusedElement: .known(FocusedElement(role: "AXTextArea", subrole: nil)),
    screenLocked: .known(false),
    streams: Dictionary(uniqueKeysWithValues: CaptureStream.allCases.map { ($0, .available) }))
}

/// Clear conditions with one change.
func conditions(_ change: (inout CaptureConditions) -> Void) -> CaptureConditions {
  var conditions = clearConditions()
  change(&conditions)
  return conditions
}

let passwordField = FocusedElement(role: "AXTextField", subrole: "AXSecureTextField")

/// The default exclusions plus entries that are known to be well formed.
func exclusions(adding entries: [String]) -> ExclusionList {
  guard case .known(let list) = ExclusionList.adding(entries) else {
    preconditionFailure("the entries are not well formed")
  }
  return list
}

func everyStream(_ reason: CaptureGap.Reason) -> [CaptureStream: CaptureGap.Reason] {
  Dictionary(uniqueKeysWithValues: CaptureStream.allCases.map { ($0, reason) })
}

struct CaptureGateTests {
  @Test func clearConditionsAllowEveryStream() {
    let decision = CaptureGate.decide(clearConditions())
    #expect(decision.allowsAll)
    #expect(decision.shared == nil)
    #expect(CaptureStream.allCases.allSatisfy(decision.allows))
  }

  // The four stops of capture rule 5, then sleep and a locked screen.
  @Test(arguments: [
    (conditions { $0.frontmostApp = .known("com.apple.Passwords") }, CaptureGap.Reason.excludedApp),
    (conditions { $0.secureInput = .known(true) }, .secureInput),
    (conditions { $0.focusedElement = .known(passwordField) }, .secureTextField),
    (conditions { $0.paused = true }, .userPaused),
    (conditions { $0.asleep = true }, .sleep),
    (conditions { $0.screenLocked = .known(true) }, .screenLocked),
  ])
  func sharedStopsStopEveryStream(_ conditions: CaptureConditions, reason: CaptureGap.Reason) {
    let decision = CaptureGate.decide(conditions)
    #expect(decision.shared == reason)
    #expect(decision.stops == everyStream(reason))
  }

  @Test(arguments: [
    (conditions { $0.frontmostApp = .unreadable }, CaptureGap.Reason.captureFault),
    (conditions { $0.frontmostApp = .known("") }, .captureFault),
    (conditions { $0.frontmostApp = .known(" \t\n") }, .captureFault),
    (conditions { $0.frontmostApp = .known(" com.apple.Passwords ") }, .captureFault),
    (conditions { $0.frontmostApp = .known("com.example.editor\n") }, .captureFault),
    (conditions { $0.frontmostApp = .known("\tcom.example.editor") }, .captureFault),
    (conditions { $0.frontmostApp = .known("com.apple.Pass\nwords") }, .captureFault),
    (conditions { $0.frontmostApp = .known("com.apple.Pass\0words") }, .captureFault),
    (conditions { $0.frontmostApp = .known("com.apple.Pass words") }, .captureFault),
    (conditions { $0.frontmostApp = .known("com.apple.Pass\u{200B}words") }, .captureFault),
    (conditions { $0.frontmostApp = .known("com.\u{0430}pple.Passwords") }, .captureFault),
    (conditions { $0.exclusions = .unreadable }, .captureFault),
    (conditions { $0.exclusions = .unconfirmed }, .unconfirmed),
    (conditions { $0.frontmostApp = .permissionMissing }, .permissionMissing),
    (conditions { $0.frontmostApp = .unconfirmed }, .unconfirmed),
    (conditions { $0.secureInput = .unreadable }, .captureFault),
    (conditions { $0.secureInput = .unconfirmed }, .unconfirmed),
    (conditions { $0.focusedElement = .permissionMissing }, .permissionMissing),
    (conditions { $0.focusedElement = .unreadable }, .captureFault),
    (conditions { $0.focusedElement = .unconfirmed }, .unconfirmed),
    (conditions { $0.screenLocked = .unreadable }, .captureFault),
    (conditions { $0.screenLocked = .unconfirmed }, .unconfirmed),
    (CaptureConditions(), .unconfirmed),
  ])
  func anUnreadConditionStopsEveryStream(_ conditions: CaptureConditions, reason: CaptureGap.Reason)
  {
    let decision = CaptureGate.decide(conditions)
    #expect(decision.shared == reason)
    #expect(decision.stops == everyStream(reason))
  }

  // The gate checks an element again, so one made without `reading` cannot let capture through.
  // The properties are constants, so an element cannot change after it is checked.
  @Test(arguments: [
    FocusedElement(role: "", subrole: nil), FocusedElement(role: " ", subrole: nil),
    FocusedElement(role: " AXTextField", subrole: nil),
    FocusedElement(role: "AXTextField", subrole: ""),
    FocusedElement(role: "AXTextField", subrole: " "),
    FocusedElement(role: "AXTextField", subrole: "AXSecureTextField\n"),
    FocusedElement(role: "AXTextField", subrole: nil, owner: ""),
    FocusedElement(role: "AXTextField", subrole: nil, owner: " com.example.editor"),
    FocusedElement(role: "AXTe\0xtField", subrole: nil),
    FocusedElement(role: "AXText Field", subrole: nil),
    FocusedElement(role: "AXTextField", subrole: "AXSecure\nTextField"),
    FocusedElement(role: "AXTextField", subrole: "AXSecure\u{200B}TextField"),
    FocusedElement(role: "AXTextField", subrole: nil, owner: "com.apple.Pass\0words"),
    FocusedElement(role: "AXTextField", subrole: nil, owner: "com.\u{0430}pple.Passwords"),
    FocusedElement(role: nil, subrole: nil, owner: editor),
    FocusedElement(role: "AXTextField", subrole: nil, owner: nil),
    FocusedElement(role: "AXTextField", subrole: nil, owner: editor, subroleWasRead: false),
  ])
  func aMalformedElementStopsEveryStreamWhoeverMadeIt(_ element: FocusedElement) {
    let decision = CaptureGate.decide(conditions { $0.focusedElement = .known(element) })
    #expect(decision.stops == everyStream(.captureFault))
  }

  // One failed part of the element read does not hide what the other parts show, so the gap log
  // names the privacy stop and not a fault.
  @Test(arguments: [
    (
      FocusedElement(role: "AXTextField", subrole: "AXSecureTextField", owner: nil),
      CaptureGap.Reason.secureTextField
    ),
    (FocusedElement(role: nil, subrole: "AXSecureTextField", owner: editor), .secureTextField),
    (
      FocusedElement(role: "AXSecureTextField", subrole: nil, owner: nil, subroleWasRead: false),
      .secureTextField
    ),
    (
      FocusedElement(role: "AXText\nField", subrole: "AXSecureTextField", owner: editor),
      .secureTextField
    ),
    (
      FocusedElement(
        role: "AXTextField", subrole: nil, owner: "com.apple.Passwords", subroleWasRead: false),
      .excludedApp
    ),
    (FocusedElement(role: nil, subrole: nil, owner: "com.bitwarden.desktop.helper"), .excludedApp),
    (FocusedElement(role: "AXTextField", subrole: " ", owner: "com.apple.Passwords"), .excludedApp),
  ])
  func anIncompleteElementStillReportsWhatItShows(
    _ element: FocusedElement, reason: CaptureGap.Reason
  ) {
    let decision = CaptureGate.decide(conditions { $0.focusedElement = .known(element) })
    #expect(decision.stops == everyStream(reason))
  }

  // `AXUnknown` is what an element answers when it declares no role or no subrole. It is a
  // well-formed answer that names no secure text field, like any other role.
  @Test func anElementThatDeclaresNoRoleIsNotASecureField() {
    for element in [
      FocusedElement(role: "AXUnknown", subrole: nil),
      FocusedElement(role: "AXTextField", subrole: "AXUnknown"),
    ] {
      #expect(CaptureGate.decide(conditions { $0.focusedElement = .known(element) }).allowsAll)
    }
  }

  // A floating panel of an excluded app has focus while another app is frontmost.
  @Test(arguments: [
    "com.1password.1password", "com.bitwarden.desktop.helper", "COM.APPLE.PASSWORDS",
    "com.example.vault",
  ])
  func anExcludedOwnerOfTheFocusedElementStopsEveryStream(_ owner: String) {
    let decision = CaptureGate.decide(
      conditions {
        $0.exclusions = ExclusionList.adding(["com.example.vault"])
        $0.focusedElement = .known(FocusedElement(role: "AXTextField", subrole: nil, owner: owner))
      })
    #expect(decision.stops == everyStream(.excludedApp))
  }

  // The user's own entries cannot be read, but the defaults still apply.
  @Test func theDefaultExclusionsApplyWhenTheUsersCannotBeRead() {
    let decision = CaptureGate.decide(
      conditions {
        $0.exclusions = .unreadable
        $0.frontmostApp = .known("com.apple.Passwords")
      })
    #expect(decision.stops == everyStream(.excludedApp))
  }

  @Test func noFocusedElementIsKnownAndNotAStop() {
    #expect(CaptureGate.decide(conditions { $0.focusedElement = .known(nil) }).allowsAll)
  }

  @Test func streamStopsStopOnlyTheirStream() {
    let decision = CaptureGate.decide(
      conditions {
        $0.streams[.gaze] = .cameraInUse
        $0.streams[.screen] = .permissionMissing
        $0.streams[.input] = .faulted
      })
    #expect(decision.shared == nil)
    #expect(
      decision.stops == [.gaze: .cameraInUse, .screen: .permissionMissing, .input: .captureFault])
    #expect(decision.allows(.focusedElement))
  }

  @Test func aStreamWithNoAvailabilityStopsAsUnconfirmed() {
    let decision = CaptureGate.decide(conditions { $0.streams[.screen] = nil })
    #expect(decision.stops == [.screen: .unconfirmed])
  }

  @Test(arguments: [
    (FocusedElement(role: "AXTextField", subrole: "AXSecureTextField"), true),
    (FocusedElement(role: "AXGroup", subrole: "AXSecureTextField"), true),
    (FocusedElement(role: "AXSecureTextField", subrole: nil), true),
    (FocusedElement(role: "AXTextField", subrole: nil), false),
    (FocusedElement(role: "AXTextField", subrole: "AXSearchField"), false),
  ])
  func findsASecureTextFieldByRoleAndSubrole(_ element: FocusedElement, secure: Bool) {
    let decision = CaptureGate.decide(conditions { $0.focusedElement = .known(element) })
    #expect(decision.shared == (secure ? .secureTextField : nil))
  }

  // Each step removes the stop reported before it, so the next one in the order shows.
  @Test func reportsTheFirstStopInTheFixedOrder() {
    var current = conditions {
      $0.paused = true
      $0.asleep = true
      $0.screenLocked = .known(true)
      $0.frontmostApp = .known("com.apple.keychainaccess")
      $0.focusedElement = .known(passwordField)
      $0.secureInput = .known(true)
      $0.streams[.gaze] = .cameraInUse
    }
    let steps: [(CaptureGap.Reason?, (inout CaptureConditions) -> Void)] = [
      (.userPaused, { $0.paused = false }),
      (.sleep, { $0.asleep = false }),
      (.screenLocked, { $0.screenLocked = .unconfirmed }),
      (.excludedApp, { $0.frontmostApp = .known("com.example.editor") }),
      (.secureTextField, { $0.focusedElement = .permissionMissing }),
      (.secureInput, { $0.secureInput = .unreadable }),
      (.permissionMissing, { $0.focusedElement = .known(nil) }),
      (.captureFault, { $0.secureInput = .known(false) }),
      (.unconfirmed, { $0.screenLocked = .known(false) }),
      (nil, { _ in }),
    ]
    for (expected, removeIt) in steps {
      let decision = CaptureGate.decide(current)
      #expect(decision.shared == expected)
      #expect(decision.stops[.gaze] == expected ?? .cameraInUse)
      #expect(decision.stops[.input] == expected)
      removeIt(&current)
    }
  }

  @Test func aKnownStopOutranksAnUnreadCondition() {
    let excluded = conditions {
      $0.frontmostApp = .known("com.apple.Passwords")
      $0.focusedElement = .unreadable
    }
    #expect(CaptureGate.decide(excluded).shared == .excludedApp)
    let secureField = conditions {
      $0.focusedElement = .known(passwordField)
      $0.frontmostApp = .permissionMissing
    }
    #expect(CaptureGate.decide(secureField).shared == .secureTextField)
  }

  // A read that failed is a fault, which outranks a reading that is only out of date.
  @Test func aFailedReadOutranksAMissingOne() {
    let both = conditions {
      $0.focusedElement = .unconfirmed
      $0.screenLocked = .unreadable
    }
    #expect(CaptureGate.decide(both).shared == .captureFault)
  }

  @Test func aUserExclusionStopsEveryStream() {
    let decision = CaptureGate.decide(
      conditions {
        $0.frontmostApp = .known("com.example.Vault")
        $0.exclusions = ExclusionList.adding(["com.example.vault"])
      })
    #expect(decision.stops == everyStream(.excludedApp))
  }

  // An entry that is not a well-formed name could never match the app the user meant, so the
  // gate stops instead of running without that exclusion.
  @Test(arguments: ["com.example.va\0ult", "com.example.va ult", "com.ex\u{0430}mple.vault"])
  func aMalformedUserExclusionStopsEveryStream(_ entry: String) {
    let saved = ExclusionList.adding(["com.example.other", entry])
    #expect(saved == .unreadable)
    let decision = CaptureGate.decide(
      conditions {
        $0.frontmostApp = .known("com.example.vault")
        $0.exclusions = saved
      })
    #expect(decision.stops == everyStream(.captureFault))
  }

  // Only gaze uses the camera, so the camera reason never reaches another stream's gaps.
  @Test func theCameraReasonIsReportedOnlyForGaze() {
    let decision = CaptureGate.decide(
      conditions {
        $0.streams[.gaze] = .cameraInUse
        $0.streams[.input] = .cameraInUse
      })
    #expect(decision.stops == [.gaze: .cameraInUse, .input: .captureFault])
  }
}

struct WellFormedNameTests {
  @Test(arguments: [
    "com.apple.Passwords", "be.kyuran.kypass-mac", "org.example.my_app", "AXTextField", "a", "7",
  ])
  func acceptsLettersDigitsPeriodsHyphensAndUnderscores(_ name: String) {
    #expect(name.isWellFormedName)
  }

  @Test(arguments: [
    "", " ", "a b", " a", "a ", "a\n", "a\tb", "a\0b", "a\u{200B}b", "a\u{00A0}b", "\u{0430}",
    "caf\u{00E9}", "a/b", "a:b", "a,b",
  ])
  func refusesEverythingElse(_ name: String) {
    #expect(!name.isWellFormedName)
  }
}

struct FocusedElementReadingTests {
  @Test func aRoleWithAnAbsentSubroleIsKnown() {
    let reading = FocusedElement.reading(
      role: .string("AXTextField"), subrole: .absent, owner: editor)
    #expect(reading == .known(FocusedElement(role: "AXTextField", subrole: nil)))
  }

  @Test func aRoleAndASubroleAreKnown() {
    let reading = FocusedElement.reading(
      role: .string("AXTextField"), subrole: .string("AXSecureTextField"), owner: editor)
    #expect(reading == .known(passwordField))
    #expect(
      CaptureGate.decide(conditions { $0.focusedElement = reading }).shared == .secureTextField)
  }

  // Every element has a role, so a missing, blank or wrongly typed one is malformed. So is a
  // subrole that is present but not a usable string. The element is then incomplete.
  @Test(arguments: [
    (AttributeRead.absent, AttributeRead.absent),
    (.notAString, .absent),
    (.string(""), .absent),
    (.string("  \n"), .absent),
    (.failed, .absent),
    (.string("AXTextField"), .notAString),
    (.string("AXTextField"), .string("")),
    (.string("AXTextField"), .string(" ")),
    (.string("AXTextField"), .failed),
    (.string(" AXTextField"), .absent),
    (.string("AXTextField"), .string("AXSecureTextField\n")),
    (.string("AXTe\0xtField"), .absent),
    (.string("AXTextField"), .string("AXSecure\nTextField")),
  ])
  func aMalformedReadingIsAFault(role: AttributeRead, subrole: AttributeRead) {
    let reading = FocusedElement.reading(role: role, subrole: subrole, owner: editor)
    guard case .known(let element?) = reading else {
      Issue.record("the reading holds no element")
      return
    }
    #expect(!element.isComplete)
    let decision = CaptureGate.decide(conditions { $0.focusedElement = reading })
    #expect(decision.stops == everyStream(.captureFault))
  }

  @Test(arguments: [
    nil, "", " ", "com.example.editor ", "com.apple.Pass\0words", "com.example.edi tor",
  ])
  func anOwnerThatIsMissingOrMalformedIsAFault(_ owner: String?) {
    let reading = FocusedElement.reading(
      role: .string("AXTextField"), subrole: .absent, owner: owner)
    let decision = CaptureGate.decide(conditions { $0.focusedElement = reading })
    #expect(decision.stops == everyStream(.captureFault))
  }

  // What the reads did return is kept, so a failed read beside it cannot hide a privacy stop.
  @Test func aFailedReadBesideAKnownStopReportsTheKnownStop() {
    let secure = FocusedElement.reading(
      role: .string("AXTextField"), subrole: .string("AXSecureTextField"), owner: nil)
    #expect(
      CaptureGate.decide(conditions { $0.focusedElement = secure }).shared == .secureTextField)
    let roleFailed = FocusedElement.reading(
      role: .failed, subrole: .string("AXSecureTextField"), owner: editor)
    #expect(
      CaptureGate.decide(conditions { $0.focusedElement = roleFailed }).shared == .secureTextField)
    let excluded = FocusedElement.reading(
      role: .string("AXTextField"), subrole: .failed, owner: "com.apple.Passwords")
    #expect(CaptureGate.decide(conditions { $0.focusedElement = excluded }).shared == .excludedApp)
  }

  @Test func theOwnerIsKeptWithTheElement() {
    let reading = FocusedElement.reading(
      role: .string("AXTextField"), subrole: .absent, owner: "com.example.browser")
    #expect(
      reading
        == .known(FocusedElement(role: "AXTextField", subrole: nil, owner: "com.example.browser")))
  }

  @Test func missingAccessibilityOnEitherReadIsAMissingPermission() {
    let reads = [
      FocusedElement.reading(role: .permissionMissing, subrole: .absent, owner: editor),
      FocusedElement.reading(
        role: .string("AXTextField"), subrole: .permissionMissing, owner: editor),
      FocusedElement.reading(role: .permissionMissing, subrole: .permissionMissing, owner: nil),
    ]
    for read in reads {
      #expect(
        CaptureGate.decide(conditions { $0.focusedElement = read }).shared == .permissionMissing
      )
    }
  }

  @Test(arguments: [Reading<Bool>.known(false), .known(true)])
  func missingAccessibilityBesideAKnownStopReportsTheKnownStop(secureInput: Reading<Bool>) {
    let secure: [Reading<FocusedElement?>] = [
      FocusedElement.reading(
        role: .permissionMissing, subrole: .string("AXSecureTextField"), owner: editor),
      FocusedElement.reading(
        role: .string("AXSecureTextField"), subrole: .permissionMissing, owner: editor),
    ]
    let excluded: [Reading<FocusedElement?>] = [
      FocusedElement.reading(
        role: .permissionMissing, subrole: .absent, owner: "com.apple.Passwords"),
      FocusedElement.reading(
        role: .permissionMissing, subrole: .permissionMissing, owner: "com.apple.Passwords"),
    ]
    for read in secure {
      let decision = CaptureGate.decide(
        conditions {
          $0.focusedElement = read
          $0.secureInput = secureInput
        })
      #expect(decision.shared == .secureTextField)
    }
    for read in excluded {
      let decision = CaptureGate.decide(
        conditions {
          $0.focusedElement = read
          $0.secureInput = secureInput
        })
      #expect(decision.shared == .excludedApp)
    }
  }
}

struct ExclusionListTests {
  private let list = ExclusionList()

  @Test func coversTheAppleAppsTheRulesName() {
    #expect(list.excludes("com.apple.Passwords"))
    #expect(list.excludes("com.apple.keychainaccess"))
    #expect(list.excludes("com.apple.notificationcenterui"))
    #expect(!list.excludes("com.apple.Safari"))
    #expect(!list.excludes("com.apple"))
  }

  @Test func ignoresCase() {
    #expect(list.excludes("COM.APPLE.PASSWORDS"))
    #expect(list.excludes("com.1Password.1Password"))
  }

  @Test func coversHelperProcessesOfAnExcludedApp() {
    #expect(list.excludes("com.apple.Passwords.MenuBarExtra"))
    #expect(list.excludes("com.bitwarden.desktop.helper"))
    #expect(list.excludes("com.bitwarden.desktop.helper.renderer"))
  }

  @Test func matchesOnlyWholeParts() {
    let custom = exclusions(adding: ["com.example.app"])
    #expect(custom.excludes("com.example.app"))
    #expect(custom.excludes("com.example.app.helper"))
    #expect(!custom.excludes("com.example.application"))
    #expect(!custom.excludes("com.example"))
    #expect(!custom.excludes("org.com.example.app"))
  }

  @Test func trimsUserEntriesAndIgnoresBlankOnes() {
    let custom = exclusions(adding: ["  com.example.app\n", "", "   "])
    #expect(custom.excludes("com.example.app"))
    #expect(!custom.excludes(""))
    #expect(!custom.excludes("com.example.other"))
  }

  @Test func coversEveryStrongboxEdition() {
    #expect(list.excludes("com.markmcguill.strongbox"))
    #expect(list.excludes("com.markmcguill.strongbox.mac"))
    #expect(list.excludes("com.markmcguill.strongbox.pro"))
  }

  @Test(arguments: [
    "app.bramble.desktop", "net.antelle.keeweb", "app.elpass.macos", "com.artemchep.keyguard",
    "pw.buttercup.desktop", "com.jumpcloud.pwm.desktop.live", "org.qtpass", "app.rowel.desktop",
    "com.dswiss.securesafe.sync",
  ])
  func coversTheOtherPasswordManagers(_ id: String) {
    #expect(list.excludes(id))
  }

  @Test(arguments: [
    "com.keepassium.ios", "com.keepassium.intune", "app.padloc", "org.keepassx.keepassx",
    "password.gorilla", "com.agilebits.onepassword4", "com.agilebits.onepassword-osx",
    "com.callpod.keepermac.lite", "com.mseven.msecuremac",
    "com.nordpass.safari.app.password.manager", "com.app77.pwsafemac", "com.ascendo.DataVaultMac",
    "com.onekeepass", "design.codeux.authpass", "com.iliumsoft.eWallet.mac", "be.kyuran.kypass-mac",
  ])
  func eachLaterPasswordManagerStopsEveryStream(_ id: String) {
    #expect(list.excludes(id))
    let frontmost = CaptureGate.decide(conditions { $0.frontmostApp = .known(id) })
    #expect(frontmost.stops == everyStream(.excludedApp))
    let owner = CaptureGate.decide(
      conditions {
        $0.focusedElement = .known(FocusedElement(role: "AXTextField", subrole: nil, owner: id))
      })
    #expect(owner.stops == everyStream(.excludedApp))
  }

  // Every default must be a name the gate can compare, or `adding` would refuse it.
  @Test func everyDefaultIsAWellFormedName() {
    let malformed = ExclusionList.defaults.filter { !$0.isWellFormedName }
    #expect(malformed.isEmpty)
  }

  @Test func defaultsAreDistinctWhateverTheirCase() {
    let lowered = ExclusionList.defaults.map { $0.lowercased() }
    #expect(Set(lowered).count == lowered.count)
  }

  // `UserDefaults.stringArray(forKey:)` returns nil for each invalid value here, which the app
  // once read as no entries at all.
  @Test func savedExclusionsCountOnlyAsAListOfStrings() {
    let notes = "com.example.notes"
    #expect(ExclusionList.savedEntries(nil) == .known([]))
    #expect(ExclusionList.savedEntries([String]()) == .known([]))
    #expect(ExclusionList.savedEntries([notes]) == .known([notes]))
    #expect(ExclusionList.savedEntries(NSArray(array: [notes])) == .known([notes]))
    let invalid: [Any] = [notes, NSArray(array: [notes, 1]), 1, [notes: notes], Data(), true]
    for value in invalid { #expect(ExclusionList.savedEntries(value) == .unreadable) }
  }
}
