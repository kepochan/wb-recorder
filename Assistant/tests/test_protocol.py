import json
import os
import subprocess
import sys
from pathlib import Path

import numpy as np

ASSISTANT = Path(__file__).resolve().parent.parent


def run_worker(stdin: bytes, factory: str):
    env = dict(os.environ)
    env["VOXTRAL_WORKER_MODEL_FACTORY"] = factory
    env["PYTHONPATH"] = str(ASSISTANT)
    return subprocess.run(
        [sys.executable, str(ASSISTANT / "voxtral_worker.py"), "--model", "/nowhere"],
        input=stdin,
        capture_output=True,
        env=env,
        cwd=ASSISTANT,
        timeout=60,
    )


def test_protocol_emits_ready_then_text():
    silence = np.zeros(16000, dtype="<f4").tobytes()
    result = run_worker(silence, "tests.stub_model:load")
    assert result.returncode == 0, result.stderr.decode()
    lines = [json.loads(line) for line in result.stdout.decode().splitlines()]
    assert lines[0] == {"type": "ready"}
    texts = [line for line in lines[1:] if line["type"] == "text"]
    # Ten 100 ms blocks, one delta each, plus the stub's closing delta.
    assert [t["text"] for t in texts] == [f" w{i}" for i in range(1, 11)] + [" end"]
    assert texts[0]["audio_time"] == 0.1
    assert texts[-1]["audio_time"] == 1.0


class ChunkedReader:
    """Hands out the bytes in fixed odd-sized pieces, as a pipe may."""

    def __init__(self, data: bytes, size: int):
        self.data, self.size = data, size

    def read(self, n: int) -> bytes:
        piece, self.data = self.data[: min(n, self.size)], self.data[min(n, self.size) :]
        return piece


def test_protocol_keeps_a_partial_sample_for_the_next_read():
    import io

    sys.path.insert(0, str(ASSISTANT))
    import voxtral_worker
    from tests import stub_model

    audio = np.arange(3200, dtype="<f4")
    fed = []
    model = stub_model.StubModel()
    original = model.create_streaming_session

    def recording_session(**kwargs):
        sess = original(**kwargs)
        feed = sess.feed
        sess.feed = lambda samples: (fed.append(samples.copy()), feed(samples))
        return sess

    model.create_streaming_session = recording_session
    out = io.StringIO()
    voxtral_worker.run(model, ChunkedReader(audio.tobytes(), 1001), out)
    np.testing.assert_array_equal(np.concatenate(fed), audio)


def test_load_failure_reports_an_error_and_exits_nonzero():
    result = run_worker(b"", "tests.stub_model:load_failing")
    assert result.returncode == 1
    lines = [json.loads(line) for line in result.stdout.decode().splitlines()]
    assert lines == [{"type": "error", "message": "no model at /nowhere"}]
