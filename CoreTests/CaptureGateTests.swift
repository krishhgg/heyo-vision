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
  ])
  func aMalformedElementStopsEveryStreamWhoeverMadeIt(_ element: FocusedElement) {
    let decision = CaptureGate.decide(conditions { $0.focusedElement = .known(element) })
    #expect(decision.stops == everyStream(.captureFault))
  }

  // A floating panel of an excluded app has focus while another app is frontmost.
  @Test(arguments: [
    "com.1password.1password", "com.bitwarden.desktop.helper", "COM.APPLE.PASSWORDS",
    "com.example.vault",
  ])
  func anExcludedOwnerOfTheFocusedElementStopsEveryStream(_ owner: String) {
    let decision = CaptureGate.decide(
      conditions {
        $0.exclusions = .known(ExclusionList(adding: ["com.example.vault"]))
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
        $0.exclusions = .known(ExclusionList(adding: ["com.example.vault"]))
      })
    #expect(decision.stops == everyStream(.excludedApp))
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
  // subrole that is present but not a usable string.
  @Test(arguments: [
    (AttributeRead.absent, AttributeRead.absent),
    (.absent, .string("AXSecureTextField")),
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
  ])
  func aMalformedReadingIsAFault(role: AttributeRead, subrole: AttributeRead) {
    let reading = FocusedElement.reading(role: role, subrole: subrole, owner: editor)
    #expect(reading == .unreadable)
    let decision = CaptureGate.decide(conditions { $0.focusedElement = reading })
    #expect(decision.stops == everyStream(.captureFault))
  }

  @Test(arguments: [nil, "", " ", "com.example.editor "])
  func anOwnerThatIsMissingOrMalformedIsAFault(_ owner: String?) {
    let reading = FocusedElement.reading(
      role: .string("AXTextField"), subrole: .absent, owner: owner)
    #expect(reading == .unreadable)
  }

  @Test func theOwnerIsKeptWithTheElement() {
    let reading = FocusedElement.reading(
      role: .string("AXTextField"), subrole: .absent, owner: "com.example.browser")
    #expect(
      reading
        == .known(FocusedElement(role: "AXTextField", subrole: nil, owner: "com.example.browser")))
  }

  @Test func missingAccessibilityOnEitherReadIsAMissingPermission() {
    #expect(
      FocusedElement.reading(role: .permissionMissing, subrole: .absent, owner: editor)
        == .permissionMissing)
    #expect(
      FocusedElement.reading(role: .string("AXTextField"), subrole: .permissionMissing, owner: nil)
        == .permissionMissing)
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
    let custom = ExclusionList(adding: ["com.example.app"])
    #expect(custom.excludes("com.example.app"))
    #expect(custom.excludes("com.example.app.helper"))
    #expect(!custom.excludes("com.example.application"))
    #expect(!custom.excludes("com.example"))
    #expect(!custom.excludes("org.com.example.app"))
  }

  @Test func trimsUserEntriesAndIgnoresBlankOnes() {
    let custom = ExclusionList(adding: ["  com.example.app\n", "", "   "])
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
  ])
  func eachLaterPasswordManagerStopsEveryStream(_ id: String) {
    #expect(list.excludes(id))
    let decision = CaptureGate.decide(conditions { $0.frontmostApp = .known(id) })
    #expect(decision.stops == everyStream(.excludedApp))
  }

  @Test func defaultsAreDistinctWhateverTheirCase() {
    let lowered = ExclusionList.defaults.map { $0.lowercased() }
    #expect(Set(lowered).count == lowered.count)
  }
}
