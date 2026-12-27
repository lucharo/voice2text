# Wake phrase benchmark

How often a wake phrase starts dictation by mistake, and how often it is missed, measured on this Mac with nothing
uploaded (`measure.py`; its docstring has the method). The 0.9.1 detector ([`v2t/wake.py`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/wake.py)) is the
`--detector vad-asr --vad energy` arm.

## Data

Everything goes in one folder, `DATA` (`~/.v2t/eval/wake-word/data` by default), downloaded from these sources
(huggingface.co is not needed):

| What | Where | Into `DATA/` |
| --- | --- | --- |
| Keyword spotter (the `kws` arm), Apache-2.0 | `https://github.com/k2-fsa/sherpa-onnx/releases/download/kws-models/sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01.tar.bz2` | `sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01/` (untar) |
| Silero VAD (the `--vad silero` arm), MIT | `https://github.com/snakers4/silero-vad/raw/master/src/silero_vad/data/silero_vad.onnx` | `silero_vad.onnx` |
| Room noise: DEMAND office, living room, kitchen, café (16 kHz), CC BY 4.0 | `https://zenodo.org/records/1227121/files/{OOFFICE,DLIVING,DKITCHEN,PCAFETER}_16k.zip` | `demand/<ENV>/ch01.wav` (unzip) |
| Read speech: LibriSpeech test-clean and test-other, CC BY 4.0 | `https://www.openslr.org/resources/12/{test-clean,test-other}.tar.gz` | `LibriSpeech/` (untar) |

The spoken phrases come from the Mac's own English `say` voices (the natural ones only) and are cached in
`DATA/../said/`. The last dictations v2t kept (`~/.v2t/run/recordings`) are read in place as the hardest negatives.

## Run

```sh
# the keyword spotter
uv run --no-config --index-url https://pypi.org/simple utils/wake_word/measure.py --detector kws --threshold 0.15 \
  --data ~/.v2t/eval/wake-word/data --out ~/.v2t/eval/wake-word/results
# the engine's detector: a voice finder, then v2t's own speech model (needs the repo's project)
uv run --no-config --index-url https://pypi.org/simple --with 'sherpa-onnx==1.12.*' --with sentencepiece \
  --with soundfile python utils/wake_word/measure.py --detector vad-asr --vad energy \
  --data ~/.v2t/eval/wake-word/data --out ~/.v2t/eval/wake-word/results
```

Each run writes one JSON: misses per 100 tries by word and noise level (exact match, and close match marked `~`),
false starts per hour by kind of audio for each, CPU per audio hour, and how long after the phrase it fired.
Results stay under `~/.v2t/eval` and never enter the repository.
