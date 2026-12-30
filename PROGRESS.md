# Progress

## 2026-10-23 — Claude (session for Vish)

Renamed the repo from Visprflow to VishPrompt, keeping the runtime identity (see DECISIONS.md D1).
Folders, files, Xcode project/targets/scheme/module, `.app` name, Makefile, `TEST_RUNNER_VISHPROMPT_*`
switches, scripts, tests, docs and the GitHub description now say VishPrompt. Bundle identifiers,
the history path, the Keychain service, the defaults keys and the `Visprflow Dev` certificate are
unchanged. The remaining `Visprflow` strings in tracked files are those identifiers plus the
"formerly Visprflow" notes.

Evidence: `gh repo view agentwolf27/vishprompt --json description -q .description`
```
VishPrompt — a macOS dictation pipeline: speech to structured prompts, routed to coding agents
```

Evidence: `make test`
```
Executed 393 tests, with 20 tests skipped and 0 failures (0 unexpected) in 12.041 (12.675) seconds
** TEST SUCCEEDED **
```

Evidence: `make verify-stt`
```
STT latency: 219ms for 14.1s of audio (64x realtime)
Executed 6 tests, with 0 failures (0 unexpected) in 8.096 (8.103) seconds
** TEST SUCCEEDED **
```

Evidence: `make verify-test-can-fail` (exit 0; the inner `make test` with the canary set fails as it should)
```
** TEST FAILED **
make[1]: *** [test] Error 65
```

Evidence: `make verify-ocr` and `make release`
```
test-class: ScreenshotOCRTests passed (Executed 5 tests, with 0 failures)
** BUILD SUCCEEDED **
build/Build/Products/Release/VishPrompt.app
```

Not re-run here: `make verify-memory`, `make verify-latency` and the per-class `make test-class`
outcomes (all are subsets of the passing `make test`, or unchanged in substance). The outcome
`ls ~/Applications/VishPrompt.app` fails until `make install` is run after this merges; the
installed app is still `~/Applications/Visprflow.app`.

## 2026-10-23 — Claude (session for Vish) — correction

Corrects the entry above: `dev` moved by four commits (a3711bd, 501cb14, 4f2b560, 7fe867e) while
PR #23 was open, so the rename was redone on top of 7fe867e, then rebased onto 316fdca , onto d76efd6, 36789ce and 43589be (each time the new files moved into the renamed folders). The four new files landed in the
renamed folders. Same decision (D1), same scope.

Evidence: `make test`
```
Executed 450 tests, with 20 tests skipped and 0 failures (0 unexpected) in 16.127 (16.353) seconds
** TEST SUCCEEDED **
```

Evidence: `make verify-stt`
```
Executed 6 tests, with 0 failures (0 unexpected) in 53.008 (53.014) seconds
** TEST SUCCEEDED **
```

Evidence: `make verify-test-can-fail` — inner run `** TEST FAILED **`, target exit 0.

Evidence: `make release`
```
** BUILD SUCCEEDED **
build/Build/Products/Release/VishPrompt.app
```

## 2026-10-23 — Claude (chassis tap probe)

Does reading the palm-rest accelerometer need Input Monitoring? No. A throwaway app
(`com.vish.visprflow.tapprobe`, hardened runtime, signed "Visprflow Dev", no grants), launched
with `open` so it is its own responsible process, opened the usage-3 device and read it after
writing the driver's three properties. Run from the shell, the same binary inherits the parent
app's grants, so only the `open` run counts.

Evidence: the probe's output, `open -W -n TapProbe.app`
```
{"accessibility":false,"device":"present","driverPropertyWrites":{"ReportInterval":0,"SensorPropertyPowerState":0,"SensorPropertyReportingState":0},"firstSampleG":[0.0863037109375,-0.5131988525390625,-0.857666015625],"inputMonitoringPreflight":false,"openStatus":"0x00000000","reportsIn3s":2395,"zRangeG":[-0.85833740234375,-0.8457794189453125]}
```

Evidence: the same probe before the driver writes (matched by a `Product` name this macOS doesn't set): `"openStatus":"0x00000000","reportsIn3s":0`. Opening alone streams nothing.

## 2026-10-23 — Claude (chassis tap, step 1: the sensor)

`SPUAccelerometer` reads the palm-rest accelerometer in the app: found by vendor page 0xFF00,
usage 3 and a 22-byte report; the driver matched by usage 3; 800 Hz active, 100 Hz idle; a
watchdog re-arms the driver if the rate sags below half. Not wired to anything yet.

Evidence: `make verify-sensor`
```
PROBE sensor: active 796 Hz, idle 99 Hz, median 1.002 g
	 Executed 1 test, with 0 failures (0 unexpected) in 6.342 (6.344) seconds
```

Evidence: `make test-class C=SPUAccelerometerTests` — `test-class: SPUAccelerometerTests passed` (3 tests).

Evidence: `make test` — `Executed 467 tests, with 21 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-23 — Claude (chassis tap, step 2: the detector, first half)

`TapDetector` is pure (no IOKit, no clock): high-pass, adaptive floor, echo guard, handling and
tilt rejection, double-tap window, burst guard, and key/click suppression. `make record-taps`
is a guided recorder. Only the idle recording is real so far (10 s, this Mac, 7,959 samples,
high-passed noise median 1.2 mg, max 5.2 mg); the tap cases are synthetic knocks laid over it.
The plan line for Tap 2 stays unticked until Vish's real taps are recorded and pass.

Evidence: `make test-class C=TapDetectorTests` — `Executed 12 tests, with 0 failures`.

Evidence: `make test` — `Executed 479 tests, with 21 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-23 — Claude (chassis tap, step 3: the gesture, the setting, the power rules)

A palm-rest double tap is a `chassisTap` event in `HotkeyGesture` (a toggle press plus its
release), delivered by `HotkeyMonitor.reportChassisTap()` on the main thread. `ChassisTapTrigger`
owns the sensor, samples only when `ChassisTapPower.shouldSample` holds, and drops a double tap
within 0.4 s of a key press or click, read from the window server's last-input ages (a grant-less
app reads the same ages as the shell: no permission). Off by default; the Settings toggle is
hidden without the sensor; the capsule says "Started by a tap · double-tap again to stop · esc".

**Correction to step 1.** `make verify-sensor` reported idle at 99 Hz, but that was timing luck:
logging the rate every 0.5 s shows the driver goes back to 800 Hz about a second after each
change to 100 Hz (`98 100 472 796 798 796 …`). The HID event system is also a client of the
driver; setting the rate through it is refused (the service is motion-restricted). The watchdog
now checks every 0.1 s and pulls the rate down again, and caches the driver instead of searching
the registry each time. Idle now averages 129 Hz, and the check allows up to 400.

Evidence: `make verify-tap-cpu`, six runs (the first three before the driver was cached)
```
PROBE tap cpu: 0.94% of one core sampling, 0.05% without, 0.89% for the trigger
PROBE tap cpu: 0.94% of one core sampling, 0.06% without, 0.88% for the trigger
PROBE tap cpu: 0.83% of one core sampling, 0.05% without, 0.78% for the trigger
PROBE tap cpu: 0.78% of one core sampling, 0.05% without, 0.73% for the trigger
PROBE tap cpu: 0.81% of one core sampling, 0.04% without, 0.76% for the trigger
PROBE tap cpu: 0.83% of one core sampling, 0.03% without, 0.81% for the trigger
```
At a steady 800 Hz it was 1.97%. Under the 1% target, without much room.

Evidence: `make verify-sensor` — `PROBE sensor: active 795 Hz, idle 129 Hz, median 0.994 g`.

Evidence: `make test-class C=ChassisTapGestureTests` passed (12 tests); `TapPipelineTests` passed (2);
`make test` — `Executed 494 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-24 — Claude (Home window, step 1: the window, sidebar and theme)

One VishPrompt window replaces the History window. The menu's "Open VishPrompt…" and ⌘Y open it.
It has a sidebar (Home, History, Dictionary, Settings, and the "To talk" footer) and the warm
light and dark themes from the mockup, following the Mac unless Settings → Appearance picks one.
Home shows the greeting and today's counts from real rows, with today's four most recent as
read-only cards. History is still the step-4 list until the next step. Dictionary shows the
current repo's words, read-only, because there is no user-editable word list. Settings has
Appearance and "More settings…", which opens the existing window.

Evidence: `make test-class C=HomeWindowTests` — `test-class: HomeWindowTests passed` (7 tests).
The snapshot checks read the rendered pixels: light background 250,248,245 (#FAF8F5), dark
background 26,25,24 (#1A1918), dark sidebar 21,20,19 (#151413).

Evidence: `make test` — `Executed 501 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-24 — Claude (Home window, step 2: the cards)

Every saved dictation on Home and History is now a card showing:
- the time, the app (the app in front at key-down; for older rows, the destination) and the
  mode (Dictate, Smart paste, Edit by voice, Screenshot fix; older rows read theirs from the
  level);
- "Stayed on this Mac" or "Sent to Claude" from the stored provider, or "Not recorded" for rows
  from before it was stored;
- Copy, which says Copied for 1.4 s; "What you said" with its own Copy; pin; and delete, with
  Undo.

Migration v3 adds `app`, `mode` and `pinned`. History searches the text, what was said, the app
and the mode, and groups Pinned, Today, Yesterday and dates. The arrow keys move the selection,
Return pastes the selection again and ⌘C copies it. The old History view is removed.

Correction: `SmartPasteHistoryTests` and `SelectionEditTests` cast every column of a row to
String, which traps on the new integer `pinned` column. They now collect text values only, as
their doc comments say.

Evidence: `make test-class C=HistoryCardTests` — `test-class: HistoryCardTests passed` (11 tests).

Evidence: `make test` — `Executed 512 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-24 — Claude (Home window, step 3: the Settings cards)

Settings in the window is now four cards, each wired to a setting that already existed:
- How you start talking: the trigger's key cap, and the palm-rest switch, which drives
  `AppState.setChassisTapEnabled` and on a Mac without the sensor says so and is disabled.
- Where the rewrite runs: three rows that set `ProviderPolicy.compilePath`. "On this Mac" sets
  the offline policy; a quick-cleanup path set elsewhere is kept.
- What can leave this Mac: audio and screenshot images are Never; your words say "Nothing leaves"
  only under the offline policy.
- Appearance.

Dictionary shipped in step 1 (the repo's words, read-only, saying there is no list of your own
yet). The sidebar footer offers the palm rest only when it is on and the sensor is present.

Evidence: `make test-class C=SettingsCardTests` — `test-class: SettingsCardTests passed` (7 tests).

Evidence: `make test` — `Executed 519 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-24 — Claude (Home window, step 4: history retention)

Settings → Appearance → "Keep history for": 30 days, 60 days, 90 days or Forever, with the
history file's size on disk (WAL included) under it.
- Pruning deletes unpinned rows older than the period, and their timings, from the local SQLite
  only. It runs at launch and every 24 hours, after the app's test-host guard, so a test run
  never touches the real file.
- Forever deletes nothing, and pinned rows are never pruned under any period.
- The first read decides the default and saves it: an install with history keeps Forever (this
  one), a new install keeps 90 days.
- A shorter period that would remove anything asks first, with the real count ("This removes 2
  items older than 30 days. Pinned items stay."). A longer one applies at once.

Evidence: `make test-class C=RetentionTests` — `test-class: RetentionTests passed` (10 tests).

Evidence: `make test` — `Executed 529 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-25 — Claude (chassis tap fix 1: the trackpad)

Vish: "the palm rest tap works on the mouse pad when i double tap and hold it not the sides of
the mouse where the mouse dont exist". Reproduced from the app's own log of his session:
`Double tap on the palm rest` eight times from 14:25 to 14:29, and only two `Double tap ignored`
(key or click 0.04 s and 0.27 s from the knock). The suppression read key presses and clicks
only. A trackpad tap or hold raises touch (gesture) events and no click, and a Force Touch
press fires the Taptic Engine, a clean knock to the accelerometer.

The window server's per-type ages answer for touch (29) and pressure (34) with no permission.
A grant-less probe read `gesture29 0.08 pressure34 0.08` while the trackpad was in use, and
`key 24.33`. `TapInputGuard` now watches keys, clicks, scrolls, trackpad touches and Force Touch
pressure. The sensor's clock matches uptime (`sensor t 32153.821  uptime 32154.131` after a
0.3 s wait), so the window is measured on one clock.

Evidence: `make test-class C=TapInputGuardTests` — `test-class: TapInputGuardTests passed` (4 tests).

## 2026-10-25 — Claude (chassis tap fix 2a: Vish's recordings, the click veto, handling)

Vish recorded all seven scenarios on his Mac14,7, sitting on a bed under a blanket. Measured
with a 13 Hz high-pass:
- Left-side taps: mostly 10–17 mg, the same size as the resting noise (idle reaches 8.6 mg),
  with three firm hits of 0.06–0.37 g that ring for 0.4–0.9 s.
- Right-side taps: 0.03–0.19 g, one at 0.54 g, ringing 0.2–0.6 s.
- Trackpad clicks: 0.016–0.055 g.

On the bed no band from 13 to 200 Hz separates the light taps from noise (the ratio of the
weakest tap to the idle maximum is 0.98–1.07). The clicks shake mostly sideways (z share
0.05–0.36), while firm palm-rest taps push down (z 0.69–0.96). An attack-based prototype
caught some doubles but also fired on a bump in idle and in handling, so it is not shipped
without desk data.

**Clicks:** `clicks.csv` holds 20 s of trackpad clicks with the left-click age polled every
5 ms, and has not one mark. The same poll caught 101 key presses in `typing.csv`. Trackpad
clicks never reached the hardware-level counter the old veto read. `TapInputGuard` now also reads
the session-level counters and watches mouse releases, on top of fix 1's touch and Force Touch
events. Whether a click now reaches the veto needs a recording made with the new recorder,
which marks touches.

**Handling:** the one false fire on the negative files ("handling", 10.2 s, live rate) was a
knock 1.2 s after the Mac was moved. The quiet period after handling goes from 0.8 s to 1.5 s.

The detector's synthetic tests now use the quiet desk idle (`idle-desk.csv`), because Vish's idle
has a bump in it.

Evidence: `make test-class C=TapRecordingTests` — `test-class: TapRecordingTests passed`:
```
PROBE live idle: 0 before the input veto, 0 after
PROBE live single: 0 before the input veto, 0 after
PROBE live typing: 1 before the input veto, 0 after
PROBE live clicks: 0 before the input veto, 0 after
PROBE live handling: 0 before the input veto, 0 after
PROBE live double-left: 0 fired
PROBE live double-right: 0 fired
```
The two positive files fire nothing on the bed. Tap fix 2 stays unticked until desk recordings
show doubles firing.

Evidence: `make test` — `Executed 537 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-25 — Claude (palm-rest gestures: planned, side separation measured)

The plan for user-chosen palm-rest gestures is frozen and queued behind the detector, which
waits for desk recordings. Measured on Vish's bed recordings, using the direction of each knock's
first push (the first 25 ms, high-passed at 13 Hz):

Evidence: `python3 -I side.py double-left.csv double-right.csv` (scratch script, recordings in Fixtures/taps)
```
knocks >0.012g: left 6, right 13 | x-sign rule 68% | nearest-centroid (leave-one-out) 42% | chance 68%
knocks >0.030g: left 5, right 16 | x-sign rule 71% | nearest-centroid (leave-one-out) 52% | chance 76%
```
Left and right are at chance on the bed, so the calibration gate would keep the side rows locked
there.

## 2026-10-25 — Claude (chassis tap fix 2b: the detector, tuned on desk recordings)

Vish recorded double-left, double-right, single and clicks at a desk.
- **Doubles:** a tap rises from about 5 mg to 0.1–0.5 g within 10 ms and dies down within about
  0.25 s, and the second tap lands 0.28–0.31 s after the first.
- **Clicks:** 8–17 mg, with 18 click marks this time; on the bed there were none.

What changed in `TapDetector`, each change from a case in the recordings:
1. **Tilt is judged at decision time.** A ~300 ms posture is compared against the gravity before
   the first knock, not a 30 ms average at the end of the knock: a firm tap swings the chassis
   without changing how it sits. Desk left went from 1 to 6 doubles. The limit is 0.08 g.
2. **A second tap inside the first one's ring starts its own knock:** a rise to 60% of the peak
   after the ring dipped below 35%.
3. **A real second tap is at least 40% of the first's peak.** A bounce in a bump's ring is weaker.
4. **Bug fix:** a pending first knock was thrown away while the second was still being measured,
   because a knock joins the list only when its capture ends. Desk right went from 2 to 4.
5. **The first tap must start from stillness:** the shaking just before it under 30% of its peak.
   This drops wobbles in a long settle on the bed.
6. **Handling is a change in posture.** Posture drifting more than 0.03 g from gravity, while no
   knock rings, opens the handling window. A long ring, or a knock inside the window, no longer
   extends it, which used to keep the detector deaf for seconds.

`bed/idle` holds one real double knock at 5.63 s (185 and 154 mg, 0.20 s apart), shaped exactly
like a double tap. The test pins it rather than pretending a detector can drop it.

Evidence: `make test-class C=TapRecordingTests` — passed:
```
PROBE desk/double-left: 6 at 800 Hz ["1.28", "4.64", "7.99", "11.18", "14.70", "18.09"], 6 live; rejected [:]
PROBE desk/double-right: 4 at 800 Hz ["1.14", "8.59", "14.89", "18.31"], 4 live; rejected ["right after handling": 3, "rang too long": 1]
PROBE desk/single: 0 at 800 Hz [], 0 live
PROBE desk/clicks: 0 at 800 Hz [], 0 live; rejected ["began in shaking": 1]
PROBE bed/single, bed/typing, bed/clicks, bed/handling: 0 at 800 Hz, 0 live
PROBE bed/idle: 1 at 800 Hz ["5.82"], 1 live
PROBE bed/double-left: 1 at 800 Hz ["8.73"], 1 live
PROBE bed/double-right: 4 at 800 Hz ["2.20", "2.87", "4.26", "18.74"], 3 live
```

Evidence: `make verify-tap-cpu` — `PROBE tap cpu: 0.40% of one core sampling, 0.02% without, 0.38% for the trigger`.
Evidence: `make verify-sensor` — `PROBE sensor: active 796 Hz, idle 99 Hz, median 0.997 g`.
Evidence: `make test` — `Executed 538 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

Tap fix 2 stays unticked until a trackpad recording (hold, Force Touch, scroll) backs "nothing
fires from the trackpad".

## 2026-10-25 — Claude (correction: there is no desk data)

**Corrects** the entry "chassis tap fix 2b: the detector, tuned on desk recordings", PR #45 and
its commit message. Vish: "i wasnt at the desk i was on my bed the whole time". The four files
recorded 16:53–16:55 (double-left, double-right, single, clicks) are a **second bed session**.
- `Fixtures/taps/bed/` is now `bed1/`, `Fixtures/taps/desk/` is now `bed2/`, and
  `idle-desk.csv` is now `idle-quiet.csv` (where that Mac sat on 2026-10-23 is not known).
- `make record-taps` has no default surface any more, so a session has to be named.

The detector's results stand; only the label changes. Second session: left 6 of 6, right 4 of 6,
nothing from its single taps or clicks. Negatives in both sessions: nothing, except the real
double knock in bed1/idle.

Left vs right, measured properly, per tap (both taps of each double, onset = an envelope rise
over 30 mg to 4× its value 10 ms earlier), leaving one tap out:

Evidence: `python3 -I side2.py bed2 bed1` (scratch script, run in Fixtures/taps/)
```
bed2: 12 left taps, 12 right taps (peaks L 0.38 g, R 0.14 g) | chance 50%
   first-push direction   centroid  96%  logistic  96%  5-NN  96%
   axis energy            centroid 100%  logistic 100%  5-NN 100%
   all features           centroid 100%  logistic 100%  5-NN 100%
bed1: 5 left taps, 14 right taps (peaks L 0.29 g, R 0.14 g) | chance 74%
   first-push direction   centroid  42%  logistic  63%  5-NN  53%
   all features           centroid  53%  logistic  47%  5-NN  68%
```
Both are bed sessions: the difference is within the bed (how firm, where), not the surface. In
bed2 the left taps were much firmer than the right, so part of that separation may be strength
rather than side. There was no gyro in these recordings. The gestures plan's calibration gate
measures each run as it happens, so it decides per session. Until desk recordings exist, the
default is "either side".

## 2026-10-25 — Claude (palm-rest gestures, step 1: mapping, and triple vs double)

Each gesture (double-tap either side, triple-tap; left and right come with calibration) maps to
Off, Dictate, Smart paste, Edit selection or Fix screenshot, saved on this Mac. Everything is Off
until the palm rest is turned on; the first time, double-tap → Dictate.
- **Dispatch uses the existing entry points.** Dictate is the hands-free tap session. Smart paste
  and Edit start the same capture and send the same `.smartPaste` / `.editSelection` action as
  fn+V and fn+R. Fix screenshot is fn+V's screenshot path when the clipboard holds an image. It
  says "No screenshot on the clipboard…" when it doesn't: the one new line of copy, because no
  existing message covered it.
- **Triples.** With a triple assigned, the detector waits out the double window (0.45 s) before
  calling a double, so a triple never also fires the double.

Turning triples on exposed two false gestures in the first bed session, and both are fixed:
- a run of eight knocks 0.1 s apart (single taps file, 13.6–14.3 s): a gesture's first knock
  now needs 0.5 s of no knocks before it;
- a "triple" whose last two knocks were 0.09 s apart (handling): knocks must now be at least
  0.12 s apart.

A weak third knock spoils the gesture instead of being dropped, and each knock of a triple must
reach 50 mg.

The cost: the first session's right-side file now fires 0 (it was 4), because its light taps came
in runs. It was measured, not required. The second session is unchanged at 6 of 6 and 4 of 6.

Evidence: `make test-class C=PalmGestureTests` — `test-class: PalmGestureTests passed` (12 tests).
Evidence: `make test` — `Executed 550 tests, with 22 tests skipped and 0 failures`; `make release` passed; `make verify-tap-cpu` — `0.50% for the trigger`.

## 2026-10-25 — Claude (palm-rest gestures, step 2: the side calibration gate)

The detector now records each knock's shape in its first 20 ms: its strongest push (direction),
the share of its energy on each axis, and the average sign of each axis over its first six
samples. `SideCalibration` classifies calibration taps by the nearest side centre, leaving one
out, and unlocks the left and right rows only at 95% or better. It is stored per Mac (keyed by
hw.model) and can be forgotten. Once unlocked, a double is placed left or right only if both its
knocks clearly agree (each at most 70% of the distance to the other side's centre); otherwise it
is not run.

**Changed from the plan: 10 taps a side, not 5.** Five a side from Vish's first bed session,
whose sides are at chance over every knock, scored 100% by chance and would have unlocked.

Evidence: `make test-class C=SideCalibrationTests` — passed:
```
PROBE bed1 with 10 taps a side (10 left, 10 right heard): 65% → locked
PROBE bed1 with 99 taps a side (10 left, 15 right heard): 68% → locked
PROBE bed1 with 5 taps a side (5 left, 5 right heard): 80% → locked
PROBE bed2 with 10 taps a side (10 left, 10 right heard): 95% → unlocked
PROBE bed2 with 99 taps a side (12 left, 11 right heard): 96% → unlocked
PROBE bed2/double-left: 6 doubles, 6 placed left, 0 on the wrong side, 0 not placed
PROBE bed2/double-right: 4 doubles, 4 placed right, 0 on the wrong side, 0 not placed
```
(The 80% for bed1 at 5 a side is with the early-sign feature added. Before it, the same five
scored 100%, which is what showed five was too few.) The placement check is in-sample: the
calibration taps come from the same files. A real calibration run on another day is the honest
test.

Evidence: `make test` — `Executed 558 tests, with 22 tests skipped and 0 failures`; `make release` passed.

## 2026-10-25 — Claude (palm-rest gestures, step 3: the Palm rest card)

Settings has a Palm rest card of its own: the switch; a row per gesture with a picker (Off,
Dictate, Smart paste, Edit selection by voice, Fix screenshot); How firm a tap (Light, Normal,
Firm); a Test area that shows the gesture it heard and runs nothing; and Left and right, with the
calibration run (five double-taps a side), the saved result either way, and Recalibrate.
- Normal is exactly the tuning every tap test ran on. Light and Firm move only the two onset
  thresholds. Firm (30 mg) still hears the second bed session's doubles (left 6, right 5) and
  nothing from either session's clicks, typing or single taps.
- A pure `PalmRoute` decides what a heard gesture becomes (near input, calibration, test, side
  unclear, run), so the Test area and calibration are tested without the sensor.
- Leaving Settings, closing the window or turning the palm rest off ends a test or calibration,
  so taps go back to running their actions.
- On a first unlock both side rows start with what the either-side row did; a recalibration never
  overwrites a choice. A failed run is saved too, and the card shows the locked reason.

Evidence: `make test-class C=PalmRestCardTests` — passed (12 tests), with
```
PROBE firm bed2/double-left: 6 doubles
PROBE firm bed2/double-right: 5 doubles
PROBE bed2 run: Calibrated 25 Oct 2026: this Mac told your sides apart 95% of the time.
```
The first bed session's knocks through the run keep the side rows locked and show the reason.

Evidence: `make test` — `Executed 570 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-25 — Claude (trigger safety: copy and paste must never be eaten)

Vish: "cant really copy and paste text due to the vishprompt hotkeys". His saved trigger was Left
Command (`triggerKeyV2` = keyCode 55, flagMask 8), so every ⌘C and ⌘V held the trigger, and a ⌘V
within a second read as the fn+V Smart Paste gesture: the V was swallowed and VishPrompt pasted
the clipboard itself. The leader session reset him to fn by hand; the app now stops it:
- Left Command, Left Option, both Controls and both Shifts are refused as the trigger, with the
  reason shown where the key is chosen. Right Option, Right Command, fn and the F-keys stay.
- A saved refused key is replaced by fn at launch (`TriggerStore.load`), with a note on Home
  until dismissed.
- Another key within 150 ms of the trigger is a shortcut, whatever the trigger (fn+Delete is
  forward delete); with Right Command or Right Option it is one at any time. The capture is
  cancelled silently and the key goes through. Hands-free and a hold already made a Smart Paste
  or an edit are left alone.
- V and R are chords only with fn or an ordinary key; with Right Command held, V is ⌘V.
- With Right Command or Right Option the capsule waits 150 ms before appearing, so it does not
  flash on every shortcut. fn and ordinary keys show it at once, as before.
- The Settings card says when macOS also acts on fn (Globe → emoji, input source or dictation;
  Apple's dictation on, whose shortcut can be fn twice) with a button to Keyboard settings. On
  Vish's Mac: no Globe setting stored (macOS default, the emoji picker on a tap) and Apple's
  dictation off (symbolic hot key 164 disabled).

The overlap audit is in PR #50. One thing is reported, not changed: the preview card's keys
(Return, Tab, ⇧Tab, Esc, R, ↑↓, 1–4, unmodified only) are intercepted while the card is on
screen, globally, because the overlay is a non-activating panel that never has focus; the card
goes away on its own after 90 s.

Evidence: `make test-class C=TriggerSafetyTests` — passed (11 tests): refusal and reasons; a saved
Left Command comes back as fn with a note until dismissed; an allowed trigger is kept; chords only
for fn and ordinary keys; a key right after the trigger, with Right Command at any time, cancels
silently; fn keeps dictating; hands-free typing is left alone; fn+V still works; the hint copy.
Evidence: `make test` — `Executed 581 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-25 — Claude (hands-free stop: when I stop talking, or when I tap again)

Vish, using the palm-rest tap: "it stops when I stop talking… Can we also add a customization
where the user can choose whether it just stops right after they stop talking or they have to
double tap it again". Settings → How you start talking → "When hands-free stops":
- When I stop talking: the silence timeout ends it after a pause of 1.2 s (what the app always
  did, and the default), 3 s or 5 s.
- When I tap again: no silence stop at all. It ends on the stop gesture, the trigger key, Escape,
  or the five-minute ceiling, which already ends a locked session through the gesture machine.
It applies to every hands-free start (the fn double-tap and the palm-rest gestures), is read at
each key-down, and the capsule says which: "stops when you pause" or "double-tap again to stop" /
"tap fn to stop". Nothing about audio leaving the Mac changes.

Evidence: `make test-class C=HandsFreeStopTests` — passed (8 tests): the default; saving; the pause
length honoured at 1.2, 3 and 5 s and never in tap-again mode; both modes end from each start; the
ceiling ends a tap-again session; the four capsule statuses; the card drives the setting.
Evidence: `make test` — `Executed 589 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-25 — Claude (Step 0, part 1: which app or site each dictation went to)

Migration v4 adds `bundleId` and `urlHost` to every dictation row: the focused app's bundle id
from key-down, and for a browser the front tab's host once the slow context is joined. The
destination id stays the formatting family. `AppIdentity` groups per-app settings and stats by
the site in a browser and the bundle id elsewhere, and names them (Slack, Messages, claude.ai,
ChatGPT, Gemini; an unknown site by its host; an unknown app by the name macOS gives it, never a
bundle id). History cards now say "claude.ai" rather than "Google Chrome". Older rows have no
identity and keep reading as before. Retention deletes the columns with the row.

Evidence: `make test-class C=AppIdentityTests` — passed (7 tests), including
`PROBE migrated a copy of the real history: 30 rows` (a copy of Vish's own file, every row kept,
both columns present) and a v3-shaped database migrated the same way.
Evidence: `make test` — `Executed 594 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-25 — Claude (Step 0, part 2: the outcome signals)

Migration v5 adds to every dictation row what the app already saw but dropped: the first key on
the preview (Return, Tab, ⇧Tab, R, Esc, or a level number), every level tried in order and the
one inserted, ⌘Z within 30 s in the app the text went into, copies of the output and of what
was said and paste-again from History (counted onto the row), and where the text came from
(spoken, clip, selection, screenshot). Short Escape cancels, which write no row, are counted per
day in the defaults. "Accepted as-is" is defined on the row: inserted, Return first (or no
preview), one level, no undo.

⌘Z needs no new permission: the event tap already receives every key-down, and the key is never
swallowed. The app cannot know the undo was of its paste, so the column is `undoWithin30s`, named
as the signal it is. Not done, and said so: reading the field back after a paste. The menu bar's
"Last dictation → Copy / Paste again" is not counted (it does not know the row).

Evidence: `make test-class C=OutcomeSignalTests` — passed (9 tests): the first decisive key and
not scrolling; levels tried once in order; provenance; accepted-as-is; the undo window; signals
counted on their row and undo marked once; a v4 row migrates with no signals and retention takes
them with the row; short cancels per day with the ninety-day drop; a card's copy names its row.
Evidence: `make test` — `Executed 603 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-25 — Claude (Step 0, part 3: "How each app is going" on Home)

Under the recent cards, Home shows per app or site with ten or more dictations in the last
seven days: how many, and the share taken as they came (inserted, Return first or no preview,
one level, no undo within 30 s). Real rows only; rows from before identities were stored group
by the app's name. Below it, in plain words, what "as they came" means and how many short
cancels there were that week. With fewer than ten for every app, it says when it will show.

Evidence: `make test-class C=AppStatsTests` — passed (6 tests): counts and shares from the last
seven days, most used first; fewer than ten hidden; cancelled and undone rows count as dictations
but not as accepted; older rows group by name; a site splits from its browser; Home renders the
section in both themes and the empty state.
Evidence: `make test` — `Executed 609 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-25 — Claude (Step 0, part 4: writing rules per app)

Settings has a "Writing rules per app" card: every app or site with an identity on its rows,
most used first, each with a free-text rule ("no greetings, lowercase is fine") saved under its
`AppIdentity.key`. `AppRules.apply` swaps the rule into the destination's existing `instructions`
slot at the one place the run picks its destination, so the rewrite and a Smart Paste both carry
it; an app with no rule keeps its family's, and the field's placeholder says which. Nothing
automatic writes here, and nothing new leaves the Mac: the rule travels where the family's
instruction already did.

Evidence: `make test-class C=AppRulesTests` — passed (5 tests): a rule is saved trimmed and blank
removes it; an app's rule replaces the family's and nothing else, and Messages keeps the family's;
the rule reaches `<instructions>` in the rewrite and `<destination_instructions>` in a Smart
Paste; the card lists apps most used first with their families and saves where the run reads;
the card renders in both themes.
Evidence: `make test` — `Executed 614 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-25 — Claude (README for launch)

The hold is lifted (the LinkedIn post is being prepared, and its first comment links the repo).
The README now describes what is built: the Home window (History cards with Copy, What you
said, pin, delete and search; Return pastes again; Dictionary read-only; keep history 30, 60, 90
days or forever), the Settings cards, the palm-rest gestures (motion sensor, never the mic; off
by default; left and right only after calibration; when hands-free stops), writing rules per
app, the trigger-key safety, and what the local file keeps about each dictation. Test counts are
gone from it; the status table lists nothing unbuilt as working, and names "learning from your
edits" as deliberately not built. Visitors see `dev`, GitHub's default branch, so the README is
live on merge; `main` is untouched.

Evidence: a link check over the README found every image and file present; `grep -q "palm rest" README.md` exits 0.

## 2026-10-26 — Claude (unwanted sessions, part 1: what started it)

Vish's five unwanted sessions on 2026-10-26 could not be traced: no row and no log line said
what started a dictation. Now migration v6 adds `startSource` to every row (fnHold, fnDoubleTap,
palmDouble, palmTriple, palmLeft, palmRight), the log says "Dictation started: <source>" at each
start, and every accepted palm gesture is logged with how many knocks, how long they spanned and
each knock's peak in mg. The cause of his sessions stays the likeliest one, not a proven one.

Evidence: `make test-class C=StartSourceTests` — passed (4 tests): each gesture its own source;
the gesture machine tells a tap start from a key start; a row keeps its source and older rows
have none; every kept knock carries the strength the detector measured.
Evidence: `make test` — `Executed 618 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-26 — Claude (unwanted sessions, part 2: a tap-started session always previews)

The run now snapshots whether a palm-rest tap started it and, if so, ends in the preview card
whatever the destination: Safari, a chat window and Messages inserted straight away before.
Return inserts; Escape drops; an unanswered card copies the text, says so and goes away. Smart
Paste and screenshot fixes already previewed. A session the key started behaves as before.

Evidence: `make test-class C=TapSessionPreviewTests` — passed (4 tests): the decision for all
four cases; every palm source counts as a tap start and no key source does; the destinations
that insert straight away are the ones his sessions landed in; an unanswered card says the text
was kept, not inserted.
Evidence: `make test` — `Executed 622 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-26 — Claude (unwanted sessions, part 3: ending a session nobody is attending)

`TapSessionGuard`, checked by the meter loop thirty times a second, on tap-started sessions only:
nothing heard in the first 3 s drops the session silently (a new gesture event, `quietStart`,
and a new discard reason, `noSpeech`); in "When I tap again", 60 s without new words finishes it
through the ordinary silence stop, so it reaches the preview card. A key-started session is never
touched. A tap start plays the system "Tink" sound unless the new switch on the Palm rest card
turns it off. "Heard anything" is read from the capture's silence clock, which resets on any
sound above the threshold: a television counts as sound, so the 3 s rule ends silent false starts,
and the preview card (part 2) is what stops what the room said from landing.

Evidence: `make test-class C=TapSessionGuardTests` — passed (7 tests).
Evidence: `make test` — `Executed 629 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.

## 2026-10-26 — Claude (unwanted sessions, part 4: the false-start rate, measured and gated)

`PalmRestGate` pins the false double-tap rate over every `idle*` recording in `Fixtures/taps`,
replayed as the app samples with its input veto, and `TapFalseTriggerTests` recomputes it from
the files, so the pinned numbers cannot go stale. The gate passes only under one false start an
hour over at least two hours of such recordings. Today: two recordings, 20 s in all, one false
double (the real double knock in Vish's first bed idle), so the gate fails, the Palm rest card
says so in those numbers, the setting stays off by default, and the README says it. The recorder
gains a ten-minute `idle-long` step: the Mac left alone on the bed or a lap.

Evidence: `make test-class C=TapFalseTriggerTests` — passed (4 tests), with
`PROBE idle recordings: bed1/idle idle-quiet, 20.0 s, 1 false double taps` (give or take the
sample clock), the gate logic at its edges, the warning's numbers, and the default off.
Evidence: `make test` — `Executed 633 tests, with 22 tests skipped and 0 failures`; `make release` — `** BUILD SUCCEEDED **`.


## 2026-12-15 — Claude (rules audit for a second collaborator)

A collaborator joined, so every rule the repo follows was checked against what is actually
there. The house rules now sit in one place, CONTRIBUTING.md, each pointing at its source
(README, PLAN constraints, the self-merge decision, DECISIONS D1, Fixtures/secrets); the README's
Git workflow links to it. The graphify hooks in `.claude/settings.json` named
`/Users/vish/.local/bin/graphify`, which fails on any other Mac on every Read, Grep, Glob and
Bash call; they now find graphify on the PATH or in `~/.local/bin` and do nothing without it.
PLAN's test-suite line quoted the 177 tests of September; it now cites the last recorded run.
`.gitignore` listed `graphify-out/` twice.

Found and not changed here, because they are GitHub settings or need Vish:
- `main` and `dev` share no history (`git merge-base` finds none). `dev` starts again at the
  rename on 2026-10-23; `main` stops at the phase 0–3 promotion of 2026-09-08. "main receives
  only dev" cannot be done by a normal pull request until that is resolved.
- Neither `main` nor `dev` is protected, and the repository allows merge commits and squash
  merges, though the rule is rebase merge only.
- `project.yml` requires FluidAudio `from: "0.15.6"`, which accepts any 0.x release after it,
  and `Package.resolved` lives in the git-ignored `.xcodeproj`, so a fresh clone can resolve a
  newer FluidAudio than Vish builds with. PLAN's constraint calls it pinned.

Evidence: every test class named in PLAN, TASKS and README has a class in VishPromptTests; every
path they name exists; every `make` target they name exists except `eval` and `verify-egress`,
both in round-1 proposals that round 2 deferred. No tracked file matches a key, token or private
key pattern. The new hook command exits 0 with no graphify, and passes graphify's own exit code
through when it is found on the PATH or in `~/.local/bin` (checked with a stand-in that exits 2).
Not run: `make test` and `make release`, which need macOS and Xcode; this session ran on Linux.
`graphify update .` was not run: graphify is not installed here and nothing under VishPrompt/
changed.

## 2026-12-23 — Claude (VishPrompt lead session, Opus 5.6; review by a separate Opus agent)

The app now also looks for `claude` in `~/.local/bin`, where Claude Code's own installer puts it.
Before, someone who installed it that way was told the command was missing. The usual system
folders are still tried first, so an older Homebrew copy wins if both are there.

Evidence:
- `make test-class C=ClaudeCLIGeneratorTests` → "Executed 8 tests, with 0 failures", exit 0.
- `make test` → "Executed 636 tests, with 22 tests skipped and 0 failures", exit 0.
- With the new line taken out, the same class → "Executed 8 tests, with 3 failures", exit 2; then
  the line was put back.

Not checked: the installed app was not replaced, so nobody has seen it pick up the command there.

The golden set has 40 cases: 33 new ones, all invented, none a real dictation. Its old check only
counted files, so it would have passed without any case going through a rewrite model. The plan now
has two lines: the cases exist and pass the guardrails (ticked), and the set has been run through
a model (open; it needs a runner, and spends Claude usage). The README no longer says that every
prompt change runs these, because nothing does yet.

Evidence:
- `make test-class C=GoldenSetTests` → "Executed 6 tests, with 0 failures", exit 0.
- `make test` → 633 tests, 22 skipped, 1 failure, exit 2: `testFindsTheInstalledCommandOnThisMachine`,
  which `dev` has too. The fix is on `fix/claude-native-install`.

Not checked: how well the rewrite prompt does on any of the 40.

## 2026-12-23 — Claude (VishPrompt lead session, Opus 5.6), after the second review of the golden set

A separate Opus agent read the replaced cases. Two were unfair and are corrected: one expected
"right now", which nobody said, and one insisted on the figure 22 where the README allows words.
Two checks were made less brittle or more complete, and an old comment that said the compiler runs
against these on every prompt change is corrected. Rebased onto `dev`, which clears the failure in
the entry above.

Evidence:
- `make test-class C=GoldenSetTests` → "Executed 6 tests, with 0 failures", exit 0.
- `make test` → "Executed 636 tests, with 22 tests skipped and 0 failures", exit 0.

## 2026-12-23 — Claude (VishPrompt lead session, Opus 5.6), one golden case loosened

Case 41 insisted on "four of them", against the README's rule that a number may be a figure or a
word. It now checks for "role question" instead.

Evidence:
- `make test-class C=GoldenSetTests` → "GoldenSetTests passed", exit 0.
- `make test` → "Executed 636 tests, with 22 tests skipped and 0 failures", exit 0.

## 2026-12-20 — Claude (session for the collaborator: the Technical level)

Starting a dictation with "technical mode", "make it technical" or "translate to technical" now
compiles at a new `technical` level: FULL, plus naming what the speaker described in an
engineer's terms. The system prompt gets the level, a narrow exception to rule 4 limited to it,
and one example. It is off the Tab cycle, the number keys and the destination level picker
(`EditLevel.cycle`), routes and models like FULL, steps down to FULL on a guardrail rejection, and
always previews. On the local compile path the preview says it was only cleaned up. Golden cases
08–11 added, one of which must keep the speaker's words. `PreviewLevelCacheTests`' "⇧Tab undoes
Tab" now loops over the cycle, since Technical is deliberately not on it.

Evidence: the four new fixtures decode as JSON, contain their `mustContain` terms, and are under
twice their transcripts' length (python3 check, all 11 fixtures OK).

Not run: `make test`, `make test-class C=TechnicalLevelTests` and `make release`. This session ran
on Linux, without macOS or Xcode, so nothing here has been compiled. Run them on a Mac before
merging. The PLAN line stays unticked until they pass.

## 2026-12-23 — Claude (VishPrompt lead session, Opus 5.6; review by a separate Opus agent)

First build of the Technical level on a Mac, a read-only review by an agent that did not write
it, and fixes for what came up. **Corrects** the 2026-12-20 entry: it is compiled now, and a
rejected rewrite "steps down to FULL" only with no local cleanup to fall back on. In the app a
rejection goes to the light cleanup on this Mac first, and steps down one level only when that
cleanup cannot do the job.

Fixed: a level key held with "technical mode" no longer sends the phrase to the model; Shift keeps
every word, the phrase included ("prompt mode" too); the card says so when a technical rewrite was
rejected, for screenshot prompts as well; a screenshot prompt that fell back to the spoken words
says that. The README now says what the check cannot catch.

Evidence:
- `make test-class C=TechnicalLevelTests` → "Executed 26 tests, with 0 failures", exit 0.
- `make test` → "Executed 659 tests, with 22 tests skipped and 1 failure", exit 2. The one failure
  is `ClaudeCLIGeneratorTests.testFindsTheInstalledCommandOnThisMachine`. It is not from this
  branch: `claude` is in `~/.local/bin` on this Mac, which `dev` does not search either. The fix is
  on `fix/claude-native-install`.
- `make release` → "** BUILD SUCCEEDED **", exit 0. Built only, not installed.
- Broken on purpose, eleven ways; each new test went red for its own break, then the code was put
  back. For the last four: "shift strips phrase", "no technical note on screenshot", "no raw line
  on screenshot" and "raw flag not carried", each exit 2.

Not checked: no live model has rewritten a technical-mode dictation, and nobody has spoken one
into a microphone. Known limits, left as they are: only code-shaped invented words are rejected,
so "caused by a missing Redis cache" would pass and has to be caught on the card; "make it
technical and add a diagram" drops "make it technical" (Shift keeps it).

## 2026-12-23 — Claude (VishPrompt lead session, Opus 5.6), after the second review

The second review found an older bug on the same card. When every rewrite of what was said with a
screenshot was rejected, the card said "Stayed on this Mac." and history said "local", although
the words had gone to Claude. Both now go by what was sent, and history marks the row as a raw
fallback. **Corrects** the counts in the entry above, which were taken before this fix.

Evidence:
- `make test-class C=TechnicalLevelTests` → "Executed 28 tests, with 0 failures", exit 0.
- With the old rule put back → 6 failures, exit 2. With the check on empty words loosened → 4
  failures, exit 2. Each hit only its own new test; then the code was restored.
- `make test` → 661 tests, 1 failure, exit 2: the same `testFindsTheInstalledCommandOnThisMachine`
  as before, fixed on `fix/claude-native-install`.
- `make release` → "** BUILD SUCCEEDED **", exit 0. Built only, not installed.

Not checked: nobody has seen this card with a real rejected rewrite.

## 2026-12-23 — Claude (VishPrompt lead session, Opus 5.6), after the third review and a rebase

Rebased onto `dev`, which now has the `claude` location fix, so the one failure in the entries
above is gone. The third review (a separate Opus agent) found two more bugs, both fixed:
- Cancelling a card, or a failed paste, after every rewrite was rejected was stored as "Inserted
  as said". It keeps "Cancelled" or "Failed" now. Ordinary dictations had this bug before.
- The screenshot card worked out where the words went each time it was drawn, so changing Settings
  while it was open could make it say "Stayed on this Mac." It is now decided once, before sending.

Evidence:
- `make test-class C=TechnicalLevelTests` → "Executed 29 tests, with 0 failures", exit 0.
- `make test` → "Executed 665 tests, with 22 tests skipped and 0 failures", exit 0.
- `make release` → "** BUILD SUCCEEDED **", exit 0. Built only, not installed.
- With the status rule loosened, and with sent words read as local again → 2 failures and exit 2
  each time, only in the test written for it; then the code was restored.

Known gap: the card names only the first place the words went. If this Mac's cleanup is rejected
and a retry goes to the API, it still says this Mac. No test drives the whole screenshot path
through the controller, and nobody has seen these cards in the app.

## 2026-12-23 — Claude (VishPrompt lead session, Opus 5.6), where the words went is decided before sending

A normal dictation's card and history worked out where the words had gone from Settings, after the
rewrite came back. Changing Settings meanwhile could make them say "Stayed on this Mac." for words
that were sent. `dev` has this bug too. The choice is now made just before sending and kept with
the prompt. A separate Opus agent reviewed the fix and found no regression.

Evidence:
- `make test-class C=TechnicalLevelTests` → 30 tests, "TechnicalLevelTests passed", exit 0.
- `make test` → "Executed 666 tests, with 22 tests skipped and 0 failures", exit 0.
- `make release` → "** BUILD SUCCEEDED **", exit 0. Built only, not installed.
- With the card reading Settings again → 3 failures, exit 2; then the code was restored.

Known bug, older than this branch, not fixed: `sentTo` belongs to the version on the card, not to
the whole dictation. If one version was rewritten by Claude and you then switch the card to one
made on this Mac, or press Esc or Return while a sent rewrite is still running, the card or
history can still say the words stayed on this Mac. Proposed fix: remember on `Pending` that words
were sent, set before the wait in `recompile`, and use it for the source line and history.
No test covers the controller's own wiring.

## 2026-12-23 — Claude (VishPrompt lead session, Opus 5.6), "stayed on this Mac" is never said of words that were sent

**Corrects** the known bug in the entry above, and the "names only the first place" gap in the one
before it. What was sent is now written down at the moment it is sent (`SendLog`), once per
dictation, and the card and history both read that. So it holds when you switch versions, change
Settings partway, or when the Claude call fails, is rejected or is cancelled. A rejected or failed
Smart Paste had the same bug, fixed too. A missing API key or `claude` command does not count as
sent. Return, Esc and a new dictation now stop a rewrite still running, so nothing is sent after
the history row is written.

The code was written before its tests, so each old behaviour was put back to show them failing.
A separate Opus agent reviewed it and found one regression: a cancelled API request was reported
as a failure and could copy the raw words mid-paste. Fixed, tested, and checked again by the same
reviewer: ready.

Evidence:
- `make test-class C=WhereTheWordsWentTests` → "WhereTheWordsWentTests passed" (18 tests), exit 0.
- Old card, history, Smart Paste and screenshot rules put back → 9 of the first 17 tests fail,
  exit 2. The log's own rules removed → 7 fail, exit 2. The cancelled-request fix removed → its
  test fails, exit 2. Nothing noted when sent → 11 of 18 fail, exit 2. Work done on this Mac noted
  as sent → 6 fail, exit 2. Restored each time; every one of the 18 failed at least once.
- `make test` → "Executed 684 tests, with 22 tests skipped and 0 failures", exit 0.
- `make release` → "** BUILD SUCCEEDED **", exit 0. Built only, not installed.

Not covered: no test presses keys on the real card, so the controller's own wiring was checked by
reading only, and nobody has seen it in the app. Older and not fixed: a new dictation started just
as the last one finishes transcribing or rewriting may still let the old one show or insert.

## 2026-12-24 — Claude (VishPrompt lead session, Opus 5.6), a new dictation is never mixed up with the last one

**Closes** the bug left open at the end of the entry above. Starting a dictation while the last
one was still finishing could insert or show the old one, stop the new recording, or put the old
words on the clipboard as if you had copied them. The old one's last second could also be typed
again at the start of the new one. Each dictation now keeps its own state (`DictationTurn`) and
is checked after every wait; the audio of one is cleared before the next; pastes run one at a time.

Unchanged on purpose: starting a new dictation drops the last one if it is not finished, unless
you had already pressed Return on it. That now also covers the last moment of recording and the
wait just before the paste.

A separate Opus agent reviewed it. First verdict: not ready (the repeated last second, a long
cancelled recording lost, and smaller ones). Second: ready once words said beside a password field
stopped being saved to history. Third: ready.

Evidence:
- Tests written first, run on the old code → "Executed 19 tests, with 33 failures", exit 2.
- `make test-class C=OverlappingDictationsTests` → "Executed 27 tests, with 0 failures", exit 0.
- 22 deliberate breakages, one at a time: 21 caught at once. The other (words accepted with Return
  dropped) was not, so a test was added that catches it. Every test but the plain one-dictation
  one has failed on the old code or a breakage. Files restored each time.
- `make test` → "Executed 711 tests, with 22 tests skipped and 0 failures", exit 0.
- `make release` → "** BUILD SUCCEEDED **", exit 0. Built only, not installed.

Not covered: nobody has tried it with a microphone, and the tests use stand-ins for the speech
model, the keystroke and the microphone. Two small changes have no test: a copied item that is not
an image while asking about a screenshot, and the live preview while its model is still loading.
Follow-ups, all older: "paste again" from history, the menu bar and onboarding does not wait for a
paste in progress; reading a selection with ⌘C can overlap a paste; a short press while the
preview model loads leaves it polling until the next dictation.

## 2026-12-24 — Claude (VishPrompt lead session, Opus 5.6), follow-ups to overlapping dictations

**Closes** the three follow-ups at the end of the entry above, one gap and one test bug. On the
local branch `fix/paste-follow-ups`, from `dev` at 12bf87b; not pushed.
- "Paste again" waits for a paste in progress, and pastes nothing if you changed app meanwhile.
- Reading a selection with ⌘C and pasting take turns with the clipboard.
- A short press while the live preview's model loads no longer leaves it checking for audio.
- A dictation dropped by the next one is saved to History as cancelled, dated when it was said, so
  "Paste again" still gives the newer one. Not saved: words dropped beside a password field,
  unless they had been accepted. A request made with fn+V or about a selection is kept as what was
  asked, with no result. Words said just after taking a screenshot are kept as ordinary words.
- The tap recordings are found by name, so their test passes in a checkout under /tmp. The
  recordings and the pinned numbers are unchanged.

A separate Opus agent reviewed it: no lost words or double pastes; it found the password field and
the fn+V screenshot request, both fixed after. Checking those fixes, it said ready and named two
rare ways password-field words were still saved; both are fixed too, and
it read those fixes and said ready. One negligible gap is left: a password field that appears,
refuses the paste and goes away again in the instant before the next key-down.

Evidence:
- Tests first, on the old code: `make test-class C=InserterTests` → 7 run, 3 failures.
  `LivePreviewTests` → 8 run, 7 failures. `TapFalseTriggerTests` → 5 run, 1 failure.
  `make test-class C=OverlappingDictationsTests` → "Executed 35 tests, with 16 failures", exit 2.
  After the review: 4 tests failed on the unfixed code, exit 2. After the second look: "Executed 40
  tests, with 2 failures", exit 2.
- Two clipboard tests had never failed. With their fixes removed on purpose, both did. Restored.
- `make test` → "Executed 737 tests, with 22 tests skipped and 0 failures", exit 0.
- `make release` → "** BUILD SUCCEEDED **", exit 0. Built only, not installed.

**Mistake:** the `/verify` skill ran every PLAN.md command in the main checkout, without the shared
lock, from 02:42:54 to about 02:45:30, before it was stopped. It rebuilt the ignored project file
and wrote to the ignored `build` folder there. No tracked file or tap recording changed, and
nothing was ticked from it.

Not covered: nobody has tried it with a microphone; the tests use stand-ins for the speech model,
the keystroke and the microphone. Not measured: whether finishing a long dropped recording delays
the next one. Still open: "Paste again" in the menu bar says nothing on screen when it can't paste.

## 2026-12-24 — Claude (VishPrompt lead session, Opus 5.6), "Paste again" messages and pausing

**Closes** the two items left at the end of the entry above. On the branch
`fix/paste-again-message`, from `dev` at 96cf36e.
- "Paste again" in the menu bar now says on screen why it didn't paste. During another dictation it
  stays quiet, and beside a password field it then leaves your clipboard alone.
- Finishing a long dropped recording does not delay the next one, so nothing was changed there.
- **Pausing behaves differently.** It ends the dictation in progress. A recording ends as Escape ends
  it, so one of 30 seconds or more is still transcribed, saved and copied. After the key is up,
  nothing is typed and no card comes up; the words go to History as cancelled. A paste already
  accepted with Return finishes. Beside a password field nothing is saved or copied. Before, the app
  could type while paused, or stay stuck on a card no key could answer.

A separate Opus agent reviewed it three times. First: not ready, five findings. Second: not ready,
because pausing beside a password field could save the words, a problem the first fixes had brought
in. Third: ready, with only the minor items below.

Evidence:
- Tests first, on the old code: "Executed 46 tests, with 6 failures", exit 2. After the first review:
  "Executed 52 tests, with 5 failures (1 unexpected)", exit 2. After the second: "Executed 59 tests,
  with 8 failures (3 unexpected)", exit 2.
- `make test-class C=OverlappingDictationsTests` → "Executed 59 tests, with 0 failures", exit 0.
- `make verify-dropped-latency` (new, opt-in) → "Executed 1 test, with 0 failures", exit 0. Key-up to
  transcript, real speech models, 5 runs each, median alone → after a dropped recording. Next one
  0.8 s long: 89→90 ms after 30 s, 89→63 ms after 120 s, 86→72 ms after 300 s. Next one 4.9 s long:
  130→137 ms, 152→142 ms, 152→149 ms. The dropped one was still being transcribed at key-up in 8 of
  the 30 runs.
- `make test` → "Executed 757 tests, with 23 tests skipped and 0 failures", exit 0.
- `make release` → "** BUILD SUCCEEDED **", exit 0. Built only, not installed.

Not covered: nobody has tried it in the real app or with a microphone. The tests use stand-ins for the
speech model, the keystroke and the microphone; the timing uses synthetic speech and leaves out the
live preview. No test pauses the whole app during a recording, only its parts. No test checks that
pausing ends the claude process started ahead for a Smart Paste.

Minor, left as they are: pausing during a short recording counts as an Escape on Home. Pausing while
a long recording you cancelled is being transcribed saves it but doesn't copy it. If you press
Return, pause while the paste waits, and the paste then fails, the words replace the clipboard with
no message.

Older, still open: words can still be saved or copied beside a password field if it takes the
keyboard while a long cancelled recording is transcribed, if it comes and goes during a recording,
or if a card times out or a rewrite fails there.

## 2026-12-24 — Claude (VishPrompt lead session, Opus 5.6)

Closed the item left open in the previous entry: words said beside a password field could still be
saved or copied plainly when the field was not in front at key-up. A field now counts if it had the
keyboard at key-down, at any moment while recording, at key-up, or when the words are dropped or
handed back. Words nobody accepted are then not saved, and a copy handed back is marked so clipboard
managers skip it. Words that were inserted are still saved. A paste looks again after waiting for
held keys, just before the keystroke.

The first version lost an accepted Smart Paste: when it could not be pasted it was neither saved nor
copied. The reviewer (Opus, wrote none of it) found that; it is now saved. Second read: READY.

Evidence: new tests against the old behaviour, five test classes: "Executed 118 tests, with 33
failures (1 unexpected)". Smart Paste tests before the correction: "Executed 122 tests, with 2
failures (2 unexpected)". On `cc501d1`, `make test`: "Executed 783 tests, with 23 tests skipped and 0 failures"; `make release`: "** BUILD SUCCEEDED **".

Not covered: nobody has tried this with a real password field or microphone. A field that comes and
goes within the first 150 ms of a Right Command or Right Option press, or after the key is up, is
missed. While a card waits the field is looked for only when the card ends. In History, "Paste
again" onto an app that never comes to the front has no test. Copies the user asks for stay plain.

## 2026-12-24 — Claude (VishPrompt lead session, Opus 5.6)

Two small fixes, on top of `fix/password-field-gaps`. The menu's "Last dictation → Copy" did nothing,
silently, when History was empty or could not be read; it now says why, unless a dictation has the
overlay. Pausing during a short recording was counted on Home as an Escape; it no longer is. A long
recording is still kept when paused, and a short one still dropped. Reviewer (Opus, wrote none of
it): READY, three nits; the wrong comment in `MenuBarView.swift` is corrected.

Evidence: new tests against the old behaviour, two test classes: "Executed 130 tests, with 4
failures (0 unexpected)". On `a213000`, `make test`: "Executed 790 tests, with 23 tests skipped and 0 failures". After the comment was corrected,
`make release`: "** BUILD SUCCEEDED **".

Not covered: nobody has tried either in the app. No test presses the menu item itself (the tests call
the controller), and none pauses a short recording through the controller's own `stop()`. While a
dictation has the overlay, a Copy that finds nothing still says nothing.

## 2026-12-29 — Claude (VishPrompt lead session, Opus 5.6)

Pausing while a dictation is being pasted, on top of `fix/menu-copy-and-pause-count`. If that paste
then failed, nothing said so: the overlay was already gone. It now says the words were copied, also
when a password field refuses them, when another window is in front, and for Smart Paste. It never
covers a newer dictation's overlay or last message. Beside a password field the words are copied,
marked private and kept out of History, as without a pause. Built by Opus 5.6. Reviewer (Opus, wrote
none of it): first round two problems, both fixed; second round READY.

Evidence: new tests against the old code, `make test-class C=OverlappingDictationsTests`: "Executed
94 tests, with 7 failures (3 unexpected)", six tests. On `925b215`, `make test`: "Executed 797
tests, with 23 tests skipped and 0 failures"; `make release`: "** BUILD SUCCEEDED **".

Not covered: nobody has tried it in the app. Two accepted dictations beside a password field that
both fail within about three seconds of a pause can lose the first one's words. A failure while
"cancelled" is showing is copied and saved, but not announced.

## 2026-12-30 — Claude (VishPrompt lead session, Opus 5.6)

Two gaps in what the app says, on top of `fix/failed-paste-after-pause`. Escape on a recording over
30 seconds, then pausing while it was transcribed, saved the words but neither copied them nor said
so; it now does both, unless another dictation has started since or another message is up. A password
field that comes up after the pause now keeps those words out of History too. And a paste that fails
while the next dictation says "Cancelled" is now announced, which closes the last gap in the entry of
2026-12-29. Built by Opus 5.6. Reviewer (Opus, wrote none of it, by reading only): READY.

Evidence: new tests against the old controller, `make test-class C=OverlappingDictationsTests`:
"Executed 100 tests, with 7 failures (0 unexpected)", four tests; the other two new ones guard
against copying too much and pass there too. On `edb3a08`, `make test`: "Executed 803 tests, with 23
tests skipped and 0 failures"; `make release`: "** BUILD SUCCEEDED **".

Not covered: nobody has tried either in the app, and no test goes from a real Escape through to
pausing. Two older gaps the reviewer found, left alone: an ordinary dictation still being transcribed
at the pause is saved in History even if a password field comes up before its words are ready; and an
older paste that fails while "kept and copied" is showing replaces those words on the clipboard
without saying so (both are in History).

## 2026-12-30 — Claude (VishPrompt lead session, Opus 5.6)

The two older gaps in the entry above, on top of `fix/escape-then-pause`. Pausing while a dictation is
being transcribed or rewritten no longer saves its words if a password field has come up by the time
they are ready. And an older paste that fails while a message says a newer recording was copied now
leaves the newer words on the clipboard; the older ones go to History. With no history open, the older
words are copied as before, since they would otherwise be lost. A failed paste also no longer puts the
old clipboard back over something copied since. Built by Opus 5.6. Reviewer (Opus, wrote none of it, by
reading only): READY, with the no-history case to guard; READY again after that fix.

Evidence: new tests against the old code, `make test-class C=OverlappingDictationsTests`: "Executed
111 tests, with 9 failures (0 unexpected)"; `make test-class C=InserterTests`: "Executed 14 tests,
with 1 failure (0 unexpected)". The no-history test against `1fe3878`: "Executed 112 tests, with 1
failure (1 unexpected)". Three other new tests are guards and pass on the old code. On `b371937`,
`make test`: "Executed 817 tests, with 23 tests skipped and 0 failures"; `make release`: "** BUILD
SUCCEEDED **".

Not covered: nobody has tried either in the app. A password field that comes and goes before the words
are ready is not noticed. Once the message about the newer words has gone, or a third dictation has
taken its place, an older failure still replaces them on the clipboard. If history is open but saving
fails, the older words are lost. An older edit or Smart Paste kept off the clipboard is saved with
secrets removed. Two failed dictations beside a password field: left alone, Vish's choice.
