"""End-to-end: audio (or a video's soundtrack) -> diarization -> ASR on speech regions -> word alignment -> speaker turns."""

from __future__ import annotations

import functools
import hashlib
import json
import logging
import os
import time
import warnings
from dataclasses import asdict, dataclass, field, replace
from pathlib import Path

from . import asr as asr_mod
from . import languages, progress
from .devices import torch_device
from .media import load_audio
from .preprocess import separate_vocals, silero_speech
from .regions import speech_coverage, speech_regions, split_regions, untranscribed_speech
from .turns import build_turns, interpolate_words, join_words, rename_speakers, speaker_summary
from .writers import WRITERS, txt_header, write_json, write_rttm, write_txt

log = logging.getLogger("whisperjet")

# pyannote warns at import when torchcodec can't find a supported FFmpeg (Homebrew
# ships a newer one than torchcodec 0.7 supports). Harmless here: audio is always
# decoded by ffmpeg via whisperx and handed to pyannote as an in-memory waveform.
warnings.filterwarnings("ignore", message=r"\s*torchcodec is not installed correctly")

SAMPLE_RATE = 16000
DIARIZATION_MODEL = "pyannote/speaker-diarization-community-1"

# How readily the clustering opens a new speaker when the count is not given: VBx's
# Fa (acoustic-feature scaling). pyannote's own default is 0.07, which merged similar
# voices in our tests (3 voices found as 2); 0.2 found the right count on all six
# test recordings (2, 3 and 6 speakers, clean and noisy, 5 to 68 minutes).
SPEAKER_SENSITIVITY = {"low": 0.07, "normal": 0.2, "high": 0.3}
DEFAULT_MIN_SPEAKERS = 2
# No upper bound by default: pyannote's VBx clustering counts the speakers itself, and
# any max_speakers it is given is enforced by re-clustering into exactly that many
# (so a cap silently merges real speakers whenever a recording has more).
DEFAULT_MAX_SPEAKERS = None


@dataclass
class Options:
    # A Whisper language code (en, es, fr, ...), or "auto" to detect it from the audio.
    language: str = languages.AUTO
    engine: str = "whisper"
    model: str = "large-v3"
    initial_prompt: str | None = None
    num_speakers: int | None = None
    min_speakers: int | None = None
    max_speakers: int | None = None
    speaker_sensitivity: str = "normal"
    diarization_model: str = DIARIZATION_MODEL
    # wav2vec2 word aligner; None picks one for the language (see languages.align_model_for).
    align_model: str | None = None
    device: str = "auto"
    clip_to_speech: bool = True
    silero_vad: bool = False
    separate_vocals: bool = False
    sentence_realign: bool = True
    numbers_as_words: bool = False
    max_gap: float = 1.5
    speaker_names: dict[str, str] = field(default_factory=dict)
    formats: list[str] = field(default_factory=lambda: ["txt", "srt", "vtt", "json"])
    hf_token: str | None = None
    force: bool = False


def _cache_key(*parts) -> str:
    return hashlib.sha1(json.dumps(parts, sort_keys=True, default=str).encode()).hexdigest()[:10]


def _load_json(p: Path):
    return json.loads(p.read_text(encoding="utf-8")) if p.exists() else None


def _save_json(obj, p: Path) -> None:
    p.write_text(json.dumps(obj, ensure_ascii=False, indent=1), encoding="utf-8")


def _on_device(fn, device: str, stage: str):
    """Run fn(device); if Apple's MPS backend chokes on an op, retry on CPU."""
    try:
        return fn(device)
    except (RuntimeError, NotImplementedError) as e:
        if device != "mps":
            raise
        log.warning("%s failed on MPS (%s); retrying on CPU", stage, str(e).splitlines()[0])
        return fn("cpu")


@functools.lru_cache(maxsize=2)
def load_diarization_pipeline(model: str, token: str | None):
    """Load (once per run) the gated pyannote pipeline, with a readable error on auth failure."""
    from huggingface_hub.errors import GatedRepoError, RepositoryNotFoundError
    from pyannote.audio import Pipeline

    help_text = (
        f"Cannot download {model}. Accept the model terms at https://huggingface.co/{model} "
        "(click 'Agree and access repository'), then sign in with the same account: run `hf auth login`, "
        "or put HF_TOKEN=hf_... in .env, or pass --hf-token. Tokens: https://huggingface.co/settings/tokens"
    )
    if not token:
        log.debug("No HF_TOKEN set; using the `hf auth login` token if there is one")
    try:
        pipe = Pipeline.from_pretrained(model, token=token)
    except (GatedRepoError, RepositoryNotFoundError) as e:
        raise SystemExit(f"{help_text}\n({type(e).__name__})") from None
    if pipe is None:
        raise SystemExit(help_text)
    return pipe


def speaker_bounds(opts: Options) -> tuple[int | None, int | None, int | None]:
    """(num, min, max) speakers for pyannote: an exact count wins; otherwise at least 2, no upper bound."""
    if opts.num_speakers:
        return opts.num_speakers, None, None
    lo = opts.min_speakers or DEFAULT_MIN_SPEAKERS
    hi = opts.max_speakers or DEFAULT_MAX_SPEAKERS
    return None, (min(lo, hi) if hi else lo), hi


def diarize(audio, opts: Options, device: str) -> list[dict]:
    import torch

    def run(dev: str):
        pipe = load_diarization_pipeline(opts.diarization_model, opts.hf_token)
        pipe.to(torch.device(dev))
        if hasattr(pipe.clustering, "Fa"):
            pipe.clustering.Fa = SPEAKER_SENSITIVITY[opts.speaker_sensitivity]
        n, lo, hi = speaker_bounds(opts)
        out = pipe(
            {"waveform": torch.from_numpy(audio[None, :]), "sample_rate": SAMPLE_RATE},
            hook=progress.diarization_hook(progress.get()) if progress.get().enabled else None,
            num_speakers=n,
            min_speakers=lo,
            max_speakers=hi,
        )
        # community-1 also offers an "exclusive" view (one speaker at a time) that is
        # better suited to aligning with words; keep both.
        rows = [
            {"start": float(seg.start), "end": float(seg.end), "speaker": spk}
            for seg, _, spk in out.speaker_diarization.itertracks(yield_label=True)
        ]
        if hi and hi > 1 and len({r["speaker"] for r in rows}) >= hi:
            log.warning(
                "found %d speakers, the most allowed by --max-speakers; "
                "if the recording has more, raise or drop the limit",
                hi,
            )
        excl = getattr(out, "exclusive_speaker_diarization", None)
        excl_rows = (
            [
                {"start": float(seg.start), "end": float(seg.end), "speaker": spk}
                for seg, _, spk in excl.itertracks(yield_label=True)
            ]
            if excl is not None
            else rows
        )
        return {"regular": rows, "exclusive": excl_rows}

    return _on_device(run, device, "diarization")


def check_language(language: str) -> str:
    """The Whisper code for a language given as a code or name ("English"), or "auto"; else SystemExit."""
    from mlx_whisper.tokenizer import LANGUAGES, TO_LANGUAGE_CODE

    try:
        return languages.normalize(language, LANGUAGES, TO_LANGUAGE_CODE)
    except ValueError as e:
        raise SystemExit(str(e)) from None


def align_model_name(language: str, explicit: str | None) -> str | None:
    """The word aligner for this language, or None when WhisperX has none."""
    from whisperx.alignment import DEFAULT_ALIGN_MODELS_HF, DEFAULT_ALIGN_MODELS_TORCH

    return languages.align_model_for(language, explicit, {**DEFAULT_ALIGN_MODELS_TORCH, **DEFAULT_ALIGN_MODELS_HF})


@functools.lru_cache(maxsize=2)
def load_align_model(language: str, device: str, model_name: str):
    import whisperx

    return whisperx.load_align_model(language, device, model_name=model_name)


def detect_language(audio, opts: Options, clips) -> tuple[str, float]:
    """Whisper's guess at the recording's language. Nemotron has no detector, so Whisper turbo does it there."""
    model = opts.model if opts.engine == "whisper" else "large-v3-turbo"
    return asr_mod.detect_language(audio, model=model, clips=clips)


ALIGN_BATCH = 20  # segments per whisperx.align call (each segment is aligned on its own anyway)


def align(result: dict, audio, opts: Options, device: str, stage: str = "alignment") -> dict:
    import whisperx

    report = progress.get()
    segs = result["segments"]
    model_name = align_model_name(opts.language, opts.align_model)
    if model_name is None:
        # No aligner for this language: spread each segment's time over its words.
        report.stage(stage, 1.0)
        out = interpolate_words(segs)
        return {
            "segments": out,
            "word_segments": [w for seg in out for w in seg["words"]],
            "language": result.get("language", opts.language),
        }

    def run(dev: str):
        model, meta = load_align_model(opts.language, dev, model_name)
        out: list[dict] = []
        for i in range(0, len(segs), ALIGN_BATCH):
            part = whisperx.align(segs[i : i + ALIGN_BATCH], model, meta, audio, dev, return_char_alignments=False)
            out += part["segments"]
            report.stage(stage, min(1.0, (i + ALIGN_BATCH) / len(segs)))
        return {"segments": out, "word_segments": [w for seg in out for w in seg.get("words", [])]}

    aligned = _on_device(run, device, "alignment")
    aligned["language"] = result.get("language", opts.language)
    return aligned


def run_asr(audio, opts: Options, clips, diar_turns=None, stage: str = "asr") -> dict:
    """Transcribe the given regions with the chosen engine; whisperx-style result."""
    report = progress.get()

    def on_progress(frac: float) -> None:
        report.stage(stage, frac)

    if opts.engine == "nemotron":
        from .nemotron import transcribe_nemotron

        # Short windows: the aligner times each window's text, and in our tests Nemotron
        # kept Spanish numbers in Spanish on short windows but wrote "thirty years" on long ones.
        if clips is not None and diar_turns:
            clips = split_regions(clips, diar_turns, max_len=30.0)
        return transcribe_nemotron(
            audio, language=opts.language, initial_prompt=opts.initial_prompt, clips=clips, on_progress=on_progress
        )
    return asr_mod.transcribe_mlx(
        audio,
        model=opts.model,
        language=opts.language,
        initial_prompt=opts.initial_prompt,
        clips=clips,
        numbers_as_words=opts.numbers_as_words,
        on_progress=on_progress,
    )


MAX_WORD_SEC = 1.5


def cap_word_durations(segments: list[dict], max_dur: float = MAX_WORD_SEC) -> int:
    """Shorten implausibly long words (no spoken word lasts over 2 s).

    When Whisper skips speech, its segment still spans the skipped audio and the
    aligner stretches the last word across it ("principales..." over 11 s). Capping
    the word exposes the stretch as untranscribed speech for the second pass.
    """
    n = 0
    for seg in segments:
        for w in seg.get("words", []):
            if "start" in w and "end" in w and w["end"] - w["start"] > max_dur:
                w["end"] = round(w["start"] + max_dur, 3)
                n += 1
    return n


def _word_spans(segments: list[dict]) -> list[tuple[float, float]]:
    return [(w["start"], w["end"]) for seg in segments for w in seg.get("words", []) if "start" in w and "end" in w]


def _drop_overlapping_words(segments: list[dict], existing: list[tuple[float, float]]) -> list[dict]:
    """Keep only words of a second-pass transcript that don't overlap words we already have."""
    import bisect

    existing = sorted(existing)
    starts = [s for s, _ in existing]
    kept = []
    for seg in segments:
        words = []
        for w in seg.get("words", []):
            if "start" not in w:
                continue
            i = bisect.bisect_right(starts, w["end"])
            if i and existing[i - 1][1] > w["start"]:
                continue
            words.append(w)
        if words:
            kept.append({**seg, "start": words[0]["start"], "end": words[-1]["end"], "words": words})
    return kept


def transcribe_file(path: Path, out_root: Path, opts: Options, out_dir: Path | None = None) -> dict:
    """Transcribe one file into out_dir (default out_root/<file stem>); returns the JSON meta plus "outputs"."""
    import pandas as pd
    import whisperx

    requested = opts
    opts = replace(opts, language=check_language(opts.language))
    if opts.language == languages.AUTO and opts.engine != "whisper":
        log.info("Nemotron cannot detect the language; Whisper large-v3-turbo will (downloads once, ~1.6 GB)")
    stem = path.stem
    out_dir = out_dir or out_root / stem
    out_dir.mkdir(parents=True, exist_ok=True)
    device = torch_device(opts.device)
    timings: dict[str, float] = {}
    report = progress.get()
    stages = ["loading", "vocals" if opts.separate_vocals else None, "diarization"]
    stages += ["language" if opts.language == languages.AUTO else None, "asr", "alignment"]
    stages += ["second_pass" if opts.clip_to_speech else None, "writing"]
    report.begin(report.job, [s for s in stages if s])

    t0 = time.time()
    report.stage("loading")
    audio = load_audio(path)
    duration = len(audio) / SAMPLE_RATE
    log.info("%s: %.1f min of audio, device=%s", path.name, duration / 60, device)

    # 0. Optional: keep only the voice stem (drops music/background), cached as a wav.
    report.emit("audio", duration_sec=round(duration, 2), out_dir=str(out_dir))
    if opts.separate_vocals:
        report.stage("vocals")
        t = time.time()
        audio = separate_vocals(audio, out_dir / ".vocals.wav", device)
        timings["vocal_separation"] = time.time() - t
        log.info("vocal separation done")

    # 1. Diarization (who speaks when). Cached: it's independent of the ASR choice.
    dkey = _cache_key(
        opts.diarization_model,
        speaker_bounds(opts),
        SPEAKER_SENSITIVITY[opts.speaker_sensitivity],
        opts.separate_vocals,
    )
    dcache = out_dir / f".diarization-{dkey}.json"
    diar = None if opts.force else _load_json(dcache)
    report.stage("diarization", detail="cached" if diar is not None else None)
    if diar is None:
        t = time.time()
        diar = diarize(audio, opts, device)
        timings["diarization"] = time.time() - t
        _save_json(diar, dcache)
    n_spk = len({r["speaker"] for r in diar["regular"]})
    log.info("diarization: %d speakers, %d turns", n_spk, len(diar["regular"]))

    # 2. ASR only on speech regions (cuts hallucinations in silence/wind/noise).
    clips = None
    vad_stats = {}
    if opts.clip_to_speech and diar["regular"]:
        spans = [(r["start"], r["end"]) for r in diar["regular"]]
        clips = speech_regions(spans, total=duration)
        if opts.silero_vad:
            # Union with Silero VAD so quiet speech pyannote missed still gets transcribed.
            base = speech_coverage(clips)
            clips = speech_regions(spans + silero_speech(audio), total=duration)
            vad_stats = {"pyannote_sec": round(base, 1), "union_sec": round(speech_coverage(clips), 1)}
            log.info("Silero VAD adds %.1f s of audio to transcribe", vad_stats["union_sec"] - base)
        log.info("ASR on %d speech regions (%.0f%% of audio)", len(clips), 100 * speech_coverage(clips) / duration)

    # 1b. The language, when asked to detect it: Whisper scores a few samples of the speech.
    detected = None
    if opts.language == languages.AUTO:
        lkey = _cache_key(
            "language", opts.engine, opts.model if opts.engine == "whisper" else None, clips, opts.separate_vocals
        )
        lcache = out_dir / f".language-{lkey}.json"
        detected = None if opts.force else _load_json(lcache)
        report.stage("language", detail="cached" if detected is not None else None)
        if detected is None:
            t = time.time()
            code, prob = detect_language(audio, opts, clips)
            detected = {"language": code, "probability": round(prob, 3)}
            timings["language"] = time.time() - t
            _save_json(detected, lcache)
        opts = replace(opts, language=detected["language"])
        log.info("language: %s (%.0f%% sure)", detected["language"], 100 * detected["probability"])
    if align_model_name(opts.language, opts.align_model) is None:
        log.warning("no word aligner for language %r: word times are estimated within each sentence", opts.language)
    akey = _cache_key(
        opts.engine,
        opts.model if opts.engine == "whisper" else "nemotron",
        opts.language,
        opts.initial_prompt,
        clips,
        opts.separate_vocals,
        opts.numbers_as_words,
    )
    acache = out_dir / f".asr-{akey}.json"
    result = None if opts.force else _load_json(acache)
    report.stage("asr", detail="cached" if result is not None else None)
    if result is None:
        t = time.time()
        result = run_asr(audio, opts, clips, [(r["start"], r["end"]) for r in diar["regular"]])
        timings["asr"] = time.time() - t
        _save_json(result, acache)
    log.info("ASR: %d segments", len(result["segments"]))

    # 3. Word-level timestamps with a wav2vec2 aligner for the language.
    t = time.time()
    report.stage("alignment")
    aligned = align(result, audio, opts, device)
    cap_word_durations(aligned["segments"])
    timings["alignment"] = time.time() - t

    # 3b. Second pass over speech that got no words (Whisper sometimes skips a stretch).
    if clips is not None:
        report.stage("second_pass")
        gaps = untranscribed_speech(
            [(r["start"], r["end"]) for r in diar["exclusive"] or diar["regular"]], _word_spans(aligned["segments"])
        )
        if gaps:
            t = time.time()
            log.info("re-transcribing %d skipped speech stretches (%.0f s)", len(gaps), speech_coverage(gaps))
            gcache = out_dir / f".asr-gaps-{_cache_key(akey, gaps)}.json"
            extra = None if opts.force else _load_json(gcache)
            if extra is None:
                pad = [(max(0.0, s - 0.5), min(duration, e + 0.5)) for s, e in gaps]
                extra = run_asr(audio, opts, pad, stage="second_pass")
                _save_json(extra, gcache)
            if extra["segments"]:
                added = align(extra, audio, opts, device, stage="second_pass")["segments"]
                cap_word_durations(added)
                added = _drop_overlapping_words(added, _word_spans(aligned["segments"]))
                aligned["segments"] = sorted(aligned["segments"] + added, key=lambda seg: seg["start"])
                log.info("second pass added %d words", sum(len(seg["words"]) for seg in added))
            timings["second_pass"] = time.time() - t

    # 4. Speaker per word (exclusive diarization = one speaker per instant), then turns.
    report.stage("writing")
    ddf = pd.DataFrame(diar["exclusive"] or diar["regular"])
    aligned = whisperx.assign_word_speakers(ddf, aligned, fill_nearest=True)
    turns = rename_speakers(
        build_turns(aligned["segments"], max_gap=opts.max_gap, sentence_realign=opts.sentence_realign),
        opts.speaker_names,
        label=languages.speaker_word(opts.language),
    )

    timings["total"] = time.time() - t0
    meta = {
        "source": str(path.resolve()),
        "duration_sec": round(duration, 2),
        "speakers_detected": n_spk,
        "speakers": speaker_summary(turns),
        "language": opts.language,
        "language_probability": detected["probability"] if detected else None,
        "word_timing": "aligned" if align_model_name(opts.language, opts.align_model) else "estimated",
        "speech_regions": vad_stats or None,
        "options": {k: v for k, v in asdict(requested).items() if k != "hf_token"},
        "timings_sec": {k: round(v, 1) for k, v in timings.items()},
        "speed_x_realtime": round(duration / timings["total"], 1) if timings["total"] else None,
    }
    if "rttm" in opts.formats:
        write_rttm(diar["regular"], stem, out_dir / f"{stem}.rttm")
    # The JSON is always written: renaming speakers later works from it.
    outputs = write_outputs(turns, meta, out_dir, stem, list(dict.fromkeys([*opts.formats, "json"])))
    report.stage("writing", 1.0)
    log.info("done in %.1f min (%.1fx realtime) -> %s", timings["total"] / 60, meta["speed_x_realtime"] or 0, out_dir)
    return {**meta, "out_dir": str(out_dir), "outputs": outputs}


TEXT_FORMATS = ("txt", "srt", "vtt", "json")


def transcript_language(meta: dict) -> str | None:
    """The language a transcript is in (older transcripts only recorded the requested one)."""
    lang = meta.get("language") or meta.get("options", {}).get("language")
    return None if lang == languages.AUTO else lang


def write_outputs(turns: list[dict], meta: dict, out_dir: Path, stem: str, formats: list[str]) -> list[str]:
    """Write the turn-based formats; returns every requested output that exists (rttm included)."""
    for fmt in formats:
        target = out_dir / f"{stem}.{fmt}"
        if fmt == "json":
            write_json(turns, meta, target)
        elif fmt == "txt":
            write_txt(turns, target, header=txt_header(meta["speakers"], transcript_language(meta)))
        elif fmt in WRITERS:
            WRITERS[fmt](turns, target)
    return [str(out_dir / f"{stem}.{f}") for f in formats if (out_dir / f"{stem}.{f}").exists()]


def relabel(json_path: Path, names: dict[str, str], formats: list[str] | None = None) -> dict:
    """Rename (or merge) speakers in a finished transcript and rewrite its files, without running any model.

    `names` maps a raw speaker id (SPEAKER_00) or a current label (Speaker 1, Ana) to a
    new name. Giving two speakers the same name merges them. An empty name restores the
    default label ("Speaker N", "Hablante N" in Spanish). Returns the updated meta plus "outputs".
    """
    data = json.loads(json_path.read_text(encoding="utf-8"))
    meta, turns = data["meta"], data["turns"]
    current = {t["speaker_id"]: t["speaker"] for t in turns}
    mapping = dict(current)  # keyed by raw id from here on
    for key, name in names.items():
        ids = [sid for sid, label in current.items() if key in (sid, label)]
        for sid in ids or [key]:
            mapping[sid] = name.strip()
    mapping = {k: v for k, v in mapping.items() if v}
    for t in turns:
        t["speaker"] = t["speaker_id"]
    turns = rename_speakers(turns, mapping, label=languages.speaker_word(transcript_language(meta)))
    # Adjacent turns that now share a name (a merge) become one turn again.
    merged: list[dict] = []
    max_gap = meta.get("options", {}).get("max_gap", 1.5)
    for t in turns:
        prev = merged[-1] if merged else None
        if prev and prev["speaker"] == t["speaker"] and t["start"] - prev["end"] <= max_gap:
            prev["words"] += t["words"]
            prev["end"] = max(prev["end"], t["end"])
            prev["text"] = join_words([w["word"] for w in prev["words"]])
        else:
            merged.append(t)
    meta["speakers"] = speaker_summary(merged)
    meta.setdefault("options", {})["speaker_names"] = mapping
    stem = json_path.stem
    fmts = formats or meta.get("options", {}).get("formats") or list(TEXT_FORMATS)
    fmts = list(dict.fromkeys([*fmts, "json"]))
    outputs = write_outputs(merged, meta, json_path.parent, stem, fmts)
    return {**meta, "out_dir": str(json_path.parent), "outputs": outputs}


def hf_token(explicit: str | None = None) -> str | None:
    return explicit or os.environ.get("HF_TOKEN") or os.environ.get("HUGGINGFACE_TOKEN")
