"""Score a WhisperJet JSON output against the synthetic sample's timed ground truth.

Usage: python tests/score_sample.py out/conversacion/conversacion.json [test_audio/conversacion.truth.tsv]

Reports speakers detected, per-line speaker accuracy (under the best one-to-one
mapping of predicted to true speakers) and word error rate.
"""

from __future__ import annotations

import csv
import json
import re
import sys
import unicodedata
from collections import Counter
from pathlib import Path


def norm_words(text: str) -> list[str]:
    text = unicodedata.normalize("NFC", text.lower())
    return re.findall(r"[\w]+", text)


def wer(ref: list[str], hyp: list[str]) -> float:
    d = list(range(len(hyp) + 1))
    for i, r in enumerate(ref, 1):
        prev, d[0] = d[0], i
        for j, h in enumerate(hyp, 1):
            prev, d[j] = d[j], min(d[j] + 1, d[j - 1] + 1, prev + (r != h))
    return d[-1] / max(1, len(ref))


def main(argv: list[str]) -> int:
    out = json.loads(Path(argv[1]).read_text(encoding="utf-8"))
    truth_path = Path(argv[2] if len(argv) > 2 else "test_audio/conversacion.truth.tsv")
    truth = list(csv.DictReader(truth_path.open(encoding="utf-8"), delimiter="\t"))
    words = [w for t in out["turns"] for w in t["words"]]

    # Predicted speaker per truth line = majority over the words whose midpoint falls in it.
    per_line = []
    for row in truth:
        s, e = float(row["start"]) - 0.3, float(row["end"]) + 0.3
        votes = Counter(w["speaker"] for w in words if s <= (w["start"] + w["end"]) / 2 <= e)
        per_line.append(votes.most_common(1)[0][0] if votes else None)

    true_spk = sorted({r["speaker"] for r in truth})
    pred_spk = sorted({p for p in per_line if p})
    # Best one-to-one mapping of predicted to true speakers (Hungarian algorithm).
    from scipy.optimize import linear_sum_assignment

    hits = [
        [sum(p == ps and r["speaker"] == ts for p, r in zip(per_line, truth)) for ts in true_spk] for ps in pred_spk
    ]
    rows, cols = linear_sum_assignment(hits, maximize=True) if hits else ([], [])
    best_map = {pred_spk[i]: true_spk[j] for i, j in zip(rows, cols)}
    best = sum(best_map.get(p) == r["speaker"] for p, r in zip(per_line, truth))

    print(f"speakers detected: {out['meta']['speakers_detected']} (truth {len(true_spk)})")
    print(f"line speaker accuracy: {best}/{len(truth)}")
    for p, r in zip(per_line, truth):
        if best_map.get(p) != r["speaker"]:
            print(f"  WRONG: truth {r['speaker']} got {p}: {r['text'][:60]}")
    ref = [w for r in truth for w in norm_words(r["text"])]
    hyp = [w for t in out["turns"] for w in norm_words(t["text"])]
    print(f"WER: {100 * wer(ref, hyp):.1f}% (numbers written as digits count as errors)")
    print(f"speed: {out['meta']['speed_x_realtime']}x realtime, timings {out['meta']['timings_sec']}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
