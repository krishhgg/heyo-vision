import Foundation

/// The apps that stop every stream while one is frontmost or owns the focused element, by bundle
/// ID.
///
/// Matching ignores case. An app is also excluded when its bundle ID starts with an excluded ID
/// followed by a dot, so a password manager's helpers, such as `com.bitwarden.desktop.helper`,
/// are covered too.
public struct ExclusionList: Equatable, Sendable {
  /// Passwords, Keychain Access, Notification Center and common password managers.
  public static let defaults = [
    "com.apple.Passwords",
    "com.apple.keychainaccess",
    "com.apple.notificationcenterui",
    "com.1password.1password",  // 1Password 8
    "com.agilebits.onepassword7",  // 1Password 7
    "com.agilebits.onepassword4",  // 1Password 4
    "com.agilebits.onepassword-osx",  // An older 1Password release
    "com.bitwarden.desktop",
    "com.dashlane.Dashlane",
    "com.dashlane.dashlanephonefinal",
    "com.lastpass.lastpassmacdesktop",
    "com.lastpass.LastPass",
    "org.keepassxc.keepassxc",
    "org.keepassx.keepassxc",  // Older KeePassXC releases
    "org.keepassx.keepassx",  // KeePassX
    "com.keepassium.ios",  // KeePassium and KeePassium Pro
    "com.keepassium.intune",  // KeePassium for Intune
    "in.sinew.Enpass-Desktop",
    "com.keepersecurity.passwordmanager",
    "com.nordsec.nordpass",
    "me.proton.pass.electron",  // Proton Pass
    "com.SiberSystems.RoboForm",
    "com.sibersystems.RoboFormMac",
    "com.hicknhacksoftware.MacPass",
    "com.markmcguill.strongbox",  // Strongbox, with its .mac and .pro editions
    "com.outercorner.Secrets",
    "com.safeincloud.Safe-In-Cloud.OSX",
    "app.bramble.desktop",  // Bramble
    "net.antelle.keeweb",  // KeeWeb
    "app.elpass.macos",  // Elpass
    "com.artemchep.keyguard",  // Keyguard
    "pw.buttercup.desktop",  // Buttercup
    "com.jumpcloud.pwm.desktop.live",  // JumpCloud Password Manager
    "org.qtpass",  // QtPass
    "app.rowel.desktop",  // Rowel
    "com.dswiss.securesafe.sync",  // SecureSafe
    "app.padloc",  // Padloc
    "password.gorilla",  // Password Gorilla
  ]

  private let ids: Set<String>

  /// The default list plus the user's own entries. Blank entries are ignored.
  public init(adding userEntries: [String] = []) {
    let entries = (Self.defaults + userEntries).map {
      $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    ids = Set(entries.filter { !$0.isEmpty })
  }

  public func excludes(_ bundleID: String) -> Bool {
    var candidate = Substring(bundleID.lowercased())
    while true {
      if ids.contains(String(candidate)) { return true }
      guard let dot = candidate.lastIndex(of: ".") else { return false }
      candidate = candidate[..<dot]
    }
  }
}
