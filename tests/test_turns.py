from whisperjet.regions import speech_regions
from whisperjet.turns import build_turns, join_words, rename_speakers
from whisperjet.writers import ts, write_srt, write_txt


def w(word, s, e, spk=None):
    d = {"word": word, "start": s, "end": e}
    if spk:
        d["speaker"] = spk
    return d


def test_split_segment_on_speaker_change():
    segs = [
        {
            "start": 0,
            "end": 4,
            "text": "¿Cómo estás? Bien, gracias.",
            "speaker": "A",
            "words": [
                w("¿Cómo", 0, 0.4, "A"),
                w("estás?", 0.4, 0.9, "A"),
                w("Bien,", 1.2, 1.5, "B"),
                w("gracias.", 1.5, 2.0, "B"),
            ],
        }
    ]
    turns = build_turns(segs)
    assert [(t["speaker"], t["text"]) for t in turns] == [("A", "¿Cómo estás?"), ("B", "Bien, gracias.")]


def test_untimed_words_inherit_neighbours():
    segs = [
        {
            "start": 0,
            "end": 3,
            "text": "tengo 25 años",
            "words": [w("tengo", 0, 0.5, "A"), {"word": "25"}, w("años", 1.0, 1.4, "A")],
        }
    ]
    turns = build_turns(segs)
    assert len(turns) == 1 and turns[0]["text"] == "tengo 25 años"
    assert turns[0]["words"][1]["start"] == 0.5


def test_single_word_flip_is_smoothed():
    words = [w("a", 0, 0.2, "A"), w("b", 0.2, 0.4, "A"), w("c", 0.4, 0.5, "B"), w("d", 0.5, 0.7, "A")]
    turns = build_turns([{"start": 0, "end": 1, "text": "", "words": words}])
    assert len(turns) == 1


def test_gap_splits_same_speaker():
    words = [w("hola", 0, 0.5, "A"), w("otra", 5, 5.5, "A")]
    assert len(build_turns([{"start": 0, "end": 6, "text": "", "words": words}], max_gap=1.5)) == 2


def test_rename_by_first_appearance_and_custom_names():
    turns = [{"speaker": "SPEAKER_03"}, {"speaker": "SPEAKER_01"}, {"speaker": "SPEAKER_03"}]
    rename_speakers(turns, {"Hablante 2": "Ana"}, label="Hablante")
    assert [t["speaker"] for t in turns] == ["Hablante 1", "Ana", "Hablante 1"]


def test_join_words_spanish_punct():
    assert join_words(["¿", "Qué", "tal", "?"]) == "¿Qué tal?"


def test_speech_regions_merge_and_pad():
    r = speech_regions([(1, 2), (2.5, 3), (10, 11)], pad=0.5, merge_gap=1.0, total=10.8)
    assert r == [(0.5, 3.5), (9.5, 10.8)]


def test_writers(tmp_path):
    turns = build_turns([{"start": 0, "end": 2, "text": "", "words": [w("Hola.", 0, 0.5, "A"), w("Sí.", 1, 1.3, "B")]}])
    rename_speakers(turns, {}, label="Hablante")
    write_txt(turns, tmp_path / "a.txt")
    write_srt(turns, tmp_path / "a.srt")
    assert "[0:00:00] Hablante 1: Hola." in (tmp_path / "a.txt").read_text()
    assert "00:00:01,000 --> 00:00:01,300\n[Hablante 2] Sí." in (tmp_path / "a.srt").read_text()
    assert ts(3725.5) == "01:02:05.500"


def test_interjection_between_pauses_keeps_its_speaker():
    words = [
        w("muchas", 0, 0.4, "A"),
        w("especies.", 0.4, 1.0, "A"),
        w("Sí.", 1.9, 2.2, "B"),
        w("Y", 3.2, 3.3, "A"),
        w("cuando", 3.3, 3.6, "A"),
    ]
    turns = build_turns([{"start": 0, "end": 4, "text": "", "words": words}])
    assert [(t["speaker"], t["text"]) for t in turns] == [("A", "muchas especies."), ("B", "Sí."), ("A", "Y cuando")]


def test_mlx_transcribes_each_region_on_the_full_timeline(monkeypatch):
    import sys
    import types

    import numpy as np

    from whisperjet import asr

    calls = []

    def fake_transcribe(chunk, **kw):
        calls.append((len(chunk), kw))
        return {"segments": [{"start": 0.5, "end": 99.0, "text": " hola "}, {"start": 1, "end": 2, "text": " "}]}

    monkeypatch.setitem(sys.modules, "mlx_whisper", types.SimpleNamespace(transcribe=fake_transcribe))
    audio = np.zeros(16000 * 60, dtype=np.float32)
    r = asr.transcribe_mlx(audio, clips=[(2.0, 5.0), (40.0, 41.0)])
    assert [n for n, _ in calls] == [16000 * 3, 16000 * 1]
    assert "clip_timestamps" not in calls[0][1]
    assert r["segments"] == [{"start": 2.5, "end": 5.0, "text": "hola"}, {"start": 40.5, "end": 41.0, "text": "hola"}]


def test_sentence_realign_fixes_mid_sentence_flip():
    words = [
        w("Puedes", 0, 0.3, "B"),
        w("verme", 0.3, 0.6, "B"),
        w("si", 0.6, 0.8, "B"),
        w("quieres,", 0.8, 1.1, "B"),
        w("para", 1.1, 1.3, "B"),
        w("que", 1.3, 1.5, "A"),
        w("no", 1.5, 1.7, "A"),
        w("te", 1.7, 1.8, "B"),
        w("distraiga.", 1.8, 2.3, "B"),
        w("Vale.", 3, 3.4, "A"),
    ]
    turns = build_turns([{"start": 0, "end": 4, "text": "", "words": words}], smooth=False)
    assert [(t["speaker"], t["text"]) for t in turns] == [
        ("B", "Puedes verme si quieres, para que no te distraiga."),
        ("A", "Vale."),
    ]


def test_sentence_realign_keeps_short_sentences_and_ties():
    words = [
        w("Es", 0, 0.2, "A"),
        w("raro.", 0.2, 0.5, "A"),
        w("Sí.", 0.5, 0.7, "B"),
        w("Muy", 0.7, 0.9, "A"),
        w("raro.", 0.9, 1.2, "A"),
        w("Ya", 2, 2.2, "A"),
        w("ves", 2.2, 2.4, "B"),
    ]
    turns = build_turns([{"start": 0, "end": 3, "text": "", "words": words}], smooth=False)
    assert [(t["speaker"], t["text"]) for t in turns] == [
        ("A", "Es raro."),
        ("B", "Sí."),
        ("A", "Muy raro. Ya"),
        ("B", "ves"),
    ]
    flip = [w("para", 0, 0.2, "B"), w("que", 0.2, 0.4, "A"), w("no.", 0.4, 0.6, "B")]
    seg = [{"start": 0, "end": 1, "text": "", "words": flip}]
    assert len(build_turns(seg, smooth=False, sentence_realign=False)) == 3
    assert len(build_turns(seg, smooth=False)) == 1


def test_sentence_realign_respects_segment_ends_and_pauses():
    # Whisper dropped the period after "península", but the segments differ: no merge.
    seg1 = {
        "start": 0,
        "end": 2,
        "text": "",
        "words": [w("otras", 0, 0.3, "B"), w("comunidades", 0.3, 1, "B"), w("península", 1, 1.6, "B")],
    }
    seg2 = {"start": 2, "end": 3, "text": "", "words": [w("Para", 2, 2.2, "A"), w("terminar,", 2.2, 2.6, "A")]}
    turns = build_turns([seg1, seg2], smooth=False)
    assert [t["speaker"] for t in turns] == ["B", "A"]
    assert all("_segment_end" not in x for t in turns for x in t["words"])
    # Same segment, but a long pause between the two speakers: no merge either.
    words = [
        w("que", 0, 0.3, "B"),
        w("respete", 0.3, 0.7, "B"),
        w("el", 0.7, 0.8, "B"),
        w("mar", 0.8, 1, "B"),
        w("Gracias", 2.5, 2.9, "A"),
    ]
    turns = build_turns([{"start": 0, "end": 3, "text": "", "words": words}], smooth=False)
    assert [t["speaker"] for t in turns] == ["B", "A"]


def test_untranscribed_speech_finds_skipped_stretches():
    from whisperjet.regions import subtract, untranscribed_speech

    assert subtract([(0, 10)], [(2, 3), (5, 6)]) == [(0, 2), (3, 5), (6, 10)]
    speech = [(0, 20), (30, 31)]
    words = [(0.2, 0.6), (0.7, 1.0), (14.5, 15.0)]
    # 1.5..14 untranscribed (with 0.5 s margin); 15.5..20 too; the 1 s blip at 30 is too short.
    assert untranscribed_speech(speech, words) == [(1.5, 14.0), (15.5, 20.0)]


def test_speaker_summary_and_txt_header(tmp_path):
    from whisperjet.turns import speaker_summary
    from whisperjet.writers import txt_header

    turns = build_turns(
        [
            {
                "start": 0,
                "end": 9,
                "text": "",
                "words": [w("Hola.", 0, 0.5, "A"), w("Sí.", 2, 2.4, "B"), w("Bueno,", 4, 64.0, "A")],
            }
        ]
    )
    rename_speakers(turns, {}, label="Hablante")
    s = speaker_summary(turns)
    assert [(x["speaker"], x["speaker_id"], x["turns"], x["talk_sec"]) for x in s] == [
        ("Hablante 1", "A", 2, 60.5),
        ("Hablante 2", "B", 1, 0.4),
    ]
    write_txt(turns, tmp_path / "a.txt", header=txt_header(s, "es"))
    text = (tmp_path / "a.txt").read_text()
    assert text.startswith("# 2 hablantes detectados (tiempo de habla: Hablante 1 1:00, Hablante 2 0:00)")
    assert "[0:00:02] Hablante 2: Sí." in text
    assert txt_header([{"speaker": "X", "talk_sec": 3725.4}], "es").startswith(
        "# 1 hablante detectado (tiempo de habla: X 1:02:05)"
    )


def test_speaker_bounds_default_to_two_or_more_with_no_cap():
    from whisperjet.pipeline import Options, speaker_bounds

    assert speaker_bounds(Options()) == (None, 2, None)
    assert speaker_bounds(Options(num_speakers=4, min_speakers=2)) == (4, None, None)
    assert speaker_bounds(Options(min_speakers=5)) == (None, 5, None)
    assert speaker_bounds(Options(min_speakers=5, max_speakers=3)) == (None, 3, 3)
    assert speaker_bounds(Options(max_speakers=30)) == (None, 2, 30)
    assert speaker_bounds(Options(max_speakers=1)) == (None, 1, 1)


def test_nemotron_response_parsing_and_request():
    import base64
    import io
    import wave

    import numpy as np

    from whisperjet.nemotron import instruction, parse_response, request_body

    resp = {
        "choices": [{"message": {"content": "Hola, ¿qué tal? Bien."}}],
        "transcription": {
            "text": "Hola, ¿qué tal? Bien.",
            "words": [
                {"word": "Hola,", "start": 0.5, "end": 0.9, "speaker": "spk:0"},
                {"word": "¿qué", "start": 1.0, "end": 1.2, "speaker": "spk:0"},
                {"word": "tal?", "start": 1.2, "end": 1.5, "speaker": "spk:0"},
                {"word": "Bien.", "start": 2.0, "end": 2.4, "speaker": "spk:1"},
            ],
            "subtitle_cues": [
                {"first_word": 0, "last_word": 2, "start": 0.5, "end": 1.5, "text": "Hola, ¿qué tal?"},
                {"first_word": 3, "last_word": 3, "start": 2.0, "end": 2.4, "text": "Bien."},
            ],
        },
    }
    segs, words = parse_response(resp, offset=100.0, region_end=103.0)
    assert segs == [{"start": 100.0, "end": 103.0, "text": "Hola, ¿qué tal? Bien."}]
    assert words[3] == {"word": "Bien.", "start": 102.0, "end": 102.4, "speaker": "spk:1"}
    # No word times (alignment unavailable): one segment over the region.
    bare = {"choices": [{"message": {"content": "Hola."}}], "transcription": {"text": "Hola.", "words": []}}
    assert parse_response(bare, 10.0, 12.0) == ([{"start": 10.0, "end": 12.0, "text": "Hola."}], [])
    assert parse_response({"choices": [{"message": {"content": ""}}]}, 0, 1) == ([], [])

    body = request_body(np.zeros(16000, dtype=np.float32), "es", "Lucía Pech, Quintana Roo")
    parts = body["messages"][0]["content"]
    assert parts[0]["text"] == instruction("es", "Lucía Pech, Quintana Roo")
    assert "Spanish" in parts[0]["text"] and "Context terms: Lucía Pech" in parts[0]["text"]
    with wave.open(io.BytesIO(base64.b64decode(parts[1]["input_audio"]["data"]))) as w:
        assert (w.getframerate(), w.getnchannels(), w.getnframes()) == (16000, 1, 16000)
    assert body["timestamp_granularities"] == ["word"] and body["language"] == "es"
    assert len(request_body(np.zeros(320, dtype=np.float32), "es", None)["messages"][0]["content"]) == 1


def test_split_regions_cuts_at_pauses():
    from whisperjet.regions import split_regions

    turns = [(0, 12), (13, 25), (26, 40), (41, 50)]
    assert split_regions([(0, 50)], turns, max_len=30) == [(0, 25.5), (25.5, 50)]
    assert split_regions([(0, 70)], [(0, 70)], max_len=30) == [(0, 30), (30, 60), (60, 70)]
    assert split_regions([(5, 20)], turns, max_len=30) == [(5, 20)]


def test_stretched_words_are_capped_so_skipped_speech_is_found():
    from whisperjet.pipeline import _word_spans, cap_word_durations
    from whisperjet.regions import untranscribed_speech

    segs = [
        {"start": 87, "end": 117, "text": "", "words": [w("beneficios", 88.2, 89.0), w("principales...", 89.0, 102.5)]}
    ]
    assert untranscribed_speech([(87.6, 102.8)], _word_spans(segs)) == []
    assert cap_word_durations(segs) == 1 and segs[0]["words"][1]["end"] == 90.5
    assert untranscribed_speech([(87.6, 102.8)], _word_spans(segs)) == [(91.0, 102.8)]
