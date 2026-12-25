# Autocorrect: Apple's keyboard as the reference

What Apple's iPhone keyboard does with autocorrect, item by item, with the source for each, and whether v2t's
keyboard does the same. Each item is a test in
`Packages/V2TKeyboardCore/Tests/V2TKeyboardCoreTests/AppleBehaviourTests.swift`; print the table with
`swift test --filter AppleBehaviour 2>&1 | grep '^behaviour'`.

Apple documents only part of its keyboard's behaviour. Where it does not, the item says what the source is,
and "observed" items rest on widely reported behaviour rather than a specification.

## Sources

1. Apple, iPhone User Guide (iOS 27), "Use predictive text on iPhone",
   https://support.apple.com/guide/iphone/use-predictive-text-iphd4ea90231/ios (read 2026-11-05).
2. Apple, iPhone User Guide (iOS 27), "Type with the onscreen keyboard on iPhone",
   https://support.apple.com/guide/iphone/type-with-the-onscreen-keyboard-iph3c50f96e/ios
3. Apple, iPhone User Guide (iOS 27), "Change typing assistance options for Magic Keyboard with iPhone",
   https://support.apple.com/guide/iphone/change-typing-assistance-options-iph6e86c4826/ios
4. Apple, iPhone User Guide (iOS 27), "Set up shorthand for frequently used text on iPhone",
   https://support.apple.com/guide/iphone/set-up-shorthand-iph6d01d862/ios
5. Apple, App Extension Programming Guide, "Custom Keyboard",
   https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/CustomKeyboard.html
6. Apple Developer Documentation, `UILexicon` and `UIInputViewController.requestSupplementaryLexicon(completion:)`,
   https://developer.apple.com/documentation/uikit/uilexicon
7. Apple Developer Documentation, `UITextInputTraits.smartQuotesType` and `smartDashesType`,
   https://developer.apple.com/documentation/uikit/uitextinputtraits/smartquotestype
8. Apple Newsroom, "iOS 17 makes iPhone more personal and intuitive" (2023-06-05),
   https://www.apple.com/newsroom/2023/06/ios-17-makes-iphone-more-personal-and-intuitive/
9. Ask Different, "How can I add an autocorrect mapping to the iOS dictionary?" (ill → I'll stopped in iOS 6),
   https://apple.stackexchange.com/questions/69391
10. Google, Gboard Help, "Get word suggestions & fix mistakes", https://support.google.com/gboard/answer/7068415
11. Microsoft Support, "How does the spacebar work with autocorrect in Microsoft SwiftKey Keyboard?",
    https://support.microsoft.com/en-us/swiftkey-keyboard/how-does-the-spacebar-work-with-autocorrect-in-microsoft-swiftkey-keyboard
12. Microsoft Support, "How does the Microsoft SwiftKey Prediction Bar work?",
    https://support.microsoft.com/en-us/swiftkey-keyboard/how-does-the-microsoft-swiftkey-prediction-bar-work

## Checklist

| # | Apple's keyboard | Source | Test id |
| --- | --- | --- | --- |
| 1 | A correction applies when you enter a space or punctuation, or tap Return | [1] "Accept a correction: Enter a space or punctuation, or tap Return" | `space-applies`, `punctuation-applies`, `return-applies` |
| 2 | The bar shows your original word in quotation marks; tapping it keeps it | [1] "Tap your original word (shown as the option in quotation marks)" | `bar-shows-typed`, `tap-typed-keeps` |
| 3 | A correction can be rejected; rejecting the same one a few times stops it | [1] "If you reject the same suggestion a few times, iPhone stops suggesting it." v2t stops after one rejection | `backspace-reverts`, `reverted-not-recorrected` |
| 4 | Deleting back into a corrected word offers the original back | Observed; [8] describes corrected words "temporarily underlined" with a tap to revert, which custom keyboards cannot draw [5] | `backspace-reverts` |
| 5 | Missing apostrophes are put back: dont, im, youre, cant, wont, whats | Observed | `dont`, `im`, `youre`, `cant-wont`, `whats` |
| 6 | Common words that are also contractions without the apostrophe stay: ill, its, were, well, hell (the contraction is in the bar) | [9] (ill → I'll was dropped because ill is a word); observed | `ill-its-kept` |
| 6a | An apostrophe you typed stays as typed: a curly one (don’t) is not rewritten, a plural possessive (parents') keeps it | Observed | `curly-apostrophe`, `plural-possessive` |
| 7 | A lone i becomes I, and i'm, i'll, i'd become I'm, I'll, I'd | Observed | `lone-i`, `i-contractions` |
| 8 | Capitalised words in mid-sentence (names) are not turned into common words; a misspelt known name is fixed (Britian → Britain) | Observed; [3] says auto-capitalisation "capitalizes proper nouns" | `capitalised-mid-sentence` |
| 9 | Web addresses, email addresses, @handles and #hashtags are left alone | Observed; [5] says the system keyboard adapts to URL and email fields | `url`, `email`, `handle-hashtag` |
| 10 | Words with digits are left alone (10am, 2nd) | Observed | `numbers` |
| 11 | Words in the user's dictionary are never corrected away; text replacements expand (omw → On my way!) | [4]; [6]: custom keyboards get the user's text replacements and contact names through `UILexicon` | `user-dictionary`, `text-replacement` |
| 12 | A real word is not swapped for a near one; a single letter other than i is left alone | Observed | `real-word-kept`, `single-letter` |
| 13 | A correction keeps the capitals typed (Teh → The) | Observed | `keeps-capitals` |
| 14 | Double-tapping space types a full stop and a space | [2], [3], [5] | `double-space` |
| 15 | Capitals at the start of a sentence | [3], [5] | `auto-capitals` |
| 16 | Smart quotes and dashes | [7]: a property of the text field, which UIKit applies "based on the keyboard type". Not checked here: whether UIKit converts text a custom keyboard inserts is unverified | none |
| 17 | Spanish: missing accents restored (cancion → canción), real words without accents stay (como) | Observed | `es-accents`, `es-rare-variant` |

## Results

Before #114, 20 of the 31 checks passed; now all 31 do. The 11 that failed:

| Check | Before | Now |
| --- | --- | --- |
| `curly-apostrophe`, `plural-possessive` | "don’t" was rewritten "don't"; "parents'" lost its apostrophe | Kept as typed |
| `capitalised-mid-sentence` | Names were corrected into words ("Susan" → "Usan" in Spanish) | Only a known name can replace them ("Britian" → "Britain") |
| `cant-wont`, `whats`, `es-rare-variant`, `i-contractions` | Any word in the lists stayed, so "cant", "whats", "ano", "i'm" did | A rare word becomes its much commoner apostrophe or accent spelling; i' takes the capital |
| `url`, `email`, `handle-hashtag` | Each part of an address or handle was corrected | Left as typed |
| `text-replacement` | No text replacements | The user's replacements and contact names come from the system (UILexicon) |

On misspellings people made (`RealTypoEval`, Wikipedia's lists, release build:
`swift test -c release -Xswiftc -enable-testing --filter RealTypoEval`). Of 4,256 English and 20,227 Spanish
entries, the scored ones are those that are not words themselves (57 and 701 real-word errors are left out) and
whose meant word is in the keyboard's word list (77 and 3,825 are not):

| Set | Fixed | Wrong word | Meant word in the bar |
| --- | --- | --- | --- |
| English, 4,122 scored, before | 83.6% | 13.1% | 88.1% |
| English, now | 89.6% | 8.9% | 93.4% |
| Spanish, 15,701 scored, before | 89.0% | 10.0% | 91.2% |
| Spanish, now | 91.1% | 8.2% | 93.7% |

Typing 1,043 correct Tatoeba sentences per language, autocorrect changed 8 English and 220 Spanish words before,
2 and 141 now. No Spanish misspelling corpus of real typing errors was found; the Spanish Wikipedia list is
the spelling bots' list, so it leans to missing accents.

### After a real typing log (2026-11-12)

A debug log of 355 keys typed on an iPhone 17 Pro (English and Spanish on, build 123), typed again through the
engine with its touch points (`LogReplayEval`, ios/README.md "Keyboard debug log"), had 10 autocorrections, 4 of
them taken back. It showed four things, each now a rule with a weight tuned on the misspelling sets
(`AutocorrectRulesTests` types the log's own words):

| What the log showed | Rule | In the log |
| --- | --- | --- |
| A first letter dropped for a commoner word | Skipping the first touch, or reading it as a far letter, costs 2 more | "hvent" was "vent", now "haven't" |
| A last letter left off was only ever a completion | The word one letter longer is a correction, at the cost of a letter missed inside a word | "som" was "son", now "some"; "lov" was left, now "love" |
| The best correction was applied whatever a completion scored, and the bar did not show it (42 of 269 keys) | When a commoner longer word leads the correction by 1 nat, the letters are left as unfinished; otherwise the bar's middle slot is the word a space puts in | "wanre" was "wants", now left with "wanted" in the bar |
| Any correction of a non-word was applied, however unlikely | A correction scoring under -18 is not applied | none in this log ("mojnf" is still "mong", at -13.3) |

Each language also keeps its own beam (one beam for all halved each language's share once a second was on), and
the bar's completions after one and two letters come from a table of the whole list rather than a scan that
stopped 4,000 entries in ("co" now offers "could").

| Set | Fixed | Wrong word | Left as typed | Meant word in the bar |
| --- | --- | --- | --- | --- |
| English, 4,122 scored, before | 89.6% | 8.9% | 1.5% | 93.4% |
| English, now | 89.5% | 6.2% | 4.3% | 93.7% |
| Spanish, 15,701 scored, before | 91.1% | 8.2% | 0.6% | 93.7% |
| Spanish, now | 90.9% | 6.7% | 2.5% | 93.7% |
| English with Spanish on, now | 89.5% | 6.2% | 4.3% | 93.8% |

Typing the 1,043 correct sentences per language, autocorrect changed 2 English and 141 Spanish words before, 0
and 126 now. The trade is deliberate: about a third fewer wrong words in English for 5 fewer fixes of 4,122, since
a wrong word has to be deleted and a misspelling left alone does not.

### On real phone taps (2026-11-12)

`NoisyTypingEval` types the phone taps of Vertanen and Kristensson's noisy-typing dataset (CC BY 4.0,
https://zenodo.org/records/24225302, moved from https://osf.io/5xwng/, fetched by `tools/fetch_noisy_typing.py`): Enron email sentences copied on an iPhone 4 or a
Nexus 4, which the authors force aligned to the words meant, typed here a word at a time with the words before
as context. Each dataset keyboard is mapped onto the 402 pt layout by one straight line for x and one for y
through the letter centres; after it, the share of taps that type the meant key is within 0.2 points of the
share nearest it on the dataset's own keyboard (86.1% against 86.3% on development, 83.5% against 83.6% on test).
The typists saw no recognition while typing, many saw no key popups, and some typed on keyboards a third or a
sixth of a phone's, so a word was tapped right less often than on a keyboard that shows each key: the full-size
keyboards with popups are the part closest to v2t. Release build:
`swift test -c release -Xswiftc -enable-testing --filter NoisyTypingEval 2>&1 | grep '^noisy'`.

| Set (English) | Words | Tapped right | Of those, changed | Tapped wrong | Fixed | Wrong word | Left as typed | Meant word in the bar |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Development, all | 15,305 | 61.3% | 2 | 5,929 | 74.2% | 5.5% | 20.3% | 89.0% |
| Development, full-size with popups | 5,728 | 64.8% | 1 | 2,016 | 79.9% | 2.9% | 17.3% | 92.8% |
| Test, all | 45,757 | 56.4% | 30 | 19,952 | 69.4% | 7.6% | 23.0% | 84.5% |
| Test, full-size with popups | 16,766 | 72.1% | 15 | 4,681 | 70.2% | 6.4% | 23.5% | 83.4% |
| Test, all, taps moved to their keys' centres | 45,757 | 56.4% | 36 | 19,952 | 50.3% | 14.1% | 35.6% | 64.4% |

The last four columns are shares of the words tapped wrong. 11.7% of those on the test split are words
themselves ("hone" for "home"), which autocorrect leaves by design: up to 11.7 of its 23.0 points left as typed.
Moving each tap to the centre of the key it typed loses 19 points of fixes: the touch model reads where the
finger lifted.

The stretched-word and near-tie rules (#192) show on these taps as they do on the misspelling sets: before
them the test split fixed 70.9% and made a wrong word of 10.0%; with them, 69.4% and 7.6%.

Tuned on the development split (`V2T_TYPO_TUNE=... --filter NoisyTypingTuning`), the touch spread is the only
constant that moves it. A wider one fixes more real taps and costs the key-centre measures (this table was
measured before #192's rules):

| `touchStd` | Test fixed / wrong | Test full-size fixed / wrong | RealTypo EN wrong | RealTypo ES wrong | Bar after 3 letters (EN) |
| --- | --- | --- | --- | --- | --- |
| 0.42 (kept) | 70.9% / 10.0% | 71.3% / 7.9% | 6.2% | 6.7% | 41.0% |
| 0.46 | 72.2% / 9.4% | 71.8% / 7.7% | 7.0% | 6.8% | 40.3% |
| 0.50 | 73.0% / 9.0% | 72.0% / 7.8% | 7.4% | 7.1% | 39.6% |
| 0.55 | 73.3% / 9.0% | 71.6% / 8.3% | 8.5% | 7.6% | 36.6% |

The evals are deterministic, so their run-to-run noise is nil and any rise in a wrong-word rate counts; no
default changed. At 0.42 the neighbour floor (0 to 1) moved no development row by more than 0.4 points. At 0.5 a
neighbour cutoff of 1.4 key widths fixed 2.3 points fewer than 1.8, and 2.2 and 2.6 matched it; a skip or
missed-letter penalty of 4 or 6 did up to 0.7 points worse than 5; the spelling-slip (6, 8), vowel (4, 6),
first-touch (1, 3) and last-letter (4, 6) penalties moved no row by more than 0.3.

Still different from Apple's keyboard, or unmeasured:

- **Real fingers.** The misspellings were typed on physical keyboards, so the taps sit at the key centres. One
  log of real touches has been replayed (above); it is 72 words from one typist, tapping only, no swipes. The
  noisy-typing dataset (above) is real taps from the participants of seven studies (126 listed in their readmes), but on an iPhone 4 or a Nexus 4, copying
  text, mostly without key popups: noisier than typing on a keyboard that shows each key.
- **Names at the start of a sentence** are still corrected when the word list lacks them ("Tom" → "Ton" with
  only Spanish on); a capitalised typo cannot be told from a name there.
- **Learning.** v2t learns a word after one rejection, and a kept word no word list knows ("marimo" over
  "merino") also goes into the v2t dictionary as a term, so dictation spells it too. It does not learn words
  you type often without rejecting a correction.
- **Smart quotes and dashes** are left to the host field; unverified.
- **Corrections after punctuation** cannot be reverted with delete, only after a space.
- **A hyphen before an address** ("exmaple-site.com") still corrects its first part: a hyphen applies the
  correction, so compound words are corrected part by part.

### Stretched words (2026-11-12)

A letter typed three or more times in a row is stretched on purpose ("saaame", "soooo", "yessss"), and the
nearest word is never what was meant: those became "salaam", "soon" and "yeasts". Such letters now stay as
typed (`Suggester.stretchedRun`, `AutocorrectRulesTests`). The one exception is a run of exactly three that
is one tap too many on a double letter ("boook" → "book", "cannnot" → "cannot"); four or more in a row is
never corrected. The misspelling sets have 15 English and 4 Spanish words with a run of three and none
longer, and all but two ("asssassans", "resssurecting") are the extra tap. English fixes go from 3,688 to
3,687 of 4,122 with wrong words unchanged at 256, and Spanish does not move.

### After a second typing log (2026-11-12, build 124)

A second log from the same phone, 191 keys and 37 words on build 124, had 6 autocorrections. Replayed
(`LogReplayEval`):

| Typed | Meant | Build 124 | Now |
| --- | --- | --- | --- |
| acutally | actually | actually | actually |
| ica | I can | ova | left as typed |
| tye | type | the | the |
| issus | issues | left as typed | left as typed |
| ecpt | except | left as typed | left as typed |
| lle | like | left as typed | left as typed |

"ica" became "ova" with "ice" 0.1 behind it: when two different words are about as likely, either may be the
one meant. The best correction must now lead the next word by 0.5 (`Suggester.runnerUpLead`), or the letters
stay. On the misspelling sets that gives up about one fix for each wrong word avoided:

| `runnerUpLead` | English fixed / wrong | Spanish fixed / wrong |
| --- | --- | --- |
| 0 (before) | 89.4% / 6.2% | 90.9% / 6.7% |
| 0.25 | 88.6% / 5.2% | 90.1% / 5.6% |
| 0.5 (now) | 87.7% / 4.5% | 89.4% / 4.6% |
| 0.75 | 86.7% / 3.9% | 88.7% / 3.9% |
| 1 | 85.6% / 3.3% | 87.8% / 3.3% |

At 0.5 both logs keep every correction that was right; 0.75 would also have left "tye" alone, but it leaves
"fnd" (find) and "som" (some) from the first log as typed. The meant word stays in the bar as often as before
(93.7%).

Still open from this log: "tye" becomes "the" where "type" was meant (0.6 ahead of "rye"); "issus" is in the
English list, so it is a real word and stays; "ecpt" and "lle" are two slips in three or four letters and the
bar does not offer the meant word.

The same log is the first check of the edge-touch fix on a phone: delete presses within 30 pt of the screen
edge took a median 18 ms from touch to deletion (2 presses) against 96 ms on build 123 (8 presses),
and edge letters 29 ms from lift to key (5) against 38 ms (7); keys elsewhere stayed at 20 ms. The bar came up
a median 4.5 ms after a key (95th percentile 8.8 ms) against 7.3 ms (19.9 ms).

### After a third typing log (2026-11-12, builds 124 to 127)

A longer log from the same phone (11,585 events, with the second log in it) had three kinds of wrong result. One is
fixed; for the other two no rule held up on the evals, so the letters still become the same words.

| Typed | Meant | Became | Now |
| --- | --- | --- | --- |
| a swipe from l to f | leaving | kirchhoff | leaving |
| tye, thse (twice), ut | type, these, out | the, the, it | the, the, it |
| thag'd | that'd | that's | that's |

**The swipe** began while "E" was still being typed: the first letter of a mistyped "Eavin", left after deleting
the rest. The keyboard passed the text before the cursor to the swipe decoder as it was, so "E" read as the word
before, and "e" (Spanish for "and") made Spanish the likelier language by more than `LanguagePrior.cap`: every
English word paid 6 nats, and the Spanish list's "kirchhoff" won at -9.05 against "leaving" at -10.41. The logged
48 points of the trace give the same scores to 0.02. The keyboard now gives the decoder the engine's own words
before the cursor (`TypingEngine.context`): they leave out the word being typed, which the swipe ends, and keep a
swiped word, which has no space after it until the next word starts (`SwipeDecoderTests`: letters still being
typed, a swiped word, a word picked from the bar). QualityEval's swipe rows do not move.

A first version cut any letters with no space after them, and so also the word a swipe had just put in: Luis swipes
words one after another, and the next swipe read the word before that one instead. Typed again through the log
(the replay's text, each trace decoded as the keyboard would; all 20 come out as the phone logged them with the text
as it was), that version read the wrong word before 7 of the 20 swipes and turned one "to" into "too"; the engine's
words change 1 of the 20, "kirchhoff" to "leaving". 8 of the 20 were in fields whose text the log does not hold.

Tried first, from the brief, and dropped (QualityEval, top-1):

| Setting | Clean EN words | Sloppy EN words | Sloppy ES words | Sloppy EN sentences |
| --- | --- | --- | --- | --- |
| Now | 90.9% | 79.5% | 79.7% | 89.6% |
| A word not starting with the key under the first point pays 1 nat | 91.0% | 76.6% | 77.5% | 88.5% |
| ... 2 nats (the least that fixes this swipe) | 90.5% | 73.8% | 74.5% | 87.2% |
| ... 3 nats | 90.1% | 71.6% | 72.9% | 85.2% |

A lower language cap (3, 4 or 5 nats) moved no QualityEval row, and it would let more Spanish words into English
sentences, so it stays at 6.

**"the" for "tye", "thse" and "ut".** "the" beat "type" by 1.3 nats (-7.08 against -8.39, "rye" -7.75 between),
reading the y, tapped 12 pt from its centre, as an h; "the" beat "these" by 3.7 nats by skipping an s tapped 2 pt
from its centre; and "out" is never a candidate for "ut", since a missed first letter is not searched. Two rules
were measured on `NoisyTypingEval`'s development split (real taps; the misspelling lists tap every key at its
centre and cannot tell a clean tap from another), as fixed / wrong word of the mistapped words:

| Setting | Dev, all | Dev, full-size with popups | RealTypo EN / ES fixed, wrong | Fixes |
| --- | --- | --- | --- | --- |
| Now | 74.2% / 5.5% | 79.9% / 2.9% | 87.7% 4.5%, 89.4% 4.6% | |
| A tap within 0.5 key widths of its key's centre costs 2 nats more to read as a neighbour | 70.9% / 6.8% | 77.1% / 3.6% | | tye |
| ... 3 nats | 68.5% / 8.2% | 74.7% / 4.9% | | tye |
| ... 2 nats within 0.4 | 72.2% / 6.4% | 78.3% / 3.3% | | tye |
| ... 2 nats within 0.6 | 69.7% / 7.2% | 76.3% / 3.7% | | tye |
| ... 1 nat within 0.25 | 73.9% / 5.7% | 79.7% / 3.1% | | |
| ... 0.5 nats within 0.5 | 73.5% / 5.9% | 79.3% / 2.9% | | |
| Skipping such a tap, or reading it as a far letter, costs 4 nats more | 74.3% / 5.3% | 79.6% / 3.0% | 82.0% 5.7%, 87.8% 4.8% | thse left as typed |
| ... 5 nats | 74.2% / 5.4% | 79.5% / 3.0% | 80.1% 5.9%, 86.9% 4.8% | thse left as typed ("these" 0.16 ahead of "those") |
| Skipping it only, 2 or 4 nats | 74.1% / 5.4%, 74.0% / 5.5% | 79.7% / 2.9%, 79.5% / 2.9% | | |
| A letter missed costs 4 rather than 5 (letters added only) | 74.0% / 5.7% | 79.7% / 3.2% | | |
| ... 3 | 73.4% / 6.0% | 79.5% / 3.3% | | tye |
| A missed first letter searched, at 5 | 74.1% / 5.6% | 79.8% / 2.8% | | ("out" -7.67, "it" -5.62) |

On real taps a touch near a key's centre is often not the key meant, so making it dearer to read otherwise lost
fixes; the variants that left the real-tap rows about level cost 5 to 8 points of RealTypo's English fixes, whose
taps are all at the centres. Raising `runnerUpLead` instead leaves "fnd" and "som" from the first log as typed.

**"that's" for "thag'd".** The d was tapped 1.2 pt on d's side of the s/d boundary, so the touch model reads s and
d as equally likely, and "that's" is the commoner word (-5.44 against -6.77). A rule that the letters typed after an
apostrophe stay as typed needs at least 1.9 nats to fix it. Neither misspelling list has an apostrophe and the
noisy-typing references have none, so it was measured on the 305 contractions of the English correct text, each
typed 20 times with real taps drawn per letter from the noisy-typing development split (6,080 typings, 2,901 with a
letter tapped wrong; no contraction tapped right was changed in any setting):

| Extra cost of changing a letter after an apostrophe | Fixed | Wrong word | Left as typed |
| --- | --- | --- | --- |
| 0 (now) | 2,238 | 336 | 327 |
| 1 | 2,243 | 337 | 321 |
| 2 | 2,223 | 342 | 336 |
| 3 | 2,194 | 374 | 333 |

On the full-size keyboards with popups alone (6,060 typings, 2,333 tapped wrong), 2 nats fixed 1,852 against 1,863
and made 265 wrong words against 258. A tap on the boundary is as likely meant for either key, and 's is much the
commoner ending, so the frequency is right more often than the letter typed.

### After a fourth typing log (2026-11-12, builds 124 and 127)

An afternoon's log from the same phone (239 words replayed, 25 autocorrections with their words) showed four
kinds of wrong result besides the ones above. Each is now a rule with its own setting in `Suggester` (or
`LanguagePrior`), tested on the log's touches in `FourthLogRulesTests`, with the old answer back when it is off,
and chat abbreviations are English words (`ChatWordsTests`). Replayed (`LogReplayEval`), three of the log's
autocorrections change and none of the earlier logs' do:

| Typed | Meant | Builds 124 and 127 | Now | Rule |
| --- | --- | --- | --- | --- |
| needsme | needs me | needs | needs me | a space left out |
| Weneed | We need | Weened in bold | We need in bold | a space left out |
| changelog | changelog | changeling | left as typed | two words run together |
| Gappy | Happy | left as typed | Happy | a touch on a key's edge |
| Can u sho | show | ahora, hombres in the bar | show, short | one short Spanish word |
| idk | idk | I'd in bold | idk, kept | chat abbreviations |

**A space left out** (`missingSpacePenalty`). Letters that are two words of one list, the second among the words
the next-word statistics have following the first, become the two words when the pair outscores the best
correction: the pair scores as its first word typed exactly, plus ln P(second | first), less the penalty.
`MissingSpaceEval` takes one space at a time out of the sentences (each pair typed at the key centres after the
words before it). The Tatoeba sentences fed the statistics, so the Enron row is the fair one:

| Space left out (pairs that are not words) | Split back | Another word | Penalty |
| --- | --- | --- | --- |
| Enron, 4,279, before | 0% | 41.0% | off |
| Enron, now | 41.9% | 15.2% | 3 |
| Enron, the space rule alone | 41.9% | 19.2% | 3 |
| Enron, the space rule alone, other penalties | 37.3%, 28.6% | 22.8%, 29.6% | 5, 7 |
| Tatoeba English, 5,379, now | 49.9% | 13.8% | 3 |
| Tatoeba Spanish, 5,670, now | 43.5% (0% before) | 18.9% (41.0% before) | 3 |

On RealTypoEval the rule costs 1 Spanish fix for 1 more wrong word at 3, and 1 English and 4 Spanish fixes for
1 and 5 at 0. The second word must be two letters or more, and both must be lowercase words, not names or
acronyms ("saaame" is not "SAA Ame"): with a single letter allowed, "Mary" became "Mar y" and RealTypoEval's
Spanish correct text had 56 more words changed. Letting any pair win over the correction turned Spanish
misspellings into two words ("haciendolo": haciendo lo, "estan": es tan); scored against it, they keep their
accent fix. (Those two variants were measured before the rule was committed and not kept.)

**Two words run together** (`compoundFloor`). Letters that are two words of three letters or more, not a pair
the rule above takes as a pair (none, or one that scores under the correction), and whose best correction
scores under -14 stay as typed. The measure is the 36,886 words of Webster's Second International (1934, public
domain, `/usr/share/dict/web2` on a Mac) the English list lacks that are two English words of three letters or
more, with the space rule on:

| `compoundFloor` | Compounds made another word | RealTypo EN fixed / wrong | RealTypo ES fixed / wrong |
| --- | --- | --- | --- |
| off | 25.5% | 3,615 / 184 | 14,042 / 721 |
| -16 | 17.4% (and "changelog", at -15.0, becomes "changeling") | 3,615 / 183 | 14,038 / 718 |
| -14 (kept) | 10.5% | 3,610 / 183 | 14,030 / 710 |
| -12 | 5.1% | 3,602 / 181 | 14,006 / 701 |
| every such word, whatever its correction scored | 0% | 3,355 / 176 | 13,060 / 670 |

A pair that loses to the correction does not lift the rule: "venirlos" (venir, los) is a stored pair at -14.55
against "venirles" at -14.03, and stays as typed. Of the 47,952 stored pairs of words of three letters or more
typed as one at a sentence's start, 5 were such losing pairs, all Spanish.

**One short Spanish word** (`LanguagePrior.shortWordCap`, `followerLanguageGap`). The language of the context
summed each word's evidence, and a word missing from a list cost that language 13 nats. The English list holds
no single letters but "a" and "I", so after "Can u" Spanish led by 3.9 nats, and when English knew nothing that
follows "u", "te", "o", "le" or "e", the bar took Spanish's (otros, gustaría, menos) whatever the prior. Now a
single letter moves the languages by at most 1 nat ("Can u" is English by 3.6), and when the language of the
last two words lacks the previous word of one or two letters, only that language's next words count, for the
bar's predictions and its completions' bonus. Two Spanish words in a row ("I told her que te") still switch, and
a Spanish sentence ("dame un", "quiero que me") stays Spanish. Holding a previous word of any length to it lost
26 Spanish next words on the Tatoeba sentences ("tom tiene": English knows Tom, not tiene) for 3 gained. No row
of QualityEval moves, nor of `LanguageEval` (next word and first letter on the 1,043 Tatoeba sentences a language
and the Enron development sentences, both languages on: English 27.1% and 40.2% in the bar, Spanish 24.4% and
31.9%, before and now).

The typing path already leaves the word being typed out of the context (`TypingEngine.context`); the swipe path
did not until #199.

**A touch on a key's edge** (`ambiguousTapCost`, `ambiguousTapGap`). A word in the list was never corrected. Now
one whose touch lands within 1 nat of a neighbouring key becomes the word that key makes when that word scores 2
nats higher here, as the bar scores finished words. RealTypoEval's taps at the key centres never come within 3
nats of a neighbour, so it does not move:

| Setting (cost / gap) | Noisy dev fixed / wrong | Tapped right, changed |
| --- | --- | --- |
| off | 74.2% / 5.5% | 2 |
| 0.5 / 4 | 75.0% / 5.6% | 2 |
| 1 / 2 (kept) | 77.1% / 5.7% | 3 |
| 1 / 0 | 77.7% / 5.9% | 31 |
| 2 / 2 | 77.7% / 5.8% | 4 |

On the test split it fixes 71.8% of the mistapped words against 69.4% without it and makes a wrong word of 7.8%
against 7.6%: 478 more fixes for 36 more wrong words.

| Set | Fixed | Wrong word |
| --- | --- | --- |
| RealTypo English, main | 87.7% | 4.5% |
| RealTypo English, now | 87.6% | 4.4% |
| RealTypo Spanish, main | 89.4% | 4.6% |
| RealTypo Spanish, now | 89.4% | 4.5% |
| Noisy test, main | 69.4% | 7.6% |
| Noisy test, now | 71.8% | 7.8% |
| Noisy test full-size with popups, main | 70.2% | 6.4% |
| Noisy test full-size with popups, now | 72.6% | 6.5% |

**Chat abbreviations** (`ios/tools/chat_words_en.txt`, added by `build_lexicons.py` at `CHAT_FREQUENCY`). The
learned words only stop autocorrect changing a word; they are not a word list, so the bar never completes them and
a swipe never makes them, and a word joins them only when a correction is taken back or the word is picked as
typed ("idk" was, at line 5804; btw, pls and ofc were left as typed, so nothing was taken back). The English list
now has 22 chat abbreviations from two places: btw, pls, ofc and idk, which the owner typed and kept in his logs,
and the keywords of CLDR's English emoji annotations (already shipped for the emoji bar) that the list lacks and
that stand for a phrase or a longer word (lol, omg, brb, thx and 14 more). They come in at 60, the frequency the
list gives its one chat abbreviation, "BTW" (100, less 40 as an abbreviation). With them, "idk" and a space stay
"idk" (I'd was in bold), and the swipe for "idk" in the log decodes to "idk" first (it was oak, irk, Isaak,
outrank). RealTypoEval and QualityEval do not move; on NoisyTypingEval's test split the same words are fixed and
one more becomes a wrong word (1,553 to 1,554 of 19,952).

Not changed:

- **"Leavn" at the start of a message** offered "Llevan": with no words before it, the language is the last one
  written; with English last it is "Lean". **"clade"** still becomes "clad".

### Preceding-word context scoring (#203, 2026-12-10)

Until now, autocorrect only added a positive lift from the lexicon's top-24 `BIGR` follower table, so words
outside a preceding word's top 24 (like "type" after "can") got zero context lift and lost to a closer high-frequency
word ("tye" → "the").

Version 3 of `.v2tlex` (`build_lexicons.py`, `BUILD = 5`) appends a read-only `CTXT` section holding all seen
Tatoeba bigram pairs per preceding word (not capped at 24) with absolute-discounted (`D = 0.75`) signed PMI and
per-context backoff `-ln(gamma(prev))`, sorted by target entry for `O(log M)` zero-allocation mmap lookup
(`en.v2tlex` 5.7 MB / +1.2 MB, 219,140 pairs across 12,128 contexts; `es.v2tlex` 8.6 MB / +1.4 MB, 258,594 pairs
across 17,659 contexts). The `BUILD = 5` builder also holds out the every-200th Tatoeba sentences used by
`RealTypoEval` so the correct-text rows stay out-of-sample.

`Suggester` scores candidates with anchored signed PMI (`contextWeight = 0.5`, `contextCap = 6`):
`0.5 * min(6, max(0, pmi - backoff))` for seen pairs and `0` for unseen pairs (non-negative so `correctionFloor`
and out-of-corpus words keep their baseline floor; v1/v2 lexicons or `contextWeight = 0` fall back to the legacy
`BIGR` lift). The `BIGR` section is unchanged, so next-word predictions and swipe decoding stay identical.

Controlled ablation on `NoisyTypingEval` (tuned on `dev`, frozen and evaluated once on `test`; paired
sentence-level bootstrap 95% CIs vs held-out v3 baseline `A0'`):

| Arm | Test all fixed (Δ, 95% CI) | Test all wrong (Δ) | Test popups fixed (Δ, 95% CI) | Test unseen fixed (Δ) | Test EN+ES fixed (Δ) | Tapped right changed | EN / EN+ES key latency (mean) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `A0'` baseline (v3, off) | 71.7% (14,314) | 7.8% (1,553) | 72.6% (3,399) | 68.9% (4,312) | 70.9% (14,139) | 35 | 0.382 / 0.728 ms |
| `G_mfirst7` (missed 1st letter) | 71.8% (+0.04 pp, [-0.02, +0.10]) | 7.8% (-0.02 pp) | 72.6% (+0.00 pp, [-0.15, +0.14]) | 68.8% (-0.05 pp) | 70.9% (+0.05 pp) | 35 | +31% (rejected) |
| `G_beam96` (`beamWidth = 96`) | 72.3% (+0.52 pp, [+0.40, +0.65]) | 7.6% (-0.20 pp) | 73.5% (+0.90 pp, [+0.60, +1.21]) | 69.2% (+0.34 pp) | 71.4% (+0.52 pp) | 35 | +52% (rejected) |
| `C1` positive-only all pairs | 72.1% (+0.34 pp, [+0.13, +0.56]) | 7.6% (-0.22 pp) | 72.8% (+0.17 pp, [-0.20, +0.55]) | 69.5% (+0.61 pp) | 71.2% (+0.38 pp) | 35 | — |
| **`C2` anchored PMI (`0.5`, cap `6`, shipped)** | **73.1% (+1.40 pp, [+1.12, +1.68])** | **7.2% (-0.61 pp)** | **73.9% (+1.28 pp, [+0.85, +1.77])** | **70.8% (+1.87 pp)** | **72.3% (+1.39 pp)** | **32 (-3)** | **0.393 / 0.735 ms (+3% / +1%)** |
| `C3` raw signed PMI (`0.6`, floor `-3`) | 73.1% (+1.37 pp, [+1.08, +1.67]) | 7.0% (-0.83 pp) | 73.9% (+1.26 pp, [+0.78, +1.78]) | 70.6% (+1.71 pp) | 72.2% (+1.37 pp) | 33 (-2) | 0.390 / 0.729 ms (+2% / +0.1%) |

Why `C2` over the alternatives:
- Candidate generation (`mfirst=7`, `beam=96`) cost +31% to +52% per-key latency (exceeding the 10% budget), and
  missed-first-letter search added only +0.04 pp on test (not significant).
- Positive-only coverage (`C1`) gave only +0.34 pp on test (+0.17 pp on popups, not significant) and regressed
  in-context `RealTypoEval`, confirming negative syntactic evidence is what drives the gain.
- Raw signed PMI (`C3`) scored slightly below `C2` on `NoisyTypingEval` test (+1.37 vs +1.40 pp, unseen +1.71 vs
  +1.87 pp) and pushed unseen bigrams below `correctionFloor = -18` in existing `AutocorrectRulesTests` cases.
- On the 2 Dec debug log (`LogReplayEval`), `tye` after `can` flips from `the` to `type`. Slips whose preceding word
  is out-of-vocabulary (`thag'd`), rare (`ut`), or a missing proper noun (`clade` → `Claude`) remain out of scope for
  a static Tatoeba bigram table.

### The pause where a letter is missing (2026-12-25)

In real typing logs (39 words with a letter missing inside, 21 with a wrong one; numbers only), the time between the two
letters either side of a missing one is about 1.9 times the word's median gap: one more tap's worth. Ordinary gaps are 1.0 and
8% reach 1.5; before a wrong letter it is 1.04. Autocorrect did not use times until now.

The keyboard now passes the time each finger landed, and `Suggester.longPauses` marks a gap of 1.3 times the word's median
or more (three gaps at least; none of 1.5 s or more, which is someone thinking; none after a delete, shift, a held accent or a
page of numbers). When autocorrect is about to change the letters, the best word with a letter missing at a mark takes the
place of its choice if it scores less than 2 nats below it: "wuld" with a pause after the w is "would", not "wild".

It never makes autocorrect change letters it would leave, so no right word is newly changed. The first idea, a discount on the
missing letter's cost in the search, repaired more but did change right words the lists lack: 93 of 12,000 at 2 nats, 8 at 0.25.

`PauseEval` types public words with made-up times drawn from those figures. The ratio and the nats were picked on one half of
each set (Enron: the development split) as the setting that repairs the most while no set of other slips loses more than 1 fix
in 2,000; from 2.5 nats swapped and extra letters lose more than that. On the other half:

| Set | Words | Right, pause ignored | Right, pause used | Repaired / lost |
| --- | --- | --- | --- | --- |
| Missing letter, English sentences | 4,821 | 85.2% (4,107) | 87.2% (4,206) | 100 / 1 |
| Missing letter, Spanish sentences | 5,610 | 79.1% (4,439) | 82.4% (4,621) | 184 / 2 |
| Missing letter, Enron, real taps | 4,439 | 75.2% (3,340) | 78.0% (3,463) | 124 / 1 |
| Wikipedia misspellings, English | 2,065 | 87.8% (1,814) | 87.8% (1,814) | 1 / 1 |
| Wikipedia misspellings, Spanish | 7,848 | 89.4% (7,013) | 89.3% (7,010) | 6 / 9 |
| Mistapped words, Enron, real taps | 15,410 | 86.2% (13,277) | 86.1% (13,270) | 0 / 7 |
| Swapped or extra letter, English and Spanish | 2,286 | 96.2% (2,198) | 96.2% (2,198) | 0 / 0 |

Right words changed, pause ignored and used: 7,745 and 7,745 of 20,000 dictionary words the lists lack, 290 and 290 of 716
Spanish words with only English on, 1 and 1 of 7,088 words of English sentences, 37 and 37 of 6,909 of Spanish ones, each with
a long pause inside.

A key costs the same: mean 0.76 ms before and after with English and Spanish on, 1.76 and 1.75 ms with the person's own words
too (`KeyLatencyBench` on GitHub's Linux runner, three alternating runs). Without times the bar and the corrections are the same to
the last digit of their scores.

The times are made up from 60 words, so the share repaired on a phone is not known; the next logs will show it.

## Where Gboard and SwiftKey differ

- **Space can insert a prediction.** SwiftKey's space bar inserts the middle prediction when autocorrect is on,
  and an option makes it always insert a prediction, next words included [11]; Apple and Gboard only correct a
  misspelt word. v2t follows Apple.
- **Undo is backspace in all three.** Gboard undoes an automatic correction with Backspace [10]; SwiftKey shows
  the earlier predictions again after Backspace [12]; Apple offers the original back [1]. v2t follows Apple.
- **Removing a suggestion.** Gboard lets you drag a suggestion to a bin to stop it [10]; Apple stops after a
  few rejections [1]. v2t learns the word after one rejection.
- **Quick period** in SwiftKey [11] is Apple's double-space full stop.
