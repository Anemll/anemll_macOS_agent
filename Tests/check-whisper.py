"""Offline replay of the existing technical phrases and additional tab controls."""
import argparse
import base64
from contextlib import contextmanager
import json
import re
import signal
import statistics
import subprocess
import time
import uuid
import wave
from pathlib import Path

TECH = [
    "Did you actually run LiteRT", "Is MacTop running", "Can you see the Core ML tab",
    "Is it running on the Apple Neural Engine", "Which tab has Gemma", "Show me the Qwen tab",
    "Well actually there is MacTop running which could tell you if it's running on Apple Neural Engine or not",
]
TABS = ["Look at tabs in Safari", "How many tabs are open in Safari", "What are their names",
        "Switch to the Forge Research tab in Safari", "Switch to tab three", "What is the active tab",
        "Open Safari", "Mute mic", "Don't switch tabs"]
HINTS = ["Safari", "MacTop", "Apple Neural Engine", "LiteRT", "Core ML", "Qwen", "Gemma", "Forge Research"]


def words(s):
    return re.findall(r"[^\W_]+", s.casefold())


@contextmanager
def deadline(seconds):
    # Bound the entire exchange, even if the helper stops reading PCM or
    # writes an incomplete reply. This macOS CLI runs on the main thread.
    def expired(*_):
        raise TimeoutError(f"Whisper worker did not respond within {seconds} seconds")

    previous = signal.signal(signal.SIGALRM, expired)
    signal.setitimer(signal.ITIMER_REAL, seconds)
    try:
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def replay(worker, directory):
    counts = [[0, 0], [0, 0]]
    latencies = [[], []]
    negation = [0, 0]
    voices = ["Daniel", "Samantha"]
    for i, expected in enumerate(TECH + TABS):
        for speaker, voice in enumerate(voices):
            sample = directory / f"{voice}-{i}.wav"
            if not sample.exists():
                phrase = expected.replace("MacTop", "Mac Top").replace("LiteRT", "light R T").replace("Core ML", "Core M L")
                subprocess.run(["say", "-v", voice, "-o", sample, "--file-format=WAVE",
                                "--data-format=LEI16@16000", phrase], check=True, timeout=30)
            with wave.open(str(sample)) as f:
                assert (f.getframerate(), f.getnchannels(), f.getsampwidth()) == (16000, 1, 2)
                pcm = f.readframes(f.getnframes())
            # Pair both modes on identical PCM. Reverse the order between
            # voices and phrases so neither mode always benefits from warmup.
            first = (i + speaker) % 2
            for mode in (first, 1 - first):
                start = time.monotonic()
                key = str(uuid.uuid4())
                request = dict(id=key, pcm=base64.b64encode(pcm).decode(), candidates=HINTS if mode else [])
                with deadline(6):
                    worker.stdin.write(json.dumps(request) + "\n")
                    worker.stdin.flush()
                    result = json.loads(worker.stdout.readline(8192))
                if result["id"] != key or not all(0 <= result[k] <= 1 for k in ("confidence", "silence")):
                    raise ValueError("Invalid Whisper reply")
                elapsed = round((time.monotonic() - start) * 1000)
                latencies[mode].append(elapsed)
                text = result["transcript"]
                exact = words(expected) == words(text)
                counts[mode][int(i >= len(TECH))] += exact
                if expected == "Don't switch tabs":
                    negation[mode] += words(text)[:3] == ["don", "t", "switch"]
                print(voice, i, "hinted" if mode else "plain", elapsed, round(result["confidence"], 2),
                      round(result["silence"], 2), "ok" if exact else "mismatch", text, flush=True)
    for mode, (technical, commands) in enumerate(counts):
        print("Hints", bool(mode), "technical", technical, "/", len(TECH)*len(voices),
              "commands", commands, "/", len(TABS)*len(voices), "negation", negation[mode], "/", len(voices),
              "median ms", statistics.median(latencies[mode]), flush=True)
    if min(negation) != len(voices):
        raise AssertionError("Negative command lost its negation")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helper", type=Path)
    parser.add_argument("model", type=Path)
    args = parser.parse_args()
    folder = Path("build/whisper-fixtures")
    folder.mkdir(exist_ok=True, parents=True)
    start = time.monotonic()
    with subprocess.Popen([args.helper, args.model], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          text=True, stderr=subprocess.DEVNULL) as proc:
        try:
            with deadline(120):
                if proc.stdout.readline(128).strip() != "READY":
                    raise RuntimeError("Whisper worker did not become ready")
            print("load and warmup ms", round((time.monotonic() - start) * 1000), flush=True)
            replay(proc, folder)
            proc.stdin.close()
            if proc.wait(timeout=15) != 0:
                raise RuntimeError(f"Whisper worker exited with status {proc.returncode}")
        finally:
            if proc.poll() is None:
                proc.kill()
