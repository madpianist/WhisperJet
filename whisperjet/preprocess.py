"""Optional audio preprocessing: vocal separation (Demucs) and Silero voice activity detection."""

from __future__ import annotations

import logging
from pathlib import Path

import numpy as np

log = logging.getLogger("whisperjet")

SAMPLE_RATE = 16000


def separate_vocals(audio: np.ndarray, cache: Path, device: str) -> np.ndarray:
    """Return the vocals stem of `audio` (16 kHz mono) using htdemucs; cached as a wav file.

    Removes music and much of the background noise. Timestamps are unchanged.
    """
    from whisperx.audio import load_audio

    if cache.exists():
        return load_audio(str(cache))
    import torch
    import torchaudio.functional as F
    from demucs.api import Separator, save_audio

    def run(dev: str):
        sep = Separator(model="htdemucs", device=dev, progress=False)
        _, stems = sep.separate_tensor(torch.from_numpy(audio)[None, :], sr=SAMPLE_RATE)
        vocals = stems["vocals"].mean(0, keepdim=True).cpu()
        return F.resample(vocals, sep.samplerate, SAMPLE_RATE)

    try:
        vocals = run(device)
    except (RuntimeError, NotImplementedError) as e:
        if device != "mps":
            raise
        log.warning("vocal separation failed on MPS (%s); retrying on CPU", str(e).splitlines()[0])
        vocals = run("cpu")
    save_audio(vocals, cache, samplerate=SAMPLE_RATE)
    return vocals[0].numpy()[: len(audio)].astype(np.float32)


def silero_speech(audio: np.ndarray, min_silence: float = 0.5, pad: float = 0.2) -> list[tuple[float, float]]:
    """Speech (start, end) spans in seconds from the Silero VAD bundled with faster-whisper."""
    from faster_whisper.vad import VadOptions, get_speech_timestamps

    spans = get_speech_timestamps(
        audio, VadOptions(min_silence_duration_ms=int(min_silence * 1000), speech_pad_ms=int(pad * 1000))
    )
    return [(s["start"] / SAMPLE_RATE, s["end"] / SAMPLE_RATE) for s in spans]
