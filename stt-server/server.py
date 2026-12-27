#!/usr/bin/env python3
"""Clicky local STT server (127.0.0.1:8788).

POST /stt   raw WAV bytes (audio/wav)  ->  {"text": "..."}
GET  /health                       ->  {"model": ..., "ready": ...}

Model: mlx-community/whisper-large-v3-turbo, loaded once at startup.
Measured on M1 (warm): 4s audio ~1.6s, 9.6s ~1.8s, but 28.8s ~19s —
so long audio is split on silence (VAD) into <=12s chunks before
transcription, keeping every push-to-talk response near ~2s.

Run:  ~/.venvs/sttbench/bin/python server.py
"""

import io
import os
import threading

import numpy as np
import soundfile as sf
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response

MODEL = os.environ.get("STT_MODEL", "mlx-community/whisper-large-v3-turbo")
LANGUAGE = os.environ.get("STT_LANGUAGE", "vi")
MAX_CHUNK_SECONDS = 10.0
MIN_SPEECH_SECONDS = 0.25
SILENCE_SPLIT_SECONDS = 0.45
FRAME_SECONDS = 0.03

app = FastAPI()
state = {"model": None, "ready": False, "lock": threading.Lock()}


def load_model():
    # ModelHolder caches the model by path, so later transcribe() calls
    # with the same path_or_hf_repo reuse the resident weights.
    import mlx.core as mx
    from mlx_whisper.transcribe import ModelHolder

    # transcribe() defaults to fp16 (decode_options["fp16"]=True); the
    # preloaded dtype must match or decoding fails on a dtype mismatch.
    model = ModelHolder.get_model(MODEL, mx.float16)
    print(f"[stt-server] model loaded: {MODEL}", flush=True)
    return model


def transcribe_segment(model, audio: np.ndarray, sample_rate: int) -> str:
    from mlx_whisper import transcribe as whisper_transcribe

    result = whisper_transcribe(
        audio,
        path_or_hf_repo=MODEL,
        language=LANGUAGE,
        condition_on_previous_text=False,
        # Cap decode retries: without this, repetitive/odd audio triggers
        # up to 6 temperature fallbacks and 3-6x longer latency.
        temperature=(0.0, 0.2, 0.4),
    )
    return result.get("text", "").strip()


def split_on_silence(audio: np.ndarray, sample_rate: int) -> list:
    """Energy-based VAD: split on silences >= SILENCE_SPLIT_SECONDS,
    then hard-cap each speech segment at MAX_CHUNK_SECONDS."""
    frame = max(1, int(FRAME_SECONDS * sample_rate))
    n_frames = len(audio) // frame
    if n_frames == 0:
        return [audio] if len(audio) else []

    frames = audio[: n_frames * frame].reshape(n_frames, frame)
    rms = np.sqrt(np.mean(frames.astype(np.float64) ** 2, axis=1))
    peak = float(np.max(rms)) if len(rms) else 0.0
    if peak < 1e-4:
        return [audio]
    threshold = max(0.004, peak * 0.06)

    is_speech = rms > threshold
    segments = []
    seg_start = None
    silent_run = 0
    frames_per_silence = SILENCE_SPLIT_SECONDS / FRAME_SECONDS
    for i, speech in enumerate(is_speech):
        if speech:
            if seg_start is None:
                seg_start = i
            silent_run = 0
        elif seg_start is not None:
            silent_run += 1
            if silent_run >= frames_per_silence:
                segments.append((seg_start, i - silent_run + 1))
                seg_start = None
                silent_run = 0
    if seg_start is not None:
        segments.append((seg_start, n_frames))

    chunks = []
    for start, end in segments:
        if (end - start) * FRAME_SECONDS < MIN_SPEECH_SECONDS:
            continue
        start_sample = int(start * frame)
        end_sample = min(int(end * frame), len(audio))
        piece = audio[start_sample:end_sample]
        max_samples = int(MAX_CHUNK_SECONDS * sample_rate)
        for offset in range(0, len(piece), max_samples):
            chunks.append(piece[offset : offset + max_samples])

    if not chunks:
        return [audio]
    return chunks


@app.get("/health")
def health():
    return {"model": MODEL, "ready": state["ready"], "language": LANGUAGE}


@app.post("/stt")
async def stt(request: Request):
    raw = await request.body()
    if not raw:
        return JSONResponse({"error": "empty body"}, status_code=400)

    try:
        audio, sample_rate = sf.read(io.BytesIO(raw), dtype="float32")
    except Exception as exc:  # noqa: BLE001
        return JSONResponse({"error": f"bad audio: {exc}"}, status_code=400)

    if audio.ndim > 1:
        audio = np.mean(audio, axis=1)
    duration = len(audio) / sample_rate
    if duration < 0.2:
        return JSONResponse({"text": ""})

    with state["lock"]:
        try:
            texts = [
                transcribe_segment(state["model"], chunk, sample_rate)
                for chunk in split_on_silence(audio, sample_rate)
            ]
        except Exception as exc:  # noqa: BLE001
            import traceback

            traceback.print_exc()
            return JSONResponse({"error": str(exc)}, status_code=500)

    text = " ".join(t for t in texts if t).strip()
    print(f"[stt-server] {duration:.1f}s -> {len(text)} chars", flush=True)
    return Response(
        content=JSONResponse({"text": text}).body,
        media_type="application/json",
        headers={"x-stt-model": MODEL.split("/")[-1]},
    )


if __name__ == "__main__":
    try:
        state["model"] = load_model()
        state["ready"] = True
    except Exception as exc:  # noqa: BLE001
        print(f"[stt-server] FAILED to load model: {exc}")
        raise SystemExit(1)

    import uvicorn

    uvicorn.run(app, host="127.0.0.1", port=8788, log_level="warning")
