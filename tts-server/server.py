#!/usr/bin/env python3
"""Clicky local TTS server (127.0.0.1:8789).

POST /tts  {"text": "..."}  ->  audio/wav (24 kHz mono, 16-bit PCM)
GET  /health                ->  {"backend": ..., "ready": ...}

Backends (env TTS_BACKEND):
  piper      — vi_VN-vais1000-medium, RTF ~0.1 on M1 (default, fast)
  omnivoice  — k2-fsa/OmniVoice 2.45B voice-clone prompt, RTF ~2-4 on M1
               (high quality, slow; set OMNI_NUM_STEP=16)

Run:  ~/.venvs/tts/bin/python server.py
"""

import io
import os
import sys
import threading
import wave

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse, Response

HOST = os.environ.get("TTS_HOST", "127.0.0.1")
PORT = int(os.environ.get("TTS_PORT", "8789"))
BACKEND = os.environ.get("TTS_BACKEND", "piper").lower()
OMNI_PROMPT = os.path.expanduser(
    os.environ.get("OMNI_VOICE_PROMPT", "~/Documents/clicky-agent/tts-server/clicky_voice.pt")
)
OMNI_NUM_STEP = int(os.environ.get("OMNI_NUM_STEP", "16"))
PIPER_VOICE = os.path.expanduser(
    os.environ.get(
        "PIPER_VOICE",
        "~/.venvs/tts/piper_voices/vi_VN-vais1000-medium.onnx",
    )
)

app = FastAPI()
state = {"backend": BACKEND, "ready": False, "voice": None, "lock": threading.Lock()}


def load_piper():
    from piper_tts import PiperVoice

    voice = PiperVoice.load(PIPER_VOICE)
    print(f"[tts-server] piper loaded: {PIPER_VOICE}", flush=True)
    return ("piper", voice)


def load_omnivoice():
    import torch
    from omnivoice import OmniVoice, VoiceClonePrompt

    model = OmniVoice.from_pretrained(
        "k2-fsa/OmniVoice", device_map="mps", dtype=torch.float16
    )
    prompt = VoiceClonePrompt.load(OMNI_PROMPT)
    print(
        f"[tts-server] omnivoice loaded (num_step={OMNI_NUM_STEP}, prompt={OMNI_PROMPT})",
        flush=True,
    )
    return ("omnivoice", (model, prompt))


def synth_piper(text: str) -> bytes:
    _, voice = state["voice"]
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wav:
        voice.synthesize_wav(text, wav)
    return buf.getvalue()


def synth_omnivoice(text: str) -> bytes:
    import numpy as np
    import soundfile as sf

    _, (model, prompt) = state["voice"]
    # generate() already runs under @torch.inference_mode()
    audios = model.generate(
        text=text,
        voice_clone_prompt=prompt,
        language="vi",
        num_step=OMNI_NUM_STEP,
    )
    pcm = np.clip(audios[0], -1.0, 1.0)
    buf = io.BytesIO()
    sf.write(buf, pcm, model.sampling_rate, format="WAV", subtype="PCM_16")
    return buf.getvalue()


@app.get("/health")
def health():
    return {
        "backend": state["backend"],
        "ready": state["ready"],
        "num_step": OMNI_NUM_STEP if state["backend"] == "omnivoice" else None,
    }


@app.post("/tts")
@app.post("/tts/{voice_id}")
async def tts(request: Request, voice_id: str = ""):
    try:
        payload = await request.json()
    except Exception:
        payload = {}
    text = (payload.get("text") or "").strip()
    if not text:
        return JSONResponse({"error": "missing 'text'"}, status_code=400)

    with state["lock"]:
        try:
            wav = (synth_omnivoice if state["backend"] == "omnivoice" else synth_piper)(text)
        except Exception as exc:  # noqa: BLE001
            import traceback

            traceback.print_exc()
            return JSONResponse({"error": str(exc)}, status_code=500)

    return Response(
        content=wav,
        media_type="audio/wav",
        headers={"x-tts-backend": state["backend"]},
    )


if __name__ == "__main__":
    try:
        state["voice"] = load_omnivoice() if BACKEND == "omnivoice" else load_piper()
        state["ready"] = True
    except Exception as exc:  # noqa: BLE001
        print(f"[tts-server] FAILED to load backend '{BACKEND}': {exc}", file=sys.stderr)
        raise SystemExit(1)

    import uvicorn

    uvicorn.run(app, host=HOST, port=PORT, log_level="warning")
