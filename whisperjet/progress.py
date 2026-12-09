"""Machine-readable progress: one JSON object per line on stdout, for the Mac app.

The pipeline reports stages ("diarization", "asr", ...) and how far each one is;
the reporter turns that into an overall fraction using rough stage weights, so a
front end can show one progress bar and an ETA without knowing the pipeline.
Off by default: then every call is a no-op.
"""

from __future__ import annotations

import json
import sys
import threading
import time
from typing import IO

# Rough share of the run time per stage on an M1 Max (Whisper large-v3, 1 h interview).
STAGE_WEIGHTS = {
    "loading": 1,
    "vocals": 15,
    "diarization": 22,
    "language": 1,
    "asr": 55,
    "alignment": 15,
    "second_pass": 5,
    "writing": 1,
}
STAGE_LABELS = {
    "loading": "Loading audio",
    "vocals": "Isolating voices",
    "diarization": "Finding speakers",
    "language": "Detecting the language",
    "asr": "Transcribing",
    "alignment": "Timing words",
    "second_pass": "Checking for skipped speech",
    "writing": "Writing files",
}
MIN_INTERVAL = 0.3  # seconds between progress lines for the same stage


class Reporter:
    def __init__(self, stream: IO[str] | None = None):
        self.stream = stream
        self.job: str | None = None
        self.plan: list[str] = []
        self._stage: str | None = None
        self._last = 0.0
        self._lock = threading.Lock()

    @property
    def enabled(self) -> bool:
        return self.stream is not None

    def emit(self, event: str, **fields) -> None:
        if self.stream is None:
            return
        payload = {"event": event, **({"id": self.job} if self.job is not None else {}), **fields}
        with self._lock:
            self.stream.write(json.dumps(payload, ensure_ascii=False, default=str) + "\n")
            self.stream.flush()

    def begin(self, job: str | None, stages: list[str]) -> None:
        """Start a file: the stages it will go through, in order (sets the progress scale)."""
        self.job = job
        self.plan = [s for s in stages if s in STAGE_WEIGHTS]
        self._stage = None

    def overall(self, stage: str, frac: float) -> float:
        if stage not in self.plan:
            return 0.0
        total = sum(STAGE_WEIGHTS[s] for s in self.plan)
        done = sum(STAGE_WEIGHTS[s] for s in self.plan[: self.plan.index(stage)])
        return round((done + STAGE_WEIGHTS[stage] * min(max(frac, 0.0), 1.0)) / total, 4)

    def stage(self, stage: str, frac: float = 0.0, detail: str | None = None) -> None:
        """Report that `stage` is `frac` done (throttled, except for a new stage or completion)."""
        if self.stream is None:
            return
        now = time.monotonic()
        if stage == self._stage and frac < 1.0 and now - self._last < MIN_INTERVAL:
            return
        self._stage, self._last = stage, now
        fields = {
            "stage": stage,
            "label": STAGE_LABELS.get(stage, stage),
            "stage_progress": round(min(max(frac, 0.0), 1.0), 4),
            "progress": self.overall(stage, frac),
        }
        if detail:
            fields["detail"] = detail
        self.emit("progress", **fields)


_reporter = Reporter()


def get() -> Reporter:
    return _reporter


def enable(stream: IO[str] | None = None) -> Reporter:
    """Send progress to `stream` (stdout by default) from now on."""
    _reporter.stream = stream or sys.stdout
    return _reporter


def diarization_hook(report: Reporter):
    """pyannote progress hook -> "diarization" stage (segmentation ~30%, speaker embeddings ~65%)."""
    spans = {"segmentation": (0.0, 0.3), "speaker_counting": (0.3, 0.3), "embeddings": (0.3, 0.95)}

    def hook(step_name, step_artifact, file=None, total=None, completed=None):
        lo, hi = spans.get(step_name, (0.95, 1.0))
        frac = lo + (hi - lo) * (completed / total if total and completed is not None else 1.0)
        report.stage("diarization", frac)

    return hook
