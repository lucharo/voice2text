# v2t for iPhone and iPad

An iPhone and iPad app and keyboard ([#75](https://github.com/lucharo/voice2text/issues/75)): a typing keyboard meant to be the
only one you need, with v2t dictation built in. Speech is transcribed on the device; audio never leaves it.
The iPad gets its own keyboard layouts, including the full keyboard with a number row on 13-inch iPads.

Status: on the App Store, and each merge to main that changes the app goes to TestFlight. No iPad has been measured. The
user guide is the
[iPhone guide](../docs/public/iphone.md), published at <https://v2t.luischav.es/iphone/>.

## Build and test

```sh
cd ios
./setup.sh                 # word lists (pinned AOSP commit) and next-word counts (pinned Tatoeba revision) via uv, then V2T.xcodeproj with xcodegen
./setup.sh test            # the app's unit and UI tests on an iPhone simulator (iPad UI tests skip there)
tools/sim_soft_keyboard.sh <udid>             # before iPad UI tests on a Simulator run without Simulator.app (#231)
xcrun simctl spawn <udid> defaults write com.apple.Preferences DidShowContinuousPathIntroduction -bool YES   # once per new Simulator, booted: Apple's slide-to-type intro otherwise covers the keyboard and the keyboard UI tests fail (#291)
(cd Packages/V2TKeyboardCore && swift test)   # keyboard engines and cleanup guard, on the Mac
(cd Packages/V2TSpeech && swift test)         # the speech engine's model choice, files and progress, on the Mac
```

The UI tests that send notes to an address ([#364](https://github.com/lucharo/voice2text/issues/364)) are skipped unless
one answers. Make a certificate authority and a certificate for `localhost`, trust the authority on the Simulator
(`xcrun simctl keychain <udid> add-root-cert ca.pem`), run `python3 tools/note_server.py leaf.pem leaf.key 8443`, and
pass `TEST_RUNNER_V2T_NOTE_SERVER=https://localhost:8443` to `xcodebuild test`.

Set `V2T_TEAM` to your Apple development team if it is not the default. `tools/ExportOptions.plist` exports an
archive to App Store Connect for TestFlight (`xcodebuild -exportArchive … -exportOptionsPlist tools/ExportOptions.plist`);
with another team, change its `teamID` too.

Every push to `main` that touches `ios/` goes to TestFlight by itself ([testflight.yml](../.github/workflows/testflight.yml)):
CI runs the keyboard engine tests, archives, uploads, and stays red unless Apple accepts the build. The wait for
Apple is its own job: when it times out, "Re-run failed jobs" waits again without a new upload. Each build is
numbered one above the last upload, so there is nothing to bump. To upload `main` without a change, run the workflow
by hand from the Actions tab. `scripts/ci-testflight-secrets.sh` loads its secrets; run it again when the Apple Distribution
certificate or the App Store Connect key is renewed. Profiles come from App Store Connect on each run, so a renewed
profile with the same name needs no change.

Pushing an `ios-v<version>` tag submits that version's newest TestFlight build for App Store review
([appstore.yml](../.github/workflows/appstore.yml); [Maintainers](../docs/public/maintainers/index.md#iphone-app) has the details).
An iOS pull request that changes what a person using the app or keyboard sees adds a line under `Unreleased` in
[CHANGELOG.md](CHANGELOG.md), and the next version's "What's New" (the tag's message) is written from that section.

To upload from a Mac with the Apple Distribution certificate but no account in Xcode, sign manually instead. Install the
"v2t App Store", "v2t keyboard App Store" and "v2t Notes App Store" profiles (App Store Connect API `GET /v1/profiles`, `profileContent`,
into `~/Library/Developer/Xcode/UserData/Provisioning Profiles/`), raise `CURRENT_PROJECT_VERSION` in `project.yml` above the last upload and rerun `./setup.sh`, then:

```sh
xcodebuild archive -project V2T.xcodeproj -scheme V2T -destination 'generic/platform=iOS' \
  -archivePath /tmp/V2T.xcarchive -xcconfig tools/AppStore.xcconfig
xcodebuild -exportArchive -archivePath /tmp/V2T.xcarchive -exportOptionsPlist tools/ExportOptions-manual.plist \
  -exportPath /tmp/V2T-export -authenticationKeyPath <AuthKey.p8> -authenticationKeyID <key id> \
  -authenticationKeyIssuerID <issuer id>
```

## How it fits together

| Part | Where | What it does |
| --- | --- | --- |
| Keyboard engines | `Packages/V2TKeyboardCore` (`V2TKeyboardCore`) | Layouts, word lists, autocorrect and suggestions, swipe decoding, the typing rules. No UIKit; tested on the Mac. |
| Speech engine | `Packages/V2TSpeech` (`V2TSpeech`) | The model each device gets, its files on the device, downloading and loading it, and 16 kHz mono samples to text (FluidAudio on the Neural Engine, pinned in its `Package.swift`). No UIKit; other apps use it too (below). |
| Cleanup guard | `Packages/V2TKeyboardCore` (`V2TCleanup`) | The Mac app's cleanup prompt and `keep_spoken_words` guard, ported to Swift and checked against the Python output (`tools/cleanup_golden.py`). |
| Keyboard | `Keyboard/` | The keyboard extension: keys drawn with Core Animation, touch handling, previews, long-press accents, swipe trail, held delete, space-bar cursor, the suggestion bar and the mic. |
| App | `App/` | Onboarding, the Try, Notes, History, Dictionary and Settings tabs, the speech model and microphone session, transcription (through `V2TSpeech`), cleanup, and the dictionary's iCloud sync. |
| Notes activity | `NoteActivity/` | The Lock Screen and Dynamic Island for recording a note. The widget's Save button runs in the app process; the recording and note text never enter the widget or keyboard container. |
| Shared | `Shared/` | Settings and the dictionary in the App Group, the keyboard-to-app dictation channel, and the dictation code the app and the keyboard both run (pieces while recording, cleanup, the keyboard's own dictation and its History inbox). |

### Dictation from the keyboard

On the iPhone's keys, holding space for 0.35 s and letting go is a tap on the mic key; a slide of more than 10 pt
moves the cursor instead (`KeyboardView.dictationHold`, `holdDrift`). **Settings › Keyboard › Dictate with** adds
the red mic key or replaces the hold with it. The mic key and the hold do the same, so "the mic key" below means either.
UI tests run with the mic key (`V2T_DICTATE_WITH`, set by `XCUIApplication.v2t()`) and leave the setting alone,
except the one that tries it, which ends on the default.

**Settings › Advanced › Dictate in the keyboard** is off by default: iOS
suspends a keyboard once the screen locks or its app goes to the background, and a keyboard cannot have background
audio, so only the app's session (background audio mode) keeps a dictation recording through a lock, Control Centre
and app switches. With no session the mic key opens the app, as below, the way Wispr Flow's keyboard opens Flow.
Turned on, and with no microphone session running, the keyboard records and transcribes by itself (#243): the mic key shows the
recording strip, Done types the text in place, and the dictation joins History when v2t next opens. iOS refuses a
keyboard its own audio engine, so it records through a hidden web view (WebKit captures in its own processes), and
it transcribes with its own copy of the speech model the app downloaded, loaded when the keyboard appears and kept
while iOS keeps the keyboard running. The same pieces while recording, cleanup and dictionary replacements apply,
and nothing leaves the device. Either way the keyboard needs Full Access: without it the mic key only says so. Any
model whose memory fits a keyboard dictates this way (`SpeechLoader.runs`); with Parakeet, which needs about 630 MB, and whenever the keyboard cannot record (the model not downloaded or
failing to load, Lockdown Mode or WebKit refusing the microphone, "This iPhone" chosen while another input takes
over), the app records:

1. The keyboard's mic opens v2t once. v2t starts recording at once and asks you
   to swipe back to the app you were typing in (iOS offers no way to send you back automatically).
2. The session then stays on for 15 minutes after your last dictation (Keep the mic ready for, under Settings › Advanced:
   5 min, 15 min, 1 hour or until turned off). During that time the mic records from the keyboard without leaving your app. The orange
   microphone dot shows while the session is on, and Settings has the Keep the mic ready switch to end it.
3. Only what you say between tapping the mic and tapping it again is kept; nothing else is buffered or saved.
4. The app and the iPad keyboard's recording view name the microphone in use ("iPhone Microphone", a wired headset).
   By default the session records from the iPhone's own microphone even with AirPods connected, so Bluetooth
   headphones stay in music mode and other apps' audio plays at its usual level. Microphone › Connected headset
   records from AirPods or a wired headset instead; with AirPods, music drops to call quality while the session is
   on. Not yet checked on a phone.
5. While you talk, the app transcribes what you have said so far in pieces of up to 14.9 s, each cut at the quietest
   moment near its 12 s mark (the Mac app's rule), so when you tap the mic again only the last piece is left. A
   dictation under 14.9 s is transcribed whole, as before (#112). Each dictation logs its timing under category
   `dictation`: how long speech took after Stop, and how many pieces were transcribed while you talked.
6. After Done, a wait of a second or more for the speech model shows “Loading model…”. The app and keyboard
   each remember the last successful load by model, app build and OS version. Only the first load after an update
   says “Loading the model after the update… Just a moment!” instead. “Transcribing” and History's speech
   time exclude loading, while “Done in” includes the whole wait. The recording view keeps Cancel while the
   model loads, transcribes or cleans up; Cancel
   then, turning Keep the mic ready off, or the session's own expiry (counted from Done) stops the work after the piece
   already in the model, and nothing of that dictation is typed or kept in History.
7. The speech model's first load after its download compiles it for the device, and nobody has timed that on an
   older chip. Until it has loaded once, the keyboard's mic opens v2t on "Preparing the speech model" instead of
   recording audio that could not be transcribed until it ends. Later launches reload the compiled copy, and a
   recording may start while they do. A file in the model's folder (`.v2t-loaded-<bundle id>`, one for each app
   that loads the model) records the first load.

After Done the keyboard stays ready for the next dictation (#282): a strip with how long the wait took, a
keyboard key back to the letters, a clock for the recent dictations and the mic to dictate again. The suggestion
bar's clock, or a held mic key, opens the same list of recent dictations over the bar and the keys (#278); ✕ goes
back to where it was opened from and the keyboard key to the letters. A tap types one again, a long press copies it.
The iPhone's recording strip shows ✕ and ✓ as icons and the microphone's name beside the waveform.

### What stays on the iPhone

- The speech model downloads only when you tap Download in the app (size in the table below). **Settings › Advanced
  › Storage** shows each model's size. **Ready-to-run copies** includes the copies iOS makes for speech and Faster
  cleanup. If iOS makes new copies after an update, v2t frees the space taken by the previous version's copies
  the next time it starts. The keyboard does the same when it next starts. Both also clear unfinished copies and
  copies from earlier versions of iOS. Your downloads stay put.
- Deleting all speech models removes their downloads and the app's ready-to-run copies. Faster cleanup keeps its
  download and loads again the next time you use it. You can also delete just one unused speech model. Delete says
  why while it is off (`DictationService.DeleteBlock`). Without the model, the keyboard's mic opens v2t on its
  download screen instead of recording.
- The model's files live in the App Group's container (`group.es.luischav.v2t`, under `FluidAudio/Models`), so
  another app of the group can load the same download, and they are kept out of device backups: after a restore
  the model downloads again on request. A download made in v2t's own Application Support by an earlier version
  moves there at launch, by renames only; while that move fails, the old copy is used where it is. Deleting a
  model in v2t deletes it for every app of the group, unless another one has marked it as loaded
  (`ModelStore.markLoaded`). Files there that belong to no model v2t knows may be another app's: it shows them and
  never deletes them.
- History keeps each dictation as text only, in one file; Storage shows its size and clears it. Audio is kept only
  until its dictation is transcribed. The app holds its own recordings in memory. A dictation the keyboard records
  by itself is written to the App Group (`unfinished-audio/`, one WAV each) with an unfinished History entry
  before it is transcribed, because iOS may end a closed keyboard at any moment: leaving mid-dictation (an app
  switch, the keyboard swiped away) stops it as Done would instead of cancelling it (#273). The finished text
  replaces the entry and the WAV is deleted. If the keyboard is ended first, the app transcribes the recording as
  it opens, or from the card's Transcribe button. iOS taking the app's microphone mid-dictation (a call, Siri)
  likewise stops it as Done would.
- The keyboard cannot read History (complete file protection, the app's own container), so the app copies the
  newest 20 finished dictations, text only, to the App Group as `recent-dictations.json` whenever History changes
  (`Shared/RecentDictations.swift`), readable once the device has been unlocked since starting; Clear History
  deletes it. The keyboard adds its own dictations still waiting for the app. Without Full Access it reads neither
  and says so.
- History shows each dictation as a card of one height: the cleaned text in three lines (tap for all of it), a
  divider, then its figures (words, speech and cleanup time, spoken length; words only for dictations saved before
  timings), the date, **Heard** (the words before cleanup, closed by default) and **Copy**. Export in its toolbar
  shares every dictation as `v2t-history-<stamp>.jsonl`: one JSON object per line, oldest first, in History's own
  format (`date`, `text`, `heard` when it differs, `language`, `timings`), written to a temporary file for the
  share sheet only, replacing the last export.
- The dictionary's entries and the keyboard's learned words sync between the user's iPhones and iPads through
  the user's private CloudKit database, with the words in encrypted fields (`App/ICloudSync.swift`,
  `../v2t/native/dictionary/DictionaryCloud.swift`, shared with the Mac app), unless **Sync with iCloud** on the Dictionary screen is off. Only the user can
  read that database, and it counts toward their iCloud storage. Only the app syncs, at launch, on return to the
  foreground, when the iCloud account changes, after an edit in the app, and when iCloud pushes that the
  dictionary changed there: a silent push from a database subscription (`dictionary-changes`, saved once per
  launch and again after an account change) wakes or launches the app in the background, through the Remote
  notifications background mode and the `aps-environment` entitlement, so a change made on the Mac or another
  device reaches the keyboard without anyone opening v2t. iOS delivers those pushes when it chooses, usually
  within minutes, and not at all once the app has been force-quit; the next launch or return to the foreground
  catches up. A push before the first unlock after a restart, while the App Group's files cannot be read, syncs
  nothing. History (written with complete file protection) is read again once the device unlocks, and nothing is
  saved over it before. A sync that writes downloaded words tells an open keyboard (a Darwin notification,
  `es.luischav.v2t.dictionary.synced`), which reloads the words autocorrect leaves alone. The keyboard never talks to iCloud, and a word it keeps while the app is closed goes up at the next
  sync. Each entry is last writer wins by when it was changed, not when its
  device synced, with deletions kept so a device that still has an entry cannot bring it back; a device's first
  sync counts the entries it already had as older than any change in iCloud. Saves are conditional on the
  server's record being the one fetched, and a conflict is merged the same way and saved again. Learned words
  are a union, since none can be removed, updated under a file coordinator the keyboard shares. Comment lines
  stay on the device. The per-entry sync state is `dictionary.sync.json` beside `dictionary.txt` in the App
  Group, and `dictionary.changes.json` notes when each entry was added, edited or deleted since the last sync,
  by the keyboard or the app, and the line it left; both are written in the dictionary's file transaction. Only
  a note whose line is the one on disk counts (a failed write never dates the old line), and a difference
  between the file and the sync state with no such note never counts as a change made on this device. A save
  that meets a newer server record is followed by one more fetch and merge. Apple limits a record to 1 MB: an
  entry or the learned words past that stop the sync, nothing is written, and the screen says why. History, the
  speech model and audio are never synced.

### iCloud records

Container `iCloud.es.luischav.v2t`, the user's private database, custom zone `Dictionary`. Written by the iPhone
and iPad app, and by the Mac menu app for `~/.v2t/dictionary.txt` (`v2t/native/DictionarySync.swift`, which never
touches `LearnedWords`). Both compile the same record and merge code, `v2t/native/dictionary`. Fields
in `encryptedValues` are encrypted on the device by CloudKit; the others, and record names, are not.

`DictionarySalt`, one record named `salt`: `salt`, 32 random bytes, encrypted. The first device to sync saves it
(a conditional save, so a second device that raced it takes the saved one).

`DictionaryEntry`, one per entry (a term, or a replacement by its heard side), named `entry-` and the
HMAC-SHA256 of its key under the salt, in hex. A plain hash would let anyone who sees record names recover a
short word by hashing a word list; readers find an entry by its decrypted `key`, not by its name:

| Field | Type | Encrypted | Meaning |
| --- | --- | --- | --- |
| `key` | String | yes | `term:` and the term, or `replace:` and the heard side, lowercased: lines with one key are one entry |
| `line` | String | yes | The line as written in `dictionary.txt` (`Term` or `heard => written`); absent once deleted |
| `time` | Date | no | When the entry last changed, by the changing device's clock; the later record wins. `distantPast` for an entry a device had before its first sync |
| `sourceDevice` | String | no | Hardware model of the device that made the change (`iPhone17,1`, `Mac16,7`); absent when unknown |
| `sourceApp` | String | no | `keyboard` or `app` on the iPhone and iPad; `file` on the Mac, whose `dictionary.txt` is edited by hand, by an agent or by `v2t dictionary`, and dated by the file; absent when unknown |

`LearnedWords`, one record named `learnedWords`: `words`, a list of strings, encrypted, each a word the keyboard
learned, lowercased with straight apostrophes. Devices take the union.

Subscription `dictionary-changes`: a `CKDatabaseSubscription` on the private database (every custom zone, which is
only `Dictionary`), silent (`shouldSendContentAvailable`, no alert, sound or badge). The iPhone and iPad app save
it; the Mac app does not. "When appropriate", CloudKit leaves out the device that made the change.

**Before a TestFlight build with sync goes out, deploy the schema.** A development-signed build creates these record
types on its first save, but TestFlight and App Store builds use the production environment, which refuses types and
fields it has not been given. Run a development build signed in to iCloud and wait for the Dictionary screen's synced
line; then add one dictionary entry (after the first sync, so it carries its source fields) and let the keyboard learn
one word. In CloudKit Console, container `iCloud.es.luischav.v2t`, check that `DictionaryEntry` lists `key`, `line`,
`time`, `sourceDevice` and `sourceApp`, and that `DictionarySalt` and `LearnedWords` exist, then use Deploy Schema
Changes to production. Until then a
TestFlight build's sync fails and says so on the Dictionary screen.

### Keyboard debug log

An opt-in log of everything the keyboard does while you type, to find where it gets typing wrong (#162). Off by
default; Settings › Developer turns it on for 24 hours, or until turned off with **Keep it on** (#281,
remembered for the next time; the deadline is then `Date.distantFuture`, so the keyboard needs no other case), and a red dot in the suggestion bar shows
while it records. It is written by `KeyboardDebugLog` (V2TKeyboardCore) as JSON lines to `KeyboardLog/keyboard.jsonl`
in the App Group, moving to `keyboard.1.jsonl` past 4 MB, so it never holds more than 8 MB. The app's Export
shares both files joined; Clear log deletes them, and the copy a phone fetch leaves in the app's Documents.

Debugging shows in TestFlight builds, debug builds and the Simulator, and is hidden in App Store builds
(`App/DebuggingVisibility+StoreKit.swift`). The App Store build is the TestFlight binary promoted, so only where
the install came from tells them apart, and a release build reads that from two signals: `AppTransaction.environment`
(`.sandbox` for TestFlight, `.production` for the App Store) and the file name of the App Store receipt
(`sandboxReceipt` for TestFlight, `receipt` for the App Store). Either one naming the sandbox shows Debugging; with
neither, it stays hidden. Build 130 read StoreKit alone, got no answer on a TestFlight install and hid the section.
The line under About in the Settings tab gives the version, the build number and the build type the app settled
on, and when the signals do not settle it, what each one read. Where the section is hidden, the app turns the log
off. Where it shows, the app
records which install it approved (the app bundle's path, which iOS changes when a build replaces another), and
outside debug and Simulator builds the keyboard records only for that install (`Shared/DebuggingVisibility.swift`).
So a log switched on in a TestFlight build stops as soon as an App Store build replaces it, even when the keyboard
is used before v2t is opened, rather than recording out its 24 hours.

**Typing exercise** (in Debugging) is a typing test for the log: it shows ten sentences one at a
time (seven English and three Spanish when Spanish is among the suggestion languages, picked at random from 24 and
8 written for v2t, `App/ExerciseSentences.swift`), the person types each with the v2t keyboard in a field with
iOS's default traits, and a summary shows the words that came out different and characters per second. It turns
the log on if it is off, for 24 hours or, with Keep it on, until turned off. Each sentence is one `exercise` line in `KeyboardLog/exercises.jsonl`
(moving to `exercises.1.jsonl` past 256 KB), written only while the log is on; Export appends these files after
the keyboard's, and Clear log deletes them too.

- **Privacy.** Local only. Never recorded: fields whose content type asks for a password, a new password, a
  one-time code or card details (iOS already swaps in its own keyboard for secure fields; `keyboardType` has no
  password or card value, so it marks nothing on its own). A `skip` line names the reason, then nothing until
  the field changes. Dictation is recorded by length only: its words are in History already. From the first
  dictation in a field until the field changes, nothing read back from that field is recorded either (the text
  before the cursor, the bar's words, words picked or corrected, text inserted, all by count only), since it
  holds the dictated words. The text the host app changes is recorded by length only (up to the 160 characters
  `TypingContext` reads), and the bar's words only once a key has been typed since the keyboard opened or the
  host changed the text: a keyboard reopened after a dictation cannot tell dictated text from typed.
- **Clear log** increments a generation counter shared through the App Group (`cleared` in the folder and
  `keyboardDebugLogGeneration` in App Group defaults, #171), so events the keyboard still holds from an earlier
  generation are dropped rather than written to a fresh file, regardless of wall-clock jumps. Export rereads if
  the keyboard rotates the files mid-read.
- **Without Full Access** iOS keeps the App Group, and so the switch, from the keyboard: it reads off and nothing
  is recorded. If the keyboard can read the switch but not write to the App Group, it writes to its own
  container, which the app cannot export.
- **Cost.** `log()` only appends to a buffer under a lock (0.15 µs a call on the Mac, release build); a
  background queue encodes and appends to the file every 64 events or second. Per key on the Mac (release build,
  English, key + engine + bar, the two arms interleaved, load average 54 to 85 from other builds), against the
  8 ms budget: log off mean 0.95, p95 2.43, p99 3.48 ms; log on 0.97, 2.46 and 3.28 ms
  (`swift test -c release -Xswiftc -enable-testing --filter perKeyCost`). The difference is within the noise.
  Phone untested.
- **Exercises.** `kb_log_report.py` reads the `exercise` lines from an export or a fetched folder and adds an
  Exercises section: for the keyboard's events between each line's `t` and `end`, the sentence's words that
  ended up different, how many autocorrections made the sentence's word and how many another word (or could not
  be placed: after the host moved the cursor, or in a sentence whose text at Next has a different number of words,
  where every word after the gap would meet the wrong target), keys per second, and, from taps in words typed with no delete
  whose letter matches the sentence's at that place, the mean offset of the finger's landing point from its key's
  centre per letter, in key widths, and for taps that typed another letter, which (meant, hit, count). Key
  centres follow `KeyboardLayout.buildPhone`'s rules (`phone_letter_centres`, checked against the Swift layout
  at 402 and 375 pt), from the `appear` line's width; iPad sessions get no offsets. The replay (below) prints
  `replay-exercise` lines when the log has exercises: each sentence word typed while it was on screen as tapped
  right, fixed by autocorrect, made a different wrong word or left as typed, whether the bar showed the
  sentence's word, and a `replay-exercise-summary`. A sentence is scored only when its finished words, as the
  logging build left them, are the field's words at Next one for one and as many as the sentence's; otherwise
  every word of it is not scored. A last word with nothing typed after it before Next was never finished, so it
  alone is not scored, and so is a word typed after a delete. Both tools match a
  sentence only with keyboard events from the same boot of the phone (the `wall` time less the uptime).
- **Fetch.** `ios/tools/fetch_kb_log.sh` copies the log off a connected iPhone or a Simulator (`--sim <udid>`) into
  `~/.v2t/eval/kb-logs/<device>-<time>/`. On an iPhone (iOS 26.5, 29 Nov 2026) devicectl refuses the App Group
  ("outside the directories the container access policy allows"), so the script launches v2t with
  `V2T_COPY_KEYBOARD_LOG=<token>`, which copies the log into the app's own Documents, copies that off once it
  carries the token, and launches v2t again, which deletes the copy (it holds typed text). Relaunching ends a
  dictation in progress, so that route runs only with `V2T_FETCH_RELAUNCH=1` (the timing run sets it). Then
  `uv run ios/tools/kb_log_report.py <that folder>` reports autocorrections kept and taken back, words deleted and
  retyped, swipes kept, bar taps by slot, taps read as swipes (#140), keys per second, how long after a touch the
  keyboard acted on it (near a screen edge against elsewhere) and how long the bar took after a key, and from
  builds with the timing lines (#226) each edit's time by part, iOS's own estimates of lift and edit to screen,
  late updates, updates per second by phone state and mic key to recording panel;
  `--json` for the numbers, `--after`/`--before <ISO time>` for the keyboard sessions opened in a window. It takes the app's Export
  file too.
- **Timing on a phone.** `ios/tools/phone_kb_timing.sh <udid> <label>` builds this checkout in Release, runs
  `PhoneTimingUITests` (warms the mic session, starts and cancels three dictations, types the ten exercise
  sentences, resetting nothing) and writes the report to `~/.v2t/eval/kb-timing/<label>-<time>/`. The phone needs
  Settings › Developer › Enable UI Automation, and stays unlocked. It replaces a TestFlight v2t with a development
  build (data kept); TestFlight's Install puts the TestFlight build back. `KeyLatencyBench` times the same work on
  the Mac: `swift test -c release -Xswiftc -enable-testing --filter KeyLatencyBench 2>&1 | grep '^latency'`.
- **Replay.** `V2T_KB_LOG=<file> swift test -c release -Xswiftc -enable-testing --filter LogReplayEval 2>&1 | grep '^replay'`
  (in `Packages/V2TKeyboardCore`) types the log again through the engine as it is now, touch points included, and
  prints for each finished word what the build that wrote the log did and what this one does. On an unchanged
  engine it prints `moved 0`. Text the log holds by length only (the host's, dictations) is replayed as blocks, and
  the first word typed after it is left out.

Each line has `t` (milliseconds of system uptime, the clock of touch timestamps) and `e`, the event:

| `e` | Fields | When |
| --- | --- | --- |
| `appear` | fullAccess, store, layout, languages, width, form, wall (the clock time), maxFPS (the screen's top rate), over60 (the keyboard may draw above 60 Hz), os, model (hardware id), reduceMotion, lowPower, thermal, battery (0 to 1, -1 unknown) and charging (Low Power Mode and heat can each hold the screen at 60 Hz; iOS gives a keyboard no public way to name the app it types in), version (build number) | the keyboard opens |
| `disappear` | | the keyboard closes |
| `field` | keyboardType, contentType, autocorrect, capitalization, return | a new text field |
| `skip`, `resume`, `auto-off` | reason | a field the log never records; the 24 hours are up |
| `down` | n (finger), key, p, fingers down | a finger lands |
| `power` | lowPower, thermal, battery, charging | Low Power Mode or the thermal state changed while the keyboard was open, and after each `resume` |
| `stray` | p (in the keys' coordinates), in (the view it landed in) | a finger lands on the keyboard off the keys (`StrayTouchLog`) |
| `lost` | p (in the keys' coordinates), cancelled, by (the gesture recognisers the touch went to, as class:state, `:delays` when one holds touches back) | a finger lands on the keys but its start never reaches them, half a second after it lifts (`StrayTouchLog`) |
| `touch` | ms (landing to lift), radius (the contact's largest, in points), cancelled, reached (whether the keys got it; null off the keys) | a finger the keyboard's window saw lifts (`StrayTouchLog`); a tap with no `touch` line is one iOS never passed on |
| `up` | n, key, liftKey, p, ms, travel, verdict (tap, slide (typed the key it lifted over), off (slid off, nothing typed), swipe, accent, trackpad, dictate (space held, then let go), rolled, cancelled), path (24 points) | it lifts |
| `rollover`, `swipe-start` | n, key, p, by | a finger typed early by a newer one lifting, or landing on a page key; a finger becomes a swipe |
| `key`, `act`, `cursor` | text, p, search (typed into emoji search) and before (how many characters the app has before the cursor, -1 when it does not say); action and search; by | a character, another key, the space-bar trackpad |
| `swipe` | n (gesture), points, trace (48 points), candidates (word, score), applied, decodeMs | a swipe decoded |
| `swiped`, `picked` | word, alternatives; word, replaced | the engine typed a swipe; a bar tap replaced a word |
| `bar`, `pick` | words, kinds, bold; slot, word, emoji | the bar changed; a slot was tapped |
| `autocorrect`, `revert-offer`, `revert` | from, to, how (bar, address) | a correction; offered back after delete; undone |
| `ins`, `del` | text (chars for dictation) | the keyboard edited the document |
| `host` | kind, chars (text before the cursor, up to 160) | the app changed the text or moved the cursor |
| `page`, `emoji`, `dictation` | page, form, width; emoji, from; chars, words | |
| `history` | chars | a recent dictation typed again from the keyboard |
| `kt` | kind (key, delete, pick, swipe-apply, emoji), engine, bar, bold, ms (the whole handling) | the keyboard handled an edit |
| `drawn` | kind, fromLift and fromEdit (ms from the finger lift, if known, and the start of handling to when iOS estimates the keyboard's change appears), spare (ms left before the update's deadline, below 0 when late), updates and missed (all updates and the late ones since the last `drawn`) | UIKit drew one or more edits, timed from the first. For consecutive `drawn` lines in one opening more than 40 and less than 450 ms apart, `kb_log_report.py` divides the second line's update count by the gap in seconds. This measures UIKit updates, not when the app shows the letter |
| `speech-timing` | run_s (start uptime), keyboard (1 for the keyboard, 0 for the app); load_wait_ms after Done; for each decode, first (1 after a load), idle_s since load or last decode, decode_ms | Match each wait to the predictions for that dictation, including pieces decoded while recording. Numbers only, no text or audio. |
| `storage` | why (loaded, shown, keyboard), model, load_s and loaded_before (on a load), freed_bytes (total space cleared before and after loading), finished_removed (previous install's copies cleared at startup), delete_block (why Delete is off), parts (each model's folder and files, MB and dates), copies (Core ML's compiled ones: iOS build, MB, unfinished MB, made, last read) | The app loaded the speech model or showed **Storage**; the keyboard writes its own copies once after dictating by itself. Sizes, dates and model file names only (`StorageLog`, #480) |
| `dictation-state` | state (idle, needsApp, listening, transcribing, cleaningUp, …) | the keyboard's dictation state changed |
| `edge-gates` | recognisers (on the keyboard's window; -1 with no window), released (those told not to hold touches back) | the keyboard appeared |
| `exercise` | end (uptime ms at Next), wall (ISO time the sentence appeared), id (`en-07`), target, typed (the field at Next); `t` is when the sentence appeared | written by the app, in `exercises.jsonl`, one a sentence |

### Which model this iPhone gets

One choice per iPhone, in three tiers. Apple's own Apple Intelligence eligibility check (`SystemLanguageModel`)
decides the top one; the hardware identifier (`utsname`, `Recommendation.notYetSupported`) the bottom one:

| iPhone | Dictation | Speech | Cleanup | Evidence |
| --- | --- | --- | --- | --- |
| Apple Intelligence-compatible (iPhone 15 Pro and Pro Max, the iPhone 16 and 17 families, 18 Pro and Pro Max, 16e, 17e, Air, Duo) | Transcription and cleanup | Cohere Transcribe 2 Nano, int8, 454 MB | Apple Intelligence with the Mac's prompt and guards; your dictionary's replacements otherwise | Measured on one iPhone 16 Pro only (#275, #67) |
| iPhone 13 and 14 families, iPhone 15 and 15 Plus, iPhone SE (3rd generation) (A15, A16), and any iPhone not listed | Transcription only, untested: the app says "Not yet tested on this iPhone model" | Parakeet TDT 0.6B v3 | Your dictionary's replacements only | Cohere Nano has not run on these chips. FluidAudio's int8 Unified encoder failed to load on an A16 (#828, the Parakeet Unified sibling; Nemotron itself untried there) and is unverified on other earlier chips. Untested on these phones |
| iPhone 11, 11 Pro, 11 Pro Max, SE (2nd generation), 12, 12 mini, 12 Pro, 12 Pro Max (A13, A14) | Not supported yet: no download; the app and the keyboard's mic say "Dictation isn't supported on this iPhone yet. The keyboard still works for typing." | None | None | None of these has passed a test run; a stuck transcription was reported from an iPhone 12 Pro |

iPads follow the same rule. The iPads on iPadOS 26 with A12 to A14 chips are not supported yet: iPad mini (5th
generation), iPad Air (3rd and 4th generation), iPad (8th, 9th and 10th generation), iPad Pro 11-inch (1st and 2nd
generation) and iPad Pro 12.9-inch (3rd and 4th generation). Identifiers come from Xcode's own device table
(`device_traits.db`), chips from Apple's iPad comparison page; the sources are in `Shared/Recommendation.swift`.

When an update recommends a model other than the one on the device, nothing breaks and nothing downloads by itself
(#283): `DictationService.modelInUse` keeps dictating on the model it last ran on (`dictation.speechModel`) while its
files are there, so a switch whose first load failed keeps the old model across launches, and the Try tab shows
one line, "A better speech model is out", with **Switch**. The switch downloads and loads the new model while the old
one keeps working, waits for any dictation under way, then swaps them, tells the keyboard (`dictation.speechModel`)
and deletes the old model's folder. A failed download leaves the old model in use and the line offers Try again.

Devices whose default is Cohere Transcribe 2 Nano can pick Nemotron-Labs Unified ASR 0.6B (627 MB), the default before
it, in **Settings › Advanced › Speech model**
(`Recommendation.speechChoices`; numbers in `internal/faq-evidence.md`). It uses the same switch but keeps both models'
files, so going back is quick. With several languages ticked, Nano finds the one spoken. The keyboard loads
either for **Dictate in the keyboard**, one at a time. Deleting the speech model deletes both, and the next download is the
device's default. Someone who dictated on Nemotron before the default changed stays on it, with no notice.

Each model is one file in `Packages/V2TSpeech/Sources/V2TSpeech` (`NemotronBackend.swift` and so on): its name, its
pinned Hugging Face revision, its files, the memory it takes, and how it loads and transcribes (`SpeechBackend`). To add
one, write that file and add a case to `SpeechEngine.Model`; the engine, the downloads and the keyboard need no change.
`Recommendation.swift` says which devices get it or may pick it, and in what words.

### The speech engine in another app

Another iPhone app can transcribe with the same engine. SwiftPM reads a package only at a repository's root, so the
repository's root `Package.swift` offers the `V2TSpeech` product, built from `Packages/V2TSpeech`'s sources. Depend
on a commit or a branch, not a version: FluidAudio is pinned by revision, which SwiftPM refuses under a version
requirement.

```swift
.package(url: "https://github.com/lucharo/voice2text", revision: "<commit>"),
.product(name: "V2TSpeech", package: "voice2text"),
```

```swift
import V2TSpeech

let model = SpeechEngine.Model.forThisDevice              // .cohereNano or .parakeet, as v2t chooses
print(model.displayName, model.downloadMB)                // name and download size in MB
let models = SpeechEngine.modelsDirectory(appGroup: "group.es.luischav.v2t")  // nil when not in the App Group
let store = ModelStore.forDevice(model, modelsDirectory: models)  // store.isOnDevice: all of the model's files are there
let engine = SpeechEngine(speech: model, modelsDirectory: models)
try await engine.prepare(language: "en", allowDownload: true) { state in print(state) }  // .downloading(0.4), .loading, …
store.markLoaded()                                        // v2t then never deletes the model this app uses
let text = try await engine.transcribe(samples, language: "en")  // samples: [Float], 16 kHz mono
```

With `allowDownload: false`, `prepare` loads only files already on the device and never downloads; preparations
must not overlap. `modelsDirectory` is the App Group's `FluidAudio/Models`, the folder v2t uses, so v2t and an app
in the group `group.es.luischav.v2t` (its App ID and entitlements must list it) share one download, whichever of
them made it. With `modelsDirectory` nil, the files stay under the app's own Application Support. Give
`ModelStore` and `SpeechEngine` the same folder. To move a download made in the app's own folder, call
`SpeechEngine.moveDownload(of: model, into: models)` before both and use the folder it returns. Each app keeps its
own Neural Engine copy in its own Caches, so the first load in each app compiles the model.

## How close it is to Apple's keyboard

Apple gives third-party keyboards none of its own swipe, prediction or autocorrect engines (no such API in the iOS
27.1 SDK's UIKit headers), so v2t has its own. iOS also limits every third-party keyboard:

- No text selection, edit menu or system undo, and the space-bar cursor moves left and right only.
- Apple's keyboard takes over in password and phone-number fields, and in apps that refuse custom keyboards.
- Key previews on the top row draw over the suggestion bar, never above the keyboard.
- The globe and microphone below the keys on Face ID iPhones belong to iOS; no keyboard can put its own key there.
  v2t sets `hasDictationKey`, the one API for it (UIInputViewController.h: "the system dictation key, if
  provided, will be disabled"), since its own mic key dictates. iOS neither hides nor greys it: on an iPhone 16 Pro
  (29 Nov 2026, `PhoneTimingUITests`' screenshots) it is drawn as bright as the globe, beside v2t's red mic key.
  Settings › General › Keyboard › Enable Dictation off removes it, for Apple's keyboard too.
- A keyboard never sees taps outside itself, and the app you type in decides when the keyboard hides (the only
  call a keyboard has is `dismissKeyboard()`), so v2t cannot hide when you tap away. The chevron at the end of
  the suggestion bar hides it on the iPhone; the iPad has a hide-keyboard key in the bottom row.

What has been checked so far, and how:

| Behaviour | Checked by | Result |
| --- | --- | --- |
| Field keyboards, landscape, sliding off keys | Apple's iOS 27.2 keyboard measured on an iPhone 17 Pro Simulator (22 Dec 2026) for every `UIKeyboardType`; `LayoutTests`, `TouchArbiterTests` and `KeySlideTests` hold v2t to it | Same keys beside space in email, web, search and Twitter fields; same number pad; rows 40 pt apart on its side. iOS gives a third-party keyboard every type but `.phonePad` and `.namePhonePad`. The iPad's were not measured |
| Swipe decoding | 1,000 synthetic noisy traces per language (the test's own trace model) | EN 96.5% top-1, 99.7% top-3; ES 95.6%, 100%. Real-finger accuracy unmeasured |
| Swipe, suggestions and next word as on a phone | `QualityEval`: 300 everyday English and 100 Spanish words, and 30 short messages swiped word by word, with finger-like traces (per-key scatter, a per-swipe offset, cut corners; "sloppy" has a 2.5 times larger offset and wider scatter) on the 402 pt iPhone layout with English and Spanish both on | Messages: EN 98.3% top-1, sloppy 89.6%; ES 89.7%, sloppy 84.6%. The next word is in the bar 37% of the time in English messages. Prints the full table: `swift test --filter QualityEval` |
| Autocorrect against Apple's keyboard | `AppleBehaviourTests`: 31 checks of what Apple's keyboard does, each with its source in [AUTOCORRECT.md](AUTOCORRECT.md) (when a correction applies, revert, contractions, names, addresses, text replacements, Spanish accents) | All 31 pass (20 before #114) |
| Autocorrect on real misspellings | `RealTypoEval`: Wikipedia's lists of common misspellings at pinned revisions (4,256 English, 20,227 Spanish, mostly missing accents), typed at the key centres. Scored: the 4,122 and 15,701 that are not themselves words and whose meant word is in the keyboard's word list | EN fixes 89.6% (a wrong word 8.9%, the meant word in the bar 93.4%); ES 91.1% (8.2%, 93.7%). Before #114: EN 83.6% (13.1%, 88.1%), ES 89.0% (10.0%, 91.2%) |
| Autocorrect on correct text | `RealTypoEval`: 1,043 Tatoeba sentences per language typed through the keyboard's engine | Changes 2 of 7,088 English words and 141 of 6,909 Spanish ones (220 before #114), mostly names at the start of a sentence and Spanish verb forms the word list lacks |
| Autocorrect on real phone taps | `NoisyTypingEval`: the word-aligned phone taps of Vertanen and Kristensson's noisy-typing dataset (CC BY 4.0), 45,757 test words from the participants of seven studies on an iPhone 4 or a Nexus 4, mapped onto the 402 pt layout and typed a word at a time ([AUTOCORRECT.md](AUTOCORRECT.md)) | Of the words tapped wrong, fixes 69.4% (a wrong word 7.6%, the meant word in the bar 84.5%); changes 30 of 25,805 words tapped right. With the taps moved to their keys' centres, fixes 50.3% |
| Autocorrect, synthetic typos | 200 noisy-tap typos per language; 1,000 correctly typed common words | EN fixes 187, ES 187; changes 0 correct words |
| Typing rules (capitals, double-space full stop, revert, swipe spacing) | Unit tests, and UI tests driving the keyboard in the Simulator | See the test files |
| Keystroke latency | Target: under one 120 Hz frame (8 ms) of our own handling per key, logged as `latency` in the keyboard. On an iPhone 16 Pro: 5.0 ms median, 11.3 ms p95 over 4,598 keys (12 Dec 2026, #75). On the Mac, `RealTypoEval` times key + suggestion bar + bold slot over 109,509 keys (release build) | Median within it, p95 not. Mac, English and Spanish on, with the Mac loaded by other builds: mean 1.2 ms, p95 3.3 ms, p99 4.2 ms; with #114's spelling-slip search off, in the same run, 0.6, 1.8 and 2.4 ms |
| Keyboard memory | Not yet measured. Provisional target: 40 MB, well under the ~60 MB commonly reported limit (Apple documents no number) | Untested |

Autocorrect is measured with real fingers only on the noisy-typing dataset's phones of 2010-2012 and one debug
log of one typist (`LogReplayEval`): the misspellings above were made on physical keyboards, so their taps sit at
the key centres. Whether iOS turns the straight quotes the keyboard types into curly ones is unchecked.

The targets are our own provisional choices, not Apple figures. Parity with Apple's keyboard is the aim, which the
app's About v2t page states in the maintainer's words; measured parity, side by side on a phone, is still to be shown.

## Third-party code and data

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
