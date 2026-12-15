# heyo

A Mac menu-bar app that reads the user's cursor, gaze and screen so an assistant knows what the user is doing without being told. [docs/plan.md](docs/plan.md) describes the plan, and [docs/privacy.md](docs/privacy.md) lists what the app captures, stores and sends.

This is an early developer build. Today it shows a menu-bar item with a permission screen and a Quit entry. The permission screen shows the state of Camera, Screen Recording, Accessibility and Input Monitoring, asks macOS for each, and tests that each granted one works. Apart from those tests, the app captures nothing. The product name is not final. `Config/Product.xcconfig` sets the display name and bundle identifier.

## Requirements

macOS 26, Xcode 26.4.1 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

## Build and test

```sh
xcodegen generate
xcodebuild -project Heyo.xcodeproj -scheme Heyo -configuration Debug \
  -destination platform=macOS -derivedDataPath build CODE_SIGNING_ALLOWED=NO test
swift format lint --strict --recursive --parallel Core ModelClient App CoreTests AppTests ModelClientTests
scripts/check-privacy.sh --products build/Build/Products/Debug
scripts/check-privacy.sh --self-test
```

CI runs the same commands, with the build and the tests in separate steps. `xcodegen generate` writes `Heyo.xcodeproj`, which git ignores, so run it again after you change `project.yml` or add a file.

## Signing

Without extra setup the app is ad-hoc signed. That is enough to build and run, but macOS drops permission grants whenever a rebuild changes the code. To keep them, sign with a fixed identity:

1. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig`. Git ignores the copy.
2. Set `CODE_SIGN_IDENTITY` to an identity from `security find-identity -v -p codesigning`, and `DEVELOPMENT_TEAM` to its team ID.
3. Run `xcodegen generate` and build from Xcode, or build from the command line without `CODE_SIGNING_ALLOWED=NO`:

   ```sh
   xcodebuild -project Heyo.xcodeproj -scheme Heyo -configuration Debug \
     -destination platform=macOS -derivedDataPath build build
   ```

4. Check the signature with `codesign -dv --verbose=2 "build/Build/Products/Debug/Heyo Vision.app"`. The `Authority` lines name your identity. An ad-hoc build shows `Signature=adhoc` instead.

macOS records the app's designated requirement with each grant, and a grant survives a rebuild when the new build satisfies that requirement. Apple's [TN3127: Inside Code Signing: Requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements) explains this. An ad-hoc signature's requirement is tied to that build. A fixed signing identity and an unchanged bundle identifier are the simple way to keep the requirement satisfied, because the requirement Xcode writes checks who signed the build and its code signing identifier, which here is the bundle identifier.

## Verify

`scripts/verify.sh` starts the built app through `open` in its verify mode. The app reads the four permissions in a fresh process, tests each granted capability and writes an evidence file under `.local/verify/`. The script watches the app's internet sockets while it runs, and any socket fails the run. It exits with 0 on a pass, 1 on a fail, 2 when it cannot run and 3 when the result is inconclusive.

- `scripts/verify.sh` runs once and expects all four permissions to be granted and working. Add `--no-camera` on a Mac without a camera.
- `scripts/verify.sh --scenario` walks through the hardware steps of the section 0 pass check and says what to change in System Settings before each one.
- `scripts/verify.sh --fixture` runs every step with fake capabilities. It then checks that a broken run fails, that a run without evidence cannot be judged, and that replayed evidence and paths outside `.local/verify/` are refused, and that the probe modes refuse a log outside `.local/probe/`. It asks macOS for nothing and uses neither the camera nor screen capture. CI runs it.

Sign with a fixed identity before a real run, or macOS forgets the grants at every rebuild.

## Probe

`scripts/probe.sh` starts the built app through `open` in its probe mode, which measures timer ticks, clock reads, session reads and how each capability delivers. Grant all four permissions first. The probe spends about 5 minutes on its own measurements, then the script asks you to lock the screen, switch users, sleep the Mac and turn off each permission in turn. Before each permission it asks you to open its pane, and after you turn the permission off it asks you to press Return. Each step can be skipped. The log goes to `.local/probe/`, and the script prints its summary at the end. A full run takes at least 30 minutes, most of it in the sleep step.

## Layout

- `Core`: pure Swift logic with no camera, screen, disk or network access.
- `ModelClient`: a dynamic framework and the only target allowed to use the network.
- `App`: the menu-bar app.
- `Fixtures`: synthetic test data, the only place outside the asset catalog where images, video or recorded input may be committed.
- `docs`: the plan, decisions, status and privacy rules.
- `AppTests`: tests for the disk store in `App/Store`. The bundle compiles the store's sources itself, so the tests never launch the app.

## License

MIT. See [LICENSE](LICENSE).
