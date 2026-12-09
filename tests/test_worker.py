import io
import json

import pytest

from whisperjet import progress
from whisperjet.pipeline import relabel, write_outputs
from whisperjet.turns import rename_speakers, speaker_summary


def _w(word, start, end, spk):
    return {"word": word, "start": start, "end": end, "speaker": spk}


def _transcript(tmp_path):
    turns = [
        {"speaker": "SPEAKER_01", "start": 0.0, "end": 1.0, "words": [_w("Hola.", 0.0, 1.0, "SPEAKER_01")]},
        {"speaker": "SPEAKER_00", "start": 1.2, "end": 2.0, "words": [_w("Buenas.", 1.2, 2.0, "SPEAKER_00")]},
        {"speaker": "SPEAKER_02", "start": 2.2, "end": 3.0, "words": [_w("Sí.", 2.2, 3.0, "SPEAKER_02")]},
        {"speaker": "SPEAKER_01", "start": 5.0, "end": 6.0, "words": [_w("Adiós.", 5.0, 6.0, "SPEAKER_01")]},
    ]
    for t in turns:
        t["text"] = t["words"][0]["word"]
    turns = rename_speakers(turns, {}, label="Hablante")
    meta = {
        "speakers": speaker_summary(turns),
        "options": {"language": "es", "formats": ["txt", "srt", "json"], "max_gap": 1.5},
    }
    write_outputs(turns, meta, tmp_path, "entrevista", ["txt", "srt", "json"])
    return tmp_path / "entrevista.json"


def test_relabel_renames_by_label_or_id(tmp_path):
    path = _transcript(tmp_path)
    meta = relabel(path, {"Hablante 1": "Ana", "SPEAKER_00": "Luis"})
    data = json.loads(path.read_text())
    assert [t["speaker"] for t in data["turns"]] == ["Ana", "Luis", "Hablante 3", "Ana"]
    assert "[0:00:00] Ana: Hola." in (tmp_path / "entrevista.txt").read_text()
    assert "[Luis] Buenas." in (tmp_path / "entrevista.srt").read_text()
    assert {s["speaker"] for s in meta["speakers"]} == {"Ana", "Luis", "Hablante 3"}
    assert sorted(meta["outputs"]) == sorted(str(tmp_path / f"entrevista.{f}") for f in ("txt", "srt", "json"))

    # Renaming again works from the new label; an empty name resets to the default.
    relabel(path, {"Ana": "Ana María", "Luis": ""})
    data = json.loads(path.read_text())
    assert [t["speaker"] for t in data["turns"]] == ["Ana María", "Hablante 2", "Hablante 3", "Ana María"]


def test_relabel_same_name_merges_speakers(tmp_path):
    path = _transcript(tmp_path)
    meta = relabel(path, {"Hablante 2": "Luis", "Hablante 3": "Luis"})
    data = json.loads(path.read_text())
    assert [(t["speaker"], t["text"]) for t in data["turns"]] == [
        ("Hablante 1", "Hola."),
        ("Luis", "Buenas. Sí."),
        ("Hablante 1", "Adiós."),
    ]
    assert len(meta["speakers"]) == 2
    assert "2 hablantes detectados" in (tmp_path / "entrevista.txt").read_text()


def test_progress_reporter_overall_and_throttle():
    buf = io.StringIO()
    rep = progress.Reporter(buf)
    rep.begin("7", ["loading", "diarization", "asr", "alignment", "writing"])
    rep.stage("diarization", 0.5)
    rep.stage("diarization", 0.6)  # throttled: same stage, too soon
    rep.stage("asr", 1.0)
    lines = [json.loads(x) for x in buf.getvalue().splitlines()]
    assert [x["stage"] for x in lines] == ["diarization", "asr"]
    total = sum(progress.STAGE_WEIGHTS[s] for s in rep.plan)
    w = progress.STAGE_WEIGHTS
    assert lines[0]["progress"] == pytest.approx((w["loading"] + w["diarization"] / 2) / total, abs=1e-4)
    assert lines[1]["progress"] == pytest.approx((w["loading"] + w["diarization"] + w["asr"]) / total, abs=1e-4)
    assert all(x["id"] == "7" and x["event"] == "progress" for x in lines)


def test_disabled_reporter_is_silent():
    rep = progress.Reporter()
    rep.begin(None, ["asr"])
    rep.stage("asr", 0.5)
    rep.emit("done")  # no stream: nothing happens, nothing raises


def test_diarization_hook_maps_steps():
    buf = io.StringIO()
    rep = progress.Reporter(buf)
    rep.begin("1", ["diarization"])
    hook = progress.diarization_hook(rep)
    hook("embeddings", None, total=10, completed=5)
    assert json.loads(buf.getvalue())["stage_progress"] == pytest.approx(0.3 + 0.65 * 0.5)


def test_worker_options_validation():
    from whisperjet.worker import options_from

    opts = options_from({"num_speakers": 2, "formats": ["txt"], "engine": "nemotron"}, "tok")
    assert (opts.num_speakers, opts.formats, opts.engine, opts.hf_token) == (2, ["txt"], "nemotron", "tok")
    with pytest.raises(ValueError, match="unknown options: bogus"):
        options_from({"bogus": 1}, None)


def test_mlx_progress_within_and_across_regions(monkeypatch):
    import sys
    import types

    import numpy as np

    from whisperjet import asr

    def fake_transcribe(chunk, verbose=None, **kw):
        assert verbose is False  # progress bar on, routed to our callback
        bar_mod = sys.modules["mlx_whisper.transcribe"]
        with bar_mod.tqdm.tqdm(total=100) as bar:
            bar.update(50)
            bar.update(50)
        return {"segments": []}

    fake_mod = types.SimpleNamespace(tqdm=None)
    monkeypatch.setitem(sys.modules, "mlx_whisper", types.SimpleNamespace(transcribe=fake_transcribe))
    monkeypatch.setitem(sys.modules, "mlx_whisper.transcribe", fake_mod)
    seen = []
    asr.transcribe_mlx(np.zeros(16000 * 10, dtype=np.float32), clips=[(0.0, 3.0), (5.0, 6.0)], on_progress=seen.append)
    assert seen == pytest.approx([0.375, 0.75, 0.75, 0.875, 1.0, 1.0])
    assert fake_mod.tqdm is None  # restored


# ---------------------------------------------------------------- worker process lifecycle

WORKER_WITH_SLEEP_JOB = """
import logging, sys, time
from whisperjet import worker
logging.basicConfig(level=logging.INFO)
def sleep_job(job, token, report):
    report.emit("start", file="slow.mp3")
    time.sleep(60)
worker.JOBS["sleep"] = sleep_job
sys.exit(worker.run_worker())
"""


def _spawn():
    import subprocess
    import sys

    p = subprocess.Popen(
        [sys.executable, "-c", WORKER_WITH_SLEEP_JOB],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    assert json.loads(p.stdout.readline())["event"] == "ready"
    return p


def _finish(p):
    p.wait(timeout=20)
    out, err = p.stdout.read(), p.stderr.read()
    return p.returncode, [json.loads(x)["event"] for x in out.splitlines()], err


@pytest.mark.parametrize("how", ["eof", "quit", "SIGTERM", "SIGINT"])
def test_idle_worker_stops_cleanly(how):
    import signal

    p = _spawn()
    if how == "eof":
        p.stdin.close()
    elif how == "quit":
        p.stdin.write('{"type": "quit"}\n')
        p.stdin.flush()
    else:
        p.send_signal(getattr(signal, how))
    code, events, err = _finish(p)
    assert code == 0
    assert events == ["stopped"]
    assert "Traceback" not in err
    assert "engine stopped" in err


@pytest.mark.parametrize("sig", ["SIGINT", "SIGTERM"])
def test_signal_during_job_cancels_it(sig):
    import signal

    p = _spawn()
    p.stdin.write('{"id": "7", "type": "sleep", "input": "/x/slow.mp3"}\n')
    p.stdin.flush()
    assert json.loads(p.stdout.readline())["event"] == "start"
    p.send_signal(getattr(signal, sig))
    code, events, err = _finish(p)
    assert code == 0
    assert events == ["cancelled", "stopped"]
    assert "cancelled slow.mp3" in err
    assert "Traceback" not in err
