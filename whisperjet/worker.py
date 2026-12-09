"""Long-running worker for the Mac app, plus its setup check.

`whisperjet worker` reads one JSON job per line on stdin and answers with JSON
lines on stdout (progress, then "done" or "error"). Models stay loaded between
jobs, so a queue of files doesn't pay the start-up cost (about a minute for
Nemotron) for every file. Library chatter that writes to stdout is sent to
stderr, which carries the human-readable log.

Jobs:
  {"id": "1", "type": "transcribe", "input": "/a/b.mp3", "out_dir": "/out/b", "options": {...Options fields}}
  {"id": "2", "type": "rename", "json": "/out/b/b.json", "names": {"SPEAKER_00": "Ana"}}

`whisperjet doctor` prints a JSON report of what the app needs (ffmpeg, Hugging
Face access to the pyannote model, the optional Nemotron engine).
"""

from __future__ import annotations

import dataclasses
import json
import logging
import os
import shutil
import signal
import sys
import threading
import time
from pathlib import Path

from . import __version__, progress

log = logging.getLogger("whisperjet")


def protocol_stream():
    """A private copy of stdout for JSON lines; fd 1 itself (print, C libraries) goes to stderr."""
    sys.stdout.flush()
    proto = os.fdopen(os.dup(1), "w", buffering=1, encoding="utf-8")
    os.dup2(2, 1)
    return proto


def options_from(raw: dict, hf_token: str | None):
    from .pipeline import Options

    known = {f.name for f in dataclasses.fields(Options)}
    unknown = sorted(set(raw) - known)
    if unknown:
        raise ValueError(f"unknown options: {', '.join(unknown)}")
    return Options(**{**raw, "hf_token": raw.get("hf_token") or hf_token})


def _watch_parent() -> None:
    """Stop everything (this process group, so the Nemotron server too) if the app goes away."""
    parent = os.getppid()

    def loop():
        while True:
            time.sleep(2)
            if os.getppid() != parent:
                os.killpg(os.getpgrp(), signal.SIGTERM)

    threading.Thread(target=loop, daemon=True, name="parent-watch").start()


class Stop(BaseException):
    """Raised by SIGINT/SIGTERM: cancels the job in progress, or ends an idle worker."""


def _stop(signum, frame):
    raise Stop(signal.Signals(signum).name)


def _transcribe(job: dict, token: str | None, report: progress.Reporter) -> dict:
    from .pipeline import transcribe_file

    opts = options_from(job.get("options") or {}, token)
    src, out_dir = Path(job["input"]), Path(job["out_dir"])
    report.emit("start", file=str(src), out_dir=str(out_dir))
    return transcribe_file(src, out_dir.parent, opts, out_dir=out_dir)


def _rename(job: dict, token: str | None, report: progress.Reporter) -> dict:
    from .pipeline import relabel

    return relabel(Path(job["json"]), job.get("names") or {}, job.get("formats"))


JOBS = {"transcribe": _transcribe, "rename": _rename}


def _describe(job: dict) -> str:
    return Path(job.get("input") or job.get("json") or "").name or str(job.get("id", ""))


def run_worker() -> int:
    """Serve jobs until stdin closes, a {"type": "quit"} line arrives, or SIGINT/SIGTERM.

    A signal while idle just ends the worker; a signal during a job cancels that job
    (reported as a "cancelled" event) and then ends the worker. Either way it exits 0,
    and atexit stops the Nemotron server if one was started.
    """
    from .pipeline import hf_token

    # Own process group, so the app can stop anything the engine started (Nemotron server).
    try:
        os.setpgid(0, 0)
    except OSError:
        pass
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)
    _watch_parent()
    report = progress.enable(protocol_stream())
    token = hf_token()
    report.emit("ready", version=__version__, pid=os.getpid())
    job: dict | None = None
    try:
        while True:
            line = sys.stdin.readline()
            if not line:
                break  # stdin closed
            line = line.strip()
            if not line:
                continue
            try:
                job = json.loads(line)
            except json.JSONDecodeError as e:
                report.emit("error", error=f"bad job line: {e}")
                continue
            kind = job.get("type", "transcribe")
            if kind == "quit":
                break
            report.job = str(job.get("id", ""))
            t0 = time.time()
            try:
                if kind not in JOBS:
                    raise ValueError(f"unknown job type {kind!r}")
                result = JOBS[kind](job, token, report)
                report.emit("done", elapsed_sec=round(time.time() - t0, 1), result=result)
            except (Exception, SystemExit) as e:
                log.exception("job %s failed", report.job)
                report.emit("error", error=str(e) or type(e).__name__, kind=type(e).__name__)
            report.job = None
            job = None
    except Stop:
        if job is not None:
            log.info("cancelled %s", _describe(job))
            report.job = str(job.get("id", ""))
            report.emit("cancelled")
            report.job = None
    log.info("engine stopped")
    report.emit("stopped")
    return 0


# ---------------------------------------------------------------- doctor


def _check(id_: str, title: str, ok: bool, detail: str = "", fix: str = "", required: bool = True) -> dict:
    return {"id": id_, "title": title, "ok": ok, "detail": detail, "fix": fix, "required": required}


def _hf_cached(repo: str, filename: str) -> bool:
    from huggingface_hub import try_to_load_from_cache

    hit = try_to_load_from_cache(repo, filename)
    return isinstance(hit, str)


def diarization_access(model: str, token: str | None) -> tuple[bool, str]:
    """Can we load the gated pyannote model? A cached copy counts; else ask the Hub."""
    from huggingface_hub import auth_check
    from huggingface_hub.errors import GatedRepoError, HfHubHTTPError, RepositoryNotFoundError

    if _hf_cached(model, "config.yaml"):
        return True, "downloaded"
    try:
        auth_check(model, token=token)
        return True, "access granted (downloads on first use)"
    except GatedRepoError:
        return False, "terms not accepted for this account"
    except RepositoryNotFoundError:
        return False, "not signed in, or no access"
    except (HfHubHTTPError, OSError) as e:
        return False, f"could not reach huggingface.co ({type(e).__name__})"


def doctor() -> dict:
    from huggingface_hub import get_token

    from .asr import MLX_MODELS
    from .pipeline import DIARIZATION_MODEL, hf_token

    checks = []
    ffmpeg = shutil.which("ffmpeg")
    checks.append(
        _check(
            "ffmpeg",
            "ffmpeg (reads audio and video files)",
            bool(ffmpeg),
            ffmpeg or "not found on PATH",
            "Install it with Homebrew: brew install ffmpeg",
        )
    )
    token = hf_token() or get_token()
    checks.append(
        _check(
            "hf_login",
            "Hugging Face sign-in",
            bool(token),
            "signed in" if token else "no token",
            "In Terminal: hf auth login (paste a read token from https://huggingface.co/settings/tokens)",
        )
    )
    ok, detail = diarization_access(DIARIZATION_MODEL, token)
    checks.append(
        _check(
            "pyannote",
            "Speaker model access (pyannote community-1)",
            ok,
            detail,
            f"Open https://huggingface.co/{DIARIZATION_MODEL}, click 'Agree and access repository' "
            "with the account you signed in with, then check again.",
        )
    )
    whisper = _hf_cached(MLX_MODELS["large-v3"], "config.json")
    checks.append(
        _check(
            "models",
            "Whisper and word-timing models",
            whisper,
            ("Whisper downloaded" if whisper else "Whisper downloads on first run (about 3 GB)")
            + "; each language's word-timing model downloads the first time it is used",
            required=False,
        )
    )
    nemotron_ok, nemotron_detail = False, ""
    try:
        from .nemotron import binary, model_path

        nemotron_detail = f"{binary()} with {Path(model_path()).name}"
        nemotron_ok = True
    except SystemExit as e:
        nemotron_detail = str(e)
    checks.append(
        _check(
            "nemotron",
            "Nemotron engine (optional)",
            nemotron_ok,
            nemotron_detail,
            "See 'Nemotron' in the README to set it up.",
            required=False,
        )
    )
    return {
        "version": __version__,
        "ok": all(c["ok"] for c in checks if c["required"]),
        "engines": ["whisper", *(["nemotron"] if nemotron_ok else [])],
        "checks": checks,
    }
