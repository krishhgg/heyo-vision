# Plan

Status: approved on 2026-12-15. Nothing is built yet.

## 1. What this is

A Mac app that reads the user's behavior (cursor, gaze and the screen) so an assistant knows what the user is doing without being told. It does two things.

1. Context when you ask. The user presses a hotkey and types a question. The app sends the question to a vision model together with the parts of the screen the user's recent behavior marked as relevant.
2. Stepping in unprompted. A local trigger notices when the user looks stuck and shows a small offer. It starts in shadow mode, where it only logs, and unlocks after the user's own reviews pass a gate.

The app never clicks or types for the user.

It follows the method of heyo (https://github.com/krishhgg/heyo), a Chrome extension that sends a missed click to the element the user aimed for. Heyo logs what it would have done, lets the user mark each decision right or wrong, and acts only after the user's own log passes numeric gates.

The name is undecided. The working folder is `heyo`.

## 2. Out of scope for this plan

- Controlling the mouse or keyboard.
- Changing other apps' interfaces.
- Emotion labels such as "frustrated". Signals name a place and a moment, such as "repeated clicks here with no screen change".
- Training a vision model, or any model on data from more than one person.
- Logging anyone's gaze except the developer's.
- External monitors and multiple displays. The first version supports the built-in display only.
- Reading browser URLs, window titles, or the label or value of any Accessibility element.
- Windows and Linux.
- A notarized public release. The repository can be public while the app stays a developer build.

## 3. Evidence this plan rests on

Each item came from research done on 2026-12-14 and 2026-12-15. Items marked "unmeasured" are tested by this plan before anything depends on them.

- Webcam gaze. The best published webcam tracker (Chiasm, https://arxiv.org/abs/2611.04946) averages 2.39 cm of error on participants' own devices. This display has 50 points per cm at its default scale of 1512 by 982 points, so that is about 120 points. Glasses, lighting changes and head movement make it worse. Unmeasured on this machine.
- macOS has no eye-tracking API for third-party apps.
- MacGaze (https://github.com/AACTools/MacGaze) is a native Swift tracker with MPL-2.0 code. Its weights were trained on datasets licensed for non-commercial and research use. It loads a prebuilt MediaPipe library fetched by a setup script. Its accuracy evidence is four targets on one video. This plan does not use it.
- The most accurate published gaze weights (UniGaze, ETH-XGaze, L2CS on Gaze360) are also licensed for non-commercial use.
- Calibration from clicks has been shown to work, but the WebGazer paper (https://ijcai.org/proceedings/2016/540) reports that it needed hundreds of varied interactions. The same paper measured gaze and cursor about 74 px apart at the moment of a click.
- The cursor trails gaze by about 700 ms and sits about 178 px from it on average (https://jeffhuang.com/papers/GazeCursor_CHI12.pdf).
- Crop plus overview. GUI-Geass (https://arxiv.org/html/2612.08556) sent a 640x360 overview plus one full-resolution crop averaging 19% of the screen, chosen by a 4B model that reads the task. It used 31 to 47% fewer tokens and scored 61.2 on OSWorld against 62.3 for full screenshots. So crops matched full screenshots at lower cost. They did not beat them. The overview alone scored 51.9.
- Heyo's Mac experiment measured one Accessibility hit test at under 0.75 ms at p95 in nine apps.
- A ScreenCaptureKit content filter is built from the apps running at that moment. A filter built as an include list leaves a newly launched app out of the frames until the filter is rebuilt. A filter built as an exclude list captures it until then.
- Setting `sharingType = .none` on a window no longer hides it from ScreenCaptureKit on recent macOS. Reports place the change at macOS 15.4.
- Ad-hoc signing ties permission grants to the binary hash, so every rebuild loses them. A fixed signing identity keeps them (https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements).
- On macOS 27 a Screen Recording request from a child process does not reach the permission system, and a process caches a denied answer. macOS 27.3 makes Accessibility access for controlling apps a per-app grant.
- macOS does not post the app-launch notification for background apps, so launches are watched through the list of running applications.
- Monthly re-approval of screen recording is confirmed for macOS 15 only. Unmeasured on macOS 26 and 27.
- The development machine is a 14 inch MacBook Pro (M5, 3024x1964 built-in display, macOS 26.2, Xcode 26.4.1, Swift 6.3.1). The hosted `macos-26` CI runner has the same Xcode. A Mac mini on macOS 27 is available. It has no camera and no built-in display.

## 4. Architecture

One Swift project with three targets, so that most of the logic runs in CI without any permission and network access sits in one place.

- `Core` is pure Swift with no camera, screen, disk or network access. It holds geometry, calibration math, filters, fixation detection, signal detectors, the record schema, retention rules, statistics, gates and the context ranker. Every function takes data in and returns data out.
- `ModelClient` is the only target allowed to use the network. It builds as a separate dynamic framework, so its networking symbols stay out of the app's own binary. It holds the provider protocol and one adapter.
- `App` is the menu-bar app. It owns the camera, screen capture, input monitoring, Accessibility calls, disk storage, the overlay and the panels. It is kept thin and passes data to `Core`.

Shared conventions, fixed in section 0: one monotonic clock stamps camera frames, input events, screen frames and questions. Positions are stored in points on the built-in display with the display scale recorded beside them. Reports give gaze error in cm and degrees as well as points. Degrees use the viewing distance the user enters at calibration.

Data flow:

1. Inputs. Cursor position, clicks, scroll events, the frontmost app's bundle ID, the focused element's role and subrole, gaze estimates and screen frames. Key events are reduced to a category (for example "undo") at the point of capture.
2. Capture gate. One component decides whether capture is allowed at this moment. Every input source asks it before recording anything.
3. Signals. Detectors in `Core` turn input streams into named events, each with a time span and a screen rectangle.
4. Buffer. A ring buffer holds the last two minutes of signals plus screen frames compressed in memory at about one frame per second. Unchanged frames are skipped. Crops are cut from these frames when needed.
5. Ask. A context builder picks a low-resolution view of the current screen and up to four crops. The model client sends them with the question and streams the answer into a panel.
6. Step in. Trigger rules in `Core` watch the signal stream. In shadow mode a firing writes a record to disk. After unlock it shows a small mark near the cursor. Nothing is sent to a model unless the user accepts the offer or presses Send on the review page.

Gaze tracker. A protocol with one backend to start. Backend A uses Apple's Vision face landmarks with a calibration model trained on the user's own calibration data. It needs no third-party binary and no third-party weights. Backend B is built only if A misses the pass figure. It uses an Apache 2.0 face mesh model with iris landmarks, converted to Core ML by a committed script from a file pinned by SHA-256, with its license confirmed in that pull request.

## 5. Privacy rules

The rules are closed lists. Anything not listed is not allowed.

What the app captures:

1. The inputs listed in the architecture: cursor positions, clicks, scroll events, key categories, the frontmost app's bundle ID, the focused element's role and subrole, gaze estimates and screen frames. It also captures the questions the user submits, and it reads the bundle IDs of running apps to build the screen filter.
2. Camera frames are processed in memory and never written to disk or sent anywhere. The app keeps the gaze point and a few scalar quality values. It shows no camera preview.
3. The app never reads the value or the label of an Accessibility element. It reads the focused element's role and subrole, which is how it detects a secure text field.
4. Key events are stored as categories, never characters.
5. Capture of every input stops while any of these is true: an excluded app is frontmost, secure event input is on, the focused element is a secure text field, or the user has paused the app from the menu. This holds from the first build that records anything.
6. Screen frames come through a ScreenCaptureKit content filter built as an include list. An app enters the list only if it is not excluded. The filter is rebuilt when the set of running apps changes, and a newly launched app is absent from frames until then. The default exclusions cover password managers, Passwords, Keychain Access and Notification Center. This app's own windows are never included. The user can add exclusions.
7. What stays visible: everything in an allowed app, including a private browser window and a web page that shows a password in plain text. The app cannot tell these apart from other pages. The permission screen says so.

What the app writes to disk:

1. Settings and calibration.
2. Numeric logs: gaze error, signals, firings, episodes, help-wanted labels (hotkey timestamps and switches to listed assistant apps), comparison runs (arm IDs, rankings, token counts, latency and cost), live offer outcomes, capture gaps, marks and daily counts. These hold numbers, timestamps, bundle IDs, and signal, detector, rule, arm and provider identifiers, and may include click positions and gaze estimates.
3. Captured contexts and answers: full screenshots, crops, typed questions and model answers. Crops are also saved for queued signals and shadow episodes, without a question being asked, so they can be reviewed. All of these live under the app's Application Support folder, are excluded from Time Machine, are deleted after 14 days, and can be exported or deleted at once from the menu.
4. Verification evidence: a random run identifier, OS and build identifiers, permission states, capability results and contacted hostnames.
5. Probe logs: clock times, permission states, the session's lock and console keys, capability delivery and failure kinds, failure error codes, skipped capability names, notice names, measured durations, phase names, the probe's start and end, step names and their confirmations, and the word `torn` after a line an earlier process left unfinished.

When the app calls a model. Only after one of these user actions:

1. The user submits a question.
2. The user accepts an offer.
3. The user presses Send on a review page that shows the crops first.
4. The user approves a comparison batch on a page that shows what will be sent and to which provider.

What the app sends to a model. It sends only to the provider chosen in section 3, or to a provider the user approved on a comparison page:

1. The fixed prompt.
2. The typed question, and the earlier questions and answers of the same conversation in the panel.
3. The images of the live arm, of each arm in an approved comparison batch, of an accepted offer, or of a reviewed episode: either one full screenshot, or a low-resolution overview with up to four crops and their positions on the screen. All are cut from frames that passed the capture filter.
4. The type, time span and rectangle of each signal that chose a crop or fired an offer.
5. The API key and the request parameters, such as the model ID and the token limit.

Nothing else is sent. Camera frames, raw gaze estimates, cursor paths, numeric logs other than the signal fields in item 4, bundle IDs and settings never leave the machine. A gaze-chosen crop, or the rectangle of a gaze signal, does show the provider roughly where the user looked.

How the rules are checked:

- CI fails if a networking symbol appears in `Core` or `App`. The check reads the source and each target's built binary, because `URLSession` needs no special import.
- CI fails if an image, a video or a recorded input stream is committed outside the synthetic fixtures folder and the app's asset catalog. Fixtures are synthetic.
- The `verify` run records every host the app contacts. Until a provider exists it fails on any host. After that it fails on any host outside the provider's.
- Replay tests feed synthetic secrets through the capture gate and the filter rules and check that nothing reaches the buffer or the logs.

## 6. How the work runs

Rules for each pull request:

- One purpose, small enough to review in one pass. The target is under 400 changed lines, not counting fixtures.
- In each section, the pull requests that define shared protocols and schema merge first. `project.yml` and the schema have one editor at a time.
- CI must be green on the final commit after updating from `main`: build without signing, unit tests, replay tests, `swift format` lint and the privacy checks.
- Review findings are fixed or answered with a written reason.
- A pull request that touches capture, permissions or the camera also needs a `verify` run on the development machine before merge.
- Pull requests are squash-merged.

Rules for hardware checks:

- The development machine has one camera, one hotkey and one bundle ID, so `verify` runs one at a time behind a lock.
- `verify` launches the app through `open` and reads permission status in a fresh process. It tests that each capability works, not only that the status says granted.
- Granting a permission is a manual step.

Rules for each section:

- A section ends when its pull requests are merged, its pass check has a result, and `docs/status.md` records the evidence.
- The section is reviewed before the next one starts, and the next section's scope is confirmed there.
- A review may cut scope freely. Adding scope needs a reason tied to a pass check.
- Every gate has three outcomes: pass, fail and inconclusive. Inconclusive never counts as a pass.

Manual steps: granting permissions, calibration, normal use while logs fill, and marking reviews.

## 7. Sections

### Section 0. Foundations

Goal: a signed app that builds, launches, gets its permissions and has green CI.

Before any file is staged, `.gitignore` excludes `/.local/`, `Local.xcconfig`, `.env` and `.env.*`, and `git check-ignore` confirms they are ignored.

Pull requests:

1. Repository layout and CI together. XcodeGen project with the three targets, `ModelClient` as a dynamic framework, a fixed local signing identity through a gitignored `Local.xcconfig`, an unsigned build configuration for CI, and `docs/` with this plan, `decisions.md`, `status.md` and `privacy.md`. The workflow runs on the `macos-26` runner with Xcode pinned. It installs XcodeGen, builds without signing, runs tests and `swift format` lint, and runs the privacy checks.
2. Schema in `Core`. Versioned records with decision inputs kept apart from labels, the shared clock and coordinate conventions, daily counts, the capture-gap record and the retention rules.
3. App shell with the first `verify`. A menu-bar app with a permission screen for Camera, Screen Recording, Accessibility and Input Monitoring, a pause switch, and the capture gate. Its screen capture test uses the include-list filter from the start. The `verify` script and its fixture mode arrive in this pull request and are extended alongside each later capability.
4. Disk store. Record logs under Application Support with Time Machine exclusion and delete-all. Captured items, their 336-hour sweep and export move to section 2.

User steps: grant the four permissions on the development machine, then deny one, grant part and revoke one when `verify` asks. Grant three on the Mac mini, then deny one, grant part and revoke one when `verify` asks.

Pass check:

- A fresh clone builds and passes CI.
- On the development machine, each of the four capabilities works after three rebuilds, and the app reports the right state after a denial, a partial grant and a revocation.
- On the Mac mini, a clean install does the same for Screen Recording, Accessibility and Input Monitoring, capturing the main display. No display at all is inconclusive. The macOS point release is recorded.

### Section 1. Gaze accuracy

Goal: know whether webcam gaze can pick a useful region for this user on this machine. This section builds only what the measurement needs.

Stage 1, measure:

1. Camera capture, the `GazeTracker` protocol and backend A. Center Stage is forced off. Sleep, wake, lock and another app taking the camera are handled and written to the capture-gap log. The capture gate applies.
2. Calibration. A 9-point routine, a ridge regression from tracker features to screen points, a stored calibration and a quality score.
3. Validation task. Sixty targets in random order, covering the center and the edges and placed away from the calibration points. The user looks at each and presses space. No gaze dot is shown. A target's estimate is the median of the valid estimates in the 500 ms before the press. A target with none counts as a miss.
4. Passive click log. At each click the app records the gaze estimate and the click position. Calibration is not changed during the day.
5. Report. Median and 90th percentile error in cm, degrees and points, the share of valid estimates, precision, and the side of the square that holds 90% of targets.

User steps: calibrate and run the validation task. Work normally for one day. Run the validation task again at the end of the day without recalibrating.

Pass check, on the end-of-day run:

- Pass: a square 8 cm on a side, centered on the estimate, contains the target for at least 54 of 60 targets. That square is 400 points across, about a quarter of the screen width.
- Middle: 54 of 60 needs a square between 8 and 11 cm. Build backend B and measure it twice, once with the built-in camera and once with the iPhone as the camera. Those two runs together are the second attempt. If neither passes, the result is a fail.
- Fail: 54 of 60 needs a square over 11 cm, which is more than half the screen height, or fewer than 54 targets have an estimate. Gaze is then off by default, later sections skip their gaze items, and the app continues on cursor signals alone. Before that decision is final, one local run with a research-licensed tracker shows whether the camera or backend A is the limit. That tracker is never committed or distributed.
- A run invalidated by a recorded capture fault does not count. The result is inconclusive until the repeat gives one.

The same-day run and the click log are reported beside it. They show drift and are not the pass figure.

Stage 2, built only if stage 1 passes:

6. Filtering and fixations. A One Euro filter and a dispersion-based fixation detector in `Core`.
7. Gaze dot. A click-through overlay that is never in the capture filter. It is a debug switch.
8. Click correction, only if replaying the day's click log shows it lowers the end-of-day error. It adjusts the estimate from click residuals and needs no stored camera features.

A performance task on the tracker is deferred until section 3 decides whether gaze stays. It moves earlier only if the baseline is under 15 frames per second or over 25% of one performance core.

### Section 2. Signals, buffer and timeline

Goal: the app notices what the user is doing and can show it.

Pull requests:

1. Input capture. Cursor at display rate, clicks, scroll, key categories, frontmost bundle ID, and the focused element's role and subrole through at most a few Accessibility calls with a timeout. Every source goes through the capture gate.
2. Screen capture and the frame buffer. A low-resolution stream for change detection, compressed full-resolution frames at about one per second, the include-list filter rebuilt when the running apps change, a memory ceiling with a stated eviction rule, and capture gaps logged. `verify` checks that Notification Center banners are absent from frames.
3. Cursor signals in `Core`: dwell, back-and-forth between two regions, wandering without a click, repeated clicks with no screen change, and undo burst.
4. Gaze signals in `Core`, only if gaze passed section 1: fixation dwell on a region, and alternation between two regions.
5. Captured items and export. The store saves captured contexts and answers, sweeps them 336 hours after they were created, and exports everything it holds. This pull request merges before the first code that saves a crop.
6. Timeline and review queue. A window that lists recent signals with their crops. The app draws the review queue at random within each signal type.

Deferred: fast scroll reversal, app switching, reading, gaze away from the cursor, and per-user baselines.

A performance task follows pull request 3, once a baseline exists: buffer memory at or under 150 MB during scrolling and video, and capture plus signal detection at or under 5% of one performance core on average. The numbers are confirmed against the baseline at the section review.

User steps: use the app for two days. For each queued signal, answer "was this rectangle what you were working on" with yes, no or unsure.

Pass check, per signal type:

- A type is on for later sections when the first 30 marks from the random queue, for the current detector version, include at least 24 yes. Unsure counts as no.
- A type with under 30 marks is inconclusive and stays off.
- A detector changed after review starts a new version and a new count.
- The section passes when at least three cursor signal types are on. It fails when every cursor type has 30 marks and fewer than three are on. Otherwise it is inconclusive and marking continues.
- On a fail, the section review chooses between reworking detectors, which starts new versions and new counts, and going on with the types that are on. Arm C in section 3 and the rules in section 4 use only types that are on. With none on, arm C and sections 4 and 5 are dropped.

### Section 3. Ask with context

Goal: learn whether behavior-chosen crops give better or cheaper answers than a plain screenshot.

Pull requests:

1. Hotkey and panel. A global hotkey opens a small panel near the cursor for a typed question and a streamed answer.
2. Model client. The protocol and one provider adapter, with current API details taken from the provider's documentation at build time, and keys read from a gitignored env file.
3. Context builder in `Core`. Three base arms: (A) one screenshot at the provider's largest documented image size, (B) an overview plus one crop at the cursor when the hotkey was pressed, and (C) an overview plus crops ranked from cursor signals. If gaze passed section 1, two gaze arms add gaze-chosen crops to B and to C, within the cap of four crops. When gaze is on, the builder cuts and saves the gaze crops at the moment of the question, so a saved question can be rated later.
4. Comparison harness. Each live answer comes from a random base arm and the arm is logged. The other arms are generated only when the user approves a comparison batch. A rating page shows the answers blind and in random order. During the gaze check, each live answer comes at random from the crop arm or its gaze version.

The provider is chosen before the test, from documented image limits, per-image resolution control, price and a ten-question trial that is not part of the test. The prompt, the crop cap and the token budget are frozen before the first test question.

Deferred until the typed version passes: push-to-talk, on-device transcription and the Microphone permission. Other providers are compared later on saved contexts, with the same approval step.

User steps: ask real questions during normal work and rate them within 14 days. For each question the user ranks the three base answers, and ties are allowed. Follow-up questions in the same conversation count once. Rating runs until 100 questions have been rated. It stops earlier if the comparison of arm B with arm C has 50 decided pairs and the crop arm has passed the better-answers check against arm A.

Pass check, in this order:

1. Ranking against one crop. Arm C is the crop arm only if it is preferred over arm B in at least 33 of the first 50 decided pairs. Otherwise, including when 100 questions give fewer than 50 decided pairs, arm B is the crop arm and the ranking code leaves the question path.
2. Crops against a screenshot. The crop arm passes against arm A in either of two ways.
   - Better answers: it is preferred in at least 33 of the first 50 decided pairs.
   - Equal answers at lower cost: this check is computed once, over all 100 rated questions, when the better-answers check has failed or has fewer than 50 decided pairs. It waits for 100 because at 50 questions with few ties it cannot pass even at exact parity. The crop arm must use at least 30% fewer input tokens, and two statistical conditions must hold. Arm A is not shown to be better, meaning the exact two-sided 95% lower bound on its share of decided pairs is at most 0.50. With no decided pairs this condition counts as met. And the crop arm is not shown to be worse by more than a small margin, meaning the one-sided 95% lower bound on the mean score is at least -0.15, where a crop win scores +1, a tie 0 and a screenshot win -1. That bound comes from a t interval over all rated questions, ties included. If every rating is a tie, the bound is zero.
   - If rating stops before 100 questions without a better-answers pass, the result is inconclusive.
   - On a fail or an inconclusive result, questions send arm A and gaze is not used for questions.
3. Gaze. If a crop arm passed, the user rates it against its gaze version, on saved questions that are still inside their 14 days and on new questions, until 50 decided pairs or 100 rated questions. Gaze stays only if the gaze version is preferred in at least 33 of the first 50 decided pairs. Otherwise, including with fewer than 50 decided pairs, the camera is off by default.
4. Time to first token and cost per question are reported.

The 33 of 50 figure puts the exact two-sided 95% Clopper-Pearson lower bound at 0.51. A 33 of 50 check with fewer than 50 decided pairs is inconclusive, and each item above says what happens then. These intervals are decision rules for one user. The plan does not claim 95% coverage for the whole procedure, because the crop arm is chosen and then tested on the same ratings.

### Section 4. Step-in trigger in shadow mode

Goal: learn whether the app can tell when the user wants help.

Pull requests:

1. Trigger rules in `Core`, each named and versioned, built only from signal types that are on. Thresholds are fixed values. Per-user baselines are added only if the tuning period shows fixed values misfire.
2. Episodes and shadow records. Firings close together in time and place form one episode. An episode writes one record.
3. Help-wanted labels. A question asked through the hotkey marks the two minutes before it. Bringing a listed assistant app to the front is logged as a separate, weaker label.
4. Review page and shadow limits. The hourly cap of 3 and the cooldown live in `Core`. In shadow mode no offer is shown, so the cooldown starts after every surviving episode. The cooldown starts at 10 minutes and is frozen with the rule version. The page draws episodes at random from those that survive, shows the crops, generates the offer text when the user presses Send, and takes a mark of useful, not useful or unsure.
5. Metrics and unlock gate in `Core`. Daily counts return here, computed from the logs. Share of reviewed episodes marked useful, share of help-wanted moments that an episode preceded, episodes per hour of capture, and the section 5 unlock calculation with its day-resampling bootstrap and per-rule floor.

The run has two periods. In the tuning period, rules may change. Then one rule version is frozen. The evaluation period lasts at least 7 days after the freeze and continues until 100 reviewed episodes from that period would have survived the hourly cap and the cooldown. If it reaches 28 days without them, the result is inconclusive.

Pass check: the section 5 gate, computed only on those episodes. Unsure counts as not useful. Too few episodes is inconclusive and offers stay off.

### Section 5. Stepping in, unlocked

Goal: offers appear only when they are usually wanted.

Pull requests:

1. Offer mark. A small mark near the cursor that never takes focus. One key accepts it, which sends the context and opens the answer panel. Ignoring it dismisses it.
2. Live gate and limits. This connects the unlock calculation from section 4 to the live offer path. Unlock needs at least 100 reviewed evaluation-period episodes of the frozen rule version that would have survived the hourly cap and the cooldown, with at least 70% useful and a 95% lower bound of at least 60%. The bound comes from a bootstrap that resamples whole days. A rule with under 20 reviewed episodes, or with fewer than half of them useful, stays off. At most 3 offers an hour. In live mode the cooldown starts after an ignored offer.
3. Automatic off. A live offer counts as useful when the user accepts it. Stepping in turns itself off when fewer than 6 of the last 20 offers were accepted, and per app when the user turns it off there.

Pass check: the live period ends at 30 shown offers, at automatic off, or when the user turns stepping in off everywhere, whichever comes first. Automatic off or that user action is a fail. Otherwise, at least 16 of 30 accepted is a pass and fewer than 16 is a fail. A live period that reaches 28 days with fewer than 30 offers is inconclusive.

## 8. Main risks

1. Webcam gaze is too inaccurate on this setup. Section 1 measures this before anything depends on it. Cursor signals and the ask feature work without gaze.
2. The signals do not describe what the user is doing. Section 2 measures this per signal type.
3. Crops do not improve answers. Section 3 measures this, accepts equal answers at lower cost as a result, and falls back to a plain screenshot otherwise.
4. Interruptions annoy. Shadow mode, the gate, the hourly cap and the automatic off limit this.
5. Privacy. The app sees the screen and the user's face. The rules in section 5 of this document are closed lists, and CI and `verify` check the ones that can be checked.
6. Reviews grow the scope. A review may cut freely and must justify additions.
7. The user's time. Sections 1 to 5 need calibration, about 210 signal marks, up to 100 rated questions, up to 100 more rated pairs if gaze is tested, and at least 100 episode reviews. If that is too much, the gates stay closed.

## 9. Open items

- Repository name and whether it is public or private.
- Whether the user wears glasses, which changes what to expect from section 1.
