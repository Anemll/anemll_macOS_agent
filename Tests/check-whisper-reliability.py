"""Synthetic Core AI speech soak. No user audio, network, microphone or app actions."""
import argparse
import array
import base64
import json
import math
from pathlib import Path
import random
import re
import select
import statistics
import subprocess
import time
import uuid
import wave

VOCAB = ["Safari", "MacTop", "Apple Neural Engine", "LiteRT", "Core ML", "Qwen", "Gemma", "Forge Research"]


def clip(voice, index):
    with wave.open(f"build/whisper-fixtures/{voice}-{index}.wav") as w:
        assert (w.getframerate(), w.getnchannels(), w.getsampwidth()) == (16000, 1, 2)
        return w.readframes(w.getnframes())


def reliable(reply):
    return reply['silence'] < 0.5 and reply['confidence'] >= 0.55 and bool(reply['transcript'].strip())


def synthetic_noise():
    rng = random.Random(240)
    n = 32000
    def to_pcm(source):
        return array.array("h", source).tobytes()
    return {
        "silence": bytes(n*2),
        "room": to_pcm(int(170*math.sin(i*math.pi*120/16000)) + rng.randrange(-64,65) for i in range(n)),
        "static": to_pcm(rng.randrange(-5000,5001) for _ in range(n)),
        "clipped": to_pcm(32767 if (i//25)%2 else -32768 for i in range(n)),
        "impulse": bytes(16000) + b'\xff\x7f' + bytes(16000),
        "max noise": to_pcm(rng.randrange(-32768,32768) for _ in range(24*16000)),
    }


def test(proc, start, rounds):
    def line(timeout=6):
        if not select.select([proc.stdout], [], [], timeout)[0]:
            proc.kill()
            raise TimeoutError(f"worker stalled for {timeout}s")
        frame = proc.stdout.readline()
        if not frame:
            raise RuntimeError("worker closed pipe")
        return frame

    assert line(120).strip() == b'READY'
    print("load and warmup ms", round((time.monotonic()-start)*1000), flush=True)
    times = {"plain": [], "hinted": [], "cancel": []}
    def send(pcm, hints, cancel=False, stale=False):
        key = str(uuid.uuid4())
        request = dict(id=key, pcm=base64.b64encode(pcm).decode(), candidates=hints)
        begin = time.monotonic()
        message = json.dumps(request).encode() + b'\n'
        if cancel or stale:
            message += json.dumps(dict(cancel=key if cancel else str(uuid.uuid4()))).encode()+b'\n'
        proc.stdin.write(message)
        proc.stdin.flush()
        r = json.loads(line())
        duration = (time.monotonic()-begin)*1000
        assert r["id"] == key and all(0 <= r[k] <= 1 for k in ("silence","confidence"))
        return r, duration

    failures = []
    for name, data in synthetic_noise().items():
        for hints in [[], VOCAB]:
            r, ms = send(data, hints)
            print(name, bool(hints), round(ms), "accepted", reliable(r), "silence", round(r["silence"],3),
                  "confidence", round(r["confidence"],3), flush=True)
            if reliable(r):
                failures.append((name, bool(hints), r["transcript"]))

    for i in range(rounds):
        voice = ["Samantha","Daniel"][i%2]
        r, ms = send(clip(voice, 6), VOCAB, cancel=True)
        assert not reliable(r) and r["transcript"] == ""
        times["cancel"].append(ms)
        for index, key in [(8,"tabs"), (10,"forge research"), (11,"tab 3"), (13,"open safari"), (14,"mute mic"), (15,"don t switch")]:
            hints = VOCAB if (index+i//2)%2 else []
            r, ms = send(clip(voice,index),hints,stale=index==8)
            times["hinted" if hints else "plain"].append(ms)
            words = ' '.join(re.findall(r'\w+',r["transcript"].casefold())).replace("three","3")
            if not reliable(r) or key not in words:
                failures.append((i,index,words))
        print("round",i+1, "failures",len(failures), flush=True)
    for mode, samples in times.items():
        print(mode, "n",len(samples), "p50/p95/max ms", round(statistics.median(samples)),
              round(sorted(samples)[math.ceil(len(samples)*.95)-1]), round(max(samples)))
    if failures:
        raise AssertionError(failures)
    print("PASS continuous process, negative controls, negation, cancellation and recovery")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helper", type=Path)
    parser.add_argument("model", type=Path)
    parser.add_argument("--rounds", type=int, default=16)
    args = parser.parse_args()
    start = time.monotonic()
    with subprocess.Popen([args.helper, args.model],stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
        try:
            test(proc, start, args.rounds)
            proc.stdin.close()
            assert proc.wait(timeout=6) == 0
        finally:
            if proc.poll() is None:
                proc.kill()
