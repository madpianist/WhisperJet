"""Reading audio from audio and video files with ffmpeg."""

from __future__ import annotations

import json
import shutil
import subprocess
from pathlib import Path

import numpy as np

SAMPLE_RATE = 16000

AUDIO_EXT = {".mp3", ".wav", ".m4a", ".flac", ".ogg", ".oga", ".aac", ".wma", ".opus", ".aif", ".aiff", ".caf"}
VIDEO_EXT = {".mp4", ".mov", ".m4v", ".mkv", ".webm", ".avi", ".wmv", ".mpg", ".mpeg", ".ts", ".mts", ".m2ts", ".3gp"}
MEDIA_EXT = AUDIO_EXT | VIDEO_EXT


class MediaError(RuntimeError):
    """A file ffmpeg cannot read, or one with no sound to transcribe."""


def is_media(path: Path) -> bool:
    return path.suffix.lower() in MEDIA_EXT


def _ffmpeg(tool: str = "ffmpeg") -> str:
    exe = shutil.which(tool)
    if not exe:
        raise MediaError(f"{tool} not found on PATH (install it with: brew install ffmpeg)")
    return exe


def streams(path: Path) -> list[str]:
    """The codec types of the file's streams, e.g. ["video", "audio"], via ffprobe."""
    cmd = [_ffmpeg("ffprobe"), "-v", "error", "-show_entries", "stream=codec_type", "-of", "json", str(path)]
    run = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if run.returncode != 0:
        raise MediaError(f"Cannot read {path.name}: {_last_line(run.stderr) or 'not an audio or video file'}")
    return [s.get("codec_type", "") for s in json.loads(run.stdout or "{}").get("streams", [])]


def load_audio(path: Path, sr: int = SAMPLE_RATE) -> np.ndarray:
    """Decode the sound of an audio or video file to 16 kHz mono float32.

    For a video, only the audio track is decoded (-vn): the picture is never touched,
    so a long video costs about the same as its soundtrack. A file with several audio
    tracks uses ffmpeg's default choice (the one with the most channels).
    """
    kinds = streams(path)
    if "audio" not in kinds:
        what = "This video has" if "video" in kinds else f"{path.name} has"
        raise MediaError(f"{what} no audio track, so there is nothing to transcribe.")
    cmd = [_ffmpeg(), "-nostdin", "-threads", "0", "-i", str(path), "-vn", "-sn", "-dn"]
    cmd += ["-f", "s16le", "-ac", "1", "-acodec", "pcm_s16le", "-ar", str(sr), "-"]
    run = subprocess.run(cmd, capture_output=True, check=False)
    if run.returncode != 0:
        raise MediaError(f"Cannot decode the audio of {path.name}: {_last_line(run.stderr.decode(errors='replace'))}")
    return np.frombuffer(run.stdout, np.int16).astype(np.float32) / 32768.0


def _last_line(text: str) -> str:
    lines = [ln.strip() for ln in text.strip().splitlines() if ln.strip()]
    return lines[-1] if lines else ""
