# cohere-metal

Vendored from the [original cohere-metal project](https://github.com/BradleyFarquharson/cohere-metal) at `3c0ff7c` (MIT); Cohere's model weights are licensed under Apache 2.0.

Run `swift test --package-path NanoEngine/GoldenTests` from the repository root to compare raw transcript bytes with the frozen benchmark receipts. The test reads weights from `~/.cache/cohere-metal/nano/` and uses `YAPLAB_ROOT` (default `~/dev/AI/yaplab`) for receipts, audio, and tokenizer assets. It skips if those inputs are not installed. The upstream benchmark and export scripts referenced below stay in the original project.

[Cohere Transcribe 2.0 Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) running on your Mac's GPU, on hand-written Metal kernels. There's no PyTorch, Core ML or MLX at runtime. It's Swift, about 1,000 lines of Metal, and one weights file.

On an M5 Pro it transcribes LibriSpeech test-clean at **397x real time** with a **1.77% word error rate**. That's the same accuracy as Cohere's own PyTorch code, and **5.9x faster**. A typical 6-second sentence comes back in about **15 ms**.

This is an unofficial port and isn't affiliated with Cohere. Cohere Labs made the model and released it under Apache 2.0.

## Results

LibriSpeech test-clean: 2,620 clips, 5.4 hours of read English speech. Measured on a MacBook Pro (M5 Pro, 24 GB, macOS 27.2) that was also running other apps. Each clip is timed from samples in memory to finished text, one clip at a time, with no batching.

| Engine | WER | Speed (RTFx) | Per clip (median) | Per clip (p95) |
|---|---|---|---|---|
| **cohere-metal** (this repo, 4-bit decoder) | **1.77%** | **397x** | **16.1 ms** | **34.0 ms** |
| cohere-metal, 8-bit decoder | 1.77% | 351x | 18.1 ms | 40.2 ms |
| Cohere's PyTorch code (transformers on the GPU via MPS, bf16) | 1.78% | 67x | 92.3 ms | 232 ms |
| Parakeet TDT 0.6B v2 (FluidAudio's Core ML port, CPU + Neural Engine) | 2.00% | 165x | 41.7 ms | 69.0 ms |

Clean mode, which drops fillers and false starts, scores 1.82% on Metal and 1.83% on PyTorch, at 399x and 62x real time.

The Metal engine and Cohere's code wrote word-for-word the same text on 2,465 of the 2,620 clips (94%). The other 155 differ. The two use different number formats (fp16 and 4-bit here, bf16 there), and on a close call between two words that can tip the choice either way.

Parakeet's model card reports 1.69% on this set, using NVIDIA's own code and normalizer. The 2.00% here comes from FluidAudio's Core ML port, scored with the same normalizer as every other row. A repeat run of Metal and Parakeet landed within 3% of these speeds.

- **WER**: word error rate, where lower is better. References and transcripts both go through Whisper's English normalizer, the one the Open ASR Leaderboard uses, here without its British-to-American spelling map.
- **RTFx**: seconds of audio transcribed per second of compute, where higher is better.
- **Per clip**: the median and 95th-percentile time for one clip. The median clip is 5.8 s long, and the longest is 35 s (59 ms with `cohere-metal bench`).
- **Versions**: transformers 5.27.0.dev0, torch 2.15.0, FluidAudio 0.17.7.

The 4-bit decoder scores exactly the same as the 8-bit one, and runs 13% faster.

Run `bench/librispeech.sh --pytorch` to reproduce all of this on your own Mac.

## Quick start

You need macOS 26 or later on Apple Silicon, and Xcode 26 or later (it was built and tested with Xcode 27.1 and Swift 6.4). The one-time export also needs Python (tested with 3.12).

```bash
git clone https://github.com/BradleyFarquharson/cohere-metal && cd cohere-metal

# 1. Export the model once (downloads about 0.9 GB from Hugging Face and writes 845 MB to ~/.cache/cohere-metal/nano)
python3 -m venv .venv && .venv/bin/pip install -r tools/requirements.txt
.venv/bin/python tools/export.py

# 2. Build and transcribe
swift build -c release
.build/release/cohere-metal transcribe recording.m4a
```

The CLI reads anything macOS can decode, including wav, m4a, mp3, flac and aiff. Recordings longer than 35 s are split at their quietest points, the same way Cohere's own code does it. Use `--verbatim` to keep fillers and false starts, and `--timing` to see where the time goes.

The first run after a build takes a few seconds longer while macOS compiles the kernels for your GPU. After that, loading takes well under a second.

## Use it from Swift

```swift
// Package.swift
.package(url: "https://github.com/BradleyFarquharson/cohere-metal", branch: "main")
// target dependency: .product(name: "CohereMetal", package: "cohere-metal")

import CohereMetal

let engine = try Engine()                                   // loads ~/.cache/cohere-metal/nano
let (text, timing) = try engine.transcribe(samples)         // 16 kHz mono Float samples in [-1, 1)
let (raw, _) = try engine.transcribe(samples, mode: .verbatim)
```

An `Engine` handles one transcription at a time. Make one when your app starts and keep it.

## How it gets its speed

The model has two halves: an encoder that reads the whole clip at once, and a decoder that writes the text one token at a time.

- **Features on the GPU.** The mel spectrogram is computed by a kernel, so audio goes to the GPU once and stays there.
- **Encoder on the matrix units.** Multiplies across the whole sequence use Metal 4 tensor ops, which run on the GPU's matrix hardware. The bias, activation and residual add are done on the result while it is still in registers, so nothing makes an extra trip through memory. The encoder stays in fp16.
- **Decoder at 4 bits.** Generating each token means reading every decoder weight, so the decoder is limited by memory bandwidth. Its matrices are re-packed to 4-bit groups when the model loads, which reads 37% fewer bytes per token than int8 at the same accuracy. The matrix-vector kernels keep many loads in flight.
- **The CPU never holds up the GPU.** Decoder steps are queued well ahead. The next token is chosen on the GPU, and the position and end-of-text flag live there too. The CPU only checks between batches of steps whether the text has ended.
- **No copies.** The weights file is memory-mapped straight into one GPU buffer.
- **Exact folds at export.** BatchNorm folds into the convolution before it. Q, K and V become one matrix. The cross-attention keys and values absorb the encoder-to-decoder projection. Each of these is exact up to rounding.

`cohere-metal profile <audio>` shows GPU time per kernel.

### Latency after idle

Apple GPUs lower their clocks after a few seconds of idle. The first clip after a pause can take 47 to 180 ms instead of 15 ms (`cohere-metal idlebench`). For dictation, transcribe one second of silence every 200 ms while the person is speaking. That keeps the clocks up, so the real transcription is fast when they stop talking (19 to 24 ms in the same test).

## Checking it's the same model

`tools/reference.py check <wav>` runs a plain fp32 PyTorch forward pass over the exported weights and compares its tokens with Cohere's own implementation. The LibriSpeech table above compares the finished engine with Cohere's code on 2,620 clips.

## Limits

- **English only.** The export builds English prompts. The model supports 14 languages, but the others are untested here.
- **No word timestamps.** The model can produce them, but this engine leaves those heads out.
- **No streaming.** It transcribes whole clips. At these speeds you can re-run on the growing clip if you want live text.
- **Tested on one Mac**, an M5 Pro. Other Apple Silicon chips that run macOS 26 should work, but the kernel tile sizes were tuned on this one.

## Layout

```
Sources/CohereMetal/    the engine: Engine.swift (the passes), ShaderSource/Kernels.metal (every GPU kernel), Model.swift (weights)
Sources/cohere-metal/   the CLI
tools/export.py         Hugging Face model -> weights.bin + index.json + vocab.json
tools/reference.py      fp32 PyTorch reference over the exported weights
bench/                  LibriSpeech download, runners and scoring
```

## License

The code is under the MIT License. The model weights are Cohere's, under Apache 2.0. See the [model card](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano).
