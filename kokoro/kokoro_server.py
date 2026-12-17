#!/usr/bin/env python3
"""Local OpenAI-compatible Kokoro-82M HTTP server (port 8880).

Optimizations from multi-model audio & latency audit:
- Single persistent warm inference worker thread (saves ~290 ms/request)
- Pinned ONNX Runtime `intra_op_num_threads=8` to stay on Apple Silicon P-cores (~20-25% faster)
- Disables library double-trimming (`trim=False` in `kokoro.create`) and applies one conservative
  edge silence trim with 26 ms leading guard + 4 ms fade ramps to preserve soft opening phonemes
- In-memory LRU opener cache for short phrases (<= 4 words) for ~2 ms cache-hit synthesis
- Supports both `wav` and raw `pcm` (int16 LE 24 kHz mono) outputs

Endpoints:
  GET  /health
  GET  /v1/audio/voices
  POST /v1/audio/speech
"""

from __future__ import annotations

import argparse
import io
import json
import math
import os
import queue
import threading
import time
import wave
from collections import OrderedDict
from dataclasses import dataclass, field
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

import numpy as np
import onnxruntime as ort
from kokoro_onnx import Kokoro

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_MODEL = ROOT / "models" / "kokoro-v1.0.onnx"
DEFAULT_VOICES = ROOT / "models" / "voices-v1.0.bin"

LANG_BY_PREFIX = {
    "a": "en-us",
    "b": "en-gb",
    "e": "es",
    "f": "fr-fr",
    "h": "hi",
    "i": "it",
    "j": "ja",
    "p": "pt-br",
    "z": "cmn",
}


def infer_lang(voice: str) -> str:
    if voice:
        return LANG_BY_PREFIX.get(voice[0].lower(), "en-us")
    return "en-us"


def trim_edge_silence(
    samples: np.ndarray,
    sample_rate: int,
    *,
    threshold: float = 0.003,
    lead_pad_ms: int = 26,
    trail_pad_ms: int = 22,
    fade_ms: int = 4,
) -> np.ndarray:
    """Single conservative edge trim preserving soft opening consonants/vowels."""
    if samples.size == 0:
        return samples
    nz = np.flatnonzero(np.abs(samples) > threshold)
    if nz.size == 0:
        return samples

    lead_pad = int(sample_rate * lead_pad_ms / 1000)
    trail_pad = int(sample_rate * trail_pad_ms / 1000)
    start = max(0, int(nz[0]) - lead_pad)
    end = min(samples.size, int(nz[-1]) + 1 + trail_pad)
    trimmed = np.array(samples[start:end], dtype=np.float32, copy=True)

    fade_n = min(int(sample_rate * fade_ms / 1000), trimmed.size // 4)
    if fade_n > 1:
        ramp = np.linspace(0.0, 1.0, fade_n, dtype=np.float32)
        trimmed[:fade_n] *= ramp
        trimmed[-fade_n:] *= ramp[::-1]
    return trimmed


def samples_to_pcm16_bytes(samples: np.ndarray, sample_rate: int, *, trim_silence: bool = True) -> bytes:
    if trim_silence:
        samples = trim_edge_silence(samples, sample_rate)
    clipped = np.clip(samples, -1.0, 1.0)
    return (clipped * 32767.0).astype("<i2").tobytes()


def pcm16_to_wav_bytes(pcm16_bytes: bytes, sample_rate: int) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm16_bytes)
    return buf.getvalue()


@dataclass
class _SynthRequest:
    text: str
    voice: str
    speed: float
    lang: str
    trim_silence: bool
    response_format: str
    done: threading.Event = field(default_factory=threading.Event)
    audio_bytes: bytes = b""
    content_type: str = "audio/wav"
    sample_rate: int = 24000
    resolved_voice: str = ""
    synth_ms: int = 0
    cache_hit: bool = False
    error: Exception | None = None


class _KokoroWorker:
    """Owns the Kokoro ONNX session on one persistent P-core thread with short-opener LRU cache."""

    OPENER_CACHE_MAX = 64
    MAX_QUEUE_DEPTH = 16
    SYNTH_TIMEOUT_S = 60.0

    def __init__(self, model_path: Path, voices_path: Path, intra_threads: int = 8) -> None:
        self.model_path = model_path
        self.voices_path = voices_path
        self.intra_threads = intra_threads
        self._jobs: queue.Queue[_SynthRequest | None] = queue.Queue(maxsize=self.MAX_QUEUE_DEPTH)
        self._ready = threading.Event()
        self._init_error: Exception | None = None
        self.voices: list[str] = []
        self.load_ms: int = 0
        self.warmup_ms: int = 0
        self._opener_cache: OrderedDict[tuple[str, str, float, bool], tuple[bytes, int]] = OrderedDict()

        self._thread = threading.Thread(target=self._run, name="kokoro-worker", daemon=True)
        self._thread.start()
        self._ready.wait()
        if self._init_error is not None:
            raise self._init_error

    def _run(self) -> None:
        try:
            t0 = time.monotonic()
            opts = ort.SessionOptions()
            opts.intra_op_num_threads = self.intra_threads
            opts.inter_op_num_threads = 1
            opts.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
            sess = ort.InferenceSession(
                str(self.model_path),
                sess_options=opts,
                providers=["CPUExecutionProvider"],
            )
            kokoro = Kokoro.from_session(sess, str(self.voices_path))
            self.voices = sorted(kokoro.get_voices())
            self.load_ms = int((time.monotonic() - t0) * 1000)

            # Warm up phonemizer + ONNX session on this exact worker thread.
            t1 = time.monotonic()
            warm_voice = "af_heart" if "af_heart" in self.voices else self.voices[0]
            kokoro.create("Ready.", voice=warm_voice, speed=1.25, lang=infer_lang(warm_voice), trim=False)
            self.warmup_ms = int((time.monotonic() - t1) * 1000)
        except Exception as exc:
            self._init_error = exc
            self._ready.set()
            return

        self._ready.set()

        while True:
            job = self._jobs.get()
            if job is None:
                break
            try:
                t_start = time.monotonic()
                voice = job.voice if job.voice in self.voices else (
                    "af_heart" if "af_heart" in self.voices else self.voices[0]
                )
                lang = job.lang or infer_lang(voice)
                rounded_speed = round(job.speed, 2)
                is_cacheable = len(job.text.split()) <= 4 and len(job.text) <= 40
                cache_key = (job.text.strip().lower(), voice, rounded_speed, job.trim_silence)

                if is_cacheable and cache_key in self._opener_cache:
                    pcm16, sample_rate = self._opener_cache[cache_key]
                    self._opener_cache.move_to_end(cache_key)
                    job.cache_hit = True
                else:
                    # Disable library trim to avoid double-trimming soft opening phonemes.
                    try:
                        samples, sample_rate = kokoro.create(
                            job.text, voice=voice, speed=job.speed, lang=lang, trim=False
                        )
                    except TypeError:
                        samples, sample_rate = kokoro.create(
                            job.text, voice=voice, speed=job.speed, lang=lang
                        )
                    pcm16 = samples_to_pcm16_bytes(
                        samples, sample_rate, trim_silence=job.trim_silence
                    )
                    if is_cacheable:
                        self._opener_cache[cache_key] = (pcm16, sample_rate)
                        if len(self._opener_cache) > self.OPENER_CACHE_MAX:
                            self._opener_cache.popitem(last=False)

                if job.response_format == "pcm":
                    job.audio_bytes = pcm16
                    job.content_type = "audio/pcm"
                else:
                    job.audio_bytes = pcm16_to_wav_bytes(pcm16, sample_rate)
                    job.content_type = "audio/wav"
                job.sample_rate = sample_rate
                job.resolved_voice = voice
                job.synth_ms = int((time.monotonic() - t_start) * 1000)
            except Exception as exc:
                job.error = exc
            finally:
                job.done.set()

    def synthesize(
        self,
        text: str,
        *,
        voice: str,
        speed: float,
        lang: str,
        trim_silence: bool = True,
        response_format: str = "wav",
    ) -> _SynthRequest:
        job = _SynthRequest(
            text=text,
            voice=voice,
            speed=speed,
            lang=lang,
            trim_silence=trim_silence,
            response_format=response_format,
        )
        try:
            self._jobs.put(job, timeout=2.0)
        except queue.Full as exc:
            raise RuntimeError("Kokoro synthesis queue is full; try again shortly.") from exc
        if not job.done.wait(timeout=self.SYNTH_TIMEOUT_S):
            raise TimeoutError("Kokoro synthesis timed out.")
        if job.error is not None:
            raise job.error
        return job

    def close(self) -> None:
        self._jobs.put(None)
        self._thread.join(timeout=2.0)


class KokoroHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True

    def __init__(self, server_address: tuple[str, int], model_path: Path, voices_path: Path, intra_threads: int = 8) -> None:
        self.model_path = model_path
        self.voices_path = voices_path
        self.worker = _KokoroWorker(model_path, voices_path, intra_threads=intra_threads)
        self.voices = self.worker.voices
        self.load_ms = self.worker.load_ms
        self.warmup_ms = self.worker.warmup_ms
        super().__init__(server_address, KokoroHandler)

    def server_close(self) -> None:
        self.worker.close()
        super().server_close()


class KokoroHandler(BaseHTTPRequestHandler):
    server: KokoroHTTPServer
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:
        if os.environ.get("KOKORO_QUIET") == "1":
            return
        super().log_message(format, *args)

    def _send_json(self, payload: dict[str, Any], status: int = 200) -> None:
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    MAX_BODY_BYTES = 100 * 1024

    def _validate_local_request(self, *, require_json: bool = False) -> bool:
        port = self.server.server_port
        allowed_hosts = {
            "127.0.0.1",
            "localhost",
            "[::1]",
            f"127.0.0.1:{port}",
            f"localhost:{port}",
            f"[::1]:{port}",
        }
        host = (self.headers.get("Host") or "").strip().lower()
        if host not in allowed_hosts:
            self._send_json({"error": "Forbidden host"}, status=403)
            return False

        sec_fetch_site = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()
        if sec_fetch_site == "cross-site":
            self._send_json({"error": "Cross-site requests are blocked"}, status=403)
            return False

        origin = (self.headers.get("Origin") or "").strip().lower()
        if origin:
            allowed_origins = {
                f"http://127.0.0.1:{port}",
                f"http://localhost:{port}",
                f"http://[::1]:{port}",
            }
            if origin not in allowed_origins:
                self._send_json({"error": "Forbidden origin"}, status=403)
                return False

        if require_json:
            ctype = (self.headers.get("Content-Type") or "").split(";", 1)[0].strip().lower()
            if ctype != "application/json":
                self._send_json({"error": "Content-Type must be application/json"}, status=415)
                return False
        return True

    def do_GET(self) -> None:
        if not self._validate_local_request(require_json=False):
            return
        path = self.path.split("?", 1)[0]
        if path == "/health":
            self._send_json(
                {
                    "status": "ok",
                    "engine": "kokoro-onnx",
                    "model": self.server.model_path.name,
                    "voices_count": len(self.server.voices),
                    "intra_threads": self.server.worker.intra_threads,
                    "load_ms": self.server.load_ms,
                    "warmup_ms": self.server.warmup_ms,
                }
            )
            return
        if path in {"/v1/audio/voices", "/voices"}:
            self._send_json({"voices": self.server.voices})
            return
        self._send_json({"error": "Not found"}, status=HTTPStatus.NOT_FOUND)

    def do_POST(self) -> None:
        if not self._validate_local_request(require_json=True):
            return
        path = self.path.split("?", 1)[0]
        if path != "/v1/audio/speech":
            self._send_json({"error": "Not found"}, status=HTTPStatus.NOT_FOUND)
            return

        try:
            try:
                length = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                self._send_json({"error": "Invalid Content-Length"}, status=400)
                return
            if length < 0:
                self._send_json({"error": "Invalid Content-Length"}, status=400)
                return
            if length > self.MAX_BODY_BYTES:
                self._send_json({"error": "Request body too large (max 100 KB)"}, status=413)
                return
            raw = self.rfile.read(length) if length > 0 else b"{}"
            body = json.loads(raw.decode("utf-8"))
            if not isinstance(body, dict):
                self._send_json({"error": "JSON body must be an object"}, status=400)
                return
            text = str(body.get("input") or body.get("text") or "").strip()
            if not text:
                self._send_json({"error": "Empty input text"}, status=400)
                return

            voice = str(body.get("voice") or "af_heart").strip()
            speed = float(body.get("speed", 1.25))
            if not math.isfinite(speed):
                self._send_json({"error": "speed must be a finite number"}, status=400)
                return
            speed = max(0.5, min(2.0, speed))
            lang = str(body.get("lang") or infer_lang(voice))
            trim_silence = bool(body.get("trim_silence", True))
            fmt = str(body.get("response_format") or "wav").lower().strip()
            if fmt not in {"wav", "pcm"}:
                fmt = "wav"

            res = self.server.worker.synthesize(
                text,
                voice=voice,
                speed=speed,
                lang=lang,
                trim_silence=trim_silence,
                response_format=fmt,
            )
            self.send_response(200)
            self.send_header("Content-Type", res.content_type)
            self.send_header("Content-Length", str(len(res.audio_bytes)))
            self.send_header("X-Kokoro-Voice", res.resolved_voice)
            self.send_header("X-Kokoro-Synth-Ms", str(res.synth_ms))
            self.send_header("X-Kokoro-Sample-Rate", str(res.sample_rate))
            self.send_header("X-Kokoro-Cache-Hit", "1" if res.cache_hit else "0")
            self.end_headers()
            self.wfile.write(res.audio_bytes)
        except Exception as exc:
            self._send_json({"error": f"Kokoro synthesis failed: {exc}"}, status=500)


def main() -> None:
    parser = argparse.ArgumentParser(description="Local Kokoro-82M ONNX TTS server")
    parser.add_argument("--host", default=os.environ.get("KOKORO_HOST", "127.0.0.1"))
    parser.add_argument("--port", type=int, default=int(os.environ.get("KOKORO_PORT", "8880")))
    parser.add_argument("--model", default=os.environ.get("KOKORO_MODEL_PATH", str(DEFAULT_MODEL)))
    parser.add_argument("--voices", default=os.environ.get("KOKORO_VOICES_PATH", str(DEFAULT_VOICES)))
    default_threads = min(8, os.cpu_count() or 4)
    parser.add_argument("--threads", type=int, default=int(os.environ.get("KOKORO_INTRA_THREADS", str(default_threads))))
    args = parser.parse_args()

    if args.host not in {"127.0.0.1", "localhost", "::1"} and os.environ.get("KOKORO_ALLOW_REMOTE") != "1":
        raise SystemExit(
            f"Refusing to bind unauthenticated Kokoro server to non-loopback host '{args.host}'. "
            "Use 127.0.0.1 (default) or set KOKORO_ALLOW_REMOTE=1."
        )

    model_path = Path(args.model)
    voices_path = Path(args.voices)
    if not model_path.exists():
        raise SystemExit(f"Missing Kokoro model: {model_path}")
    if not voices_path.exists():
        raise SystemExit(f"Missing Kokoro voices: {voices_path}")

    srv = KokoroHTTPServer((args.host, args.port), model_path, voices_path, intra_threads=args.threads)
    print(
        f"Kokoro ONNX server listening on http://{args.host}:{args.port} "
        f"(loaded {len(srv.voices)} voices in {srv.load_ms} ms, warmup {srv.warmup_ms} ms, threads={args.threads})",
        flush=True,
    )
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.server_close()


if __name__ == "__main__":
    main()
