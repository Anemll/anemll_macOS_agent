# Whisper on Core AI · AGY review

This is the CC branch of macOS Agent. The goal is local English speech recognition without Apple Speech, a Python runtime, LiteRT or network inference. Native Forge Gemma interprets the transcript. An optional Qwen advisor receives eligible text and names only. A successful transcription alone grants no authority to operate the desktop.

## Status

Build 26 runs a local Swift and Accelerate frontend and two Core AI Whisper small.en graphs. The host streams partial results while listening. Only the final decode can initiate an action. The encoder requests the Neural Engine and the decoder requests the GPU. Physical placement has not been independently verified.

## Reproduce the export

The source is the standard [ggml-small.en.bin](https://huggingface.co/ggerganov/whisper.cpp/blob/main/ggml-small.en.bin) checkpoint. The file is 487,614,201 bytes. Its published SHA-1 identifier is `db8a495a91d927739e50b3fc1cc4c6b8f6c2d022`. The converter also verifies the original layout, dimensions and vocabulary. The generated files and model weights stay out of Git.

From the repository root, use the existing Apple conversion environment with Python 3.13, PyTorch 2.11, coreai-torch 0.4.2, coreai-opt 0.2.1 and coreai-core 1.0.0b2. Use a fresh output directory when exporting again.

```sh
mkdir -p build/cc24
curl -fL 'https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small.en.bin' \
  -o build/cc24/ggml-small.en.bin
../anemll-forge/coreai/.venv/bin/python -Bu Tests/export_whisper.py \
  build/cc24/ggml-small.en.bin build/cc24/whisper-coreai
```

The exporter reads the FP16 weights directly, including the original learned position tables and mel filterbank. It reconstructs all 12 encoder and 12 decoder layers in PyTorch. Core AI PyTorch Extensions lower both inference functions. The exported assets are `encode.aimodel` (195 MiB), `decode.aimodel` (266 MiB), `mel.bin` and `vocabulary.json`. Python is used for conversion and offline checks only. See [Apple Core AI](https://developer.apple.com/documentation/coreai/).

## Inference contract

| Stage | Input | Output | Execution |
|---|---|---|---|
| Acoustic features | Mono 16 kHz signed PCM16, up to 24 s | FP16 [1,80,3000] | Swift and Accelerate, fixed 30 s right padding |
| Encoder | 80-channel log mel | FP16 cross K/V [24,1500,768] | Core AI once per clip, including all decoder cross projections |
| Decoder | Int32 token and position [1,1], cross K/V, FP16 history [24,127,768], FP16 mask [1,1,1,128] | FP16 logits [1,1,51864] and K/V delta [24,1,768] | Core AI per token |
| Sampling | English special tokens, byte vocabulary, logits | Transcript or rejection | Swift, local selection and loop limits |

The optional batched prefill evaluates up to 33 prefix positions with shared decoder weights. The first 127 keys are cached history. At position p, unmask history [0,p) and the current key at slot 127. Copy the returned delta to history slot p only for p < 127. Clear history for each utterance. Bind the same IOSurface for the encoder output and the decoder cross input. Cross attention depends on the current clip.

English small.en starts with 50257 and 50362. A bounded optional history of technical terms starts with 50360. Compute the no-speech probability for 50361 at the start-of-transcript step, before suppressing control tokens. Permit 50256 as end of transcript only after actual text. Never submit partial text when the token limit is reached.

## Baseline and review questions

The isolated reference worker used whisper.cpp v1.7.6 (commit `a8d002cfd879315632a579e73f0148d06959de36`), Metal and Accelerate. [The replay](Tests/check-whisper.py) uses two synthetic voices with identical input for both hint settings. Matching ignores punctuation and case. “Three” and “3” count as different transcriptions. The old Apple and Gemma audio figures come from [the earlier speech replay](docs/CC-build21.md).

| Engine | Technical phrases | Other commands | Median warm time per clip |
|---|---:|---:|---:|
| Apple with hints, earlier run | 10/14 | — | — |
| Gemma via LiteRT, earlier run | 5/14 | — | — |
| Core AI without hints | 6/14 | 15/18 | 92.5 ms |
| Core AI with batched hints | 13/14 | 15/18 | 96.5 ms |
| whisper.cpp without hints | 6/14 | 15/18 | 256 ms |
| whisper.cpp with hints | 13/14 | 15/18 | 244 ms |

The Swift frontend matched torch.stft to within 0.000977 on 32 synthetic clips plus silence, edge impulses, very short clips and 24-second noise. The supplied screen recording has no audio track. These numbers do not establish accuracy for the speaker.

AGY can review the following independently.

1. Compare the encoder, first token and cached decoder steps against the original weights. Check normalization, attention scale, position and mask handling before investigating differences in later text.
2. Verify no previous utterance, dictated draft or stale screen name can influence the next action. Check mute, cancellation, clipped audio and silence. Require fresh target verification outside the model.
3. Separate model load, audio preprocessing, encoder, hint prefill, decode and endpoint wait. The framework choice alone does not establish Neural Engine placement. See the [offloading review](docs/CC-whisper-offloading.md).
4. Check that recognition succeeds using microphone access alone. Do not test on raw user audio without permission.
