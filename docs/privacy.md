# Privacy

This is the reference for what the app captures, writes to disk and sends to a model. It restates section 5 of [plan.md](plan.md). The rules are closed lists. Anything not listed is not allowed.

## What the app captures

1. Cursor positions, clicks, scroll events, key categories, the frontmost app's bundle ID, the focused element's role and subrole, gaze estimates and screen frames. It also captures the questions the user submits, and it reads the bundle IDs of running apps to build the screen filter.
2. Camera frames are processed in memory and never written to disk or sent anywhere. The app keeps the gaze point and a few scalar quality values. It shows no camera preview.
3. The app never reads the value or the label of an Accessibility element. It reads the focused element's role and subrole, which is how it detects a secure text field.
4. Key events are stored as categories, never characters.
5. Capture of every input stops while any of these is true: an excluded app is frontmost, secure event input is on, the focused element is a secure text field, or the user has paused the app from the menu. This holds from the first build that records anything.
6. Screen frames come through a ScreenCaptureKit content filter built as an include list. An app enters the list only if it is not excluded. The filter is rebuilt when the set of running apps changes, and a newly launched app is absent from frames until then. The default exclusions cover Passwords, Keychain Access, Notification Center and the password managers listed in `Core/ExclusionList.swift`. No list of password managers is complete, so one that is missing is covered only by the secure input and secure text field stops until the user adds it. This app's own windows are never included. The user will be able to add exclusions in the settings, which do not exist yet.
7. What stays visible: everything in an allowed app, including a private browser window and a web page that shows a password in plain text. The app cannot tell these apart from other pages. The permission screen will say so.

## What the app writes to disk

1. Settings and calibration.
2. Numeric logs: gaze error, signals, firings, episodes, help-wanted labels (hotkey timestamps and switches to listed assistant apps), comparison runs (arm IDs, rankings, token counts, latency and cost), live offer outcomes, capture gaps, marks and daily counts. These hold numbers, timestamps, bundle IDs, and signal, detector, rule, arm and provider identifiers, and may include click positions and gaze estimates.
3. Captured contexts and answers: full screenshots, crops, typed questions and model answers. Crops are also saved for queued signals and shadow episodes, without a question being asked, so they can be reviewed. All of these live under the app's Application Support folder, are excluded from Time Machine, are deleted after 14 days, and can be exported or deleted at once from the menu.
4. Verification evidence: OS and build identifiers, permission states, capability results and contacted hostnames.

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
- The `verify` run records every host the app contacts. Until a provider exists it fails on any host. After that it fails on any host outside the provider's. This arrives with the app shell pull request.
- Replay tests will feed synthetic secrets through the capture gate and the filter rules and check that nothing reaches the buffer or the logs. They arrive with the first input source and the screen filter, because nothing records yet. Today the gate's unit tests check its decision for each stop.

`docs/decisions.md` lists what these checks cannot see. CI also runs `scripts/check-privacy.sh --self-test`, which plants one violation of each kind in a temporary folder and fails if the checks miss it.

## Where the disk store writes

`App/Store` holds the store for numeric logs, daily counts and captured contexts and answers. Nothing in the app uses it yet. It creates the root folder it is given, and that folder's parents if they are missing, and it writes nothing else outside the root except an export. Every time it opens, it marks the root excluded from Time Machine and sets every folder under the root to 0700 and every file to 0600. Its sweep deletes captured contexts and answers 336 hours after the creation time stored with each one, and sooner when that time is missing or damaged. Record logs and counts are not swept. Export copies the logs, the counts and the captured items into a new folder outside the store that the caller names, with folders at 0700 and files at 0600. It builds the copy in a folder named `.export-` and a random UUID beside that folder and renames it into place, and if it fails and cannot remove what it built, it throws an error with that folder's path. If the app is killed during an export, that folder stays with part of the copy in it. Delete-all removes everything under the root, and if a crash interrupts it, the next open finishes it. A program running as the same user that moves the store's folders while the store runs can make the store finish a write or a removal in a folder that is no longer under the root. `docs/decisions.md` describes the layout and these limits.
