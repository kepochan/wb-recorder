import sys
from pathlib import Path

# The worker modules live one level up, and the suite is run both from
# Assistant/ and from the repo root (`uv run --project Assistant pytest`).
ASSISTANT = Path(__file__).resolve().parent.parent
if str(ASSISTANT) not in sys.path:
    sys.path.insert(0, str(ASSISTANT))
