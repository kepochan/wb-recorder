"""Live speech-to-text worker for WhiteboardRecorder's assistant.

Protocol (the app's VoxtralTranscriber is the other end):
- stdin: raw little-endian float32 PCM, mono, 16 kHz, in any chunking.
- stdout: one JSON object per line, flushed as it is written:
    {"type": "ready"}                                   once the model is loaded
    {"type": "text", "audio_time": s, "text": "..."}    per transcript delta
    {"type": "error", "message": "..."}                 before exiting with 1
- EOF on stdin: transcribe what is left, then exit 0.

audio_time is the number of seconds of audio fed when the delta came out. The
model lags the audio by its transcription delay, so it is an upper bound on
when the words were spoken. Text deltas are sub-word fragments carrying their
own spacing, and are written verbatim.

VOXTRAL_WORKER_MODEL_FACTORY="module:function" replaces the model loader, so
tests can drive the protocol without the weights.
"""

import argparse
import importlib
import json
import os
import sys

import numpy as np

SAMPLE_RATE = 16_000
# 100 ms blocks, as measured in the spike: the encoder works in 80 ms steps,
# so smaller blocks only add per-call overhead.
BLOCK_SAMPLES = 1_600
BYTES_PER_SAMPLE = 4

# Decoder window reduced from 8192 to 2048 tokens (spec §4.1): same English
# score, a quarter of the KV cache.
SLIDING_WINDOW = 2048
TRANSCRIPTION_DELAY_MS = 1200
# A meeting is one utterance as far as the session knows; the cap only exists
# to stop a runaway decode, so it is set out of reach.
MAX_TOKENS = 10_000_000
MAX_DECODE_TOKENS = 64
MLX_CACHE_LIMIT = 512 * 1024**2


def emit(out, message: dict) -> None:
    out.write(json.dumps(message, ensure_ascii=False) + "\n")
    out.flush()


def load_model(model_dir: str):
    factory = os.environ.get("VOXTRAL_WORKER_MODEL_FACTORY")
    if factory:
        module_name, _, attr = factory.partition(":")
        return getattr(importlib.import_module(module_name), attr)(model_dir)

    import mlx.core as mx
    from mlx_audio.stt import load

    import memory_fixes

    # Freed buffers otherwise stay cached for reuse and the footprint climbs
    # well past what the model needs.
    mx.set_cache_limit(MLX_CACHE_LIMIT)
    memory_fixes.apply()
    model = load(model_dir)
    model.decoder.config.sliding_window = SLIDING_WINDOW
    for layer in model.decoder.layers:
        layer.attention.sliding_window = SLIDING_WINDOW
    return model


def new_session(model):
    return model.create_streaming_session(
        max_tokens=MAX_TOKENS, transcription_delay_ms=TRANSCRIPTION_DELAY_MS
    )


def emit_deltas(out, deltas, samples_fed: int) -> None:
    audio_time = samples_fed / SAMPLE_RATE
    for text in deltas:
        if text:
            emit(out, {"type": "text", "audio_time": audio_time, "text": text})


def catch_up(out, sess, samples_fed: int) -> None:
    # Decode until the decoder has used every encoder frame available; the
    # next frames need more audio.
    while True:
        emit_deltas(out, sess.step(max_decode_tokens=MAX_DECODE_TOKENS), samples_fed)
        if sess.done or sess._n_adapter() <= sess._pos:
            return


def run(model, stdin, out) -> None:
    emit(out, {"type": "ready"})
    sess = new_session(model)
    samples_fed = 0
    leftover = b""
    while True:
        chunk = stdin.read(BLOCK_SAMPLES * BYTES_PER_SAMPLE)
        if not chunk:
            break
        data = leftover + chunk
        usable = len(data) - len(data) % BYTES_PER_SAMPLE
        leftover = data[usable:]
        if not usable:
            continue
        samples = np.frombuffer(data[:usable], dtype="<f4").astype(np.float32)
        sess.feed(samples)
        samples_fed += samples.size
        catch_up(out, sess, samples_fed)
        if sess.done:
            # The model ended the utterance on its own (end-of-stream token):
            # keep listening with a fresh session rather than going deaf.
            print("voxtral_worker: session ended early, starting a new one", file=sys.stderr)
            sess = new_session(model)

    sess.close()
    while not sess.done:
        emit_deltas(out, sess.step(max_decode_tokens=MAX_DECODE_TOKENS), samples_fed)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True, help="directory of the MLX model")
    args = parser.parse_args()
    out = sys.stdout
    try:
        model = load_model(args.model)
        run(model, sys.stdin.buffer, out)
    except Exception as error:  # noqa: BLE001 — every failure must reach the app
        emit(out, {"type": "error", "message": str(error)})
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
