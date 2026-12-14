# Apple's Foundation Model as a Mac cleanup (#129)

Times Apple's on-device model on the Mac's cleanup inputs, the way the iPhone app runs it, and writes rows the
iPhone bench's scorers read. It needs a Mac with Apple Intelligence on (macOS 26 or later); elsewhere it stops at once
and says why.

```sh
mkdir -p ~/.v2t/eval/phone-jobs/mac-afm
swift run --package-path utils/mac_afm -c release mac-afm \
  <inputs.jsonl> <prompt.json> ~/.v2t/eval/phone-jobs/mac-afm/mac-afm.afm.jsonl
```

- inputs: the iPhone bench's cleanup inputs (one `{"id": "<set>/<clip>", "chunks": [...]}` per line), e.g. the 600
  transcripts in `~/.v2t/eval/phone-q08/q08-inputs.jsonl`.
- prompt: a prompt file as the iPhone bench reads it (`instructions`, `frame` with `{text}`, `cap`, `min_cap`,
  `chunk_words`), e.g. `~/.v2t/eval/phone-q08/prompts/afm-today.json`, the prompt the iPhone app ships.
- A stopped run resumes: items already in the output file are skipped.

Then score it beside the MLX models, on the Mac that holds the references:

```sh
.venv/bin/python utils/phone_bench/phone_to_bench.py mac-afm afm mac-apple-fm
```
