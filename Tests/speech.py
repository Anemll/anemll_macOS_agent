"""Optional local speech worker. One transient PCM clip per private pipe request.

The worker has no desktop tools. Labels are vector inputs only, never speech prompts.
Input and output contain speech and must never be written to logs.
"""
import base64
from collections import OrderedDict
import hashlib
import io
import json
import math
from pathlib import Path
import re
import sys
import wave


def words(text):
    return re.findall(r"[^\W_]+", text.casefold())


def wave_bytes(encoded):
    pcm = base64.b64decode(encoded, validate=True)
    if not 320 <= len(pcm) <= 8 * 32000 or len(pcm) % 2:
        raise ValueError("bad audio length")
    stream = io.BytesIO()
    with wave.open(stream, "wb") as out:
        out.setparams((1, 2, 16000, 0, "NONE", ""))
        out.writeframes(pcm)
    return stream.getvalue()


def vector(embeddings, content):
    v = embeddings.compute_embedding(content).embedding
    if len(v) != 768 or not 0.99 < math.hypot(*v) < 1.01:
        raise ValueError("invalid vector")
    return v


def dot(a, b):
    return sum(x * y for x, y in zip(a, b))


def match(req, lm, embeddings, cache):
    labels, query = req["labels"], req["query"]
    if not isinstance(labels, list) or not 1 <= len(labels) <= 32:
        raise ValueError("bad labels")
    if any(not isinstance(s, str) or not 0 < len(s.encode()) <= 512 for s in [query, *labels]):
        raise ValueError("bad query")
    # Cache at most 96 label vectors in this process. No raw text keys,
    # utterances, audio or window identities survive the request.
    docs = []
    for label in labels:
        key = hashlib.sha256(label.encode()).digest()
        if key not in cache:
            cache[key] = tuple(vector(embeddings, "title: none | text: " + label))
            if len(cache) > 96:
                cache.popitem(last=False)
        cache.move_to_end(key)
        docs.append(cache[key])
    prefix = "task: search result | query: "
    text = vector(embeddings, prefix + query)
    audio_scores = []
    if req.get("pcm"):
        audio = vector(embeddings, [lm.Content.Text(prefix), lm.Content.AudioBytes(wave_bytes(req["pcm"]))])
        audio_scores = [dot(audio, doc) for doc in docs]
    return {"scores": [dot(text, doc) for doc in docs], "audio": audio_scores, "gemma": ""}


def recognize(req, lm, speech, embeddings):
    candidates = req["candidates"]
    if not isinstance(candidates, list) or not 1 <= len(candidates) <= 4:
        raise ValueError("bad candidate count")
    if any(not isinstance(s, str) or not 0 < len(s.encode()) <= 512 for s in candidates):
        raise ValueError("bad candidate")
    clip = wave_bytes(req["pcm"])
    prompt = lm.Contents([lm.Content.AudioBytes(clip), lm.Content.Text(
        "Transcribe the following speech segment in English into English text. "
        "Only output the transcription, with no newlines.")])
    with speech.create_conversation(sampler_config=lm.SamplerConfig(temperature=0.0, top_k=1)) as turn:
        text = str(turn.send_message(prompt, max_output_tokens=48)).strip()
    if not words(text) or len(text.encode()) > 512 or len(text.splitlines()) != 1:
        raise ValueError("bad transcription")
    # A matching transcription needs no tie-breaker. The order of scores
    # is Gemma first, followed by Apple's original and its alternatives.
    scores = []
    if words(text) != words(candidates[0]):
        audio = vector(embeddings, [lm.Content.Text("task: search result | query: "), lm.Content.AudioBytes(clip)])
        for reading in [text, *candidates]:
            document = vector(embeddings, "title: none | text: " + reading)
            scores.append(dot(audio, document))
    return {"gemma": text, "scores": scores}


def serve(folder):
    import litert_lm as lm
    # Model files and compiled weights are local. The cache only holds runtime
    # artifacts. No audio, transcript history or inference results are cached.
    config = lm.SpeculativeDecodingConfig(mode=lm.SpeculativeDecodingMode.ON)
    with lm.Engine(str(folder / "gemma-4-E2B-it_coreai_4k.litertlm"),
                   backend=lm.Backend.NPU(), audio_backend=lm.Backend.CPU(),
                   max_num_tokens=4096, use_ringbuffers_local_attention=True,
                   cache_dir=str(folder), speculative_decoding_config=config) as speech, \
            lm.EmbeddingEngine(str(folder / "embeddinggemma-2-740m_coreai.litertlm"),
                               backend=lm.Backend.NPU(), audio_backend=lm.Backend.NPU(),
                               cache_dir=str(folder)) as embeddings:
        cache = OrderedDict()
        print("READY", flush=True)
        while True:
            line = sys.stdin.buffer.readline(360001)
            if not line or len(line) > 360000 or not line.endswith(b"\n"):
                return
            try:
                req = json.loads(line)
                if "labels" in req:
                    answer = match(req, lm, embeddings, cache)
                else:
                    answer = recognize(req, lm, speech, embeddings)
                print(json.dumps({"id": req["id"], **answer}, allow_nan=False), flush=True)
            except Exception:
                print("ERROR", flush=True)
            finally:
                line = req = answer = None


if __name__ == "__main__":
    serve(Path(sys.argv[1]))
