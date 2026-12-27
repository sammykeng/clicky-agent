/**
 * Clicky Proxy Worker
 *
 * Proxies requests to Claude and ElevenLabs APIs so the app never
 * ships with raw API keys. Keys are stored as Cloudflare secrets.
 *
 * Routes:
 *   POST /chat  → Anthropic Messages API (streaming)
 *   GET  /v1/models → router's model catalog (fills the app's Model dropdown)
 *   POST /tts   → ElevenLabs TTS API
 */

interface Env {
  // Local FreeLLMAPI router (http://127.0.0.1:31415) — Anthropic-compatible.
  CHAT_API_KEY: string;
  CHAT_MODEL: string;
  ELEVENLABS_API_KEY: string;
  ELEVENLABS_VOICE_ID: string;
  ASSEMBLYAI_API_KEY: string;
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);

    // GET /v1/models: expose the router's model catalog so the app's Model
    // dropdown fills with the models that actually work through this proxy.
    if (request.method === "GET" && url.pathname === "/v1/models") {
      return handleModels(env);
    }

    if (request.method !== "POST") {
      return new Response("Method not allowed", { status: 405 });
    }

    try {
      if (url.pathname === "/chat") {
        return await handleChat(request, env);
      }

      if (url.pathname === "/tts") {
        return await handleTTS(request, env);
      }

      if (url.pathname === "/transcribe-token") {
        return await handleTranscribeToken(env);
      }

      if (url.pathname === "/stt") {
        return await handleSTT(request);
      }
    } catch (error) {
      console.error(`[${url.pathname}] Unhandled error:`, error);
      return new Response(
        JSON.stringify({ error: String(error) }),
        { status: 500, headers: { "content-type": "application/json" } }
      );
    }

    return new Response("Not found", { status: 404 });
  },
};

async function handleChat(request: Request, env: Env): Promise<Response> {
  const body = await request.text();

  // Pass the app's model through untouched (the dropdown lists the router's
  // own catalog via GET /v1/models). Only fall back to the configured default
  // when the request carries no model at all.
  let payload: Record<string, unknown> = {};
  try {
    payload = JSON.parse(body);
  } catch {
    // leave as-is — the router will return a clear error
  }
  const requestedModel = payload.model;
  if (typeof requestedModel !== "string" || requestedModel.trim() === "") {
    payload.model = env.CHAT_MODEL || "auto";
  }

  const response = await fetch("http://127.0.0.1:31415/v1/messages", {
    method: "POST",
    headers: {
      "x-api-key": env.CHAT_API_KEY,
      "anthropic-version": "2023-06-01",
      "content-type": "application/json",
    },
    body: JSON.stringify(payload),
  });

  if (!response.ok) {
    const errorBody = await response.text();
    console.error(`[/chat] Anthropic API error ${response.status}: ${errorBody}`);
    return new Response(errorBody, {
      status: response.status,
      headers: { "content-type": "application/json" },
    });
  }

  return new Response(response.body, {
    status: response.status,
    headers: {
      "content-type": response.headers.get("content-type") || "text/event-stream",
      "cache-control": "no-cache",
    },
  });
}

async function handleModels(env: Env): Promise<Response> {
  // Straight passthrough of the router's model catalog
  // ({"object":"list","data":[{"id":...,"name":...},...]}). The router's
  // own key stays server-side — the app never sees it.
  const response = await fetch("http://127.0.0.1:31415/v1/models", {
    method: "GET",
    headers: {
      "x-api-key": env.CHAT_API_KEY,
      "anthropic-version": "2023-06-01",
    },
  });

  if (!response.ok) {
    const errorBody = await response.text();
    console.error(`[/v1/models] router error ${response.status}: ${errorBody}`);
    return new Response(errorBody, {
      status: response.status,
      headers: { "content-type": "application/json" },
    });
  }

  return new Response(response.body, {
    status: response.status,
    headers: { "content-type": response.headers.get("content-type") || "application/json" },
  });
}

async function handleSTT(request: Request): Promise<Response> {
  // Local Whisper STT server (stt-server/server.py, :8788).
  // The app POSTs raw WAV (audio/wav, 16 kHz mono) and receives {"text"}.
  const wav = await request.arrayBuffer();

  const response = await fetch("http://127.0.0.1:8788/stt", {
    method: "POST",
    headers: { "content-type": "audio/wav" },
    body: wav,
  });

  if (!response.ok) {
    const errorBody = await response.text();
    console.error(`[/stt] Whisper STT error ${response.status}: ${errorBody}`);
    return new Response(errorBody, {
      status: response.status,
      headers: { "content-type": "application/json" },
    });
  }

  const data = await response.text();
  return new Response(data, {
    status: 200,
    headers: { "content-type": "application/json" },
  });
}

async function handleTranscribeToken(env: Env): Promise<Response> {
  const response = await fetch(
    "https://streaming.assemblyai.com/v3/token?expires_in_seconds=480",
    {
      method: "GET",
      headers: {
        authorization: env.ASSEMBLYAI_API_KEY,
      },
    }
  );

  if (!response.ok) {
    const errorBody = await response.text();
    console.error(`[/transcribe-token] AssemblyAI token error ${response.status}: ${errorBody}`);
    return new Response(errorBody, {
      status: response.status,
      headers: { "content-type": "application/json" },
    });
  }

  const data = await response.text();
  return new Response(data, {
    status: 200,
    headers: { "content-type": "application/json" },
  });
}

async function handleTTS(request: Request, _env: Env): Promise<Response> {
  const body = await request.text();

  // Local TTS server (tts-server/server.py, run with ~/.venvs/tts/bin/python).
  // POST {text} -> audio/wav. Backends via env TTS_BACKEND:
  //   piper (fast, RTF ~0.04) | omnivoice (clone voice, quality, RTF ~2-4 on M1)
  const response = await fetch("http://127.0.0.1:8789/tts", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body,
  });

  if (!response.ok) {
    const errorBody = await response.text();
    console.error(`[/tts] local TTS server error ${response.status}: ${errorBody}`);
    return new Response(errorBody, {
      status: response.status,
      headers: { "content-type": "application/json" },
    });
  }

  return new Response(response.body, {
    status: response.status,
    headers: {
      "content-type": response.headers.get("content-type") || "audio/wav",
    },
  });
}
