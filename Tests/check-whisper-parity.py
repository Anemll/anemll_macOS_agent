"""Compare the native worker's cached Core AI steps with dense FP32 PyTorch.

Run from the repo root after Tests/check-whisper.py has generated the synthetic WAVs.
../coreai-models/.venv/bin/python -Bu Tests/check-whisper-parity.py build/cc24/whisper-batch
Use --sequential-only for older model assets without the batched prefill entry point.
The Swift test uses the same private bindings, mask and cache writes as the worker.
The reference imports no exporter code and recomputes all token positions together.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import wave

import numpy as np
import torch
from torch.nn import functional as F


CASES = ("speech", "hinted", "edge", "noise", "silence", "boundary")


def capture(root, assets, sequential_only):
    root.mkdir(parents=True, exist_ok=True)
    worker = Path("Gemma/WhisperWorker.swift").read_text()
    src, separator, _ = worker.partition("@main struct WhisperWorker")
    if not separator:
        raise RuntimeError("Check worker entry point")
    (root / "Probe.swift").write_text(src + Path("Tests/WhisperParity.swift").read_text())
    forge = Path(os.environ.get("ANEMLL_FORGE_ROOT", "../anemll-forge-gemma-e2b"))
    subprocess.run(["xcrun", "swiftc", "-swift-version", "5", "-O", "-parse-as-library",
                    "-target", "arm64-apple-macos27.0", "-Xcc", "-DACCELERATE_NEW_LAPACK",
                    "-module-cache-path", root / "modules", root / "Probe.swift",
                    "Gemma/WhisperMel.swift", forge / "coreai/swift_bridge/CoreAIBridge.swift",
                    "-framework", "Accelerate", "-o", root / "Probe"], check=True, timeout=180)
    subprocess.run(["codesign", "--force", "--sign", "-", "--options", "runtime",
                    "--timestamp=none", root / "Probe"], check=True, timeout=30)

    def speech(name):
        with wave.open(f"build/whisper-fixtures/{name}.wav") as f:
            assert (f.getframerate(), f.getsampwidth(), f.getnchannels()) == (16000, 2, 1)
            return f.readframes(f.getnframes())

    edge = np.zeros(161, dtype="<i2")
    edge[0], edge[-1] = 32767, -32768
    noise = np.random.default_rng(42).integers(-32768, 32768, 24 * 16000, dtype="<i2")
    for name, pcm in zip(CASES, [speech("Daniel-10"), speech("Samantha-6"), edge.tobytes(),
                                 noise.tobytes(), bytes(32000), speech("Daniel-13")], strict=True):
        (root / name).mkdir(exist_ok=True)
        (root / name / "input.pcm").write_bytes(pcm)
    options = ["--sequential-only"] if sequential_only else []
    subprocess.run([root / "Probe", assets, root, *CASES, *options], check=True, timeout=180)


def weights(checkpoint):
    result = {}
    with checkpoint.open("rb") as f:
        if hashlib.file_digest(f, "sha1").hexdigest() != "db8a495a91d927739e50b3fc1cc4c6b8f6c2d022":
            raise ValueError("Expected the stock ggml-small.en.bin")
        f.seek(56 + 80 * 201 * 4)
        for _ in range(struct.unpack("<i", f.read(4))[0]):
            f.seek(struct.unpack("<i", f.read(4))[0], 1)
        while header := f.read(12):
            rank, size, kind = struct.unpack("<iii", header)
            shape = struct.unpack(f"<{rank}i", f.read(rank * 4))[::-1]
            name = f.read(size).decode()
            data = np.fromfile(f, dtype={0: "<f4", 1: "<f2"}[kind], count=int(np.prod(shape)))
            result[name] = torch.from_numpy(data.reshape(shape)).float()
    return result


def reference(w, mel, tokens):
    def norm(x, key):
        return F.layer_norm(x, (768,), w[key + ".weight"], w[key + ".bias"], eps=1e-5)

    def project(x, key):
        return x @ w[key + ".weight"].T + w.get(key + ".bias", 0)

    def attention(x, memory, key, causal=False):
        q = project(x, key + ".query")
        k, v = (project(memory, key + "." + part) for part in ("key", "value"))

        def heads(t):
            return t.reshape(-1, 12, 64).transpose(0, 1)

        scores = (heads(q) @ heads(k).transpose(1, 2)) / 8
        if causal:
            scores.masked_fill_(torch.ones_like(scores[0], dtype=torch.bool).triu(1), -torch.inf)
        context = (scores.softmax(-1) @ heads(v)).transpose(0, 1).reshape(-1, 768)
        return project(context, key + ".out"), [k, v]

    def mlp(x, block):
        h = F.gelu(project(norm(x, block + ".mlp_ln"), block + ".mlp.0"))
        return x + project(h, block + ".mlp.2")

    x = mel
    for i in (1, 2):
        key = f"encoder.conv{i}"
        x = F.gelu(F.conv1d(x, w[key + ".weight"], w[key + ".bias"].flatten(), stride=i, padding=1))
    x = x.T + w["encoder.positional_embedding"]
    for i in range(12):
        block = f"encoder.blocks.{i}"
        a = norm(x, block + ".attn_ln")
        x = mlp(x + attention(a, a, block + ".attn")[0], block)
    memory = norm(x, "encoder.ln_post")

    table = w["decoder.token_embedding.weight"]
    x = table[tokens] + w["decoder.positional_embedding"][:len(tokens)]
    deltas, cross = [], []
    for i in range(12):
        block = f"decoder.blocks.{i}"
        a = norm(x, block + ".attn_ln")
        context, kv = attention(a, a, block + ".attn", causal=True)
        deltas.extend(kv)
        x = x + context
        a = norm(x, block + ".cross_attn_ln")
        context, kv = attention(a, memory, block + ".cross_attn")
        cross.extend(kv)
        x = mlp(x + context, block)
    logits = norm(x, "decoder.ln") @ table.T
    return torch.stack(cross), torch.stack(deltas, 1), logits


def metrics(actual, ref):
    if actual.shape != ref.shape or not torch.isfinite(actual).all() or not torch.isfinite(ref).all():
        raise ValueError("Missing data or nonfinite output")
    # Accumulate in FP64. Naive FP32 vector norms bias large cross-cache sums.
    def rms(x):
        return x.square().mean(dtype=torch.float64).sqrt()

    diff = (actual - ref).abs()
    rmse, norm = rms(diff), rms(ref)
    cosine = (actual * ref).mean(dtype=torch.float64) / (norm * rms(actual))
    return dict(cosine=float(cosine), mae=float(diff.mean()), max_abs=float(diff.max()),
                rmse=float(rmse), relative_l2=float(rmse / norm))


def compare(root, w, sequential_only):
    def read(name, *shape):
        data = np.fromfile(root / (name + ".f16"), dtype="<f2")
        return torch.from_numpy(data.reshape(shape)).float()

    ids = json.loads((root / "tokens.json").read_text())
    first = ids.index(50362)
    assert first >= 1 and ids[first - 1] == 50257
    assert ids[0] == (50360 if root.name == "hinted" else 50257)
    assert len(ids) == (128 if root.name == "boundary" else first + 5)
    cross, delta, logits = reference(w, read("mel", 80, 3000), ids)
    native = read("logits", len(ids), 51864)
    stats = dict(cross=metrics(read("cross", 24, 1500, 768), cross),
                 delta=metrics(read("delta", len(ids), 24, 768), delta),
                 sot=metrics(native[first - 1], logits[first - 1]),
                 first=metrics(native[first], logits[first]),
                 cached=metrics(native[first + 1:], logits[first + 1:]))
    for key, values in stats.items():
        print(root.name, key, " ".join(f"{k}={v:.6g}" for k, v in values.items()))
    stats["silence"] = [float(t[first - 1].softmax(-1)[50361]) for t in (native, logits)]
    stats["raw_top1_hits"] = int((native.argmax(-1) == logits.argmax(-1)).sum())
    stats["steps"] = len(ids)
    stats["rows"] = []
    for p in range(len(ids)):
        a, b = native[p], logits[p]
        row = metrics(a, b)
        row.update(p=p, token=ids[p], native=int(a.argmax()), fp32=int(b.argmax()),
                   tv=float((a.softmax(-1) - b.softmax(-1)).abs().sum() / 2))
        stats["rows"].append(row)
    print(root.name, "no-speech", stats["silence"], "raw top-1", stats["raw_top1_hits"], "/", len(ids))
    if not sequential_only:
        stats["prefill"] = {}
        for count in (4, 10, 33):
            tags = [f"prefix-{count}-{mode}-" for mode in ("batch", "sequential")]
            samples = [json.loads((root / (tag + "sample.json")).read_text()) for tag in tags]
            batch, sequential = [read(tag + "logits", 2, 51864) for tag in tags]
            cache = metrics(*(read(tag + "history", 24, count, 768) for tag in tags))
            tv = (batch.softmax(-1) - sequential.softmax(-1)).abs().sum(-1) / 2
            result = dict(cache=cache, sot=metrics(batch[0], sequential[0]),
                          first=metrics(batch[1], sequential[1]), tv=tv.tolist(),
                          samples=samples, silence=[float(t[0].softmax(-1)[50361]) for t in (batch, sequential)])
            stats["prefill"][count] = result
            print(root.name, "prefix", count, "batch vs sequential", samples,
                  f"cache relative L2={cache['relative_l2']:.6g} max TV={float(tv.max()):.6g}")
    return stats


@torch.inference_mode()
def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("assets", type=Path)
    parser.add_argument("--checkpoint", type=Path, default=Path("build/cc24/ggml-small.en.bin"))
    parser.add_argument("--reuse-traces", action="store_true", help="Analyze existing test captures only")
    parser.add_argument("--sequential-only", action="store_true", help="Skip batched prefill for older assets")
    args = parser.parse_args()
    root = Path("build/cc24/parity")
    torch.set_num_threads(4)
    if not args.reuse_traces:
        capture(root, args.assets, args.sequential_only)
    w = weights(args.checkpoint)
    results = {name: compare(root / name, w, args.sequential_only) for name in CASES}
    (root / "results.json").write_text(json.dumps(results, indent=2) + "\n")
    hits = sum(result["raw_top1_hits"] for result in results.values())
    steps = sum(result["steps"] for result in results.values())
    worst_tv = max(row["tv"] for result in results.values() for row in result["rows"])
    print(f"Raw top-1 {hits}/{steps}. Worst probability total variation {worst_tv:.6g}.")
    # Numerical regression bounds for FP16 vs FP32. Allow tied or near-tied
    # logits to swap argmax, but fail if the distribution moves substantially.
    for name, result in results.items():
        if max(result[k]["relative_l2"] for k in ("cross", "delta")) > 0.01:
            raise RuntimeError(f"{name} cache relative L2 exceeds 1%")
        if max(result[k]["rmse"] for k in ("sot", "first", "cached")) > 0.1:
            raise RuntimeError(f"{name} logit RMSE exceeds 0.1")
        if max(row["tv"] for row in result["rows"]) > 0.03:
            raise RuntimeError(f"{name} probability total variation exceeds 3%")
        for count, batch in result.get("prefill", {}).items():
            if batch["samples"][0] != batch["samples"][1]:
                raise RuntimeError(f"{name} prefix {count} SOT or first text decision changed")
            if batch["cache"]["relative_l2"] > 0.01 or max(batch["tv"]) > 0.03 or \
                    max(batch[k]["rmse"] for k in ("sot", "first")) > 0.1:
                raise RuntimeError(f"{name} prefix {count} batched prefill exceeds regression limits")
    if not args.sequential_only:
        checks = [p for r in results.values() for p in r["prefill"].values()]
        print(f"Batched prefill matched all {len(checks)} SOT/first text pairs. "
              f"Worst TV {max(max(p['tv']) for p in checks):.6g}.")


if __name__ == "__main__":
    main()
