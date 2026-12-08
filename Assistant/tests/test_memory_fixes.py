import mlx.core as mx
import numpy as np
import pytest

import memory_fixes
from mlx_audio.stt.models.voxtral_realtime.audio import compute_mel_filters
from mlx_audio.stt.models.voxtral_realtime.streaming import (
    StreamingMel,
    VoxtralStreamingSession,
)


@pytest.fixture(autouse=True)
def patched():
    memory_fixes.apply()


def test_mel_buffer_stays_bounded():
    filters = mx.array(compute_mel_filters(num_mel_bins=128, window_size=400, sample_rate=16000))
    mel = StreamingMel(filters, window_size=400, hop_length=160)
    rng = np.random.default_rng(0)
    # 600 blocks of 100 ms: one minute of audio. Unpatched, the buffer holds
    # all of it (960 000 samples).
    for _ in range(600):
        mel.append(rng.standard_normal(1600).astype(np.float32))
        assert len(mel._buf) < 4 * mel.window_size + 1600


def test_mel_output_is_unchanged_by_the_trim():
    # The trim must only drop samples no future frame reads: the frames match
    # a fresh, never-trimmed computation over the same audio.
    filters = mx.array(compute_mel_filters(num_mel_bins=128, window_size=400, sample_rate=16000))
    audio = np.random.default_rng(1).standard_normal(1600 * 50).astype(np.float32)

    patched_mel = StreamingMel(filters)
    patched_out = [patched_mel.append(audio[i : i + 1600]) for i in range(0, len(audio), 1600)]
    patched_out.append(patched_mel.close())

    reference = StreamingMel(filters)
    original_append = memory_fixes._ORIGINALS["StreamingMel.append"]
    reference_out = [original_append(reference, audio[i : i + 1600]) for i in range(0, len(audio), 1600)]
    reference_out.append(reference.close())

    got = np.concatenate([np.array(o) for o in patched_out if o is not None], axis=1)
    want = np.concatenate([np.array(o) for o in reference_out if o is not None], axis=1)
    assert got.shape == want.shape
    np.testing.assert_allclose(got, want, rtol=1e-5, atol=1e-5)


def _fake_session(sizes):
    # Bypass __init__, which needs a whole model: the adapter bookkeeping only
    # touches _adapter_frames.
    sess = object.__new__(VoxtralStreamingSession)
    rng = np.random.default_rng(2)
    pieces = [mx.array(rng.standard_normal((n, 4)).astype(np.float32)) for n in sizes]
    sess._adapter_frames = list(pieces)
    return sess, np.concatenate([np.array(p) for p in pieces], axis=0)


def test_adapter_frames_are_dropped_once_consumed():
    sizes = [1 + (i % 3) for i in range(100)]
    sess, reference = _fake_session(sizes)
    unpatched, _ = _fake_session(sizes)
    original_at = memory_fixes._ORIGINALS["VoxtralStreamingSession._adapter_at"]
    original_n = memory_fixes._ORIGINALS["VoxtralStreamingSession._n_adapter"]
    total = sum(sizes)
    assert sess._n_adapter() == total

    for pos in range(total):
        got = np.array(sess._adapter_at(pos))
        np.testing.assert_array_equal(got, np.array(original_at(unpatched, pos)))
        np.testing.assert_array_equal(got, reference[pos])
        assert len(sess._adapter_frames) <= 9
        # The count the decode loop compares against must not shrink.
        assert sess._n_adapter() == original_n(unpatched) == total


def test_adapter_keeps_counting_pieces_added_after_a_drop():
    sess, _ = _fake_session([2] * 20)
    sess._adapter_at(30)
    sess._adapter_frames.append(mx.zeros((5, 4)))
    assert sess._n_adapter() == 45
    np.testing.assert_array_equal(np.array(sess._adapter_at(44)), np.zeros(4))


def test_apply_is_idempotent():
    memory_fixes.apply()
    memory_fixes.apply()
    sess, _ = _fake_session([3] * 4)
    assert sess._n_adapter() == 12
