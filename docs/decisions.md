# Decisions

Each entry records a choice, why it was made and the pull request that made it.

## XcodeGen generates the project

`project.yml` describes the project and `xcodegen generate` writes `Heyo.xcodeproj`, which git ignores. A generated project avoids merge conflicts in `project.pbxproj`, and a change to targets or settings reads as a short YAML diff. Section 0, pull request 1.

## Three targets

`Core` is a static library of pure Swift with no camera, screen, disk or network access, so most logic runs in CI without permissions. `ModelClient` is the only target allowed to use the network. `App` is the menu-bar app and links both. `Core` and `ModelClient` each have a unit test target, written with Swift Testing. All targets use Swift 6 language mode with complete concurrency checking and a deployment target of macOS 26.0. Section 0, pull request 1.

## ModelClient is a dynamic framework

A static library's code is copied into the app's executable, so its networking symbols would sit in the same binary as the app's own code. As a dynamic framework, `ModelClient` lives in `Contents/Frameworks` and keeps those symbols in its own binary. The privacy check can then read every file in `Contents/MacOS` and `libCore.a`, and fail on any networking symbol, without exempting parts of a binary. Section 0, pull request 1.

## A fixed local signing identity

macOS ties permission grants to the app's code signature. An ad-hoc signature changes with every build, so every rebuild loses the Camera, Screen Recording, Accessibility and Input Monitoring grants ([TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)). A developer puts a fixed identity in `Config/Local.xcconfig`, which git ignores, and `Config/Signing.xcconfig` includes it. Without that file the build is ad-hoc signed, so a fresh clone still builds. CI builds with `CODE_SIGNING_ALLOWED=NO` and needs no identity. Section 0, pull request 1.

## The product name lives in one file

The name is not final. `Config/Product.xcconfig` sets the display name and the base bundle identifier, and every target derives its own identifier from that base. A rename touches that file only. Section 0, pull request 1.

## CI pins Xcode 26.4.1 on the macos-26 runner

The runner image lists `/Applications/Xcode_26.4.1.app`, which matches the development machine. The workflow selects it with `DEVELOPER_DIR`. The image's default Xcode is newer. The image replaces a patch release when a newer patch of the same version ships, so the pinned path may need an update later. Section 0, pull request 1.

## What the privacy check can and cannot see

The check has three parts, and each one avoids parsing a file format, because an earlier version that did so could be fooled.

Networking names. The check matches named networking APIs in source, in symbol tables, in linked frameworks and in the strings of a binary. The list covers URL loading, the Network framework, sockets, DNS and host lookup, Bonjour, web views, remote images and peer-to-peer sessions. The list is a deny list, so it is not proof. It grows when a new route is found. It does not catch an API that loads a remote URL through a general-purpose call, for example `Data(contentsOf:)`, or a framework that talks to a server on the app's behalf. The `verify` run's host log covers those cases.

Source. The check reads every file in `Core` and `App` as plain text, comments and strings included. So a comment or a string in those folders may not name a networking API. Removing comments first would need a full Swift lexer, and a mistake in one hides real code. In source, `connect`, `bind`, `listen` and `accept` are not matched, because they are ordinary names for a project's own functions. The binary check matches their C symbols. A symlink in `Core` or `App` fails.

Binaries. The check reads `libCore.a` and every Mach-O file anywhere in the app bundle, following symlinks and reading every architecture of a universal binary. The one exemption is the executable of the app's own `ModelClient` framework. Any other embedded code is read, including a framework nested inside `ModelClient`, so adding one that uses the network needs a change to the script.

Tracked files. Files are denied by default. A file passes when it sits in `Fixtures/` or the asset catalog, or when its path is on the allow list in the script and its content is text. The allow list holds source, Markdown, shell and build configuration files. So an image, a video, a recording or any data file outside `Fixtures/` fails, whatever its format, and a new kind of file needs a line in the script. A tracked symlink or submodule fails. The check cannot tell a recording pasted into a source or Markdown file from ordinary text. The same goes for an image in a text format, such as an SVG saved under a Markdown name. It does not read `Fixtures/`, where everything must be synthetic.

Every check exits with an error when a tool it depends on fails or a file cannot be read, so neither can produce a pass. Section 0, pull request 1.
