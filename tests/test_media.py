"""Reading the sound of audio and video files (needs ffmpeg; skipped without it)."""

import shutil
import subprocess
from pathlib import Path

import numpy as np
import pytest

from whisperjet.cli import collect, out_dirs
from whisperjet.media import MediaError, is_media, load_audio, streams

needs_ffmpeg = pytest.mark.skipif(not (shutil.which("ffmpeg") and shutil.which("ffprobe")), reason="needs ffmpeg")


def ffmpeg(*args: str) -> None:
    subprocess.run(["ffmpeg", "-loglevel", "error", "-y", *args], check=True)


def video(path: Path, seconds: float = 2.0, audio: bool = True) -> Path:
    """A small synthetic video: a test pattern, plus a 440 Hz tone when audio=True."""
    args = ["-f", "lavfi", "-i", f"testsrc2=size=160x120:rate=10:duration={seconds}"]
    if audio:
        args += ["-f", "lavfi", "-i", f"sine=frequency=440:sample_rate=48000:duration={seconds}", "-ac", "2"]
    ffmpeg(*args, "-pix_fmt", "yuv420p", "-shortest", str(path))
    return path


@needs_ffmpeg
@pytest.mark.parametrize("ext", [".mp4", ".mov", ".mkv", ".webm"])
def test_video_soundtrack_is_decoded(tmp_path, ext):
    f = video(tmp_path / f"clip{ext}")
    assert set(streams(f)) == {"video", "audio"}
    audio = load_audio(f)
    assert audio.dtype == np.float32
    assert abs(len(audio) / 16000 - 2.0) < 0.1
    # A 440 Hz tone: about 880 zero crossings per second, and clearly not silence.
    crossings = np.count_nonzero(np.diff(np.signbit(audio))) / 2.0  # over 2 s, so per second
    assert 800 < crossings < 960
    assert np.abs(audio).max() > 0.05


@needs_ffmpeg
def test_video_without_sound_says_so(tmp_path):
    f = video(tmp_path / "silent.mp4", audio=False)
    with pytest.raises(MediaError, match="no audio track"):
        load_audio(f)


@needs_ffmpeg
def test_not_media(tmp_path):
    f = tmp_path / "notes.mp4"
    f.write_text("not a video")
    with pytest.raises(MediaError, match="Cannot read notes.mp4"):
        load_audio(f)


def test_folder_scan_picks_up_video(tmp_path):
    for name in ["a.mp3", "b.MP4", "c.mkv", "d.webm", "e.mov", "notes.txt", "f.srt", ".hidden.mp4"]:
        (tmp_path / name).write_bytes(b"")
    assert [f.name for f in collect([str(tmp_path)])] == ["a.mp3", "b.MP4", "c.mkv", "d.webm", "e.mov"]
    assert is_media(Path("x.M4V")) and not is_media(Path("x.srt"))


def test_same_name_files_get_their_own_folders():
    files = [Path("a/interview.mp4"), Path("b/interview.WAV"), Path("c/other.mp3")]
    assert out_dirs(files, Path("out")) == [Path("out/interview.mp4"), Path("out/interview.wav"), Path("out/other")]
