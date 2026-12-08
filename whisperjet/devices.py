"""Pick the torch device for diarization and alignment (WhisperJet targets Apple Silicon Macs)."""

from __future__ import annotations


def torch_device(preferred: str = "auto") -> str:
    """Apple GPU (MPS) when available, else CPU."""
    if preferred != "auto":
        return preferred
    import torch

    return "mps" if torch.backends.mps.is_available() else "cpu"
