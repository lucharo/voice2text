# Privacy

v2t collects no data. It has no account, no analytics, no ads and no tracking, and its maintainer
receives nothing about you or your use of it.

## On iPhone and iPad

- **Your speech** is transcribed on the device. The recording stays on it, and so does the text, unless you
  send your notes somewhere (below).
- **Voice notes** are kept on the device until you delete them: the text, the length and a small outline of how loud
  the recording was. The recording itself is deleted once it is text. If you turn on **Send saved notes** in
  **Settings › Notes**, off by default, v2t sends the text, date and id of each note you save to the one
  `https` address you enter. Recordings are never sent. What happens to a note there, or where the address
  passes it on to, is up to whoever runs it; v2t's maintainer never sees it. The address is kept in the app's
  settings on the device, secret part included if it has one.
- **What you type** with the v2t keyboard stays on the device, apart from the words you keep
  (below). When **Learn from typing** is on, the keyboard keeps local counts of words and word pairs
  you type and keep so next-word suggestions and autocorrect adapt to your writing; it stores counts
  only (never sentences or order), never counts password, one-time-code, card or secure fields, and
  never syncs those counts to iCloud. You can turn it off or reset the counts in the app.
  The keyboard asks for Full Access so it can ask the v2t app to record and store learned counts; it sends
  nothing anywhere.
- **Cleanup** with Apple Intelligence runs on the device too.
- **History** is kept on the device until you delete it, in the app or by deleting the app.
- **Your dictionary and the words you keep on the keyboard** are kept on the device and, unless you
  turn off **Sync with iCloud** on the Dictionary screen, copied to your other iPhones and iPads
  through your private iCloud database. Only your iCloud account can open that database, v2t's
  maintainer cannot see it, and it counts toward your iCloud storage. The words are encrypted on
  the device before they go; with Advanced Data Protection on, only your devices hold the keys.
  Nothing else goes to iCloud: never audio.
- **Model downloads** are the only other time v2t itself uses the network. When you tap Download, for speech or for
  **Faster cleanup**, the app fetches the model's files from [Hugging Face](https://huggingface.co/privacy), which, like any
  website, sees your device's IP address. v2t sends nothing else with the request.

TestFlight builds also share crash reports and feedback with the maintainer when you choose to
send them through TestFlight; Apple's [TestFlight terms](https://www.apple.com/legal/internet-services/itunes/testflight/)
cover that.

## On the Mac

Speech is transcribed on your Mac. The Mac app uses the network to download models from Hugging
Face when it first needs them, to ask PyPI whether a newer version exists, and to install or update itself from
PyPI and GitHub (and [uv](https://docs.astral.sh/uv/), which runs it, from astral.sh the first time).
**Start with a phrase**, off until you turn it on, keeps the microphone open to listen for the phrase; that
listening happens on your Mac too, and nothing it hears before the phrase is kept. Cleanup with Ollama
uses the Ollama server on your own Mac by default; if you set `ollama.url` to another machine, v2t
sends the transcript and your dictionary's terms to that server for cleanup.

The menu app (Homebrew, the installer or the `.dmg`) keeps your dictionary (`dictionary.txt`) the
same as the iPhone and iPad app's, through your own private iCloud database, with each entry's words in
fields CloudKit encrypts on your Mac before they leave it. Only you can read that database, and it counts
toward your iCloud storage. It is on unless you turn off **Dictionary → Sync with iCloud** in the menu.
Audio, transcripts, history and settings never sync.

## Contact

Questions about privacy go to a [GitHub issue](https://github.com/lucharo/voice2text/issues) or to
the maintainer, Luis Chaves Rodriguez, through [luischav.es](https://luischav.es).
