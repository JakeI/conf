#!/usr/bin/env python3
"""sst diarization worker — runs inside a uv-managed torch environment.

Invoked by the main `sst` script (never directly):

    uv run --no-project --python 3.12 \
        --with torch --with transformers==5.23.0 sst_diarize.py WAV MAX_SPEAKERS

WAV must be 16 kHz mono PCM (the main script prepares it with ffmpeg).
Prints one JSON object on stdout:

    {"exclusive": [{"start": .., "end": .., "speaker": ".."}, ...],
     "overlapping": [...],
     "metadata": {...}}

Progress goes to stderr as plain lines. Mirrors the proven Nemotron-3
predict path from the transcriber project.
"""

from __future__ import annotations

import json
import math
import sys
import wave

import numpy as np

MODEL_ID = "nvidia/Nemotron-3-Diarization"
MODEL_REVISION = "52a432672732425e4c19765b9fec9b5810e6f4ba"
SAMPLE_RATE = 16000


def log(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


def load_audio(wav_path: str) -> np.ndarray:
    with wave.open(wav_path, "rb") as handle:
        if handle.getframerate() != SAMPLE_RATE:
            raise SystemExit(f"expected {SAMPLE_RATE} Hz input, got "
                             f"{handle.getframerate()} Hz")
        if handle.getnchannels() != 1:
            raise SystemExit("expected mono input")
        if handle.getsampwidth() != 2:
            raise SystemExit("expected 16-bit PCM input")
        frames = handle.readframes(handle.getnframes())
    return np.frombuffer(frames, dtype=np.int16).astype(np.float32) / 32768.0


def load_model():
    import torch
    from transformers import AutoModelForAudioFrameClassification, AutoProcessor

    processor = AutoProcessor.from_pretrained(
        MODEL_ID, revision=MODEL_REVISION, token=False, trust_remote_code=False)
    device = "cuda" if torch.cuda.is_available() else "cpu"
    model = AutoModelForAudioFrameClassification.from_pretrained(
        MODEL_ID, revision=MODEL_REVISION, token=False, trust_remote_code=False,
    ).to(device).eval()
    return processor, model


def predict(audio, *, max_speakers: int):
    """Return (overlapping_turns, exclusive_turns, metadata)."""
    import torch

    if not 1 <= max_speakers <= 8:
        raise SystemExit("Nemotron supports at most eight speakers")
    log("loading neural diarization model")
    processor, model = load_model()
    inputs = processor(audio, sampling_rate=SAMPLE_RATE,
                       return_tensors="pt").to(model.device)
    duration = len(audio) / SAMPLE_RATE
    log(f"neural speaker diarization: {duration:.0f}s of audio")
    chunks = 0

    def report_chunk(_module, _args, _output):
        nonlocal chunks
        chunks += 1
        seconds = chunks * model.config.chunk_length * 0.08
        log(f"neural speaker diarization: "
            f"{min(seconds, duration):.0f}/{duration:.0f}s")

    hook = model.model.register_forward_hook(report_chunk)
    try:
        with torch.inference_mode():
            logits = model(**inputs).logits
    finally:
        hook.remove()

    mask = inputs.attention_mask[:, :logits.shape[1]]
    # Restrict eligible model channels to the requested speaker ceiling.
    if max_speakers < logits.shape[-1]:
        support = ((logits.sigmoid() > 0.5) & mask.bool()[..., None]).sum((0, 1))
        keep = torch.argsort(support, descending=True, stable=True)[:max_speakers]
        eligible = torch.zeros(logits.shape[-1], device=logits.device,
                               dtype=torch.bool)
        eligible[keep] = True
        logits = logits.masked_fill(~eligible, -torch.inf)
    overlapping = processor.extract_speaker_dict(logits, mask)[0]
    best = logits.argmax(-1, keepdim=True)
    exclusive_logits = torch.full_like(logits, -torch.inf)
    exclusive_logits.scatter_(-1, best, logits.gather(-1, best))
    exclusive = processor.extract_speaker_dict(exclusive_logits, mask)[0]

    def turns(segments):
        return [{"start": float(s["Start"]), "end": min(float(s["End"]), duration),
                 "speaker": str(s["Speaker"])}
                for s in segments
                if math.isfinite(s["Start"]) and math.isfinite(s["End"])
                and 0 <= s["Start"] < min(s["End"], duration)]

    log("extracting speaker turns")
    return turns(overlapping), turns(exclusive), {
        "backend": "transformers", "model": MODEL_ID,
        "revision": MODEL_REVISION, "device": str(model.device),
        "exclusive_assignment": True,
    }


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    wav_path, max_speakers = sys.argv[1], int(sys.argv[2])
    audio = load_audio(wav_path)
    overlapping, exclusive, metadata = predict(audio, max_speakers=max_speakers)
    json.dump({"overlapping": overlapping, "exclusive": exclusive,
               "metadata": metadata}, sys.stdout, ensure_ascii=False)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
