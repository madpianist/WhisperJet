"""Build speaker turns from word-level speaker labels.

Whisper segments often span a speaker change (a quick "sí" from the interviewer,
an interruption in a group). WhisperX labels each *word* with a speaker, so we
re-split on word-level speaker changes and then merge consecutive words from the
same speaker into readable turns.
"""

from __future__ import annotations

from collections import Counter

UNKNOWN = "SPEAKER_??"
SEG_END = "_segment_end"  # internal marker on the last word of each Whisper segment


def _fill_word_gaps(words: list[dict]) -> None:
    """Words the aligner couldn't time (often digits/symbols) inherit neighbours."""
    for i, w in enumerate(words):
        if "start" in w and "end" in w:
            continue
        prev = next((words[j] for j in range(i - 1, -1, -1) if "end" in words[j]), None)
        nxt = next((words[j] for j in range(i + 1, len(words)) if "start" in words[j]), None)
        if prev is not None:
            w.setdefault("start", prev["end"])
        elif nxt is not None:
            w.setdefault("start", nxt["start"])
        if nxt is not None:
            w.setdefault("end", max(w["start"], nxt["start"]))
        else:
            w.setdefault("end", w.get("start", 0.0))
        w.setdefault("start", w["end"])


def _smooth_speakers(words: list[dict], max_dur: float = 0.6, max_pause: float = 0.25) -> None:
    """Fix single-word speaker flips inside continuous speech (A A B A A).

    Only words that run straight into both neighbours are relabelled: a short word
    set off by pauses ("Sí.", "Claro.") is a real interjection and keeps its speaker.
    """
    for i in range(1, len(words) - 1):
        prev, w, nxt = words[i - 1], words[i], words[i + 1]
        a, b, c = prev.get("speaker"), w.get("speaker"), nxt.get("speaker")
        if not a or a != c or b == a:
            continue
        if w["end"] - w["start"] >= max_dur:
            continue
        if w["start"] - prev["end"] > max_pause or nxt["start"] - w["end"] > max_pause:
            continue
        w["speaker"] = a


def interpolate_words(segments: list[dict]) -> list[dict]:
    """Approximate word times for segments no aligner could time (a language without one).

    Each word gets a share of its segment's time in proportion to its length, so
    subtitles can still be split and speakers still change mid-segment, if less
    precisely than with forced alignment.
    """
    out = []
    for seg in segments:
        tokens = seg["text"].split()
        weights = [len(t) + 1 for t in tokens]  # +1: the space, so short words still take time
        total = sum(weights) or 1
        span = seg["end"] - seg["start"]
        words, t = [], seg["start"]
        for tok, wgt in zip(tokens, weights):
            end = t + span * wgt / total
            words.append({"word": tok, "start": round(t, 3), "end": round(end, 3)})
            t = end
        if words:
            words[-1]["end"] = seg["end"]
        out.append({**seg, "words": words})
    return out


def flatten_words(segments: list[dict]) -> list[dict]:
    words: list[dict] = []
    for seg in segments:
        seg_words = seg.get("words") or []
        if not seg_words:
            # No alignment for this segment: treat the whole segment as one "word".
            seg_words = [{"word": seg["text"], "start": seg["start"], "end": seg["end"]}]
            if "speaker" in seg:
                seg_words[0]["speaker"] = seg["speaker"]
        for i, w in enumerate(seg_words):
            w = dict(w)
            if "speaker" not in w and "speaker" in seg:
                w["speaker"] = seg["speaker"]
            if i == len(seg_words) - 1:
                w[SEG_END] = True
            words.append(w)
    _fill_word_gaps(words)
    # Unlabelled words take the previous labelled speaker (or the next one).
    last: str | None = None
    for w in words:
        if w.get("speaker"):
            last = w["speaker"]
        elif last:
            w["speaker"] = last
    nxt: str | None = None
    for w in reversed(words):
        if w.get("speaker"):
            nxt = w["speaker"]
        else:
            w["speaker"] = nxt or UNKNOWN
    return words


SENTENCE_END = (".", "?", "!", "…")
SENTENCE_PAUSE = 1.0  # seconds of silence that end a sentence even without punctuation


def _ends_sentence(word: str) -> bool:
    return word.strip().rstrip("\"'»”)]").endswith(SENTENCE_END)


def sentences(words: list[dict]) -> list[tuple[int, int]]:
    """[start, end) index spans of sentences.

    A sentence ends at sentence-ending punctuation, at the end of a Whisper segment
    (Whisper sometimes drops the final period, but rarely runs two speakers' lines
    into one segment) or at a long pause.
    """
    spans, start = [], 0
    for i, w in enumerate(words):
        pause = i + 1 < len(words) and words[i + 1].get("start", 0) - w.get("end", 0) >= SENTENCE_PAUSE
        if _ends_sentence(w.get("word", "")) or w.get(SEG_END) or pause:
            spans.append((start, i + 1))
            start = i + 1
    if start < len(words):
        spans.append((start, len(words)))
    return spans


def realign_sentences(words: list[dict], max_words: int = 50) -> None:
    """Give a sentence whose speaker changes mid-way to its majority speaker.

    Diarization often flips a few words to the other speaker during overlap or a
    backchannel ("mm") even though the sentence clearly belongs to one person.
    A complete sentence is never merged into a neighbour, so a short "Sí." stays
    its own turn. Sentences longer than max_words (often unpunctuated run-ons that
    may really contain a speaker change) are left alone, as are ties.
    """
    for a, b in sentences(words):
        if b - a > max_words:
            continue
        counts = Counter(w["speaker"] for w in words[a:b]).most_common()
        if len(counts) < 2:
            continue
        (top, n), (_, n2) = counts[0], counts[1]
        if n > n2 and 2 * n >= b - a:
            for w in words[a:b]:
                w["speaker"] = top


def build_turns(
    segments: list[dict], max_gap: float = 1.5, smooth: bool = True, sentence_realign: bool = True
) -> list[dict]:
    """Return [{speaker, start, end, text, words}] turns in time order."""
    words = [w for w in flatten_words(segments) if w.get("word", "").strip()]
    if smooth:
        _smooth_speakers(words)
    if sentence_realign:
        realign_sentences(words)
    for w in words:
        w.pop(SEG_END, None)
    turns: list[dict] = []
    for w in words:
        text = w.get("word", "").strip()
        if not text:
            continue
        cur = turns[-1] if turns else None
        if cur and cur["speaker"] == w["speaker"] and w["start"] - cur["end"] <= max_gap:
            cur["words"].append(w)
            cur["end"] = max(cur["end"], w["end"])
        else:
            turns.append({"speaker": w["speaker"], "start": w["start"], "end": w["end"], "words": [w]})
    for t in turns:
        t["text"] = join_words([w["word"] for w in t["words"]])
    return turns


def _unspaced(ch: str) -> bool:
    """Characters of scripts written without spaces between words (Chinese, Japanese, Thai, ...)."""
    o = ord(ch)
    return (
        0x3000 <= o <= 0x30FF  # CJK punctuation, hiragana, katakana
        or 0x3400 <= o <= 0x4DBF  # CJK extension A
        or 0x4E00 <= o <= 0x9FFF  # CJK ideographs
        or 0xF900 <= o <= 0xFAFF  # CJK compatibility ideographs
        or 0xFF00 <= o <= 0xFFEF  # full-width forms
        or 0x0E00 <= o <= 0x0EFF  # Thai, Lao
        or 0x1000 <= o <= 0x109F  # Myanmar
        or 0x1780 <= o <= 0x17FF  # Khmer
    )


def join_words(words: list[str]) -> str:
    """Join words with spaces, except between characters of scripts written without them."""
    text = ""
    for w in (w.strip() for w in words):
        if not w:
            continue
        if text and not (_unspaced(text[-1]) and _unspaced(w[0])):
            text += " "
        text += w
    for p in (" ,", " .", " ?", " !", " ;", " :", " …"):
        text = text.replace(p, p[1:])
    return text.replace("¿ ", "¿").replace("¡ ", "¡")


def rename_speakers(turns: list[dict], names: dict[str, str], label: str = "Speaker") -> list[dict]:
    """Apply SPEAKER_00=Ana style names, and number the others by first appearance ("Speaker 1")."""
    order: dict[str, str] = {}
    for t in turns:
        if t["speaker"] not in order:
            order[t["speaker"]] = f"{label} {len(order) + 1}"
    for t in turns:
        raw = t["speaker"]
        t["speaker_id"] = raw
        t["speaker"] = names.get(raw) or names.get(order[raw]) or order[raw]
    return turns


def speaker_summary(turns: list[dict]) -> list[dict]:
    """Per speaker: label, raw diarization id, turns and talk time (sum of word durations), most first."""
    stats: dict[str, dict] = {}
    for t in turns:
        st = stats.setdefault(
            t["speaker"], {"speaker": t["speaker"], "speaker_id": t.get("speaker_id"), "turns": 0, "talk_sec": 0.0}
        )
        st["turns"] += 1
        st["talk_sec"] += sum(w["end"] - w["start"] for w in t["words"])
    out = sorted(stats.values(), key=lambda st: -st["talk_sec"])
    for st in out:
        st["talk_sec"] = round(st["talk_sec"], 1)
    return out
