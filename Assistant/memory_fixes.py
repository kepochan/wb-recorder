"""Fixes for two unbounded buffers in mlx-audio 0.6.8's Voxtral Realtime
streaming path (design spec §4.2). Without them the worker's footprint grows by
about 0.23 GB per minute of audio, which a meeting-long session cannot afford.

They patch private methods, which is why pyproject.toml pins mlx-audio to the
exact version they were measured on.
"""

from mlx_audio.stt.models.voxtral_realtime.streaming import (
    StreamingMel,
    VoxtralStreamingSession,
)

# Unpatched methods, kept so apply() stays idempotent and tests can compare.
_ORIGINALS: dict = {}

# _adapter_at coalesces past this many pieces, as upstream does.
_MAX_PIECES = 8


def _bounded_append(self, samples):
    # Upstream concatenates every block onto a raw-audio buffer that nothing
    # trims, copying the whole history each time. The next mel frame starts at
    # _next_k * hop - pad; keeping one extra window before it leaves the
    # reflect padding at close() everything it reads.
    out = _ORIGINALS["StreamingMel.append"](self, samples)
    self.trim(self._next_k * self.hop_length - self.pad_size - self.window_size)
    return out


def _n_adapter(self):
    # Frames already dropped still count: the decode loop compares this total
    # against its absolute position.
    return getattr(self, "_adapter_base", 0) + sum(a.shape[0] for a in self._adapter_frames)


def _adapter_at(self, pos):
    # Upstream keeps every encoder output and re-concatenates the whole history
    # every 8 pieces. The decoder only moves forward (prefill, which reads the
    # start, runs before the first call), so pieces wholly before pos are never
    # read again.
    base = getattr(self, "_adapter_base", 0)
    frames = self._adapter_frames
    drop = 0
    while drop < len(frames) and base + frames[drop].shape[0] <= pos:
        base += frames[drop].shape[0]
        drop += 1
    if drop:
        del frames[:drop]
    self._adapter_base = base

    if len(frames) > _MAX_PIECES:
        self._coalesce_adapter()
    offset = base
    for piece in self._adapter_frames:
        if pos < offset + piece.shape[0]:
            return piece[pos - offset]
        offset += piece.shape[0]
    raise IndexError(f"pos={pos} out of adapter range (have {offset})")


def apply() -> None:
    """Install both fixes. Safe to call more than once."""
    if _ORIGINALS:
        return
    _ORIGINALS["StreamingMel.append"] = StreamingMel.append
    _ORIGINALS["VoxtralStreamingSession._n_adapter"] = VoxtralStreamingSession._n_adapter
    _ORIGINALS["VoxtralStreamingSession._adapter_at"] = VoxtralStreamingSession._adapter_at
    StreamingMel.append = _bounded_append
    VoxtralStreamingSession._n_adapter = _n_adapter
    VoxtralStreamingSession._adapter_at = _adapter_at
