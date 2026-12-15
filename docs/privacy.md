# Privacy

This is the reference for what the app captures, writes to disk and sends to a model. It restates section 5 of [plan.md](plan.md). The rules are closed lists. Anything not listed is not allowed.

## What the app captures

1. Cursor positions, clicks, scroll events, key categories, the frontmost app's bundle ID, the focused element's role and subrole, gaze estimates and screen frames. It also captures the questions the user submits, and it reads the bundle IDs of running apps to build the screen filter.
2. Camera frames are processed in memory and never written to disk or sent anywhere. The app keeps the gaze point and a few scalar quality values. It shows no camera preview.
3. The app never reads the value or the label of an Accessibility element. It reads the focused element's role and subrole, which is how it detects a secure text field.
4. Key events are stored as categories, never characters.
5. Capture of every input stops while any of these is true: an excluded app is frontmost, secure event input is on, the focused element is a secure text field, or the user has paused the app from the menu. This holds from the first build that records anything. Item 8 says how soon the gate sees each change.
6. Screen frames come through a ScreenCaptureKit content filter built as an include list. An app enters the list only if it is not excluded. The test builds its filter once from a snapshot of running apps. Apps launched after that snapshot are absent from its frames. Rebuilding the filter when the set of running apps changes applies to continuous capture, which does not exist yet, and there a newly launched app is absent from frames until the rebuild. The default exclusions cover Passwords, Keychain Access, Notification Center, the login window and the password managers listed in `Core/ExclusionList.swift`. No list of password managers is complete, so one that is missing is covered only by the secure input and secure text field stops until the user adds it. This app's own windows are never included. The user will be able to add exclusions in the settings, which do not exist yet.
7. What stays visible: everything in an allowed app, including a private browser window and a web page that shows a password in plain text. The app cannot tell these apart from other pages. The permission screen says so.
8. Once the app runs the capture gate, which a later pull request in section 0 adds, it will start a read of the focused element and of the lock state about every 100 ms. A reading counts for 300 ms from when its read started, and then capture stops until a newer reading arrives. A notice from macOS can make the gate react sooner. Without one, a secure text field, or a floating panel of an excluded app, that gets focus and loses it before the next read will never be seen. A lock, or a switch to another user's session, that comes with no notice will be seen at the next read, and one that begins and ends between two reads with no notice will never be seen. Every capture source, none of which exists yet, will hold what it records for at least 301 ms, until a decision whose reads of the focused element and of the lock state both started after it, and drop it if the gate learns of a stop of that stream in that time. A notice that arrives after a source has kept its data cannot take the data back. Secure event input, which most password fields turn on, the frontmost app and the pause switch will be checked at every decision. A source on another queue will use the last decision until a reading it used runs out, at most 300 ms after the decision. So a source on another queue can keep what it recorded during secure event input, a pause or an excluded app in front, when that begins and ends with no notice, read of the focused element, decision or retry of a failed clock sample seeing it.

## Permission reads and capability tests

The permission screen reads the status of Camera, Screen Recording, Accessibility and Input Monitoring. A status read never makes macOS ask. macOS asks only when the user presses a button on the screen.

A capability test shows that a granted permission works, and runs only when the user presses Test or during a `verify` run. Each test keeps one fact, whether the capability worked, with a reason and an error code when it did not. Nothing else from the test is kept.

- Camera: the test waits for one frame from the default camera. Frames are dropped as they arrive.
- Screen Recording: the test waits for one frame of the built-in display, or of the main display on a Mac without one, through an include-list filter as in rule 6. The test builds its filter once from a snapshot of running apps. Only those that are not excluded and are not this app enter the filter, and apps launched after that snapshot are absent from its frames. Frames are dropped as they arrive.
- Accessibility: the test reads two attributes and drops both. It asks the system-wide element for `AXFocusedUIElement`, then asks the returned element for `AXRole`. Neither call reads a label or a value, and the test reads no other attribute.
- Input Monitoring: the test makes an event tap that only listens, for modifier key changes only, and closes it. Those events carry no characters.

A test starts only if a status read just before the start says granted, because using a capability without the permission can make macOS ask. The Accessibility test reads the status again before each read. While the permission screen is open it reads every status once a second, and when one of those reads finds that a running test's permission is no longer granted, the test stops and reports not tested, also after the capability worked, while its session stops, and after it has stopped but before the screen shows the result. A test reports its result when its session's stop returns or 3 seconds after the stop began, whichever comes first. At the deadline it reports that the capability did not stop in time, or not tested after such a read. A start still under way can finish after that, and the session then tries to stop the camera or the stream it started. A screen stop is attempted once. Its error is reported unless revocation, the deadline or the stream stopping on its own takes precedence.

The `verify` mode reads the four states in a fresh app process, runs the test of each granted capability, writes the evidence file and quits. Its screen lock step runs no test. It reads the session's lock key every 100 ms while the person locks the screen and keeps only the check's result, which says whether the key read as unlocked and then as locked.

The `probe` mode measures timing and delivery, as `docs/decisions.md` says. Every 100 ms it reads the four states and the session's lock and console keys. It starts each capability whose permission reads as granted and keeps it running until the probe stops. Each delivery adds a line with the time and the capability's name. Frames are dropped as they arrive, and each modifier key event is passed on by its type alone. The Accessibility read keeps nothing, as in the test. The probe writes no frame, no event content, no element value or label and no window title.

## What the app writes to disk

1. Settings and calibration.
2. Numeric logs: gaze error, signals, firings, episodes, help-wanted labels (hotkey timestamps and switches to listed assistant apps), comparison runs (arm IDs, rankings, token counts, latency and cost), live offer outcomes, capture gaps, marks and daily counts. These hold numbers, timestamps, bundle IDs, and signal, detector, rule, arm and provider identifiers, and may include click positions and gaze estimates.
3. Captured contexts and answers: full screenshots, crops, typed questions and model answers. Crops are also saved for queued signals and shadow episodes, without a question being asked, so they can be reviewed. All of these live under the app's Application Support folder, are excluded from Time Machine, are deleted after 14 days, and can be exported or deleted at once from the menu.
4. Verification evidence: a random run identifier, OS and build identifiers, permission states, capability results and contacted hostnames. The screen lock check's result counts as a capability result. Hosts are numeric addresses with a port, as `lsof` reports them. `scripts/verify.sh` keeps the evidence under `.local/verify/`, which git ignores, and the app's verify modes refuse to write or read evidence anywhere else.
5. Probe logs: on each line the uptime and continuous clock times, then one of these: the four permission states with the lock and console keys, the name of a capability with each delivery, or with each failure's reason and error code, the name of a skipped capability, the name of a session, lock, sleep or wake notice, a clock span or session read duration, a phase name, the probe's start or end, or the name of the person's step or its confirmation. Each key reads true, false or absent, and both read `-` without a session. A line that an earlier process left without a newline gets the word `torn`. `scripts/probe.sh` keeps the log under `.local/probe/`, which git ignores, and the app's probe modes refuse a log anywhere else.

## When the app calls a model

Only after one of these user actions:

1. The user submits a question.
2. The user accepts an offer.
3. The user presses Send on a review page that shows the crops first.
4. The user approves a comparison batch on a page that shows what will be sent and to which provider.

## What the app sends to a model

It sends only to the provider chosen in section 3 of the plan, or to a provider the user approved on a comparison page:

1. The fixed prompt.
2. The typed question, and the earlier questions and answers of the same conversation in the panel.
3. The images of the live arm, of each arm in an approved comparison batch, of an accepted offer, or of a reviewed episode: either one full screenshot, or a low-resolution overview with up to four crops and their positions on the screen. All are cut from frames that passed the capture filter.
4. The type, time span and rectangle of each signal that chose a crop or fired an offer.
5. The API key and the request parameters, such as the model ID and the token limit.

Nothing else is sent. Camera frames, raw gaze estimates, cursor paths, numeric logs other than the signal fields in item 4, bundle IDs and settings never leave the machine. A gaze-chosen crop, or the rectangle of a gaze signal, does show the provider roughly where the user looked.

## How the rules are checked

- CI fails if a networking symbol appears in `Core` or `App`. The check reads the source and each target's built binary, because `URLSession` needs no special import. `scripts/check-privacy.sh` runs this check today.
- CI fails if an image, a video or a recorded input stream is committed outside the synthetic fixtures folder (`Fixtures/`) and the app's asset catalog (`App/Assets.xcassets/`). Fixtures are synthetic. `scripts/check-privacy.sh` runs this check today.
- The `verify` run records every host the app contacts. Until a provider exists it fails on any host. After that it fails on any host outside the provider's. `scripts/verify.sh` runs this check on a real run, and `docs/decisions.md` says what it can miss. CI runs the script in fixture mode, which checks the script and the evaluation but not the real capabilities.
- Replay tests will feed synthetic secrets through the capture gate and the filter rules and check that nothing reaches the buffer or the logs. They arrive with the first input source and the screen filter, because nothing records yet. Today the gate's unit tests check its decision for each stop.

`docs/decisions.md` lists what these checks cannot see. CI also runs `scripts/check-privacy.sh --self-test`, which plants one violation of each kind in a temporary folder and fails if the checks miss it.

## Where the disk store writes

`App/Store` holds the store for record logs. Nothing in the app uses it yet. It creates its root folder and that folder's missing parents. It changes nothing else outside the root unless another program moves one of its folders out of the root while the store is writing there. It holds the root open from launch until it is released. If the user moves the folder while the app runs, the store keeps writing into the moved folder until then. At the next launch it makes a new, empty root at the standard path, and the moved copy becomes the user's. Each open marks the root excluded from Time Machine and sets it to 0700. The store sets each folder it opens under the root to 0700 and each file to 0600. It refuses a root that is a symlink and never follows a symlink under the root. A symlink in the path above the root is followed. It never reads, writes or changes a socket, a FIFO or a file with more than one link. Record logs are not swept. Delete-all removes everything under the root and keeps the root and its backup exclusion. If the app stops after delete-all has started removing records, the next launch finishes it. If delete-all fails while it is removing records, the store takes no new record until a delete-all has removed them. Captured contexts and answers, their 14-day deletion and export arrive in section 2, before the first code that saves a crop. `docs/decisions.md` describes the layout.
