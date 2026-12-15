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

Without extra setup the app is ad-hoc signed. That is enough to build and run, but macOS drops permission grants on every rebuild. To keep them, sign with a fixed identity:

1. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig`. Git ignores the copy.
2. Set `CODE_SIGN_IDENTITY` to an identity from `security find-identity -v -p codesigning`, and `DEVELOPMENT_TEAM` to its team ID.
3. Run `xcodegen generate` and build from Xcode, or build from the command line without `CODE_SIGNING_ALLOWED=NO`:

   ```sh
   xcodebuild -project Heyo.xcodeproj -scheme Heyo -configuration Debug \
     -destination platform=macOS -derivedDataPath build build
   ```

4. Check the signature with `codesign -dv --verbose=2 "build/Build/Products/Debug/Heyo Vision.app"`. The `Authority` lines name your identity. An ad-hoc build shows `Signature=adhoc` instead.

Grants survive a rebuild only while the identity and the bundle identifier stay the same.

## Layout

- `Core`: pure Swift logic with no camera, screen, disk or network access.
- `ModelClient`: a dynamic framework and the only target allowed to use the network.
- `App`: the menu-bar app.
- `Fixtures`: synthetic test data, the only place outside the asset catalog where images, video or recorded input may be committed.
- `docs`: the plan, decisions, status and privacy rules.
- `AppTests`: tests for the disk store in `App/Store`. The bundle compiles the store's sources itself, so the tests never launch the app.

## License

MIT. See [LICENSE](LICENSE).
