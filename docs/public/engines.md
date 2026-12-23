---
title: Speech engines and hardware
description: "Which speech model, framework and chip v2t uses on each device, what makes it quick, and what other platforms would need."
---

# Speech engines and hardware

v2t aims to be a cross-platform speech-to-text engine that runs really small models, tuned for whatever hardware you have. Think [llama.cpp](https://github.com/ggml-org/llama.cpp), but for voice. The Mac comes first, to get that one really right.

## What runs where { #what-runs-where }

<div class="tight-table" markdown="1">

| Device | Speech model | Framework | Chip |
| --- | --- | --- | --- |
| **Mac, today** | Parakeet v3 | Core ML | Neural Engine |
| **Mac, coming** | Parakeet v3 stays the default | Core ML | Neural Engine |
| **iPhone and iPad, today** | Cohere Transcribe 2 Nano, or Parakeet v3 on older iPhones | Core ML, through FluidAudio | Neural Engine |
| **Linux and Windows, not started** | Not chosen | transcribe.cpp is the candidate | GPU or CPU |

</div>

The **Neural Engine** is the part of Apple's chips built to run models. The **GPU** is the graphics chip.

"Coming" is a new Mac engine written in Swift. None of it ships yet: today's app runs the Python engine, and will until the Swift one has proved itself in everyday dictation.

??? note "What changes with the Swift engine"

    - **Speech models:** Parakeet v3, Qwen3-ASR 1.7B, Bark 3.0 Pro and Cohere Transcribe 2 Nano, which is new on the Mac.
    - **Left behind:** Whisper turbo, Parakeet Unified and the MLX build of Parakeet v3. If your settings name one of them, v2t will use the default and tell you.
    - **macOS:** it will need macOS 14. Today's app runs on macOS 13.
    - **Install:** no Python. That is the main gain. In a test on an M1 Max, Swift wrote the same words as Python on all 540 clips (one had different punctuation), started 0.3 s sooner and transcribed no faster in any way you would notice ([#370](https://github.com/lucharo/voice2text/issues/370)).

## Which speech model to pick { #speech-engines }

| Model | Where | Pick it when |
| --- | --- | --- |
| **Parakeet v3** | Mac default, older iPhones | You want the shortest wait, in any of 25 European languages |
| **Qwen3-ASR 1.7B** | Mac | Fewer mistakes matter more to you than a wait about four times as long |
| **Bark 3.0 Pro** | Mac | You dictate only in English, often in noise |
| **Cohere Transcribe 2 Nano** | iPhone default, coming to the Mac | Your iPhone can run Apple Intelligence |
| **Nemotron Unified** | iPhone | You want the text up to 0.2 s sooner than Cohere Nano, for a few more mistakes |

[Benchmarks](benchmarks.md#landscape) has the measurements, and [Configuration](reference/config.md#transcription-backends) lists every Mac model and how to switch.

## The frameworks { #frameworks }

A framework is the software that runs a model on a chip.

- **[Core ML](https://developer.apple.com/documentation/coreml)** is Apple's, for its own devices. It can use the CPU, the GPU and the Neural Engine. v2t uses it for speech.
- **[MLX](https://github.com/ml-explore/mlx)** is Apple's open-source library for machine learning. It uses the GPU and the CPU, not the Neural Engine. On the Mac, v2t uses it for cleanup and for optional speech models such as Qwen3-ASR.
- **[FluidAudio](https://github.com/FluidInference/FluidAudio)** is an open-source Swift library that runs speech models through Core ML. The iPhone app uses it. The Mac app uses its makers' Core ML copy of Parakeet v3.
- **[ggml](https://github.com/ggml-org/ggml)** is the library under llama.cpp, and runs on most computers. [transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) runs speech models on it. v2t uses neither today.

## Neural Engine or GPU? { #neural-engine-or-gpu }

Both, because the two jobs go opposite ways. Speech is quicker on the Neural Engine. Cleanup, the optional tidying of the text, is several times quicker on the GPU.

<figure markdown>
  ![Two bar charts of the median time on an M4 Pro. Speech: 54 ms on the Neural Engine, 91 ms on the GPU. Cleanup: 776 ms on the Neural Engine, 112 ms on the GPU.](images/chips-light.svg){ .for-light width="504" }
  ![Two bar charts of the median time on an M4 Pro. Speech: 54 ms on the Neural Engine, 91 ms on the GPU. Cleanup: 776 ms on the Neural Engine, 112 ms on the GPU.](images/chips-dark.svg){ .for-dark width="504" }
  <figcaption>Median time on an M4 Pro; shorter is better. The two charts are separate tests, each with its own scale.</figcaption>
</figure>

So on a Mac, speech runs on the Neural Engine, which leaves the GPU free for cleanup and your other apps. On an iPhone, iOS gives an app in the background no GPU, so **Faster cleanup** runs [on the Neural Engine](faq.md#cleanup-on-the-neural-engine).

??? note "How this was measured"

    - **Speech:** Parakeet v3 on 450 clips, October 2026: Core ML on the Neural Engine against MLX at 8 bits on the GPU. The Neural Engine was quicker on every clip ([#56](https://github.com/lucharo/voice2text/pull/56)). This was before the shorter windows below.
    - **Cleanup:** Qwen2.5 0.5B at 4 bits on 30 transcripts, December 2026, with the same prompt and with drafting off on both chips ([#92](https://github.com/lucharo/voice2text/issues/92#issuecomment-7681405468)).
    - **The framework changes with the chip**, because MLX cannot use the Neural Engine. Inside Core ML alone the answer is the same. The main part of the speech model took 27 ms on the Neural Engine and 278 ms on the GPU. Cleanup, with a longer prompt, took 1,218 ms on the Neural Engine and 846 ms on the GPU.
    - **Why cleanup is slow there:** it writes its answer one small piece of a word at a time. Each piece took 26 to 43 ms through Core ML and about 4 ms through MLX.
    - **Memory:** speech peaked at 0.34 GB through Core ML against 2.6 GB through MLX. macOS does not count what the Neural Engine itself holds.
    - **Battery:** not measured.

## What makes it quick { #what-makes-it-quick }

- **Transcribing while you speak.** v2t cuts the recording at quiet moments, so only the last piece is left when you let go. One ten-minute dictation took 0.19 s instead of 9 s (M4 Pro).
- **Shorter windows.** Parakeet reads a fixed 15 s of sound, however little you said. On macOS 15 and later v2t adds 5 s and 8 s windows. Dictations up to 3 s went from 36 to 18 ms, with the same words (M4 Pro).
- **Drafting.** Cleanup mostly repeats what you said, so v2t guesses the next words from your dictation and the model checks several at once. That took cleanup from 195 to 89 ms (M4 Pro).
- **Your dictionary inside the speech model.** Parakeet on the Mac writes a dictionary word where it fits the sound nearly as well as its own guess. This one buys accuracy, not speed. On 91 of the maintainer's dictations, 88% of dictionary words came out right in the pasted text, up from 76%, for 2 ms more a clip (M1 Max). "Right" means as Wispr Flow, another dictation app, wrote them.

??? note "Two smaller gains"

    - **8-bit weights.** Weights are the numbers a model has learned. Storing Bark 3.0 Pro's in 8 bits instead of 16 halved its size and took its wait from 187 to 108 ms, with as many mistakes as before (M1 Pro).
    - **Weights kept in memory.** macOS squeezes memory that sits unused, so v2t brings the cleanup model back while you speak. After 20 idle minutes the first cleanup took 0.36 s instead of 0.49 s (Mac not recorded).

??? note "What we tried and dropped"

    - **4-bit speech weights.** Parakeet v3 on MLX took 479 MB of memory instead of 867 MB, but got 0.3 to 0.5 more words in a hundred wrong and was no quicker (M4 Pro).
    - **Cleanup on the Mac's Neural Engine.** Even with every trick we found, it took about 7 times as long as MLX without drafting, and 12 times as long as MLX with it (M4 Pro, [#92](https://github.com/lucharo/voice2text/issues/92#issuecomment-7681405468)).
    - **Removing noise first.** It never helped, and made loud places worse ([Benchmarks](benchmarks.md#in-noise)).

## Other platforms { #other-platforms }

Linux and Windows are not started, but the Swift engine is built to keep them possible.

- **Shared:** cutting recordings, the dictionary, the cleanup rules, your settings and history live in [shared packages](https://github.com/lucharo/voice2text/tree/main/engine) that need nothing only Apple has, and are tested on Linux.
- **Needed for each system:** its own way to run the speech model, record, listen for the hotkey, paste and show a menu.

transcribe.cpp is the candidate for running the speech model. Its makers list Parakeet v3 and Cohere Transcribe 2 Nano. On Linux it runs on NVIDIA (CUDA) and AMD (ROCm) graphics cards. On Linux and Windows it runs on others through Vulkan, and on the CPU. We have not measured it.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-23 · verified against code._
