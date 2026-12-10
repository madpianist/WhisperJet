# WhisperJet

[![CI](https://github.com/madpianist/whisperjet/actions/workflows/ci.yml/badge.svg)](https://github.com/madpianist/whisperjet/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Transcription with speaker diarization for Apple Silicon Macs (M1 or later; Mac only).
Built for documentary interviews and noisy group recordings with any number of speakers (2-speaker interviews to large groups).
It works in the 99 languages Whisper knows, detects the language by itself, and has word-level timing for about 40 of them, English and Spanish included.
Spanish is the most tested language so far.

## How it works

| Stage | Model | Runs on |
|---|---|---|
| Who speaks when | [pyannote `speaker-diarization-community-1`](https://huggingface.co/pyannote/speaker-diarization-community-1) (no speaker limit) | Apple GPU (MPS) |
| What they say | Whisper `large-v3` via [mlx-whisper](https://github.com/ml-explore/mlx-examples/tree/main/whisper) | Apple GPU (MLX) |
| Word timing | A wav2vec2 model for the language via WhisperX alignment (see [Languages](#languages)) | Apple GPU (MPS) |
| Speaker per word | WhisperX `assign_word_speakers` + word-level re-splitting + sentence cleanup | CPU |

Diarization runs first, and Whisper only transcribes the regions where someone is speaking.
That cuts Whisper's habit of inventing text in silence, wind or crowd noise.
Whisper segments that span a speaker change (a quick "sí", an interruption) are split at the
word where the speaker changes, so short interjections get the right label.

## Languages

By default WhisperJet detects the language: Whisper listens to three 30-second samples of speech spread over the recording and picks the most likely language.
Pass `-l` / `--language` (a code like `en`, or a name like `English`) to skip detection, which is safer for very short recordings or ones that mix languages.

Word timing uses a wav2vec2 model trained on the language, downloaded the first time that language is used:

- Spanish: [`jonatasgrosman/wav2vec2-large-xlsr-53-spanish`](https://huggingface.co/jonatasgrosman/wav2vec2-large-xlsr-53-spanish).
- English, French, German and Italian: the torchaudio models WhisperX uses by default.
- About 35 more languages (Portuguese, Dutch, Japanese, Chinese, Russian, Polish, Arabic, Hindi, ...): the Hugging Face models WhisperX uses by default.
- Any other language Whisper knows (Bulgarian, Malay, Swahili, ...): there is no word aligner, so each word's time is estimated from its share of the sentence.
  The transcript is just as good, but subtitle timing and speaker changes inside a sentence are less precise; the `.json` says `"word_timing": "estimated"`.

`--align-model` picks another wav2vec2 model from Hugging Face or torchaudio.
Speakers are labelled in the transcript's language where WhisperJet knows the word ("Speaker 1", "Hablante 1", "Locuteur 1", ...), and in English otherwise.

## Setup (once)

```bash
brew install ffmpeg
git clone https://github.com/madpianist/whisperjet.git && cd whisperjet
python3.12 -m venv .venv && source .venv/bin/activate
pip install -e '.[dev]'
hf auth login          # or: cp .env.example .env and paste your token as HF_TOKEN
```

Accept the model terms at https://huggingface.co/pyannote/speaker-diarization-community-1
("Agree and access repository") with the same Hugging Face account you signed in with.

## Use

```bash
whisperjet interview.mp3                           # -> out/interview/interview.{txt,srt,vtt,json}
whisperjet interview.mp4                           # video works too: its soundtrack is transcribed
whisperjet recordings/                              # every audio and video file in a folder
whisperjet panel.mp3 --min-speakers 6 --max-speakers 12
whisperjet interview.mp3 --speakers 2 --name "Speaker 1=Ana" --name "Speaker 2=Luis"
whisperjet interview.mp3 --prompt "Interview with Ana Gómez in Mérida, Yucatán."
whisperjet entrevista.mp3 -l es                     # say the language instead of detecting it
```

Tips for accuracy:

- **Give a speaker count or range whenever you know it.** Guessing the number of speakers is
  the biggest source of diarization errors, especially with many people.
- **Use `--prompt` for names and places**, written in the recording's language. Whisper spells proper nouns from the prompt.
- Re-running is cheap: diarization and ASR results are cached in `out/<name>/`, so changing
  formats or names doesn't redo the heavy work. Use `--force` to recompute.
- To rename or merge speakers afterwards without running any model:
  `whisperjet rename out/interview/interview.json --name "Speaker 1=Ana" --name "Speaker 3=Ana"`.
- `--model large-v3-turbo` is several times faster with a small accuracy cost.
- Video files (MP4, MOV, M4V, MKV, WebM, AVI and others ffmpeg reads) are handled like audio: only the soundtrack is decoded, so a long video costs about the same as its audio.
  When several inputs share a name (`interview.mp4` and `interview.wav`), each gets its own folder (`out/interview.mp4/`, `out/interview.wav/`).

## Mac app

![WhisperJet app](https://raw.githubusercontent.com/madpianist/whisperjet/main/docs/app.png)

Build it once (after the setup above):

```bash
app/build.sh             # -> app/build/WhisperJet.app
app/build.sh --install   # same, and copies it to /Applications
```

Then drag audio or video files (or whole folders) onto the window and press Start.
Every file gets its own subfolder in the output folder you pick, for example `~/Documents/WhisperJet/interview/`.

- Files are processed one at a time; the models stay loaded between files.
- Each file shows its stage, progress and time left; the queue shows the total time left.
- Settings: language (detected, or chosen from Whisper's 99), number of speakers (automatic, exact, or a range), names and places, engine (Whisper or Nemotron when installed), which files to write, and options for difficult audio.
  Set the defaults in Settings (⌘,); any file can have its own settings.
- When a file is done, the speakers panel lets you listen to each speaker and name them ("Speaker 1" becomes "Ana").
  Giving two speakers the same name merges them. The transcript and subtitles are rewritten instantly.
- Click any line of the transcript to hear it.
- **Review** (on a finished file, or File › Open for Review… ⇧⌘O for any video or audio file and its SRT) opens a player with the subtitles underneath, in sync, to check them without VLC.
  Each subtitle shows its speaker in that speaker's color; a timeline of colored blocks shows who speaks when, and clicking it jumps there.
  ← and → step from subtitle to subtitle, ⇧← and ⇧→ skip 5 seconds, space plays and pauses; the list on the right jumps to any subtitle.
  The subtitles reload when the SRT changes (renaming speakers, or editing it in a text editor), and you can drop another SRT or VTT on the window.
  Opening an SRT with WhisperJet in Finder finds its video by name, or from the transcript for WhisperJet's own output.
  Formats the Mac can't play directly (MKV, WebM, AVI, OGG) get a playable copy once, kept in `~/Library/Caches/WhisperJet/Previews`.
- Files that were already transcribed into the output folder show as done; Run Again reuses the cached steps.
- The Mac does not sleep while the queue runs, and a notification says when it is finished.
- The queue is kept when you quit. Window › Log shows the engine log (also in `~/Library/Logs/WhisperJet/engine.log`).
- At launch it checks ffmpeg, the Hugging Face sign-in and access to the pyannote model, and explains how to fix anything missing.

The app runs this folder's `.venv/bin/whisperjet worker`; the build records the folder's location.
If you move the folder, choose it again in Settings › Engine.

## Second engine: NVIDIA Nemotron 3.5 Transcribe (optional)

`--engine nemotron` swaps Whisper for NVIDIA's 30B speech-LLM; everything else (speakers,
word timing, cleanup) stays the same. It writes a more verbatim transcript (fillers like
"um", "pues", "¿no?", false starts and retakes) and spells names well, but needs about 40 GB
of memory while running (Whisper: about 12 GB). It covers about 40 languages (Whisper: 99) and
has no language detector, so with automatic detection Whisper `large-v3-turbo` picks the
language first (a one-time 1.6 GB download). Setup, once:

```bash
brew install cmake ninja sentencepiece abseil
git clone https://github.com/NVIDIA/NeMo-Speech.cpp ~/models/NeMo-Speech.cpp
cd ~/models/NeMo-Speech.cpp && git submodule update --init llama.cpp third_party/cpp-httplib
scripts/configure.sh metal-server && cmake --build --preset metal-server
hf download AtomicChat/NVIDIA-Nemotron-3.5-Transcribe-30B-A4B-GGUF \
  NVIDIA-Nemotron-3.5-Transcribe-30B-A4B-Q8_0.gguf NVIDIA-Nemotron-3.5-Transcribe-30B-A4B-Encoder-F16.gguf \
  --local-dir ~/models/nemotron
```

Other locations: set `NEMO_SPEECH_BIN` and `NEMOTRON_MODEL`.

## When you don't know the number of speakers

Just leave out `--speakers`. WhisperJet then counts them itself, with no upper limit (use `--min-speakers 1`
for a monologue, or `--max-speakers` to cap it; a cap is enforced by merging voices, so only set one you are sure of). The top of the `.txt` shows what it found:

```
# 2 speakers detected (talk time: Speaker 1 57:30, Speaker 2 1:06)
```

and the `.json` lists every speaker with turns and talk time. If the count looks wrong:

- Too few speakers (two people merged into one): re-run with `--speaker-sensitivity high`.
- Too many (one person split, or a tiny extra "speaker" with a few seconds of talk):
  `--speaker-sensitivity low`.
- If you know the number, `--speakers N` is always best.

Optional switches (all off by default; on our tests they did not improve accuracy on a clean
interview, but they can help on harder recordings):

- `--separate-vocals` isolates voices with Demucs before anything else. Try it for recordings
  with music or loud background noise. Costs about 4 to 5 minutes per hour of audio.
- `--silero-vad` also transcribes anything the Silero voice detector hears as speech, in case
  pyannote misses very quiet speech.
- `--numbers-as-words` writes numbers in words ("thirty years" instead of "30 years"). Numbers
  written as words get exact word timings, so they are also matched to the right speaker.
- `--no-sentence-realign` turns off sentence-level speaker cleanup. By default, a sentence that
  switches speaker in the middle (usually overlap or an "mm" from the listener) is given to the
  speaker of most of its words; short complete sentences like "Yes." keep their own speaker.

## Output

`out/<name>/<name>.txt`:

```
[0:00:03] Speaker 1: How did all this start?

[0:00:06] Speaker 2: Well, it was back in ninety-eight...
```

Also `.srt` / `.vtt` subtitles with speaker tags, and `.json` with word-level timings,
speaker IDs, the language (`language`, and `language_probability` when detected) and run timings (`speed_x_realtime`). The `.json` is always written.

Other commands: `whisperjet doctor` checks the setup and prints JSON, and `whisperjet worker`
is the JSON-lines job server the Mac app uses (see `whisperjet/worker.py`).
`--progress-json` makes the normal command print progress as JSON lines too.

## Development

```bash
pip install -e '.[dev]'
pytest                    # unit tests: no models, GPU or network needed
ruff check . && ruff format --check .
```

`tests/make_sample.sh` builds synthetic conversations with macOS `say` for end-to-end checks (Spanish by default; `tests/make_sample.sh tests/sample_truth_en.txt interview_en` makes an English one), and `tests/score_sample.py` scores a run against the ground truth.
`tests/make_video_sample.sh` turns one into a video (MP4, or MKV and WebM to test conversion) whose picture lights up a box for whoever really speaks, to check the review window's sync by eye.
See [CONTRIBUTING.md](CONTRIBUTING.md) for more.

## License

WhisperJet's code is released under the [MIT License](LICENSE).

The models are not part of this repository.
They are downloaded on first use, and each one has its own license that you accept when you use it:

| Model | License | Notes |
|---|---|---|
| [pyannote `speaker-diarization-community-1`](https://huggingface.co/pyannote/speaker-diarization-community-1) | CC-BY-4.0 | Gated: sign in to Hugging Face and accept the terms (sharing your contact information) before the first download. |
| Whisper `large-v3` / `large-v3-turbo` ([mlx-community](https://huggingface.co/mlx-community)) | MIT | |
| Word-timing models: [`jonatasgrosman/wav2vec2-large-xlsr-53-spanish`](https://huggingface.co/jonatasgrosman/wav2vec2-large-xlsr-53-spanish) and [WhisperX's defaults](https://github.com/m-bain/whisperX/blob/main/whisperx/alignment.py) for other languages | Varies (Apache-2.0 for most) | Downloaded per language on first use; check the card of the one your language uses. |
| [Demucs](https://github.com/adefossez/demucs) (only with `--separate-vocals`) | MIT | |
| [NVIDIA Nemotron 3.5 Transcribe](https://research.nvidia.com/labs/nemotron/NVIDIA-Nemotron-3.5-Transcribe/) (only with `--engine nemotron`) | OpenMDW-1.1 | |

Check each model card for the current terms before using the output commercially.
Transcribing a recording does not change the rights or privacy expectations of the people in it: get consent where it is required.
