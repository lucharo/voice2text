# v2t for iPhone and iPad: changes

What changed for people using the app and keyboard, newest first. The Mac app has its own
[CHANGELOG](../CHANGELOG.md).

## Unreleased

- On iPhone, a skippable keyboard tour shows swipe typing, suggestions and recent dictations. Pick a mic key on the left or right, or hold space to dictate. The waveform is wider when space is the only dictation key. **Try** takes you straight to any setup steps you missed.

- After **Done**, the keyboard says **Loading model…** if the speech model takes a moment to load. It tells you when it’s the first time since an update. The transcription timer and History’s speech time no longer count that wait.

- **"Quote unquote" writes quotation marks**, as on the Mac: "the quote unquote quick fix" is written: the "quick fix". Say "quote", the words and then "unquote" to quote more than two.
- The keyboard debug log now uses iOS's own estimate of when the keyboard's changes appear. Its report counts iOS updates while you type instead of reading a separate timer that could show 60 Hz at 120 updates a second.
- **A dictation is no longer lost when something goes wrong.** v2t saves the recording every three seconds while you talk. If iOS closes the app or the keyboard, or the speech model fails, the dictation waits in **History** and is transcribed when you next open v2t, and the keyboard says so. Turning off **Keep the mic ready** mid-dictation now types what you said. A dictation finished while the iPhone is locked is always saved.
- If iOS makes new model copies after an update, v2t frees up the space taken by the previous version's copies the next time it starts. Deleting all speech models removes both the downloads and the app's ready-to-run copies.
- **Settings › Advanced › Storage** shows what takes the space: each speech model and the ready-to-run copies iOS makes. A model you no longer dictate with has its own **Delete**. When **Delete** is off, the line under it says why, such as "The speech model is loading. Try again in a moment."
- With **Tidy punctuation** on **Apple Intelligence**, the first dictation after a while can wait less after **Done**: Apple's model starts loading as you start talking.
- **Clear History** and **Clear log** also delete the last file you exported. A word kept in a password, one-time-code or card field no longer goes into your dictionary. Another app or a web page can no longer make v2t start recording: only the v2t keyboard can.
- **Hold space or the mic key on iPhone** to choose where to record. Let go for **Background** to keep talking across apps, or slide up for **Keyboard** to stay in your app. **Dictate in the keyboard** swaps the two when both are available. Slide sideways on space to move the cursor. The clock still opens recent dictations.
- With just **Hold space** selected, Return is now as wide as on Apple's keyboard. **Settings › Keyboard › Dictate with** brings back the mic key, on its own or alongside the space hold.
- **Cohere Nano is the speech model new users get**, on every iPhone and iPad that can run Apple Intelligence: a 454 MB download instead of Nemotron's 627 MB, a fifth fewer words that differ from Wispr Flow's transcript on 90 real dictations (4.0% against 4.9%, on a Mac), and up to 0.2 s slower. **Dictate in the keyboard** works with it too. If you already dictate on Nemotron you stay on it: pick Cohere Nano in **Settings › Advanced › Speech model**. Both models stay on the device, so you can switch back at once.
- Autocorrect notices where you paused. Type "wuld" with a longer gap after the w and you get "would", not "wild". Words it leaves alone today it still leaves alone.
- **Settings** says less, and **Keep the mic ready** and **Tidy punctuation** are on its first page. **Speech model** is one row per model with its size, and the row you pick shows its own download; the measurements are behind **How we chose this model**. **Tidy punctuation** is one menu: **Off**, **Apple Intelligence** or **Faster cleanup**, which was in **Advanced**. **Advanced › Storage** deletes the faster one.
- The iPhone's speech model leaves out the full stop or question mark at the end less often.
- Setup asks for the microphone, on a step of its own, so your first dictation can record. While the microphone is off, **Try** says so with a button to iOS Settings, and the screen the keyboard opens says why it isn't recording.
- Small fixes in setup: **Skip** on adding the keyboard no longer skips the speech download too. **Permissions** no longer says the keyboard is on after you remove it. **Spell exactly** says when dictation ignores it because **Tidy punctuation** is off. The keyboard no longer names the last session's microphone after iOS closes v2t.
- **The keyboard feels closer to Apple's.** A letter goes to the app before the suggestions are worked out, not after. Capitals and small letters switch at once instead of fading, and so do the suggestions. The balloon over a key is Apple's size and stays a moment after a quick tap, with the key shaded under it. Capitals, shift, delete and **123** are Apple's size too. Key clicks sound when **Keyboard Feedback › Sound** is on in iOS Settings.
- The iPhone keyboard now fits the field you type in, as Apple's does. An email field has **@** and **.** beside the space bar, a web address **.**, **/** and **.com** (**.co.uk** in the UK), and holding **.** in an email offers more endings. Number fields get a number pad. The return key shows what it does there: a blue arrow, tick or magnifying glass, grey until you have typed something where the app asks for that. On its side, the iPhone gets lower keys, so more of your app shows.
- Slide off a key to change your mind, as on Apple's keyboard: slide off return, the mic, shift or emoji onto your text and nothing happens. Hold **123**, slide to a mark and let go to type it and go straight back to the letters.
- The Dictionary tab fits about half as many again on a screen, and each entry is edited where it stands: tap it to change it, swipe left to delete it, swipe right to move it between **Spell exactly** and **Replace**. One field adds either (`heard => written` for a replacement). Tap a list's title to fold it away, and sort both lists newest first, oldest first or A to Z from the **…** menu. The top line says whether the dictionary syncs through iCloud and when it last did, with **Turn on** when sync is off.
- Small fixes: without Full Access, trying to dictate says **Allow Full Access in Settings to dictate** instead of doing nothing. The screen that sends you back to your app scrolls at the largest text sizes, and names the keyboard's **✓**. The hint on the keyboard's recent dictations is easier to read.
- Swipe up on the emoji panel, or tap the arrow by the category's name, to browse every emoji in a taller keyboard that scrolls up and down, each category under its name. The category buttons still jump between them, and search and skin tones work as before. Swipe down or tap the arrow again for the usual panel.
- **Settings › Keyboard › Languages** adds Français: French suggestions, autocorrect, swipe, emoji words and key names, and French speech. Every language stays on QWERTY with accents on a long press, é first under e in French. **Layout** is now **Keys**, and says so: "Español (QWERTY with ñ)".
- Autocorrect and swipe find words with œ, æ or ß typed the way a keyboard without those keys spells them ("coeur" for "cœur").
- **Settings** › **My details** keeps your name, emails, phone numbers and address on the iPhone. In a form's email, phone, name or address field, the keyboard's suggestion bar offers them as chips; a tap fills the field.
- **Send notes** says where a link comes from while none is set: copy a prompt for the AI agent on your computer, which sets up a receiver and shows a code to scan, or follow the guide for Zapier, Home Assistant and others.
- Settings is now a few rows, each opening one page with nothing under it: Dictation, Keyboard, Notes, Advanced and About. **Languages** lists the languages v2t supports to tick any of, replacing speech language, layout and two-language suggestions (a **Layout** choice shows when more than one is ticked); **Learn from typing** moves to the Dictionary tab; permissions move into Advanced, with **Finish setting up** at the top of Settings until setup is done; the debug log and typing exercise move to **Developer**, in TestFlight builds only.
- The keyboard opens the way you left it: on the small dictation strip after you dictate, on the letters once you bring them back. The waveform at the left of the suggestion bar shrinks the letters to the strip.
- The keyboard reads the text around the cursor less often, updates suggestions just once when switching back to letters, and skips touch checks when the debug log is off.
- The keyboard switches back to letters after numbers or punctuation without rebuilding the swipe dictionary each time.
- **Settings › Advanced › Cleanup model** adds **Faster cleanup** (Qwen2.5 0.5B on the Neural Engine, 584 MB download) beside Apple Intelligence, which stays the default. On an iPhone 16 Pro over 188 dictations it took 1.13 s against 2.53 s for Apple Intelligence, and also runs on supported iPhones without Apple Intelligence, though it leaves more filler words in (55% against 23%).
- Debugging's keyboard log now records taps hit-tested into the keys that a gesture recogniser cancelled before they reached them, so dropped letters name the recogniser that took them.
- With Nemotron, turn on **Settings › Advanced › Dictate in the keyboard** to stay in your app when **Keep the mic ready** is off. Leaving your app or locking the screen ends an in-keyboard recording.
- A calmer app in four tabs: Try (a field to type or dictate into), History, Dictionary and Settings. Settings keeps dictation and keyboard settings on top; permissions, the model and everything rarely changed (the mic's timeout, which microphone, emoji skin tone, storage) sit under Permissions and Advanced lower down.
- The first launch walks you through adding the keyboard and downloading speech, one step a screen, once.
- A fifth tab, **Notes**, keeps voice notes on this device. Add **Record a Voice Note** to the iPhone's Action button for quick capture, and stop to save from the same button or the recording Live Activity.
- Recording a note fills the screen: the time, your voice as it comes in, **Stop and save**, and **Cancel**, which asks before deleting the recording. Opening v2t while a note records shows it too. A saved note goes straight to the top of the list, which now shows each note's sound, length and time.
- On an iPhone with an Action button, **Settings › Notes › Action button** shows how to put **Record a Voice Note** on it, and an empty Notes tab links there until the shortcut has recorded its first note.
- **Settings › Notes › Send notes** can post each note you save to an `https` link of yours, such as a Zapier or Home Assistant webhook. Paste the link and v2t checks it by itself; a server's QR code or button can fill it in for you. Off by default: turned on, the note's text, date and id leave the device, never the recording. A note with no signal is sent later, and an open note says whether it was sent.
- When a better speech model comes out, one line on the Try tab offers it: tap Switch and keep dictating on the old one until the new one is ready.
- Your recent dictations are in the keyboard: tap the clock in the suggestion bar, or hold the mic key, to see them; tap one to type it again or hold it to copy it, and ✕ to go back.
- After a dictation the keyboard stays ready for the next one, with the mic and a clock for your recent dictations; the keyboard key brings the letters back.
- While you dictate on iPhone, Cancel and Done are ✕ and ✓, and the strip shows which microphone is recording.
- A dictation now carries on when the screen locks, when you pull down Control Centre or Notification Centre, and when you switch apps, until you tap Done or Cancel. With the mic session off, the mic key opens v2t once to start it, and v2t records, since iOS stops a keyboard's own recording on a lock. A call or Siri taking the microphone ends the dictation as Done would, keeping it.
- Debugging's new **Keep it on** switch keeps the keyboard debug log on until you turn it off, instead of for 24 hours, so every glitch is in the log you export.
- A word added on the Mac or another iPhone or iPad reaches the keyboard within minutes, without opening v2t (unless v2t was force-quit).
- Sync with iCloud now includes the Mac menu app's dictionary too.
- Letters you spell out are joined, as on the Mac: "C L I" is written "CLI", and a replacement written with spelled letters ("A B testing => A/B testing") also catches the joined form.
- The iPhone keyboard shrinks to a strip during dictation, leaving more of your app visible.
- On iPad, the recording waveform moves across the keyboard's whole width instead of stopping short.
- The speech model is no longer copied into iPhone backups; after restoring one, download it again in the app.
- Debugging shows in TestFlight builds only. (Build 130 hid it there too; fixed.)
- The home page ends with the version, the build number and the kind of build.
- History cards are one height; tap one to read all of it.
- Copy a dictation, or export all of History from its share button.
- A swipe begun with a stray letter in the field no longer picks an odd word.
- A space left out between two words is put back: "needsme" becomes "needs me".
- Words made of two words, like "changelog", stay as you typed them.
- One short Spanish word no longer turns the suggestions Spanish in an English sentence.
- Chat abbreviations such as idk, btw and pls count as words, typed or swiped.
- More mistyped words are corrected when a tap lands on the edge of a key.

## 1.1

Waiting for App Review: build 127 was submitted on 12 November 2026. TestFlight builds 124 to 127,
12 November 2026.

- Fewer wrong autocorrections, and a quicker keyboard.
- Words you stretch on purpose, like "soooo", stay as you typed them.
- The suggestion bar always shows the word a space will put in.
- The bar tells you when a word you keep joins your dictionary.
- You can cancel a dictation while it transcribes; turning the microphone off stops it.
- A new About v2t page opens on the first launch.
- iPhone 11, iPhone 12 and iPhone SE (2nd generation) have no dictation yet; typing works.
- Keys go back to letters when an app empties the field.
- Debugging has a Typing exercise: ten sentences to copy with the keyboard.

## 1.0.1

On the App Store: build 123, submitted on 10 November 2026. TestFlight build 123, 10 November 2026.

- While it transcribes, the keyboard counts the seconds, then says how long it took.
- With Apple Intelligence, long dictations are ready sooner: cleanup starts while you talk.
- An opt-in log of your typing, to find where the keyboard goes wrong (Debugging).

## 1.0

On the App Store: submitted on 9 November 2026. TestFlight builds 1 to 3 (5 November 2026) and
102 to 122 (6 to 8 November 2026); which of them Apple reviewed is not recorded.

- A typing keyboard for iPhone and iPad with v2t dictation built in.
- Speech is transcribed on the device; audio never leaves it.
- Swipe typing, autocorrect and suggestions, in English and Spanish.
- Emoji, with search, suggestions and a skin tone per person.
- After the first dictation, the mic records without leaving the app you type in.
- Music keeps playing as usual while the microphone is on.
- The speech model downloads only when you tap Download; Storage deletes it.
- Words you keep on the keyboard join your v2t dictionary.
