import itertools
import json

import pytest

from whisperjet import languages
from whisperjet.pipeline import Options, relabel, transcript_language, write_outputs
from whisperjet.regions import sample_windows, speech_coverage
from whisperjet.turns import build_turns, interpolate_words, join_words, rename_speakers, speaker_summary
from whisperjet.writers import txt_header

KNOWN = {"en": "english", "es": "spanish", "haw": "hawaiian"}
NAMES = {"english": "en", "spanish": "es", "castilian": "es", "hawaiian": "haw"}
WHISPERX_DEFAULTS = {"en": "WAV2VEC2_ASR_BASE_960H", "es": "VOXPOPULI_ASR_BASE_10K_ES"}


def test_default_language_is_auto():
    assert Options().language == languages.AUTO
    assert Options().align_model is None


@pytest.mark.parametrize(
    "given, code",
    [
        ("en", "en"),
        (" EN ", "en"),
        ("English", "en"),
        ("castilian", "es"),
        ("haw", "haw"),
        ("auto", "auto"),
        ("", "auto"),
        (None, "auto"),
    ],
)
def test_normalize_language(given, code):
    assert languages.normalize(given, KNOWN, NAMES) == code


def test_normalize_rejects_unknown_language():
    with pytest.raises(ValueError, match="unknown language 'klingon'"):
        languages.normalize("klingon", KNOWN, NAMES)


def test_align_model_choice():
    # Spanish keeps the tested large model; English takes WhisperX's default.
    assert languages.align_model_for("es", None, WHISPERX_DEFAULTS) == "jonatasgrosman/wav2vec2-large-xlsr-53-spanish"
    assert languages.align_model_for("en", None, WHISPERX_DEFAULTS) == "WAV2VEC2_ASR_BASE_960H"
    # An explicit model wins; a language without one has none.
    assert languages.align_model_for("en", "my/model", WHISPERX_DEFAULTS) == "my/model"
    assert languages.align_model_for("haw", None, WHISPERX_DEFAULTS) is None


def test_speaker_labels_follow_language():
    assert languages.speaker_word("es") == "Hablante"
    assert languages.speaker_word("en") == "Speaker"
    assert languages.speaker_word("haw") == "Speaker"
    assert languages.speaker_word(None) == "Speaker"
    turns = [{"speaker": "B", "words": []}, {"speaker": "A", "words": []}]
    assert [t["speaker"] for t in rename_speakers(turns, {})] == ["Speaker 1", "Speaker 2"]


def test_english_txt_header():
    speakers = [{"speaker": "Speaker 1", "talk_sec": 65}, {"speaker": "Speaker 2", "talk_sec": 5}]
    head = txt_header(speakers, "en")
    assert head.startswith("# 2 speakers detected (talk time: Speaker 1 1:05, Speaker 2 0:05)")
    assert "--speakers N" in head
    assert txt_header(speakers[:1], None).startswith("# 1 speaker detected")


def test_interpolated_words_cover_the_segment():
    [seg] = interpolate_words([{"start": 10.0, "end": 14.0, "text": "Aloha mai kākou"}])
    words = seg["words"]
    assert [w["word"] for w in words] == ["Aloha", "mai", "kākou"]
    assert words[0]["start"] == 10.0 and words[-1]["end"] == 14.0
    assert all(a["end"] == b["start"] for a, b in itertools.pairwise(words))
    # Longer words get more time.
    assert words[1]["end"] - words[1]["start"] < words[0]["end"] - words[0]["start"]


def test_unaligned_segments_still_split_by_speaker():
    segs = interpolate_words([{"start": 0.0, "end": 4.0, "text": "one two three four"}])
    for w, spk in zip(segs[0]["words"], "AABB"):
        w["speaker"] = spk
    turns = build_turns(segs, smooth=False, sentence_realign=False)
    assert [(t["speaker"], t["text"]) for t in turns] == [("A", "one two"), ("B", "three four")]


def test_join_words_without_spaces_for_cjk():
    assert join_words(["日", "本", "語", "です。"]) == "日本語です。"
    assert join_words(["Hello,", "world", "."]) == "Hello, world."
    assert join_words(["iPhone", "が", "好き"]) == "iPhone が好き"


def test_sample_windows_spread_over_speech():
    regions = [(0.0, 50.0), (100.0, 150.0), (200.0, 250.0)]
    samples = sample_windows(regions, count=3, length=30.0)
    assert len(samples) == 3
    assert all(abs(speech_coverage(s) - 30.0) < 1e-6 for s in samples)
    # One sample from each part of the recording, all inside speech.
    assert samples[0][0][0] < 50 and 100 <= samples[1][0][0] < 150 and samples[2][-1][1] <= 250
    for spans in samples:
        assert all(any(rs <= s and e <= re for rs, re in regions) for s, e in spans)


def test_sample_windows_short_audio():
    assert sample_windows([(1.0, 9.0)]) == [[(1.0, 9.0)]]
    assert sample_windows([]) == []
    # Speech in short pieces is gathered across regions.
    [spans] = sample_windows([(0.0, 10.0), (20.0, 30.0), (40.0, 50.0)], count=3)
    assert spans == [(0.0, 10.0), (20.0, 30.0), (40.0, 50.0)]


def _write(tmp_path, meta_lang):
    w = {"word": "Hello.", "start": 0.0, "end": 1.0, "speaker": "SPEAKER_00"}
    turns = rename_speakers(
        [{"speaker": "SPEAKER_00", "start": 0.0, "end": 1.0, "text": "Hello.", "words": [w]}],
        {},
        label=languages.speaker_word(meta_lang),
    )
    meta = {"speakers": speaker_summary(turns), "language": meta_lang, "options": {"language": "auto"}}
    write_outputs(turns, meta, tmp_path, "talk", ["txt", "json"])
    return tmp_path / "talk.json"


def test_relabel_reset_uses_the_detected_language(tmp_path):
    path = _write(tmp_path, "en")
    relabel(path, {"Speaker 1": "Ann"})
    relabel(path, {"Ann": ""})
    data = json.loads(path.read_text())
    assert [t["speaker"] for t in data["turns"]] == ["Speaker 1"]
    assert (tmp_path / "talk.txt").read_text().startswith("# 1 speaker detected")


def test_transcript_language():
    assert transcript_language({"language": "en", "options": {"language": "auto"}}) == "en"
    assert transcript_language({"options": {"language": "es"}}) == "es"  # made before detection existed
    assert transcript_language({"options": {"language": "auto"}}) is None
