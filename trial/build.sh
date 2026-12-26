# the Swift engine and the app that holds it, both from this checkout, ready to be signed on the MacBook
set -eo pipefail; out=$RUNNER_TEMP/out; mkdir -p $out
(cd engine/mlx && xcodebuild build -scheme v2t -configuration Release -destination platform=macOS -derivedDataPath .build/xcode -skipMacroValidation -quiet > $out/engine-build.log 2>&1) || { grep error: $out/engine-build.log | head -30; exit 1; }
rel=engine/mlx/.build/xcode/Build/Products/Release; prog=$RUNNER_TEMP/prog; mkdir -p $prog
cp -R $rel/v2t $rel/*.bundle $prog/; cp -R v2t/skills $prog/skills
uv run --frozen --python 3.13 v2t menubar build $RUNNER_TEMP/new/Voice2Text.app --identity - --engine $prog
codesign --verify --deep --strict $RUNNER_TEMP/new/Voice2Text.app; echo "SAY new app signed right $?"
COPYFILE_DISABLE=1 tar -C $RUNNER_TEMP/new -czf $out/app.tgz Voice2Text.app; shasum -a 256 $out/app.tgz | sed 's/^/SAY /'
