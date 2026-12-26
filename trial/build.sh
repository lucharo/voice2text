# the app and the PyPI package of this checkout as 0.10.0, whose updates come from a server on this Mac. Signed ad hoc, which the
# update takes only here.
set -eo pipefail; out=$RUNNER_TEMP/out; mkdir -p $out; base=http://127.0.0.1:8099
sed -i '' 's/^version = .*/version = "0.10.0"/' pyproject.toml
u=engine/Sources/V2TCommands/Updates.swift
sed -i '' "s|https://github.com/lucharo/voice2text/releases/download|$base/download|; s|https://api.github.com/repos/lucharo/voice2text/releases/latest|$base/latest.json|; s|anchor apple generic and certificate leaf\[subject.OU\] = \"7V3HZUL435\" and ||" $u
git diff --stat; grep -c "$base" $u; grep '=identifier' $u
python3 scripts/build_app.py app $RUNNER_TEMP/new/Voice2Text.app --identity - > $out/build.log 2>&1 || { grep -E "error|Error" $out/build.log | head -30; tail -5 $out/build.log; exit 1; }
app=$RUNNER_TEMP/new/Voice2Text.app; codesign --verify --deep --strict $app
python3 scripts/build_app.py wheel $app $out; uvx twine check --strict $out/*.whl | sed 's/^/SAY twine: /'
ditto -c -k --keepParent $app $out/Voice2Text-0.10.0.zip; ls -l $out | sed 's/^/SAY /'
echo "SAY app: $(du -sm $app | cut -f1) MB, v2t --version in it: $($app/Contents/MacOS/v2t --version)"
