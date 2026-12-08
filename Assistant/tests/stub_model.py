"""A stand-in for the Voxtral model, loaded by the worker through
VOXTRAL_WORKER_MODEL_FACTORY so the protocol can be tested without 4 GB of
weights. Each 100 ms block fed yields one text delta."""


class StubSession:
    def __init__(self):
        self._pos = 0
        self._fed_blocks = 0
        self._closed = False
        self.done = False

    def _n_adapter(self):
        return self._fed_blocks

    def feed(self, samples):
        self._fed_blocks += 1

    def close(self):
        self._closed = True

    def step(self, *, max_decode_tokens=4):
        if self._pos < self._fed_blocks:
            self._pos += 1
            return [f" w{self._pos}"]
        if self._closed:
            self.done = True
            return [" end"]
        return []


class StubModel:
    def create_streaming_session(self, **kwargs):
        return StubSession()


def load(model_dir):
    return StubModel()


def load_failing(model_dir):
    raise RuntimeError(f"no model at {model_dir}")
