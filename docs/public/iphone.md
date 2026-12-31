# iPhone and iPad

- A keyboard that types like Apple's and takes dictation: hold the space bar, let go, talk, tap **Done**, and v2t types
  the text where your cursor was.
- v2t transcribes speech on the device, and the audio never leaves it.
- It is free on the [App Store](https://apps.apple.com/app/id6831059370).

!!! note "Where to get it"

    Install v2t from the [App Store](https://apps.apple.com/app/id6831059370). Every change goes to TestFlight first, for invited
    testers, and reaches the App Store in a later release. Send problems as a
    [GitHub issue](https://github.com/lucharo/voice2text/issues), or through TestFlight's
    **Send Beta Feedback** if you test it there.

## Will it work on my device?

- **Installs on:** any iPhone or iPad on iOS 26 or later, which rules out the iPhone XS, XR and
  older. No iPad has been tried.
- **Recommended:** an iPhone that can run Apple Intelligence: the iPhone 15 Pro and Pro Max, the
  iPhone 16 and 17 families, 16e, 17e, Air, Duo, and 18 Pro and Pro Max. These get the more
  accurate speech model and cleanup.
- **Transcription only, untested:** the iPhone 13 and 14 families, iPhone 15 and 15 Plus, and iPhone
  SE (3rd generation). Dictation works, without cleanup, but no one has tested it on these phones;
  the app says "Not yet tested on this iPhone model".
- **Dictation not supported yet:** the iPhone 11, 11 Pro and 11 Pro Max, iPhone SE (2nd generation),
  and the iPhone 12, 12 mini, 12 Pro and 12 Pro Max. These phones have not passed a test run. The app
  offers no model download and says "Dictation isn't supported on this iPhone yet. The keyboard still
  works for typing."; the keyboard's mic opens that message. The same goes for the iPad mini (5th
  generation), iPad Air (3rd and 4th generation), iPad (8th, 9th and 10th generation), iPad Pro 11-inch
  (1st and 2nd generation) and iPad Pro 12.9-inch (3rd and 4th generation).
- **Measured so far:** the speech and cleanup models on an iPhone 16 Pro (benchmark app), and the app itself on iPhone 16 Pro and iPhone 17 Pro. v2t has not been end-to-end tested on an iPad yet, and the project will claim full iPad support once an M-series iPad and an iPad mini (A17 Pro) pass an end-to-end test.

The app picks the default for you, by asking iOS whether the device can run Apple Intelligence:

| This device | Speech model | Cleanup |
| --- | --- | --- |
| Can run Apple Intelligence | Cohere Transcribe 2 Nano (454 MB download) | Apple Intelligence, when it is turned on in Settings |
| Cannot (iPhone 15 and 15 Plus, the iPhone 13 and 14 families, SE 3rd generation) | NVIDIA Parakeet TDT 0.6B v3 (630 MB download) | Only your dictionary's replacements, or **Faster cleanup** once you pick it in **Settings** › **Tidy punctuation** |
| iPhone 11 and 12 families, SE 2nd generation | None: dictation is not supported yet | None |

Older phones get Parakeet, which makes a few more mistakes (see
[Benchmarks](benchmarks.md#on-the-iphone)): Cohere Nano has not been tried on their chips. iPads follow the same rule.

Where the default is Cohere Nano, **Advanced** › **Speech model** also offers NVIDIA Nemotron Unified 0.6B
(627 MB), the default before it. Nemotron is up to 0.2 s quicker, but on 90 real dictations, tested on a Mac, a fifth
fewer of Cohere Nano's words differed from Wispr Flow's transcript. Wispr Flow makes mistakes too, so read that as a
comparison, not a count of errors. Both models stay on the device, so you can switch back at once. If you already
dictate on Nemotron, an update leaves you on it.

The **Speech model** section ticks the model in use, says so when your iPhone model is untested, and links to
**How we chose this model**. When a better model comes out, a line at the top of the app offers it: tap
**Switch**, and dictation keeps working on the old model until the new one has downloaded.

## Set up

1. Install v2t from the [App Store](https://apps.apple.com/app/id6831059370) and open it. The first time, v2t walks you
   through setup, one step a screen: what v2t does, adding the keyboard, the
   microphone, then downloading speech.
2. On **Add the keyboard**, tap **Open Settings**: go to **v2t** › **Keyboards**, turn on **v2t**, then turn on
   **Allow Full Access** and confirm. (General › Keyboard › Keyboards › Add New Keyboard does the same.) The keyboard
   needs Full Access to ask the app to record; without it, dictating only says so. The keyboard never sends what you type anywhere.
3. Back in v2t, switch to the v2t keyboard in the field with the globe key. iOS does not tell an app whether its
   keyboard is on, so v2t knows only once its keyboard has opened with Full Access.
4. On **Turn on the microphone**, tap **Continue** and allow it. If you said no before, the button opens iOS Settings.
5. On **Download speech**, tap **Download** (454 or 630 MB, once, as [above](#will-it-work-on-my-device)). The mic needs it; typing doesn't. Then
   transcription works offline.

The app has **Try**, a field to type or dictate into; **Notes**; **History**; **Dictionary**; and **Settings**. A
step you skip stays at the top of **Try** with the button that finishes it, and **Settings** shows **Finish setting
up** until it is done. Afterwards, **Settings** › **Advanced** › **Permissions** shows whether the keyboard, Full
Access and the microphone are on. While the microphone is off, **Try** says so, with a button to turn it on.

**Settings** starts with **Keep the mic ready** and **Tidy punctuation**. The rows under them each open one page with
nothing under it: **Keyboard** (**Languages**, **Dictate with** and the emoji skin tone), **Notes** (the Action button and **Send
notes**), **My details** (your name, emails, phone numbers and address, for forms), **Advanced** (permissions, the microphone, the speech model and storage) and **About**. TestFlight builds add
**Developer**.

<figure markdown>
  ![The v2t app's Try tab: a card reading Finish adding the keyboard, Allow Full Access, then switch to v2t once, with a Set up button; a card saying Speech is ready, speech stays on this iPhone, offline; then a large field reading Type, swipe, or hold space to dictate; at the bottom the tabs Try (a microphone beside a keyboard), Notes, History, Dictionary and Settings](images/iphone/setup.png){ width="300" }
  <figcaption>The Try tab with one step left: <strong>Set up</strong> finishes it. Screenshots on this page come from the iPhone Simulator.</figcaption>
</figure>

## Dictate

On iPhone, hold the space bar or the red mic key. Let go for **Background** to keep talking across apps.
If you see **Keyboard**, slide up until the tick moves, then let go to record without opening v2t.
Slide sideways on space to move the cursor instead. On iPad, tap the red mic key.

To tap a red mic key on the iPhone too, open **Settings** › **Keyboard** › **Dictate with**: **Hold space**,
**Mic key**, or **Space or mic key**. The **Mic key** row then puts it to the left or the right of space.

With the [microphone session](#the-microphone-session) off, **Background** opens the v2t app, which is
already listening: go back to your app (tap ◀ at the top left, or swipe right along the bottom
edge) and keep talking. iOS gives v2t no way to send you back. From then on the session stays on,
and the keyboard records without leaving your app. It needs Full Access for this.

**Keyboard** needs Full Access, a downloaded model that fits (Nemotron or Cohere) and enough free memory.
If the microphone won't start, try **Background**. Locking the screen or leaving the app stops a **Keyboard**
recording and keeps what you said in History. To make **Keyboard** the default on iPhone, turn on
**Settings › Advanced › Dictate in the keyboard**. Then let go or tap the mic for **Keyboard**, and slide up
for **Background**. VoiceOver offers both choices in the key's Actions rotor.

A dictation recorded by v2t carries on when the screen locks, when you pull down Control Centre or Notification
Centre, and when you switch apps, until you tap **Done** or **Cancel** on the v2t keyboard. v2t
uses its own microphone session for this.

<figure markdown>
  ![The v2t app's Listening screen: the microphone in use, then go back to your app and keep talking, how to go back, and tap ✓ on the v2t keyboard; a Stop and stay here button at the bottom](images/iphone/handoff.png){ width="300" }
  <figcaption>What dictating opens when the microphone session is off. On a phone it names the real microphone.</figcaption>
</figure>

```mermaid
sequenceDiagram
    participant K as v2t keyboard, in your app
    participant A as v2t app
    alt the microphone session is off
        K->>A: dictating opens v2t, which records
        Note over K,A: you go back to your app and keep talking
    else it is on
        K->>A: v2t records, without leaving your app
    end
    Note over A: recording carries on through a lock, Control Centre and app switches
    K->>A: Done: v2t transcribes
    A->>K: the text is typed where you were
```

While you talk on iPhone, the keyboard shrinks to a strip with a timer, the microphone's name, a waveform,
**✕** (Cancel) and **✓** (Done), leaving more of your app visible. Tap **✓** to finish. If the speech model
needs a moment to load, the keyboard says "Loading model…" before the transcription timer starts.
The keyboard shows "Transcribing…", then "Cleaning up…" if cleanup is on, then
types the text and stays ready for the next dictation: a strip with how long it took, a clock for your recent
dictations and the mic. Tap the keyboard key at its left for the letters. The keyboard opens the way you left it:
on the strip after a dictation, on the letters once you brought them back. The waveform at the left of the
suggestion bar shrinks the letters to the strip at any time. A number field always opens on its digits. A dictation over about
15 seconds is transcribed in pieces while you talk, so only the last piece is left after Done.
**Cancel** stops without typing anything, and the mic is ready for the next dictation at once; v2t still saves the cancelled one in History. Cancel stays on screen while v2t loads the model, transcribes or cleans up; tapping it then stops that work, and v2t keeps
nothing of the dictation.

<figure markdown>
  ![The v2t keyboard: suggestion bar with a waveform and a clock at its left end and the hide chevron at its right, letter keys, and a bottom row of 123, emoji, a wide space bar with a waveform in its middle and v2t in its corner, and return](images/iphone/keyboard.png){ width="320" }
  <figcaption>The waveform on the space bar: hold it to dictate.</figcaption>
</figure>

### Recent dictations

Tap the clock near the left of the suggestion bar to see your recent dictations in place of
the keys, newest first; scroll for older ones. Tap one to type it again, or hold it to copy it. ✕ at the top right
goes back to where you were, and the keyboard key at the bottom left goes back to the letters. After a dictation,
the clock in the strip opens the same list. The keyboard shows the newest 20 and needs Full Access to see them.

### Voice notes

In **Notes**, tap the microphone to record. The whole screen shows the time and your voice coming in until you tap
**Stop and save**, or **Cancel** to keep nothing; opening v2t while a note records shows it too. The saved note is
then at the top of the list, with the shape of its sound and its length. Notes work without adding the keyboard.

On an iPhone with an Action button, open iOS **Settings** › **Action Button** › **Shortcut** › **Choose a Shortcut**.
Under **v2t**, choose **Record a Voice Note**. Press and hold the button to start. Press and hold again, or tap
**Save** on the recording Live Activity, to stop and save. The shortcut needs microphone access, a prepared speech
model and Live Activities enabled for v2t. iOS may ask you to unlock or bring v2t forward. v2t's **Settings** ›
**Notes** shows the same steps on the iPhone.

v2t transcribes on the device and keeps notes there, separate from History. Open a note to copy or share its text.
If saving is interrupted, **Finish saving note** in Notes retries the stopped recording.

#### Send notes to a link

**Settings** › **Notes** › **Send notes** posts each note you save to a link of yours: a Zapier, Make or n8n webhook,
Home Assistant, or a small server an agent reads from. It is off until you turn it on, and then each saved note's
text, date and id leave the device. Recordings are never sent.

Paste the link and v2t checks it at once with a test note, then shows **Connected** or what went wrong. A link that
needs a key carries it inside, as webhook links from those services already do; v2t sends nothing else. A server
can skip the pasting: a QR code or button that opens `v2t://send-notes?link=<link>` (the link percent-encoded)
fills it in, after v2t asks you. To have notes reach an agent on your computer, tap **Copy a prompt for your
computer's agent** under **Get a link** (shown while no link is set) and paste it to Claude Code, Codex or Pi there.
The prompt points the agent at the `v2t-notes-receiver` skill (also installed by `v2t agents install skills claude`,
or `codex` or `pi`): it sets up a small receiver, puts it online and shows a QR code on the computer's screen for
the iPhone's camera.

The link must start with `https://`. v2t sends a `POST` with this JSON, and counts any `2xx` answer as received:

```json
{"date": "2026-12-17T08:13:09Z", "id": "6F9619FF-8B86-4D01-B42D-00CF4FC964FF", "text": "Ask Sam about the train on Friday."}
```

The test note has `"test": true`. If the link redirects, use the one it redirects to: only a `307` or `308` carries
the note on.

v2t saves the note first and sends it second, also with the phone locked or v2t closed. With no signal or no
answer it tries again, after a minute at first and then up to an hour apart. A note can arrive twice, always with
the same `id`, so drop the ones you already have. An open note says whether it was sent, with **Try now** while it
waits. Turning the setting off keeps waiting notes on the device.

### The microphone session

The keyboard dictates through it. Dictating turns it on when it is off (it opens v2t once), or
turn it on yourself with **Keep the mic ready**, in v2t's **Settings**.

- iOS shows the orange microphone dot while the session is on. v2t keeps only what you say between
  starting a dictation and tapping Done or Cancel; it records and saves nothing else.
- **Switch microphone from the keyboard, even while recording:** tap the microphone's name in the
  recording strip, the ready strip or the recent dictations drawer to switch between **This iPhone**
  (or iPad) and a **Connected headset** without opening v2t. Switching mid-dictation keeps everything
  you have already said. You can also set the default in **Settings** › **Advanced** › **Microphone**:
  **This iPhone** (default) uses the built-in mic even with AirPods connected so music keeps playing
  at full quality; **Connected headset** uses AirPods or a wired headset (with AirPods, music drops
  to call quality while the session is on).
- The session turns off 15 minutes after your last dictation. Change that with **Keep the mic
  ready for**, in **Advanced**: 5 minutes, 15 minutes, 1 hour, or until you turn it off
  yourself, as below. A dictation still being transcribed by then is stopped with it and waits in **History**.
- To turn it off now, open v2t's **Settings** and turn off **Keep the mic ready**. A dictation under
  way is finished and typed first. After that, dictating opens v2t again.

### What happens to your words

```mermaid
flowchart LR
    R[Recording] --> S[Speech model] --> C[Cleanup, if on] --> D[Replacements] --> T[Typed and in History]
```

- **Cleanup** runs only on a device that can run Apple Intelligence, with Apple Intelligence turned
  on. It adds punctuation and capitals, drops "um" and repeated words, writes numbers as digits and
  uses your dictionary's spellings. Any other word it changes reverts to what you said. Across 330
  real iPhone 16 Pro dictations up to 17.8 minutes
  ([#122](https://github.com/lucharo/voice2text/issues/122#issuecomment-7680645816)), speech
  transcription stays at **0.16–0.20 s** after Done while cleanup takes **1.65–2.82 s** median
  (about 90% of the wait). Turn it off with **Settings** › **Tidy punctuation**; **Apple Intelligence** is greyed out
  in that menu when it is off or not ready, or when the device can't run it.
- **Faster cleanup**, under **Tidy punctuation** too, is a second choice beside Apple
  Intelligence, which stays the default: a small open model (Qwen2.5 0.5B, 584 MB download) that
  cleans on the Neural Engine. On the same iPhone 16 Pro over 188 real dictations it took **1.13 s**
  per dictation against **2.53 s** for Apple Intelligence, faster on every one, but left 55% of "um"s
  and repeats in against 23%
  ([#343](https://github.com/lucharo/voice2text/issues/343#issuecomment-7694793109)). On a device
  without Apple Intelligence it is the only cleanup there is. The keyboard's own dictation (**Dictate
  in the keyboard**) can't hold it, so there you get the words as heard plus your replacements.
- **Dictionary** has two lists. **Spell exactly** holds names and jargon: cleanup spells them as
  written, and the keyboard never autocorrects them. **Replace** turns what v2t heard into what you
  want written (whole words, any capitalisation); it runs after cleanup, whether cleanup is on or
  off. Letters spelled out one by one are joined first ("C L I" becomes "CLI"), as on the Mac. The longest heard side applies first, and a second line for the same heard side is ignored.
  [Quotation marks you say aloud](guide.md#quotation-marks) are written last.
  One field at the top adds either: type a word, or `heard => written`. Tap an entry to change it where
  it stands, swipe left to delete it, or swipe right to move it to the other list. Tap a list's title
  to fold it away; the **…** menu sorts both lists newest first, oldest first or A to Z.
  The file format is the Mac app's, so you can paste your Mac dictionary into **Edit as text**, in the **…** menu.
  iCloud sync keeps the dictionary and the words you keep on the keyboard
  the same on your iPhones, iPads and the Mac menu app, through your private iCloud database,
  encrypted; it is on unless you turn it off. The line at the top of the tab says whether it is on and
  when it last synced, with **Turn on** when it is off; **Sync with iCloud** in the **…** menu turns it off. Changes from another device reach this one in the background, usually
  within minutes, without opening v2t; after you force-quit v2t (swipe it away in the app switcher), they wait until you open it. A word you delete
  on one device goes from the others too. Comment lines in the file stay on each device, and
  nothing else syncs: not History, and never audio, which does not leave the device.
- **History** lists your dictations on this device, newest first, as cards of one height: three
  lines of text (tap the text to read all of it), then the number of words, how long speech and
  cleanup took and how long you spoke. **Copy** copies the text. **Heard** opens the words before
  cleanup and replacements changed them, where they did. Swipe left to delete. **Export** (the share
  button at the top) shares all of them as one file, one dictation per line; the stopwatch menu
  copies the timings and opens **Compare cleanup**.
- **Languages**, in **Settings** › **Keyboard**: tick each language you speak and type in, from English, Español and
  Français. One language sets speech, the keys and suggestions to it; with several, speech detects which one you
  speak, the keyboard suggests in all of them, and **Keys** picks which language's keys show. Every language is
  QWERTY: Español adds ñ, and the iPad's return key is named in the language's own words. Hold a letter for its accents
  (é, ç, ñ).
- **Storage**, in **Advanced**, shows the space the speech model, **Faster cleanup** and your dictations take, with a button to
  delete each. History keeps text only. A recording is kept only until it is
  transcribed: if iOS closes v2t or the keyboard mid-dictation, or the speech model fails, History
  shows the dictation as **Not transcribed yet**, and v2t transcribes it when you next open it. At most the last
  three seconds you said are missing.

<figure markdown>
  ![Storage: the speech model at 1.35 GB with Delete speech model, and Dictations with the line Text, and recordings not transcribed yet, then Clear History](images/iphone/storage.png){ width="340" }
  <figcaption>Settings › Advanced: Storage, under the models. Sizes are the Simulator's; a phone's may differ.</figcaption>
</figure>

<figure markdown>
  ![History with two dictations of the same height: a short one with Copy, and a long one cut at three lines with Heard and Copy. Under each text, a line, then 88 words, speech 0.1 s, cleanup 1.7 s and 98 s spoken](images/iphone/history.png){ width="340" }
  <figcaption>History's cards: the same height however long the dictation. Heard shows only where cleanup or a replacement changed the words.</figcaption>
</figure>

## Typing

The keyboard does its own swiping, autocorrection and word suggestions, because iOS withholds
Apple's from other keyboards. It types English, Spanish and French, all on QWERTY (Spanish with ñ), suggests in
every language **Languages** has ticked, offers accents on a long press, and moves the cursor
when you hold the space bar and slide. Their settings are in the app's **Settings** › **Keyboard**.

- **Emoji:** on Face ID iPhones the emoji key sits after 123, where Apple's keyboard has it, and
  opens v2t's emoji panel; long-press an emoji for skin tones and tap **ABC** to go back. iOS's own
  globe below the keys switches keyboards. Where iOS draws no globe (iPads, Touch ID iPhones), v2t
  shows its own globe with the emoji key after it. The panel has a **Search Emoji** field, and while
  you type, the suggestion bar's last slot offers the word's emoji (🍕 after "pizza"). Swipe up on the
  panel, or tap the arrow by the category's name, to browse every emoji in a taller panel that scrolls
  up and down; swipe down or tap the arrow again to go back.
- **The field's own keys:** on the iPhone, an email field has **@** and **.** beside the space bar, a web address has
  **.**, **/** and **.com** (**.co.uk** in the UK) in its place, with the red mic key to dictate, and a number field gets
  a number pad. Hold **.** in an email field for more endings. The return key shows what it does there: an arrow, a tick or a magnifying glass.
- **Slide to change your mind:** slide off return, the mic, shift or emoji onto your text and let go: nothing happens.
  Hold **123**, slide to a mark and let go to type it and come back to the letters.
- **Words you keep:** when autocorrect changes a word and you take yours back (delete, then tap it
  in the bar), v2t adds it to your dictionary if no word list knows it. Autocorrect then leaves it
  alone, and cleanup spells it too. Delete a typo kept by mistake in **Dictionary**.
- **Learn from typing:** on by default, under **Suggestions** at the foot of the **Dictionary** tab. The keyboard counts words and
  word pairs you type and keep (counts only, never sentences, never in password, one-time-code, card
  or secure fields) to adapt next-word suggestions, completions and autocorrect to how you write. A
  new word you type and keep three times stops being corrected and appears in suggestions. Counts
  stay on this device and never sync to iCloud; turn the switch off to pause learning while keeping
  existing counts, or tap **Reset learned suggestions** at any time to delete them.
- **My details:** in the app's **Settings** › **My details**, keep your name, email addresses, phone
  numbers and address. When a form's field asks for one of them (an email field, a name field, an address
  field), the suggestion bar shows the matching entries as chips in place of the words; letters you type
  narrow them, and a tap fills the field. An address field gets the whole address as one entry. They stay
  on this device and never sync to iCloud. iOS keeps its AutoFill and saved passwords to Apple's
  keyboard, which also takes over in password fields, so v2t never sees those.
- **Hide the keyboard** with the chevron at the right end of the suggestion bar (on the iPad, the
  hide key in the bottom row).
- **Keyboard debug log:** off unless you turn it on, in the app's **Settings** › **Developer** (TestFlight builds
  only).
  While it is on, a small red dot shows at the left of the suggestion bar and the keyboard records
  what you type with it (keys, swipes, suggestions, corrections, and the words themselves) to a file
  on your iPhone, so the keyboard's mistakes can be studied. Dictation is recorded by length only.
  Nothing leaves the iPhone unless you tap **Export**, and **Clear log** deletes it. It turns itself
  off after 24 hours unless **Keep it on** is set, which keeps it on until you turn it off (keeping the
  newest 8 MB), so every glitch is there to export. It never records in password, one-time-code or card fields. It needs Full
  Access, like dictation.
- **Typing exercise:** in **Developer**, like a typing test: it shows ten
  short sentences one at a time to type with the v2t keyboard, then the words that came out
  different and your speed. It turns the debug log on if it is off (for 24 hours, unless **Keep it on** is set), and records each
  sentence and what you typed beside the keyboard's log, so the keyboard's mistakes can be told
  from what you meant.

iOS limits every third-party keyboard, v2t's included:

- No text selection, edit menu or system undo. The space-bar cursor moves only left and right.
- Apple's keyboard takes over in password and phone-number fields, and in apps that refuse other
  keyboards.
- Key previews on the top row draw over the suggestion bar, not above the keyboard.
- iOS gives a keyboard no microphone of its own that keeps recording once the screen locks or you
  leave its app, and no public way to open its app. So v2t records, and the first dictation of a
  session opens the v2t app once.
- A keyboard never sees taps outside itself, so it cannot hide when you tap away; the app you type
  in decides that. Use the chevron.
- The globe and microphone below the keys on Face ID iPhones belong to iOS. v2t asks iOS to
  disable that microphone (`hasDictationKey`), since v2t's own keys dictate, but iOS still draws
  it below them. Turning off Settings › General › Keyboard › **Enable Dictation**
  removes it (for Apple's keyboard too).

## Troubleshooting

**Dictating does nothing, or asks for Full Access.** Full Access is off. Turn it on in Settings › v2t › Keyboards › Allow
Full Access.

**Dictating opens the v2t app.** The microphone session is off: it turns off 15 minutes after
your last dictation unless **Keep the mic ready for** says otherwise. v2t is already listening; go
back to your app and keep talking.

**The text never appeared.** v2t types the text once, into the field where you tapped Done. You can
go to the v2t app and back before then. If you left the field before the text arrived, or tapped
Cancel while recording, find the text in the app's **History**. Cancel after Done keeps nothing.

**The orange dot stays on.** The microphone session is waiting for your next dictation. Open v2t and
turn off **Keep the mic ready**.

**Dictating opens v2t on "Download the speech model".** The model isn't on this device yet,
or was deleted. Tap **Download**, then go back to your app and dictate again.

<figure markdown>
  ![v2t's Download the speech model screen: the keyboard's mic needs the speech model first, with a Download button](images/iphone/no-model.png){ width="300" }
  <figcaption>What dictating opens when the speech model isn't on the device.</figcaption>
</figure>

**Dictating opens v2t on "Preparing the speech model".** The first time the model loads after
its download, v2t prepares it for this device, and the mic waits until that is done. Stay in v2t
until it says the model is ready, then go back to your app and dictate again.

**The speech model shows an error, or "The speech model didn't load".** The download needs a network
connection. Tap **Try again** once you're online.

**Apple Intelligence is greyed out in Tidy punctuation.** If it says this device can't run it, pick **Faster
cleanup** instead. Otherwise Apple Intelligence is off or still downloading: turn it on in Settings ›
Apple Intelligence & Siri, then reopen v2t. With **Tidy punctuation** off you get the words as heard, plus your
replacements.

**Apple's keyboard appears instead of v2t's.** iOS does that in password and phone-number fields and
in apps that refuse other keyboards. v2t cannot change it.

## How well it works

Each part was measured separately, and the gaps are listed too. Details and sources:
[Benchmarks on the iPhone](benchmarks.md#on-the-iphone).

- **Transcription:** speech models timed and scored on one iPhone 16 Pro in a benchmark app, plus
  330 real dictations up to 17.8 minutes where speech wait stayed at 0.16–0.20 s
  ([#122](https://github.com/lucharo/voice2text/issues/122#issuecomment-7680645816)).
- **Cleanup:** Apple Intelligence scored on the same iPhone 16 Pro in a benchmark app, and timed
  across those 330 real dictations at 1.65–2.82 s median (~90% of the Done-to-text wait).
- **Keyboard:** typing rules and autocorrect are covered by unit and Simulator tests; on real
  iPhone 16 Pro typing logs (12 December 2026, 300 sessions,
  [#75](https://github.com/lucharo/voice2text/issues/75#issuecomment-7680761222)), 70% of real-finger
  swipes were kept (44 of 63), 0.03% of taps were read as swipes (2 of 6,426), and median
  key-to-suggestions-bar time was 5.0 ms. Nothing has been measured on a physical iPad yet.

## Build it yourself

To build, test and sign the app, see
[ios/README.md](https://github.com/lucharo/voice2text/blob/main/ios/README.md).
