"""Test the signed native label worker using only synthetic data."""

import argparse
import json
import os
from pathlib import Path
import select
import subprocess
import uuid


def receive(worker, timeout):
    if not select.select([worker.stdout], [], [], timeout)[0]:
        raise TimeoutError("No reply from the label helper")
    return worker.stdout.readline()


def test_case(helper, changes, expected):
    request = dict(id=str(uuid.uuid4()), query="increase size", labels=["Zoom In", "Zoom Out"], candidates=[])
    request.update(changes)
    env = {key: os.environ[key] for key in ("HOME", "TMPDIR") if key in os.environ}
    with subprocess.Popen([helper], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, env=env) as worker:
        try:
            # The host waits for model readiness before submitting a line.
            ready = receive(worker, 120)
            assert ready == b"READY\n"
            worker.stdin.write((json.dumps(request) + "\n").encode())
            worker.stdin.flush()
            if expected == 0:
                response = json.loads(receive(worker, 6))
                assert set(response) == {"scores", "id", "gemma"}
                assert response["gemma"] == "" and response["id"] == request["id"]
                scores = response["scores"]
                assert len(scores) == 2 and scores[0] > scores[1]
            worker.stdin.close()
            status = worker.wait(timeout=18)
            assert status == expected and not worker.stdout.read(1)
        finally:
            if worker.poll() is None:
                worker.kill()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("helper", type=Path)
    executable = parser.parse_args().helper.resolve()
    test_case(executable, {}, 0)
    for malformed in [{"pcm": "AAAA"}, {"candidates": ["Alternative"]}, {"id": "invalid"},
                      {"labels": ["overflow"] * 33}]:
        test_case(executable, malformed, 2)
    print("Native ranking, no text echo, audio exclusion and malformed request checks passed.")
