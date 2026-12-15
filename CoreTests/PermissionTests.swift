import Foundation
import Testing

@testable import Core

struct PermissionTests {
  @Test func eachPermissionGuardsItsOwnStream() {
    let streams = Permission.allCases.map(\.stream)
    #expect(Set(streams) == Set(CaptureStream.allCases))
    #expect(Permission.camera.stream == .gaze)
    #expect(Permission.inputMonitoring.stream == .input)
  }

  // AVAuthorizationStatus: 0 not determined, 1 restricted, 2 denied, 3 authorized.
  @Test(arguments: [
    (0, PermissionState.notAsked), (1, .denied), (2, .denied), (3, .granted), (4, .unknown),
    (-1, .unknown),
  ])
  func cameraStatusMaps(raw: Int, state: PermissionState) {
    #expect(PermissionState(cameraAuthorization: raw) == state)
  }

  // IOHIDAccessType: 0 granted, 1 denied, 2 unknown, which means not asked yet.
  @Test(arguments: [
    (UInt32(0), PermissionState.granted), (1, .denied), (2, .notAsked), (3, .unknown),
  ])
  func listenAccessMaps(raw: UInt32, state: PermissionState) {
    #expect(PermissionState(listenAccess: raw) == state)
  }

  @Test func aYesOrNoAnswerIsGrantedOrDenied() {
    #expect(PermissionState(trusted: true) == .granted)
    #expect(PermissionState(trusted: false) == .denied)
  }

  @Test func rawValuesAreFixed() throws {
    let names = Permission.allCases.map(\.rawValue)
    #expect(names == ["camera", "screenRecording", "accessibility", "inputMonitoring"])
    let failed = CapabilityResult.failed(.permissionRefused, code: -3801)
    let json = try JSONEncoder.sorted.encode(failed)
    #expect(
      String(decoding: json, as: UTF8.self)
        == #"{"code":-3801,"failure":"permissionRefused","outcome":"failed"}"#)
    #expect(try JSONDecoder().decode(CapabilityResult.self, from: json) == failed)
    let works = try JSONEncoder.sorted.encode(CapabilityResult.works)
    #expect(String(decoding: works, as: UTF8.self) == #"{"outcome":"works"}"#)
  }
}

struct ScreenFilterTests {
  private let list = ExclusionList()
  private let own = "com.example.heyo"

  @Test func anOrdinaryAppEnters() {
    #expect(list.admitsToScreenFilter("com.example.editor", ownBundleID: own))
  }

  @Test(arguments: [
    "com.apple.Passwords", "com.1password.1password", "com.bitwarden.desktop.helper",
    "com.apple.notificationcenterui",
  ])
  func anExcludedAppStaysOut(_ id: String) {
    #expect(!list.admitsToScreenFilter(id, ownBundleID: own))
  }

  @Test(arguments: ["com.example.heyo", "COM.EXAMPLE.HEYO", "com.example.heyo.helper"])
  func thisAppStaysOut(_ id: String) {
    #expect(!list.admitsToScreenFilter(id, ownBundleID: own))
  }

  @Test func aNameThatOnlyStartsLikeThisAppEnters() {
    #expect(list.admitsToScreenFilter("com.example.heyonext", ownBundleID: own))
  }

  // An ID the exclusions cannot be checked against stays out of the include list.
  @Test(arguments: ["", "com.example.app name", "com.exämple.app", "com.example.app\n"])
  func aMalformedIDStaysOut(_ id: String) {
    #expect(!list.admitsToScreenFilter(id, ownBundleID: own))
  }

  @Test func aUserExclusionStaysOut() {
    let list = exclusions(adding: ["com.example.vault"])
    #expect(!list.admitsToScreenFilter("com.example.vault", ownBundleID: own))
  }
}

extension JSONEncoder {
  static var sorted: JSONEncoder {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }
}
