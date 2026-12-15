import Foundation

/// The apps that stop every stream while one is frontmost or owns the focused element, by bundle
/// ID.
///
/// Matching ignores case. An app is also excluded when its bundle ID starts with an excluded ID
/// followed by a dot, so a password manager's helpers, such as `com.bitwarden.desktop.helper`,
/// are covered too.
public struct ExclusionList: Equatable, Sendable {
  /// Passwords, Keychain Access, Notification Center, the login window and the password managers
  /// whose Mac bundle IDs are known. No list of them can be complete, so the user can add more.
  public static let defaults = [
    "com.apple.Passwords",
    "com.apple.keychainaccess",
    "com.apple.notificationcenterui",
    "com.apple.loginwindow",  // Draws the lock screen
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
    "com.callpod.keepermac.lite",  // Keeper from the Mac App Store
    "com.mseven.msecuremac",  // mSecure
    "com.nordpass.safari.app.password.manager",  // NordPass from the Mac App Store
    "com.app77.pwsafemac",  // pwSafe
    "com.ascendo.DataVaultMac",  // DataVault
    "com.onekeepass",  // OneKeePass
    "design.codeux.authpass",  // AuthPass
    "com.iliumsoft.eWallet.mac",  // eWallet
    "be.kyuran.kypass-mac",  // KyPass
  ]

  private let ids: Set<String>

  /// The default list alone.
  public init() { ids = Set(Self.defaults.map { $0.lowercased() }) }

  private init(ids: Set<String>) { self.ids = ids }

  /// The default list plus the user's own entries. An entry is trimmed of whitespace at either
  /// end, and a blank one is ignored. An entry that is then not a well-formed name could never
  /// match the app the user meant, so the whole list is unreadable and capture stops.
  public static func adding(_ userEntries: [String]) -> Reading<ExclusionList> {
    var ids = ExclusionList().ids
    for entry in userEntries {
      let name = entry.trimmingCharacters(in: .whitespacesAndNewlines)
      if name.isEmpty { continue }
      guard name.isWellFormedName else { return .unreadable }
      ids.insert(name.lowercased())
    }
    return .known(ExclusionList(ids: ids))
  }

  /// Whether an app may enter the screen filter's include list. It enters only when its bundle
  /// ID is a well-formed name, is not excluded, and is not this app's own ID or one that starts
  /// with it followed by a dot.
  public func admitsToScreenFilter(_ bundleID: String, ownBundleID: String) -> Bool {
    guard bundleID.isWellFormedName, !excludes(bundleID) else { return false }
    let id = bundleID.lowercased()
    let own = ownBundleID.lowercased()
    return id != own && !id.hasPrefix(own + ".")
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
