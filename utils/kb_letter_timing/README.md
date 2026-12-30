# How long after a finger lifts does the letter appear?

Compare Apple and v2t in the same iPhone text view. XCTest presses each key and a numbered spot on a separate pad together for 60 ms, with 250 ms or more between letters. The pad timestamps the lift. The host timestamps the edit and records iOS’s estimate of the first frame after it commits. It counts host updates, not physical screen refreshes.

From this folder:

1. On the build Mac, run `./build.sh` with XcodeGen and `build-slot`. Try `LetterTimingTests/LetterTimingTests/testTwoFingers` first on a Simulator with Apple’s English keyboard visible. It needs both pad timestamps and a presented edit from one press.
2. Copy `build/device/Build/Products` to the same relative location on the signing Mac. Run `python3 sign.py "$PROFILE"` with a wildcard development profile.
3. With Apple’s English keyboard and v2t already enabled, unlock the phone and run `./run.sh "$UDID" "$LABEL"` with a new label. Use one Low Power Mode setting per run. If iOS changes the keyboard during a block, the test drops those letters and types the block again. The script collects `timing.jsonl` and `report.txt` under `.v2t/eval/letter-timing` in your home directory and removes both test apps.

The first two blocks delay insertion by 30 ms. Each must move by 30 ms, give or take less than one frame, because a letter only shows on a whole frame. Five fresh fields alternate Apple and v2t. The first and last Apple medians must agree within one frame (at the screen’s top rate, or 60 Hz in Low Power Mode). The report compares each position with the surrounding Apple blocks and bootstraps positions, not devices. Read a difference smaller than one frame as no difference.

Synthetic taps skip glass and iOS work before the touch timestamp. The test assumes simultaneous delivery across keyboard and host; it cannot prove it. The frame is an estimate, not a camera observation. If iOS routes both touches to one window, stop: XCTest dispatch time is not a lift timestamp. Filming finger and screen together at 240 fps would give about ±4.2 ms of sampling error, before any rolling-shutter error.
