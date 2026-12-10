"""whisperjet CLI."""

from __future__ import annotations

import argparse
import json
import logging
import sys
from pathlib import Path

from .media import is_media


def parse_names(items, allow_empty: bool = False):
    names = {}
    for item in items or []:
        if "=" not in item:
            raise SystemExit(f"--name expects LABEL=Name, got {item!r}")
        k, v = item.split("=", 1)
        if not v.strip() and not allow_empty:
            raise SystemExit(f"--name needs a name after '=', got {item!r}")
        names[k.strip()] = v.strip()
    return names


def collect(inputs):
    files = []
    for p in map(Path, inputs):
        if p.is_dir():
            files += sorted(f for f in p.rglob("*") if is_media(f) and not f.name.startswith("."))
        elif p.exists():
            files.append(p)
        else:
            raise SystemExit(f"not found: {p}")
    return files


def out_dirs(files: list[Path], out: Path) -> list[Path]:
    """One output folder per file: out/<name>, or out/<name>.<ext> when several files share a name
    (a camera's interview.mp4 next to the recorder's interview.wav), so neither overwrites the other."""
    stems = [f.stem for f in files]
    return [out / (f.stem if stems.count(f.stem) == 1 else f"{f.stem}.{f.suffix.lstrip('.').lower()}") for f in files]


def setup_logging(verbose: bool) -> None:
    logging.basicConfig(
        level=logging.DEBUG if verbose else logging.INFO, format="%(asctime)s %(message)s", datefmt="%H:%M:%S"
    )
    try:
        from dotenv import load_dotenv

        load_dotenv()
    except ImportError:
        pass


def rename_main(argv) -> int:
    ap = argparse.ArgumentParser(
        prog="whisperjet rename",
        description="Rename or merge speakers in a finished transcript and rewrite its files (no models run).",
    )
    ap.add_argument("json", help="the transcript's .json file, e.g. out/interview/interview.json")
    ap.add_argument(
        "--name",
        action="append",
        required=True,
        metavar="LABEL=Name",
        help="'Speaker 1=Ana' or 'SPEAKER_00=Ana'; the same name twice merges speakers; 'LABEL=' resets",
    )
    ap.add_argument("--formats", help="comma list of txt,srt,vtt,json (default: the ones made originally)")
    a = ap.parse_args(argv)
    setup_logging(False)
    from .pipeline import relabel

    fmts = [f.strip() for f in a.formats.split(",") if f.strip()] if a.formats else None
    meta = relabel(Path(a.json), parse_names(a.name, allow_empty=True), fmts)
    for st in meta["speakers"]:
        print(f"{st['speaker']}: {st['turns']} turns, {st['talk_sec']:.0f} s")
    return 0


def main(argv=None):
    argv = sys.argv[1:] if argv is None else list(argv)
    if argv[:1] == ["worker"]:
        setup_logging("-v" in argv)
        from .worker import run_worker

        return run_worker()
    if argv[:1] == ["doctor"]:
        logging.basicConfig(level=logging.WARNING)
        from .worker import doctor

        print(json.dumps(doctor(), ensure_ascii=False, indent=1))
        return 0
    if argv[:1] == ["rename"]:
        return rename_main(argv[1:])
    ap = argparse.ArgumentParser(
        prog="whisperjet",
        description="Transcription with speaker diarization on Apple Silicon (Whisper large-v3 + pyannote community-1).",
        epilog="Other commands: 'whisperjet rename' (rename/merge speakers afterwards), 'whisperjet doctor' "
        "(setup check), 'whisperjet worker' (JSON-lines job server used by the Mac app).",
    )
    ap.add_argument("inputs", nargs="+", help="audio or video files, or folders of them")
    ap.add_argument("-o", "--out", default="out", help="output folder (default: ./out)")
    ap.add_argument(
        "-l",
        "--language",
        default="auto",
        help="language spoken, as a code or name (en, es, English, ...); default 'auto' detects it",
    )
    ap.add_argument(
        "--engine",
        choices=["whisper", "nemotron"],
        default="whisper",
        help="speech recognizer: Whisper via MLX (default) or NVIDIA Nemotron 3.5 Transcribe via NeMo-Speech.cpp",
    )
    ap.add_argument("--model", default="large-v3", help="large-v3 (most accurate) or large-v3-turbo (faster)")
    ap.add_argument(
        "--prompt",
        help="names/terms to bias spelling, in the recording's language, e.g. 'Interview with Ana Gómez in Mérida.'",
    )
    ap.add_argument("--speakers", type=int, help="exact number of speakers, if known (biggest accuracy win)")
    ap.add_argument("--min-speakers", type=int, help="lower bound when the count is unknown (default 2)")
    ap.add_argument(
        "--max-speakers",
        type=int,
        help="upper bound when the count is unknown (default: none, the count is found automatically)",
    )
    ap.add_argument(
        "--speaker-sensitivity",
        choices=["low", "normal", "high"],
        default="normal",
        help="when the count is unknown: 'high' if it finds too few speakers, 'low' if too many",
    )
    ap.add_argument(
        "--name",
        action="append",
        metavar="LABEL=Name",
        help="rename a speaker, e.g. --name 'Speaker 1=Ana' ('Hablante 1=Ana' in Spanish; repeatable)",
    )
    ap.add_argument(
        "--formats", default="txt,srt,vtt,json", help="comma list of txt,srt,vtt,json,rttm (json is always written)"
    )
    ap.add_argument("--no-clip", action="store_true", help="run ASR over the whole file, not just speech regions")
    ap.add_argument(
        "--silero-vad",
        action="store_true",
        help="also transcribe what Silero VAD hears as speech (union with pyannote)",
    )
    ap.add_argument(
        "--separate-vocals", action="store_true", help="isolate voices with Demucs first (music or loud background)"
    )
    ap.add_argument(
        "--no-sentence-realign",
        action="store_true",
        help="don't give a sentence that switches speaker mid-way to its majority speaker",
    )
    ap.add_argument(
        "--numbers-as-words", action="store_true", help="write numbers in words (thirty, not 30) so they get timed"
    )
    ap.add_argument(
        "--align-model",
        help="wav2vec2 word-timing model (Hugging Face or torchaudio name); default: one for the language",
    )
    ap.add_argument("--device", default="auto", help="torch device for diarization/alignment: auto|mps|cpu")
    ap.add_argument("--hf-token", help="Hugging Face token (or set HF_TOKEN / .env)")
    ap.add_argument("--force", action="store_true", help="ignore cached diarization/ASR results")
    ap.add_argument(
        "--progress-json", action="store_true", help="print progress as JSON lines on stdout (log stays on stderr)"
    )
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args(argv)
    setup_logging(a.verbose)

    from . import progress
    from .pipeline import Options, check_language, hf_token, transcribe_file

    report = progress.get()
    if a.progress_json:
        from .worker import protocol_stream

        progress.enable(protocol_stream())

    opts = Options(
        language=check_language(a.language),
        align_model=a.align_model,
        engine=a.engine,
        model=a.model,
        initial_prompt=a.prompt,
        num_speakers=a.speakers,
        min_speakers=a.min_speakers,
        max_speakers=a.max_speakers,
        speaker_sensitivity=a.speaker_sensitivity,
        device=a.device,
        clip_to_speech=not a.no_clip,
        silero_vad=a.silero_vad,
        separate_vocals=a.separate_vocals,
        sentence_realign=not a.no_sentence_realign,
        numbers_as_words=a.numbers_as_words,
        speaker_names=parse_names(a.name),
        formats=[f.strip() for f in a.formats.split(",") if f.strip()],
        hf_token=hf_token(a.hf_token),
        force=a.force,
    )
    files = collect(a.inputs)
    if not files:
        raise SystemExit("no audio or video files found")
    failed = []
    for i, (f, out_dir) in enumerate(zip(files, out_dirs(files, Path(a.out)))):
        report.job = str(i)
        report.emit("start", file=str(f), index=i, total=len(files))
        try:
            result = transcribe_file(f, Path(a.out), opts, out_dir=out_dir)
            report.emit("done", result=result)
        except Exception as e:
            logging.getLogger("whisperjet").exception("failed: %s", f)
            report.emit("error", error=str(e) or type(e).__name__)
            failed.append(f)
    if failed:
        print(f"{len(failed)} of {len(files)} files failed", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
