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

## One monotonic clock in nanoseconds since boot

Camera frames, input events, screen frames and questions carry a `MonotonicTime`, which counts nanoseconds from boot on the host clock behind `mach_absolute_time`. Screen frames and input events report host-clock times, so the app only changes the unit. It converts mach ticks with the timebase read at run time and full-width arithmetic. Camera frames are stamped on the capture session's synchronization clock, which can differ from the host clock, so the app converts them to host time. Each capture pull request confirms the clock of its source on the machine. The clock stops during sleep and restarts at boot, so every record also stores an identifier for the boot and the wall clock in whole milliseconds. The monotonic time orders records within one boot. Boot identifiers tell boots apart but do not order them, so the wall clock orders records from different boots. It also decides which day a record counts toward and when it expires. It is kept as the last whole millisecond not after the moment, so an instant just before midnight stays on its day. A record holds wall-clock times from year 1 to year 4001, Foundation's distant past and distant future, where every whole millisecond reads back from a `Date` unchanged. A date outside that range is moved to the nearest end when a record is made, and a record on disk with a time outside it is refused as corrupt. `Core` never reads either clock. Section 0, pull request 2.

## Positions are top-left points on the built-in display

Positions and rectangles are in points, with the origin at the top-left corner of the built-in display and y growing downward, as in screen frames and crops. AppKit positions, whose origin is bottom-left, are flipped at capture. Each position and rectangle stores the display scale, so it maps back to pixels of the frame it came from. Section 0, pull request 2.

## Marks are separate records and cannot sit inside a decision input

A decision record holds only the data a decision was made from. A mark is its own record that names the decision record's identifier, with a verdict of yes, no or unsure, and its record time is when it was given. Adding a mark never touches the decision record. The compiler stops the ordinary mistakes. A decision input must be `Codable`. `Mark`, its verdict and `Record` are not, so a decision input with a mark field, or with a field holding a mark record, does not compile, and a test fails if one of those types becomes `Codable`. A `Mark` can only be made from a record that holds a decision input. `Mark` encodes itself through two hooks on `RecordPayload`, and only `RecordCoding` can encode a record. This is not a proof. A decision input with hand-written coding can still carry a verdict as a plain string or leave a field out of its coding keys, and review has to catch that. The type uses the plan's word, which also avoids a clash with SwiftUI's `Label` in the app. Section 0, pull request 2.

## Records are JSON with sorted keys and one schema version

A record encodes as one JSON object with `id`, `kind`, `time`, `version` and `payload`. Keys are sorted, so a record always gives the same bytes, and a test pins those bytes for one record. Times are integers, and identifiers and enum values are fixed strings. JSON needs nothing outside Foundation and stays readable on disk. `version.schema` is one number for every kind. It goes up when an existing kind's encoding changes. A new payload kind leaves it alone, because an older reader refuses an unknown kind by name. A record also carries the app build and, when a detector or rule made it, that producer's name and version. Gates group by producer and version, so results from different versions are never pooled. Section 0, pull request 2.

## A reader stops at a newer schema

A reader decodes `version.schema` before any other field. If the schema is newer than the build reads, decoding throws `newerSchema` and reads nothing else, because a newer build may have changed any field. The caller leaves that record untouched and reports it as unread. It does not delete it, rewrite it or count it. A schema older than any the build reads throws `unsupportedSchema`, and a record of another kind throws `wrongKind`. Section 0, pull request 2.

## Capture gaps and capture time are kept per stream

Capture can stop for one stream while the others run. For example, another app taking the camera stops gaze but not the cursor. So a gap names one stream (input, focused element, gaze or screen) and one reason from a closed list, and a stop that covers every stream writes one gap per stream. The reasons are the capture gate's four stops, sleep, a locked screen, another app taking the camera, a missing permission, a capture fault, which section 1 counts against a validation run, and `unconfirmed`, for a gate with no current reading, which section 1 does not count. Daily counts keep capture seconds per stream and records written per kind. Section 0, pull requests 2 and 3.

## Days end at local midnight and retention counts elapsed time

Daily counts take a `DayBoundary`, built from a time zone the caller passes in, and split capture time at each local midnight. So a day with a daylight-saving change holds 23 or 25 hours. The calendar is always Gregorian. A day is stored as a year, a month and a day, and a calendar with leap months would give two different days the same three numbers. Captured contexts and answers expire exactly 336 hours after they were created and count as expired from that instant, so a daylight-saving change does not move the expiry. A change to the system clock does. Setting the clock back makes an expired item read as kept until the clock passes the expiry again. Section 0, pull request 2.

## Unknown means stop

The gate stops every stream when it has no usable reading of the frontmost app, of the user's exclusions, of whether secure event input is on, of the focused element or of the lock state, because any of them could hide a password. A `Reading` that is not `known` says why. `permissionMissing` means a missing permission, which today means Accessibility. `unreadable` means a read that failed, such as an app that did not answer an Accessibility call in time or answered with a malformed value, and it stops with `captureFault`. `unconfirmed` means that the gate has no current reading, as in the moment after an app switch, and it stops with the reason of the same name. No frontmost app, a frontmost app without a bundle ID, and a bundle ID that is blank or has whitespace at either end are all unreadable. No exclusion can name a blank ID, and a bundle ID never holds whitespace. Every Accessibility element has a role, so a focused element whose role is missing, blank or not a string is malformed. So is a subrole that is present but blank or not a string, a role or subrole with whitespace at either end, and an element whose owning app has no bundle ID or a malformed one. An absent subrole is normal. No focused element at all is known, and it is not a stop. Outside `Core` and its tests, the only way to make a `FocusedElement` is `FocusedElement.reading`, which refuses a malformed one, and its properties are constants. The gate checks every element again, so a malformed one made any other way still stops capture. When the user's exclusions cannot be read, the default exclusions still apply, and the gate stops for the unread condition. A new `CaptureConditions` starts with every reading unconfirmed and no stream availability, and a stream without an availability entry stops as unconfirmed, so a condition the app forgot to fill in stops capture. Section 0, pull request 3.

## A reading that is not current is unconfirmed, not a fault

Section 1 counts a capture fault against a validation run. If the gate reported a condition it has not read yet as a fault, every app switch would invalidate a run. So `CaptureGap.Reason` has `unconfirmed` for a gate with no current reading, and `captureFault` is kept for a read that failed. Nothing is on disk yet, so the new raw value needs no migration. Section 0, pull request 3.

## One order of precedence for stop reasons

When several stops hold, the gate reports the first of these: paused, asleep, screen locked, an excluded app that is frontmost or owns the focused element, secure text field, secure input, a condition unread for lack of a permission, a condition whose read failed, a condition with no current reading, and then the stream's own state, which is a missing permission, the camera in use, a fault or no availability entry. The order runs from the broadest cause to the narrowest, and a known stop comes before an unknown one. Pause comes first because it is the user's choice and holds through sleep, lock and every app switch, so a paused stretch writes one gap per stream. Sleep comes before lock because a Mac often locks as it sleeps. An excluded app comes before its own password fields. A password field comes before secure input, because focusing one usually turns secure input on, and the field is the cause. Among the unknown conditions, a missing permission comes first, because every read fails without it. Among the shared conditions, a failed read comes before an unconfirmed one, so a short unconfirmed gap never hides a failed read of a shared condition. A stream's own state comes after every shared stop, so while a shared condition is unconfirmed, a stream whose own state is a fault reports `unconfirmed` too. Section 0, pull request 3.

## Exclusions cover an app and its helpers

The gate checks the list against the frontmost app and against the app that owns the focused element, so a floating panel of an excluded app, such as a password manager's quick-access window, stops capture while another app is frontmost. Matching ignores case. An app is excluded when its bundle ID equals an excluded ID or starts with one followed by a dot. So `com.bitwarden.desktop.helper` and `com.apple.Passwords.MenuBarExtra` are covered, and an exclusion for `com.example.app` does not cover `com.example.application`. A helper whose ID goes on with a hyphen, or starts with a team prefix, is not covered and needs its own entry. The defaults are in `ExclusionList.defaults`. Strongbox is listed as `com.markmcguill.strongbox`, which covers its `.mac` and `.pro` editions. The IDs for Bramble, KeeWeb, Elpass, Keyguard, Buttercup, JumpCloud Password Manager, QtPass, Rowel and SecureSafe come from the uninstall and cleanup paths in Homebrew's cask definitions, where an app's preferences file, saved state or web data folder is named after its bundle ID. The list also holds `com.keepassium.ios` for KeePassium and KeePassium Pro, `com.keepassium.intune` for KeePassium for Intune, `app.padloc` for Padloc, `org.keepassx.keepassx` for KeePassX, `password.gorilla` for Password Gorilla, and `com.agilebits.onepassword4` and `com.agilebits.onepassword-osx` for older 1Password releases. Nothing checks a user entry beyond trimming it, so a short one covers more than its author may mean. `com` excludes every `com.*` app, `com.apple` excludes every Apple app, and `com.apple.` matches no ordinary Apple ID. No settings screen exists yet. The one that adds user entries has to check them. Section 0, pull request 3.
