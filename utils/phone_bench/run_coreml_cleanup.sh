#!/bin/bash
# The iPhone part of #343 in one command: Apple's model against the Core ML cleanup model with #92's levers.
#   ./run_coreml_cleanup.sh <jobs dir> <models dir> <results dir> [main|levers|background ...]
# <jobs dir> comes from tools/coreml_cleanup_job.py; <models dir> holds the converted model folders the jobs
# name; results go to <results dir>/<job>. With no stage names it runs all three, in that order: about an hour.
# Plug the phone in, unlock it, leave the bench app on screen (no Guided Access: the background stage
# switches apps itself), Low Power Mode off. Env: V2T_PHONE (UDID; default iPhone L), BUILD=0 to install the
# app already built, BACKUP=0 when a fresh copy of v2t's container already exists, PY and SCORE_PY.
set -euo pipefail
cd "$(dirname "$0")"
JOBS=$(cd "${1:?jobs dir}" && pwd); MODELS=$(cd "${2:?models dir}" && pwd); OUT=${3:?results dir}
shift 3
STAGES=${*:-main levers background}
UDID=${V2T_PHONE:-00008140-0005691E2E63001C}
BUNDLE=es.luischav.v2t.phonebench
PY=${PY:-python3}                  # push and sync need only the standard library
SCORE_PY=${SCORE_PY:-uv run python}  # the scorer imports v2t
mkdir -p "$OUT"
say() { echo "== $(date +%H:%M:%S) $*"; }

# phone_common.reach takes the hardware UDID or the CoreDevice identifier and opens a tunnel over whichever link works
how=$($PY -c 'import sys; sys.path.insert(0, "."); import phone_common as pc; print(pc.reach(sys.argv[1]) or "")' "$UDID")
[ -n "$how" ] || { echo "iPhone $UDID does not answer (plugged in and unlocked? xcrun devicectl list devices)" >&2; exit 1; }
say "iPhone $UDID answers over $how"

# A fresh copy of v2t's own container first. Nothing here installs over v2t (the bench is a separate app),
# but a copy costs a minute and is the only way back if something does go wrong.
backup="$OUT/v2t-container-$(date +%Y%m%dT%H%M%S)"
if [ "${BACKUP:-1}" = 0 ]; then
  say "skipping the copy of v2t's container (BACKUP=0)"
elif xcrun devicectl device copy from --device "$UDID" --domain-type appDataContainer --domain-identifier es.luischav.v2t \
  --source / --destination "$backup" --quiet 2> "$OUT/backup.err"; then
  say "copied v2t's container to $backup ($(du -sh "$backup" | cut -f1))"
else
  say "could not copy v2t's container (an App Store build is not readable): see $OUT/backup.err; the bench never touches v2t"
fi

if [ "${BUILD:-1}" = 1 ]; then
  say "building the bench app"
  ~/.local/bin/build-slot ./setup.sh build
fi

for stage in $STAGES; do
  job="$JOBS/$stage/job.json"
  name=$($PY -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "$job")
  res="$OUT/$name"
  install=$([ "$stage" = "${STAGES%% *}" ] && echo "" || echo --no-install)  # install once, before the first job
  say "$stage: pushing $name"
  $PY phone_push.py "$job" --device "$UDID" --models "$MODELS" $install
  if [ "$stage" = background ]; then
    # Wait for the model to load and the first rows, then, while at least 5 dictations remain, send the bench to
    # the background for 4 minutes (Settings comes to the front) and bring it back to finish.
    total=$($PY -c 'import sys,json; from pathlib import Path; sys.path.insert(0,"."); import phone_common as pc; p=Path(sys.argv[1]); print(pc.item_count(json.loads(p.read_text()), job_path=p) or 0)' "$job")
    n=0; ended=0
    for _ in $(seq 40); do
      $PY phone_sync.py "$job" --device "$UDID" --out "$res" > /dev/null 2>&1 || true
      n=$(grep -c '"event":"clean"' "$res/$name.coreml.jsonl" 2> /dev/null || true); n=${n:-0}
      # ended or stopped in the latest launch only: the log keeps earlier launches' rows
      ended=$($PY -c 'import json,sys; rows=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]; s=max((i for i,r in enumerate(rows) if r.get("event")=="start"), default=-1); print(int(s >= 0 and any(r.get("event") in ("end","stopped") for r in rows[s:])))' "$res/$name.log.jsonl" 2> /dev/null || echo 0)
      [ "$ended" = 1 ] || [ "$n" -ge 3 ] && break
      sleep 30
    done
    if [ "$ended" = 1 ] || [ $((total - n)) -lt 5 ]; then
      say "background: skipped, $n of $total dictations already done (job ended: $ended), nothing left to run in the background"
    else
      say "background: opening Settings for 4 minutes ($n of $total done)"
      xcrun devicectl device process launch --device "$UDID" com.apple.Preferences > /dev/null
      sleep 240
      say "background: bringing the bench back"
      xcrun devicectl device process launch --device "$UDID" "$BUNDLE" > /dev/null
    fi
  fi
  $PY phone_sync.py "$job" --device "$UDID" --out "$res" --watch 60 --relaunch-after 10
done

say "scoring"
$SCORE_PY tools/score_cleanup_job.py --jobs "$JOBS" --results "$OUT"
