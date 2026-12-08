# Contributing to WhisperJet

Thanks for your interest!
Bug reports, ideas and pull requests are welcome.

## Reporting a bug

Open an issue with:

- What you ran (the command or what you did in the app) and what you expected.
- Your Mac model, macOS version and Python version, and the output of `whisperjet doctor`.
- The relevant part of the log (`~/Library/Logs/WhisperJet/engine.log` for the app).

Please do not attach recordings or transcripts of real people unless they agreed to it.
A short synthetic sample (see `tests/make_sample.sh`) that shows the problem is ideal.

## Development setup

```bash
brew install ffmpeg
python3.12 -m venv .venv && source .venv/bin/activate
pip install -e '.[dev]'
```

Before opening a pull request:

```bash
ruff check . && ruff format --check .
pytest
swift build --package-path app   # if you changed the Mac app
```

The unit tests must not need models, a GPU or network access, so they run in CI on Linux and macOS.
For changes that affect accuracy, also run an end-to-end check with a synthetic sample:

```bash
tests/make_sample.sh
whisperjet test_audio/conversacion.mp3 --speakers 3
python tests/score_sample.py out/conversacion/conversacion.json test_audio/conversacion.truth.tsv
```

Include the before and after scores in the pull request.

## Pull requests

- Keep each pull request focused on one change.
- Add or update tests for behavior changes.
- Update the README when you change a command-line option or an app feature.
- Never commit audio, transcripts, `.env` files or tokens.

## Releases

Maintainers bump `__version__` in `whisperjet/__init__.py`, merge to `main`, and push a matching tag (for example `v0.2.0`).
The release workflow builds the package and creates the GitHub release.

By contributing, you agree that your contributions are licensed under the MIT License.
