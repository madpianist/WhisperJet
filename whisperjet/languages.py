"""Per-language choices: which language to transcribe, which word aligner times it, how speakers are named.

Kept free of heavy imports (no torch, MLX or WhisperX) so it is cheap to import and easy to test;
the callers pass in the tables those libraries define.
"""

from __future__ import annotations

from collections.abc import Mapping

AUTO = "auto"

# Word aligners we prefer over WhisperX's per-language defaults. Spanish is the
# most tested language, always with this model rather than WhisperX's default
# (VOXPOPULI_ASR_BASE_10K_ES).
PREFERRED_ALIGN_MODELS = {
    "es": "jonatasgrosman/wav2vec2-large-xlsr-53-spanish",
}

# The default speaker label ("Speaker 1"); English for languages not listed.
SPEAKER_WORD = {
    "ca": "Parlant",
    "de": "Sprecher",
    "en": "Speaker",
    "es": "Hablante",
    "fr": "Locuteur",
    "it": "Parlante",
    "nl": "Spreker",
    "pt": "Falante",
}


def normalize(language: str | None, known: Mapping[str, str], names: Mapping[str, str] | None = None) -> str:
    """A Whisper language code ("en"), or AUTO.

    `known` maps codes to names (Whisper's LANGUAGES), `names` maps names to codes
    (Whisper's TO_LANGUAGE_CODE), so "English" and "english" work too. Raises
    ValueError for anything else.
    """
    value = (language or "").strip().lower()
    if value in ("", AUTO, "detect"):
        return AUTO
    if value in known:
        return value
    if names and value in names:
        return names[value]
    raise ValueError(f"unknown language {language!r}; use a code such as en, es or fr, or 'auto' to detect it")


def align_model_for(language: str, explicit: str | None, defaults: Mapping[str, str]) -> str | None:
    """The wav2vec2 model that times words in this language, or None when there is none.

    An explicit choice wins, then our preference, then WhisperX's default (`defaults`).
    """
    return explicit or PREFERRED_ALIGN_MODELS.get(language) or defaults.get(language)


def speaker_word(language: str | None) -> str:
    return SPEAKER_WORD.get(language or "", SPEAKER_WORD["en"])
