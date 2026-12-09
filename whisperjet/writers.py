"""Output formats: readable transcript, subtitles, JSON and RTTM."""

from __future__ import annotations

import json
from pathlib import Path


def ts(seconds: float, sep: str = ".", hours: bool = True) -> str:
    ms = round(seconds * 1000)
    h, ms = divmod(ms, 3_600_000)
    m, ms = divmod(ms, 60_000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d}{sep}{ms:03d}" if hours or h else f"{m:02d}:{s:02d}{sep}{ms:03d}"


def short_ts(seconds: float) -> str:
    s = int(seconds)
    return f"{s // 3600:d}:{(s % 3600) // 60:02d}:{s % 60:02d}"


def _duration(seconds: float) -> str:
    s = round(seconds)
    return f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}" if s >= 3600 else f"{s // 60}:{s % 60:02d}"


def txt_header(speakers: list[dict], language: str | None = None) -> str:
    """Two-line summary so a wrong speaker count is easy to spot (then re-run with --speakers N).

    In Spanish for Spanish transcripts, in English otherwise.
    """
    talk = ", ".join(f"{s['speaker']} {_duration(s['talk_sec'])}" for s in speakers)
    n = len(speakers)
    if language == "es":
        found = "1 hablante detectado" if n == 1 else f"{n} hablantes detectados"
        return (
            f"# {found} (tiempo de habla: {talk})\n"
            "# Si el número no es correcto, vuelve a procesar indicando el número de hablantes "
            "(en la app, o --speakers N), o une dos hablantes dándoles el mismo nombre.\n\n"
        )
    found = "1 speaker detected" if n == 1 else f"{n} speakers detected"
    return (
        f"# {found} (talk time: {talk})\n"
        "# If the count is wrong, process the file again with the number of speakers "
        "(in the app, or --speakers N), or merge two speakers by giving them the same name.\n\n"
    )


def write_txt(turns: list[dict], path: Path, header: str = "") -> None:
    lines = [f"[{short_ts(t['start'])}] {t['speaker']}: {t['text']}" for t in turns]
    path.write_text(header + "\n\n".join(lines) + "\n", encoding="utf-8")


def _subtitle_chunks(turns: list[dict], max_chars: int = 84, max_dur: float = 6.0):
    for t in turns:
        buf: list[dict] = []
        for w in t["words"]:
            if buf and (
                len(" ".join(x["word"] for x in buf + [w])) > max_chars or w["end"] - buf[0]["start"] > max_dur
            ):
                yield t["speaker"], buf
                buf = []
            buf.append(w)
        if buf:
            yield t["speaker"], buf


def _cues(turns: list[dict]):
    from .turns import join_words

    for speaker, words in _subtitle_chunks(turns):
        yield words[0]["start"], words[-1]["end"], f"[{speaker}] {join_words([w['word'] for w in words])}"


def write_srt(turns: list[dict], path: Path) -> None:
    out = []
    for i, (s, e, text) in enumerate(_cues(turns), 1):
        out.append(f"{i}\n{ts(s, ',')} --> {ts(e, ',')}\n{text}\n")
    path.write_text("\n".join(out), encoding="utf-8")


def write_vtt(turns: list[dict], path: Path) -> None:
    out = ["WEBVTT\n"]
    for s, e, text in _cues(turns):
        out.append(f"{ts(s)} --> {ts(e)}\n{text}\n")
    path.write_text("\n".join(out), encoding="utf-8")


def write_json(turns: list[dict], meta: dict, path: Path) -> None:
    payload = {
        "meta": meta,
        "turns": [
            {
                "speaker": t["speaker"],
                "speaker_id": t.get("speaker_id", t["speaker"]),
                "start": round(t["start"], 3),
                "end": round(t["end"], 3),
                "text": t["text"],
                "words": [{k: (round(v, 3) if isinstance(v, float) else v) for k, v in w.items()} for w in t["words"]],
            }
            for t in turns
        ],
    }
    path.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")


def write_rttm(diar_rows: list[dict], uri: str, path: Path) -> None:
    lines = [
        f"SPEAKER {uri} 1 {r['start']:.3f} {r['end'] - r['start']:.3f} <NA> <NA> {r['speaker']} <NA> <NA>"
        for r in diar_rows
    ]
    path.write_text("\n".join(lines) + "\n", encoding="utf-8")


WRITERS = {"txt": write_txt, "srt": write_srt, "vtt": write_vtt}
