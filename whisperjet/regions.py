"""Speech-region helpers: turn diarization turns into clips for the ASR."""

from __future__ import annotations

from collections.abc import Iterable

Region = tuple[float, float]


def speech_regions(
    turns: Iterable[tuple[float, float]],
    pad: float = 0.5,
    merge_gap: float = 1.5,
    min_len: float = 0.3,
    total: float | None = None,
) -> list[Region]:
    """Merge (start, end) speaker turns into padded, non-overlapping speech regions.

    Padding keeps word onsets/offsets that the diarizer clipped; merging small gaps
    gives Whisper enough context to punctuate and avoids cutting mid-sentence.
    """
    spans = sorted(
        (max(0.0, s - pad), e + pad if total is None else min(total, e + pad)) for s, e in turns if e - s >= min_len
    )
    merged: list[list[float]] = []
    for s, e in spans:
        if merged and s - merged[-1][1] <= merge_gap:
            merged[-1][1] = max(merged[-1][1], e)
        else:
            merged.append([s, e])
    return [(round(s, 3), round(e, 3)) for s, e in merged]


def speech_coverage(regions: list[Region]) -> float:
    return sum(e - s for s, e in regions)


def subtract(regions: Iterable[Region], covered: Iterable[Region]) -> list[Region]:
    """Parts of `regions` not overlapped by any span in `covered`."""
    cov = sorted(covered)
    out: list[Region] = []
    for s, e in sorted(regions):
        cur = s
        for cs, ce in cov:
            if ce <= cur:
                continue
            if cs >= e:
                break
            if cs > cur:
                out.append((cur, cs))
            cur = max(cur, ce)
        if cur < e:
            out.append((cur, e))
    return out


def untranscribed_speech(
    speech: Iterable[Region], words: Iterable[Region], margin: float = 0.5, min_len: float = 1.5
) -> list[Region]:
    """Speech spans with no transcribed word within `margin` seconds, at least `min_len` long.

    Whisper's long-form decoding sometimes jumps over a stretch of speech (a short
    phrase stamped across a whole 30 s window), so those words never appear.
    """
    covered = [(max(0.0, s - margin), e + margin) for s, e in words]
    merged = speech_regions(list(speech), pad=0.0, merge_gap=0.0, min_len=0.0)
    return [(round(s, 3), round(e, 3)) for s, e in subtract(merged, covered) if e - s >= min_len]


def split_regions(regions: list[Region], turns: Iterable[Region], max_len: float = 30.0) -> list[Region]:
    """Cut regions longer than max_len into windows, at pauses between diarization turns.

    Cut points are the middles of the gaps between turns (where nobody speaks),
    so no word is cut. A stretch with no pause for max_len seconds is cut hard.
    """
    spans = sorted(turns)
    gaps: list[float] = []
    end = None
    for s, e in spans:
        if end is not None and s > end:
            gaps.append((end + s) / 2)
        end = e if end is None else max(end, e)
    out: list[Region] = []
    for s, e in regions:
        start = s
        cuts = [g for g in gaps if s < g < e]
        while e - start > max_len:
            inside = [g for g in cuts if start < g <= start + max_len]
            cut = inside[-1] if inside else start + max_len
            out.append((round(start, 3), round(cut, 3)))
            start = cut
        out.append((round(start, 3), round(e, 3)))
    return out
