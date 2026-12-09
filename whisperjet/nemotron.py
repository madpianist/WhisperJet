"""NVIDIA Nemotron 3.5 Transcribe as an alternative ASR engine, run by NeMo-Speech.cpp.

The 30B speech-LLM stays loaded in a local `nemo-speech serve` process (Metal on
Apple Silicon); each speech region is sent to its OpenAI-style chat completions
endpoint and comes back as text with word times, which we group into
sentence-sized segments for the wav2vec2 word aligner, like Whisper's output.

Setup (once): build NeMo-Speech.cpp with the `metal-server` preset and download a
GGUF decoder plus its encoder file into one folder; see the README. Locations come
from NEMO_SPEECH_BIN and NEMOTRON_MODEL, or the defaults below.
"""

from __future__ import annotations

import atexit
import base64
import io
import json
import logging
import os
import shutil
import socket
import subprocess
import time
import urllib.error
import urllib.request
import wave
from collections.abc import Callable
from pathlib import Path

import numpy as np

from .regions import Region

log = logging.getLogger("whisperjet")

SAMPLE_RATE = 16000
DEFAULT_BIN = Path.home() / "models/NeMo-Speech.cpp/build/metal-server/bin/nemo-speech"
DEFAULT_MODEL = Path.home() / "models/nemotron/NVIDIA-Nemotron-3.5-Transcribe-30B-A4B-Q8_0.gguf"
LANGUAGE_NAMES = {"es": "Spanish", "en": "English", "fr": "French", "pt": "Portuguese", "it": "Italian", "de": "German"}


def binary() -> str:
    found = os.environ.get("NEMO_SPEECH_BIN") or shutil.which("nemo-speech")
    path = Path(found) if found else DEFAULT_BIN
    if not path.exists():
        raise SystemExit(f"nemo-speech not found (looked at {path}). Build NeMo-Speech.cpp or set NEMO_SPEECH_BIN.")
    return str(path)


def model_path() -> str:
    path = Path(os.environ.get("NEMOTRON_MODEL") or DEFAULT_MODEL)
    if not path.exists():
        raise SystemExit(f"Nemotron model not found at {path}. Download it or set NEMOTRON_MODEL.")
    return str(path)


def _whisper_language_name(code: str) -> str | None:
    try:
        from mlx_whisper.tokenizer import LANGUAGES
    except ImportError:
        return None
    name = LANGUAGES.get(code)
    return name.title() if name else None


def instruction(language: str, prompt: str | None) -> str | None:
    """Prompt for the speech-LLM: the server's default when no context is given, else the model card's
    "names and terms" instruction with the language spelled out (a custom instruction replaces the default)."""
    if not prompt:
        return None
    lang = LANGUAGE_NAMES.get(language) or _whisper_language_name(language)
    said = f" The speech is in {lang}; do not translate." if lang else ""
    return f"Transcribe with punctuation and capitalization.{said} Context terms: {prompt}"


def wav_bytes(audio: np.ndarray) -> bytes:
    pcm = (np.clip(audio, -1.0, 1.0) * 32767).astype("<i2").tobytes()
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SAMPLE_RATE)
        w.writeframes(pcm)
    return buf.getvalue()


def request_body(audio: np.ndarray, language: str, prompt: str | None) -> dict:
    content: list[dict] = []
    text = instruction(language, prompt)
    if text:
        content.append({"type": "text", "text": text})
    data = base64.b64encode(wav_bytes(audio)).decode()
    content.append({"type": "input_audio", "input_audio": {"data": data, "format": "wav"}})
    return {
        "model": "salm",
        "language": language,
        "temperature": 0,
        "timestamp_granularities": ["word"],
        "messages": [{"role": "user", "content": content}],
    }


def parse_response(resp: dict, offset: float, region_end: float) -> tuple[list[dict], list[dict]]:
    """(segments, words) on the full-file timeline from a chat completion.

    The whole window becomes one segment: Nemotron's own word times can be off by
    seconds, so the wav2vec2 aligner times the words within the window.
    Words keep Nemotron's own times and speaker labels, for comparison.
    """
    tr = resp.get("transcription") or {}
    text = " ".join((tr.get("text") or resp["choices"][0]["message"].get("content") or "").split())
    words = [
        {
            "word": w["word"],
            "start": round(offset + w["start"], 3),
            "end": round(offset + w["end"], 3),
            "speaker": w.get("speaker"),
        }
        for w in tr.get("words") or []
        if w.get("word", "").strip()
    ]
    segments = [{"start": round(offset, 3), "end": round(region_end, 3), "text": text}] if text else []
    return segments, words


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Server:
    """A `nemo-speech serve` subprocess with the model loaded, or an already running server (NEMOTRON_URL)."""

    def __init__(self, url: str | None = None):
        self.url = url or os.environ.get("NEMOTRON_URL")
        self.proc: subprocess.Popen | None = None

    def start(self) -> Server:
        if self.url:
            return self
        port = _free_port()
        self.url = f"http://127.0.0.1:{port}"
        cmd = [binary(), "serve", "--asr-model", model_path(), "--host", "127.0.0.1", "--port", str(port)]
        log.info("starting Nemotron server (loading the model takes a minute)")
        self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        deadline = time.time() + 900
        while time.time() < deadline:
            if self.proc.poll() is not None:
                raise RuntimeError(f"nemo-speech serve exited: {self.proc.stderr.read()[-2000:]}")
            try:
                with urllib.request.urlopen(f"{self.url}/v1/models", timeout=2) as r:
                    if r.status == 200:
                        return self
            except (urllib.error.URLError, OSError):
                time.sleep(2)
        raise RuntimeError("Nemotron server did not start within 15 minutes")

    def stop(self) -> None:
        if self.proc is not None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=30)
            except subprocess.TimeoutExpired:
                self.proc.kill()

    def transcribe(self, audio: np.ndarray, language: str, prompt: str | None) -> dict:
        body = json.dumps(request_body(audio, language, prompt)).encode()
        req = urllib.request.Request(
            f"{self.url}/v1/chat/completions", data=body, headers={"Content-Type": "application/json"}
        )
        try:
            with urllib.request.urlopen(req, timeout=3600) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            raise RuntimeError(f"Nemotron request failed ({e.code}): {e.read()[:500]!r}") from None


_SERVER: Server | None = None


def shared_server() -> Server:
    """One server per process: loading the 30B model takes a while, so it is reused and stopped at exit."""
    global _SERVER
    if _SERVER is None:
        _SERVER = Server().start()
        atexit.register(_SERVER.stop)
    return _SERVER


def transcribe_nemotron(
    audio: np.ndarray,
    language: str = "es",
    initial_prompt: str | None = None,
    clips: list[Region] | None = None,
    max_region: float = 3000.0,
    on_progress: Callable[[float], None] | None = None,
) -> dict:
    """Whisperx-style result; also returns Nemotron's own word list (with its speakers) under "nemotron_words"."""
    regions = clips or [(0.0, len(audio) / SAMPLE_RATE)]
    # The server takes up to one hour per request; split longer regions.
    chunks = [(s + i, min(e, s + i + max_region)) for s, e in regions for i in np.arange(0, e - s, max_region)]
    segments: list[dict] = []
    words: list[dict] = []
    server = shared_server()
    total = sum(e - s for s, e in chunks) or 1.0
    done = 0.0
    for start, end in chunks:
        chunk = audio[int(start * SAMPLE_RATE) : int(end * SAMPLE_RATE)]
        done += end - start
        if len(chunk) >= 320:
            segs, ws = parse_response(server.transcribe(chunk, language, initial_prompt), float(start), float(end))
            segments += segs
            words += ws
        if on_progress:
            on_progress(done / total)
    return {"language": language, "segments": segments, "nemotron_words": words}
