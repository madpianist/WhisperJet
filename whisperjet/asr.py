"""Whisper on the Apple GPU via MLX. Returns a whisperx-style result: {"language", "segments": [{start, end, text}]}."""

from __future__ import annotations

import contextlib
import functools
import logging
import sys
import types
from collections.abc import Callable

import numpy as np

from .regions import Region, sample_windows

SAMPLE_RATE = 16000

log = logging.getLogger(__name__)

MLX_MODELS = {
    "large-v3": "mlx-community/whisper-large-v3-mlx",
    "large-v3-turbo": "mlx-community/whisper-large-v3-turbo",
}

# Settings that reduce Whisper's classic long-form failure modes (looping and
# hallucinated text in noise/silence) at a small cost in speed.
ANTI_HALLUCINATION = {
    "temperature": (0.0, 0.2, 0.4, 0.6, 0.8, 1.0),
    "compression_ratio_threshold": 2.4,
    "logprob_threshold": -1.0,
    "no_speech_threshold": 0.6,
    "condition_on_previous_text": False,
}


@functools.lru_cache(maxsize=1)
def numeral_symbol_tokens() -> tuple[int, ...]:
    """Whisper large-v3 tokens that contain a digit or a number-like symbol.

    Suppressing them makes Whisper write numbers out in words ("thirty years", "treinta años"),
    which the wav2vec2 aligner can time, so those words get a proper speaker too.
    """
    from mlx_whisper.tokenizer import get_tokenizer

    tok = get_tokenizer(multilingual=True, num_languages=100)
    symbols = set("0123456789%$€£°")
    return tuple(i for i in range(tok.eot) if symbols & set(tok.decode([i])))


def detect_language(audio: np.ndarray, model: str = "large-v3", clips: list[Region] | None = None) -> tuple[str, float]:
    """Whisper's language guess for the recording: (code, probability).

    Whisper only listens to 30 s at a time, so we score a few 30 s samples of speech
    spread over the file (silence and music left out when clips are given) and add
    up their language probabilities.
    """
    import mlx.core as mx
    from mlx_whisper.audio import N_FRAMES, N_SAMPLES, log_mel_spectrogram, pad_or_trim
    from mlx_whisper.transcribe import ModelHolder

    whisper = ModelHolder.get_model(MLX_MODELS.get(model, model), mx.float16)
    samples = sample_windows(clips or [(0.0, len(audio) / SAMPLE_RATE)])
    totals: dict[str, float] = {}
    for spans in samples:
        chunk = np.concatenate([audio[int(s * SAMPLE_RATE) : int(e * SAMPLE_RATE)] for s, e in spans])
        mel = log_mel_spectrogram(chunk, n_mels=whisper.dims.n_mels, padding=N_SAMPLES)
        _, probs = whisper.detect_language(pad_or_trim(mel, N_FRAMES, axis=-2).astype(mx.float16))
        for lang, p in probs.items():
            totals[lang] = totals.get(lang, 0.0) + float(p)
    if not totals:
        raise ValueError("no speech to detect the language from; choose the language instead")
    lang = max(totals, key=totals.get)
    return lang, totals[lang] / len(samples)


class _Bar:
    """Stands in for mlx-whisper's tqdm bar and reports the fraction of frames decoded."""

    def __init__(self, total, report):
        self.total, self.n, self.report = total or 1, 0, report

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False

    def update(self, n):
        self.n += n
        self.report(min(1.0, self.n / self.total))


@contextlib.contextmanager
def _frame_progress(report: Callable[[float], None] | None):
    """Route mlx-whisper's progress bar (shown with verbose=False) to `report` instead of the terminal."""
    if report is None:
        yield None
        return
    mod = sys.modules["mlx_whisper.transcribe"]
    saved = mod.tqdm
    mod.tqdm = types.SimpleNamespace(tqdm=lambda total=None, **_: _Bar(total, report))
    try:
        yield False
    finally:
        mod.tqdm = saved


def transcribe_mlx(
    audio: np.ndarray,
    model: str = "large-v3",
    language: str = "en",
    initial_prompt: str | None = None,
    clips: list[Region] | None = None,
    beam_size: int | None = None,
    numbers_as_words: bool = False,
    on_progress: Callable[[float], None] | None = None,
) -> dict:
    """on_progress(fraction) is called after each region, weighted by its length."""
    import mlx_whisper

    repo = MLX_MODELS.get(model, model)
    opts = dict(ANTI_HALLUCINATION)
    if numbers_as_words:
        # -1 keeps Whisper's default suppression of non-speech symbols.
        opts["suppress_tokens"] = [-1, *numeral_symbol_tokens()]
    if beam_size:
        # mlx-whisper does not implement beam search yet; greedy + temperature fallback.
        log.warning("beam search is not supported by mlx-whisper; using greedy decoding")

    # mlx-whisper 0.4.3 accepts clip_timestamps but never seeks past the gap between
    # clips, so the gaps get transcribed anyway. Transcribe each region as its own
    # slice instead, and shift its timestamps back onto the full-file timeline.
    regions = clips or [(0.0, len(audio) / SAMPLE_RATE)]
    segments = []
    total = sum(e - s for s, e in regions) or 1.0
    done = 0.0
    for start, end in regions:
        chunk = audio[int(start * SAMPLE_RATE) : int(end * SAMPLE_RATE)]
        before = done
        done += end - start
        if len(chunk) < SAMPLE_RATE // 10:
            continue
        within = (lambda f, b=before, n=end - start: on_progress((b + f * n) / total)) if on_progress else None
        with _frame_progress(within) as verbose:
            result = mlx_whisper.transcribe(
                chunk,
                path_or_hf_repo=repo,
                language=language,
                task="transcribe",
                initial_prompt=initial_prompt,
                word_timestamps=False,
                verbose=verbose,
                **opts,
            )
        for s in result["segments"]:
            text = s["text"].strip()
            if text:
                segments.append(
                    {
                        "start": round(start + float(s["start"]), 3),
                        "end": round(min(end, start + float(s["end"])), 3),
                        "text": text,
                    }
                )
        if on_progress:
            on_progress(done / total)
    return {"language": language, "segments": segments}
