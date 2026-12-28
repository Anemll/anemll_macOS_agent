"""Offline retrieval probe with ANEMLL Embeddings, its demo media and synthetic speech.

Run with the anemll-embeddings Python environment on macOS. No app, microphone,
network calls or desktop actions. The exact typed queries stand in for perfect ASR.
"""
import argparse
import json
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time
import wave

import numpy as np
from PIL import Image


IMAGES = [
    ("01-tabby-cat", "the shot with a kitten"),
    ("02-dog-portrait", "the close up of a dog"),
    ("03-songbird", "a bird sitting on a branch"),
    ("04-red-fox", "a fox in the wild"),
    ("05-horse", "the horse scene"),
    ("06-penguin", "show the penguin footage"),
    ("07-butterfly", "the butterfly shot"),
    ("08-sunflower", "the large yellow flower"),
    ("09-mountain-lake", "a lake surrounded by mountains"),
    ("10-ocean-wave", "the wave crashing in the sea"),
    ("11-forest-path", "a trail through the woods"),
    ("12-desert-dune", "the sandy desert scene"),
    ("13-stone-bridge", "the bridge built of stone"),
    ("14-bicycle", "the shot with a bike"),
    ("15-coffee-cup", "the coffee shot"),
    ("16-red-apple", "a piece of red fruit"),
]
SOUNDS = [
    ("01-cat-meow", "a cat meowing"), ("02-dog-bark", "a dog barking"),
    ("03-bird-song", "the birds chirping"), ("04-rain", "falling rain"),
    ("05-ocean-waves", "surf on the beach"), ("07-bell", "a bell ringing"),
    ("08-footsteps", "someone walking"), ("09-thunder", "the thunderclap"),
    # The locally supplied train-whistle recording contains just 48 samples.
]
COMMANDS = [
    ("Zoom In", "make the timeline bigger"),
    ("Zoom Out", "make the timeline smaller"),
    ("Add Marker", "put a marker here"),
    ("Delete Marker", "remove this marker"),
    ("Next Marker", "jump to the following marker"),
    ("Previous Marker", "go to the preceding marker"),
    ("Mute", "turn the sound off"),
    ("Unmute", "turn the sound back on"),
    ("Mark In", "set the beginning of the selection"),
    ("Mark Out", "set the end of the selection"),
    ("Play", "start playback"),
    ("Pause", "pause playback"),
]


def read_wav(path):
    with wave.open(str(path), "rb") as wav:
        if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) != (1, 2, 16000):
            raise ValueError(f"Expected mono 16 kHz signed PCM16 in {path}")
        return np.frombuffer(wav.readframes(wav.getnframes()), dtype="<i2").astype(np.float32) / 32768


def metrics(scores):
    # Count equal scores as ties for last place to avoid accidental index matches.
    ranks = (scores >= np.diag(scores)[:, None]).sum(axis=1)
    return {f"top{k}": int((ranks <= k).sum()) for k in (1, 3)}


def timing(samples):
    return dict(n=len(samples), p50=round(statistics.median(samples), 4),
                p95=round(float(np.percentile(samples, 95)), 4))


def probe(model, corpus, tmp):
    times = {}
    report = {}

    def timed(kind, fn, *args, **kwargs):
        start = time.perf_counter()
        v = fn(*args, **kwargs)
        times.setdefault(kind, []).append((time.perf_counter() - start) * 1000)
        if v.shape != (768,) or not np.isfinite(v).all() or abs(np.linalg.norm(v) - 1) > 1e-3:
            raise ValueError(f"Invalid {kind} vector")
        return v

    def synth(query):
        path = tmp / "spoken.wav"
        path.unlink(missing_ok=True)
        subprocess.run(["/usr/bin/say", "-v", "Samantha", "-o", str(path),
                        "--file-format=WAVE", "--data-format=LEI16@16000", query], check=True)
        wav = read_wav(path)
        return timed("speech", model.embed_audio, wav)

    for kind, pairs in (("frame", IMAGES), ("sound", SOUNDS), ("control", COMMANDS)):
        docs = []
        for name, _ in pairs:
            if kind == "frame":
                with Image.open(corpus / "images" / (name + ".jpg")) as img:
                    docs.append(timed(kind, model.embed_image, img.convert("RGB")))
            elif kind == "sound":
                docs.append(timed(kind, model.embed_audio, read_wav(corpus / "audio" / (name + ".wav"))))
            else:
                docs.append(timed("text", model.embed_text, name, role="document"))
        docs = np.stack(docs)
        text = np.stack([timed("query", model.embed_text, q, role="query") for _, q in pairs])
        speech = np.stack([synth(q) for _, q in pairs])
        a, b = text @ docs.T, speech @ docs.T
        report[kind] = dict(n=len(pairs), text=metrics(a), speech=metrics(b),
                            equal_weight=metrics((a + b) / 2),
                            combined_shortlist=int(np.logical_or(
                                (a >= np.diag(a)[:, None]).sum(axis=1) <= 3,
                                (b >= np.diag(b)[:, None]).sum(axis=1) <= 3).sum()),
                            speech_rescues=int(((a.argmax(1) != np.arange(len(pairs))) &
                                                (b.argmax(1) == np.arange(len(pairs)))).sum()))
    # Measure only the retrieval cost for a cached float32 matrix. Repeat rows to
    # vary cache size, never to compute an accuracy metric.
    for count in (96, 2048):
        cached = np.tile(docs, ((count + len(docs) - 1) // len(docs), 1))[:count]
        for i in range(110):
            q = text[i % len(text)]
            start = time.perf_counter_ns()
            np.argpartition(cached @ q, -3)[-3:]
            if i >= 10:
                times.setdefault(f"cached_top3_{count}", []).append((time.perf_counter_ns() - start) / 1e6)
    report["ms"] = {k: timing(t) for k, t in times.items()}
    return report


def main():
    args = argparse.ArgumentParser()
    args.add_argument("embeddings_repo", type=Path)
    args.add_argument("--corpus", type=Path, default=Path.home() / "Models/anemll-embeddings/demo-corpus")
    args.add_argument("--coreai-python", type=Path)
    opts = args.parse_args()
    os.environ["HF_HUB_OFFLINE"] = "1"
    sys.path.insert(0, str(opts.embeddings_repo.resolve()))
    from api import Embedder
    model = Embedder(compute="ane", coreai_python=opts.coreai_python)
    try:
        start = time.perf_counter()
        model.warmup()
        load_ms = round((time.perf_counter() - start) * 1000, 1)
        with tempfile.TemporaryDirectory() as temp:
            print(json.dumps(dict(placement=model.placement, load_ms=load_ms,
                                  **probe(model, opts.corpus, Path(temp))), indent=2))
    finally:
        model.close()


if __name__ == "__main__":
    main()
