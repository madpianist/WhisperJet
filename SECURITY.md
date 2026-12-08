# Security policy

## Reporting a vulnerability

Please report security issues privately through GitHub's [private vulnerability reporting](https://github.com/madpianist/whisperjet/security/advisories/new), not in a public issue.
You should get a reply within a week.

## Scope

WhisperJet runs locally and sends no audio or transcripts anywhere.
It contacts the network only to download models from Hugging Face (and, with `--engine nemotron`, to talk to a NeMo-Speech server it starts on `localhost`).

Things worth reporting include:

- A way for a crafted audio file, output folder or job message to run code or write outside the chosen output folder.
- The Hugging Face token (`HF_TOKEN`) leaking into logs, outputs or error messages.
- The local Nemotron server being reachable from other machines.

## Keeping your token safe

Keep `HF_TOKEN` in `.env` (which is git-ignored) or use `hf auth login`, and never paste it into an issue or log.
A read-only token is enough.
