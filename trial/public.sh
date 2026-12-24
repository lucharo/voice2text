# the app everyone gets, built as release.yml builds it (its runner, its default Xcode) but signed by nobody
set -eo pipefail; sw_vers | tr '\n' ' ' | sed 's/^/SAY /'; echo; echo "SAY $(uname -m) $(xcode-select -p) $(xcrun swiftc --version 2>&1 | head -1)"
uv sync -q --frozen; app=$RUNNER_TEMP/public/Voice2Text.app
uv run v2t menubar build $app --identity -
plist=$app/Contents/Info.plist; b=/usr/libexec/PlistBuddy
echo "SAY public app $($b -c 'Print :CFBundleShortVersionString' $plist), $(lipo -archs $app/Contents/MacOS/Voice2Text), macOS $($b -c 'Print :LSMinimumSystemVersion' $plist)+, holds: $(ls $app/Contents/MacOS | tr '\n' ' ')"
for k in V2THome V2TPythonExecutable V2TConfig; do ! $b -c "Print :$k" $plist > /dev/null 2>&1 || { echo "FAIL bakes $k"; exit 1; }; done
[ ! -e $app/Contents/MacOS/v2t ] || { echo "FAIL the public app holds the Swift engine"; exit 1; }
uv build -q; uvx -q twine check dist/* | sed 's/^/SAY /'
