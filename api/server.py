#!/usr/bin/env python3
"""Local desktop TTS API for Skydive Voice Companion.

Zero external dependencies (Python 3 standard library only).
Architecture:
- Persistent zero-gap Swift AVAudioEngine + AVAudioUnitTimePitch streaming helper
  (`build/skydive-stream-player`) with automatic `afplay` fallback.
- Split-speed Kokoro synthesis: synthesizes at <= 1.25x inside Kokoro (preserving
  100% of opening phonemes cleanly) and applies real-time Apple AVAudioUnitTimePitch
  for 1.5x / 1.75x / 2x playback speed with zero added latency.
- Incremental FIFO chunked speech queue with natural phrase boundaries, scheduled
  seam pauses, generation-safe Stop cancellation, and SQLite usage/timeout recording.
"""

from __future__ import annotations

import argparse
import http.client
import io
import json
import math
import os
import re
import shlex
import shutil
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import wave
from collections import deque
from dataclasses import dataclass
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable

from chunker import (
    IncrementalSessionTracker,
    SpeechChunk,
    seam_gap_ms,
    split_into_speech_chunks,
    split_speech_chunks_with_seams,
)
from text_cleaner import clean_reply_text
from usage_recorder import DEFAULT_DB_PATH, UsageRecorder

APP_DIR = Path(__file__).resolve().parent
ROOT_DIR = APP_DIR.parent
WEB_UI_PATH = APP_DIR / "web_ui.html"
USAGE_UI_PATH = APP_DIR / "usage_ui.html"
DEFAULT_STREAM_PLAYER = ROOT_DIR / "build" / "skydive-stream-player"

KOKORO_VOICES: list[dict[str, str]] = [
    {"id": "af_heart", "label": "Heart (US Female)", "engine": "kokoro"},
    {"id": "af_bella", "label": "Bella (US Female)", "engine": "kokoro"},
    {"id": "af_nicole", "label": "Nicole (US Female)", "engine": "kokoro"},
    {"id": "af_sarah", "label": "Sarah (US Female)", "engine": "kokoro"},
    {"id": "af_sky", "label": "Sky (US Female)", "engine": "kokoro"},
    {"id": "am_adam", "label": "Adam (US Male)", "engine": "kokoro"},
    {"id": "am_michael", "label": "Michael (US Male)", "engine": "kokoro"},
    {"id": "bf_emma", "label": "Emma (UK Female)", "engine": "kokoro"},
    {"id": "bm_george", "label": "George (UK Male)", "engine": "kokoro"},
]

MACOS_FALLBACK_VOICES: list[dict[str, str]] = [
    {"id": "Samantha", "label": "Samantha (macOS)", "engine": "macos-say"},
    {"id": "Daniel", "label": "Daniel (macOS UK)", "engine": "macos-say"},
    {"id": "Karen", "label": "Karen (macOS AU)", "engine": "macos-say"},
    {"id": "Moira", "label": "Moira (macOS IE)", "engine": "macos-say"},
]

MAX_BODY_BYTES = 100 * 1024
KOKORO_CLEAN_MAX_SPEED = 1.25


def split_kokoro_speed(target_speed: float, *, use_time_pitch: bool) -> tuple[float, float]:
    """Return (kokoro_model_speed, playback_time_pitch_rate).

    Kokoro's duration predictor starves opening phonemes at >= 1.5x. Keeping Kokoro at
    <= 1.25x preserves 100% of opening consonants/vowels while AVAudioUnitTimePitch
    delivers crisp real-time 1.5x / 1.75x / 2.0x speed with zero added latency.
    """
    spd = max(0.5, min(2.0, float(target_speed)))
    if not use_time_pitch or spd <= KOKORO_CLEAN_MAX_SPEED:
        return spd, 1.0
    return KOKORO_CLEAN_MAX_SPEED, round(spd / KOKORO_CLEAN_MAX_SPEED, 4)


def wav_to_pcm16(audio_bytes: bytes) -> tuple[bytes, int]:
    """Extract raw int16 LE mono PCM and sample rate from WAV bytes."""
    with wave.open(io.BytesIO(audio_bytes), "rb") as wf:
        return wf.readframes(wf.getnframes()), wf.getframerate()


class TTSError(Exception):
    """Structured TTS failure with HTTP status code."""

    def __init__(self, message: str, *, status: int = 500, code: str = "tts_error") -> None:
        super().__init__(message)
        self.message = message
        self.status = status
        self.code = code


@dataclass
class ServerConfig:
    host: str = "127.0.0.1"
    port: int = 8765
    kokoro_base_url: str = "http://127.0.0.1:8880"
    kokoro_model: str = "kokoro"
    kokoro_voice: str = "af_heart"
    kokoro_speed: float = 1.75
    kokoro_cli_cmd: str = ""
    kokoro_timeout: float = 30.0
    allow_fallback: bool = False
    macos_voice: str = "Samantha"
    afplay_volume: str = ""
    usage_db_path: str = str(DEFAULT_DB_PATH)
    stream_player_bin: str = str(DEFAULT_STREAM_PLAYER)

    @classmethod
    def from_env(cls) -> "ServerConfig":
        return cls(
            host=os.environ.get("SKYDIVE_VOICE_HOST", "127.0.0.1"),
            port=int(os.environ.get("SKYDIVE_VOICE_PORT", "8765")),
            kokoro_base_url=os.environ.get("KOKORO_BASE_URL", "http://127.0.0.1:8880").rstrip("/"),
            kokoro_model=os.environ.get("KOKORO_MODEL", "kokoro"),
            kokoro_voice=os.environ.get("KOKORO_VOICE", "af_heart"),
            kokoro_speed=float(os.environ.get("KOKORO_SPEED", "1.75")),
            kokoro_cli_cmd=os.environ.get("KOKORO_CLI_CMD", "").strip(),
            kokoro_timeout=float(os.environ.get("KOKORO_TIMEOUT_SECONDS", "30")),
            allow_fallback=os.environ.get("SKYDIVE_VOICE_ALLOW_FALLBACK", "0") in {"1", "true", "yes"},
            macos_voice=os.environ.get("SKYDIVE_VOICE_MACOS_VOICE", "Samantha"),
            afplay_volume=os.environ.get("SKYDIVE_VOICE_AFPLAY_VOLUME", "").strip(),
            usage_db_path=os.environ.get("SKYDIVE_VOICE_USAGE_DB", str(DEFAULT_DB_PATH)),
            stream_player_bin=os.environ.get("SKYDIVE_STREAM_PLAYER_BIN", str(DEFAULT_STREAM_PLAYER)),
        )


class StreamAudioPlayer:
    """Persistent AVAudioEngine streaming helper process for zero-gap scheduled playback."""

    def __init__(
        self,
        binary_path: str,
        *,
        volume: str = "",
        on_event: Callable[[dict[str, Any]], None] | None = None,
    ) -> None:
        self.binary_path = binary_path
        self.volume = volume
        self._on_event = on_event
        self._lock = threading.Lock()
        self._proc: subprocess.Popen[bytes] | None = None
        self._reader_thread: threading.Thread | None = None
        self._closed = False
        self._ready = threading.Event()
        self._start_process_locked()

    @property
    def available(self) -> bool:
        proc = self._proc
        return proc is not None and proc.poll() is None

    def _start_process_locked(self) -> bool:
        if self._closed or not os.path.exists(self.binary_path):
            return False
        env = os.environ.copy()
        if self.volume:
            env["SKYDIVE_VOICE_AFPLAY_VOLUME"] = self.volume
        try:
            self._ready.clear()
            proc = subprocess.Popen(
                [self.binary_path],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.DEVNULL,
                env=env,
            )
            self._proc = proc
            self._reader_thread = threading.Thread(
                target=self._read_stdout, args=(proc,), name="stream-player-events", daemon=True
            )
            self._reader_thread.start()
            self._ready.wait(timeout=1.5)
            return proc.poll() is None
        except OSError:
            self._proc = None
            return False

    def _read_stdout(self, proc: subprocess.Popen[bytes]) -> None:
        assert proc.stdout is not None
        for raw_line in proc.stdout:
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line:
                continue
            try:
                evt = json.loads(line)
            except json.JSONDecodeError:
                continue
            if evt.get("event") == "ready":
                self._ready.set()
            if self._on_event is not None:
                try:
                    self._on_event(evt)
                except Exception:
                    pass

    def _send_locked(self, header: dict[str, Any], payload: bytes = b"") -> bool:
        if self._closed:
            return False
        if self._proc is None or self._proc.poll() is not None:
            if not self._start_process_locked():
                return False
        assert self._proc is not None and self._proc.stdin is not None
        try:
            line = (json.dumps(header) + "\n").encode("utf-8")
            self._proc.stdin.write(line)
            if payload:
                self._proc.stdin.write(payload)
            self._proc.stdin.flush()
            return True
        except (BrokenPipeError, OSError):
            self._proc = None
            return False

    def prewarm(self, pre_roll_ms: int = 45) -> bool:
        with self._lock:
            return self._send_locked({"cmd": "prewarm", "pre_roll_ms": pre_roll_ms})

    def schedule_pcm(
        self,
        *,
        gen: int,
        seq: int,
        rate: float,
        gap_before_ms: int,
        sample_rate: int,
        pcm16: bytes,
    ) -> bool:
        header: dict[str, Any] = {
            "cmd": "play",
            "gen": gen,
            "seq": seq,
            "rate": rate,
            "gap_before_ms": gap_before_ms,
            "sample_rate": sample_rate,
            "bytes": len(pcm16),
        }
        if self.volume:
            try:
                header["volume"] = float(self.volume)
            except ValueError:
                pass
        with self._lock:
            return self._send_locked(header, pcm16)

    def stop(self, new_gen: int) -> bool:
        with self._lock:
            if self._proc is None or self._proc.poll() is not None:
                return False
            return self._send_locked({"cmd": "stop", "gen": new_gen})

    def close(self) -> None:
        with self._lock:
            self._closed = True
            proc = self._proc
            self._proc = None
        if proc is not None and proc.poll() is None:
            try:
                if proc.stdin:
                    proc.stdin.write(b'{"cmd":"quit"}\n')
                    proc.stdin.flush()
                    proc.stdin.close()
            except OSError:
                pass
            try:
                proc.wait(timeout=1.0)
            except subprocess.TimeoutExpired:
                proc.kill()


class AudioPlayer:
    """Fallback playback via macOS `afplay` (and custom mock playback hook for tests)."""

    def __init__(
        self,
        *,
        afplay_volume: str = "",
        custom_blocking_player: Callable[[bytes, str, threading.Event, Callable[[], None] | None], bool] | None = None,
    ) -> None:
        self._lock = threading.Lock()
        self._proc: subprocess.Popen[bytes] | None = None
        self._current_file: str | None = None
        self._cancel_event: threading.Event | None = None
        self._afplay = shutil.which("afplay") or "/usr/bin/afplay"
        self._afplay_volume = afplay_volume
        self._custom_blocking_player = custom_blocking_player

    @property
    def has_custom_player(self) -> bool:
        return self._custom_blocking_player is not None

    def is_playing(self) -> bool:
        with self._lock:
            if self._cancel_event is not None and not self._cancel_event.is_set():
                return True
            return self._proc is not None and self._proc.poll() is None

    def stop(self) -> bool:
        with self._lock:
            return self._stop_locked()

    def _stop_locked(self) -> bool:
        stopped = False
        if self._cancel_event is not None:
            if not self._cancel_event.is_set():
                self._cancel_event.set()
                stopped = True
            self._cancel_event = None
        if self._proc is not None:
            if self._proc.poll() is None:
                self._proc.terminate()
                try:
                    self._proc.wait(timeout=1.5)
                except subprocess.TimeoutExpired:
                    self._proc.kill()
                stopped = True
            self._proc = None
        if self._current_file:
            try:
                os.unlink(self._current_file)
            except OSError:
                pass
            self._current_file = None
        return stopped

    def _afplay_cmd(self, path: str) -> list[str]:
        cmd = [self._afplay]
        if self._afplay_volume:
            cmd.extend(["-v", self._afplay_volume])
        cmd.append(path)
        return cmd

    def play_bytes(
        self,
        audio_bytes: bytes,
        suffix: str = ".wav",
        on_started: Callable[[], None] | None = None,
    ) -> None:
        if not os.path.exists(self._afplay):
            raise TTSError("macOS afplay binary not found.", status=500, code="player_missing")

        tmp_path = self._write_temp(audio_bytes, suffix)
        with self._lock:
            self._stop_locked()
            proc = subprocess.Popen(
                self._afplay_cmd(tmp_path),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            self._proc = proc
            self._current_file = tmp_path
            if on_started is not None:
                on_started()

        watcher = threading.Thread(target=self._cleanup_when_done, args=(proc, tmp_path), daemon=True)
        watcher.start()

    def play_bytes_blocking(
        self,
        audio_bytes: bytes,
        suffix: str = ".wav",
        on_started: Callable[[], None] | None = None,
    ) -> bool:
        if self._custom_blocking_player is not None:
            cancel_evt = threading.Event()
            with self._lock:
                self._stop_locked()
                self._cancel_event = cancel_evt
            try:
                return self._custom_blocking_player(audio_bytes, suffix, cancel_evt, on_started)
            finally:
                with self._lock:
                    if self._cancel_event is cancel_evt:
                        self._cancel_event = None

        if not os.path.exists(self._afplay):
            raise TTSError("macOS afplay binary not found.", status=500, code="player_missing")

        tmp_path = self._write_temp(audio_bytes, suffix)
        cancel_evt = threading.Event()
        with self._lock:
            self._stop_locked()
            proc = subprocess.Popen(
                self._afplay_cmd(tmp_path),
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            self._proc = proc
            self._current_file = tmp_path
            self._cancel_event = cancel_evt
            if on_started is not None:
                on_started()

        try:
            rc = proc.wait()
            return rc == 0 and not cancel_evt.is_set()
        finally:
            with self._lock:
                if self._proc is proc:
                    self._proc = None
                if self._current_file == tmp_path:
                    self._current_file = None
                if self._cancel_event is cancel_evt:
                    self._cancel_event = None
            try:
                os.unlink(tmp_path)
            except OSError:
                pass

    @staticmethod
    def _write_temp(audio_bytes: bytes, suffix: str) -> str:
        fd, tmp_path = tempfile.mkstemp(prefix="skydive-voice-", suffix=suffix)
        try:
            with os.fdopen(fd, "wb") as handle:
                handle.write(audio_bytes)
        except Exception:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            raise
        return tmp_path

    def _cleanup_when_done(self, proc: subprocess.Popen[bytes], tmp_path: str) -> None:
        proc.wait()
        with self._lock:
            if self._proc is proc:
                self._proc = None
            if self._current_file == tmp_path:
                self._current_file = None
        try:
            os.unlink(tmp_path)
        except OSError:
            pass


class TTSBackend:
    """Synthesizes speech using local Kokoro (HTTP or CLI) or macOS `say` preview."""

    def __init__(self, config: ServerConfig) -> None:
        self.config = config
        self._say = shutil.which("say") or "/usr/bin/say"

    def probe_kokoro(self, timeout: float = 1.5) -> dict[str, Any]:
        if self.config.kokoro_cli_cmd:
            parts = shlex.split(self.config.kokoro_cli_cmd)
            executable = parts[0] if parts else ""
            found = bool(executable and (os.path.exists(executable) or shutil.which(executable)))
            return {
                "mode": "cli",
                "command": executable,
                "reachable": found,
                "detail": "Configured local Kokoro CLI ready." if found else f"Command not found: {executable}",
            }

        for path in ("/health", "/v1/audio/voices", "/v1/models", "/"):
            url = f"{self.config.kokoro_base_url}{path}"
            req = urllib.request.Request(url, method="GET")
            try:
                with urllib.request.urlopen(req, timeout=timeout) as resp:
                    if 200 <= resp.status < 400:
                        return {
                            "mode": "http",
                            "base_url": self.config.kokoro_base_url,
                            "reachable": True,
                            "detail": f"Kokoro local API responded at {url}",
                        }
            except urllib.error.HTTPError as exc:
                if path == "/":
                    return {
                        "mode": "http",
                        "base_url": self.config.kokoro_base_url,
                        "reachable": True,
                        "detail": f"Server listening at {self.config.kokoro_base_url} (HTTP {exc.code})",
                    }
            except (urllib.error.URLError, TimeoutError, OSError):
                continue

        return {
            "mode": "http",
            "base_url": self.config.kokoro_base_url,
            "reachable": False,
            "detail": f"No Kokoro server reachable at {self.config.kokoro_base_url}",
        }

    def list_voices(self) -> dict[str, Any]:
        kokoro_voices = list(KOKORO_VOICES)
        if not self.config.kokoro_cli_cmd:
            url = f"{self.config.kokoro_base_url}/v1/audio/voices"
            try:
                with urllib.request.urlopen(url, timeout=1.5) as resp:
                    payload = json.loads(resp.read().decode("utf-8"))
                    remote_voices = payload.get("voices") if isinstance(payload, dict) else payload
                    if isinstance(remote_voices, list) and remote_voices:
                        kokoro_voices = [
                            {"id": str(v), "label": str(v), "engine": "kokoro"}
                            if isinstance(v, str)
                            else {
                                "id": str(v.get("id") or v.get("name")),
                                "label": str(v.get("label") or v.get("name") or v.get("id")),
                                "engine": "kokoro",
                            }
                            for v in remote_voices
                        ]
            except Exception:
                pass

        return {
            "kokoro": kokoro_voices,
            "macos_say": MACOS_FALLBACK_VOICES if os.path.exists(self._say) else [],
        }

    def synthesize(
        self,
        text: str,
        *,
        engine: str = "kokoro",
        voice: str | None = None,
        speed: float | None = None,
        response_format: str = "wav",
        allow_fallback: bool | None = None,
    ) -> tuple[bytes, str, str, bool]:
        """Returns (audio_bytes, content_type, used_engine, used_fallback)."""
        if not text.strip():
            raise TTSError("Text is empty.", status=400, code="empty_text")

        chosen_speed = self.config.kokoro_speed if speed is None else float(speed)
        if not (0.5 <= chosen_speed <= 2.0):
            raise TTSError("Speed must be between 0.5 and 2.0.", status=400, code="invalid_speed")

        fmt = response_format.lower().strip()
        if fmt not in {"wav", "mp3", "pcm"}:
            raise TTSError("response_format must be 'wav', 'mp3', or 'pcm'.", status=400, code="invalid_format")

        fallback_enabled = self.config.allow_fallback if allow_fallback is None else bool(allow_fallback)

        if engine == "macos-say":
            audio = self._synthesize_macos_say(text, voice=voice, speed=chosen_speed)
            return audio, "audio/wav", "macos-say", False

        if engine != "kokoro":
            raise TTSError(f"Unsupported engine '{engine}'. Use 'kokoro' or 'macos-say'.", status=400, code="invalid_engine")

        try:
            chosen_voice = (voice or self.config.kokoro_voice).strip() or self.config.kokoro_voice
            if self.config.kokoro_cli_cmd:
                audio = self._synthesize_kokoro_cli(text, voice=chosen_voice, speed=chosen_speed)
                return audio, "audio/wav", "kokoro-cli", False
            audio, content_type = self._synthesize_kokoro_http(
                text, voice=chosen_voice, speed=chosen_speed, response_format=fmt
            )
            return audio, content_type, "kokoro-http", False
        except TTSError:
            if fallback_enabled and os.path.exists(self._say):
                audio = self._synthesize_macos_say(text, voice=self.config.macos_voice, speed=chosen_speed)
                return audio, "audio/wav", "macos-say", True
            raise

    def _synthesize_kokoro_http(
        self, text: str, *, voice: str, speed: float, response_format: str
    ) -> tuple[bytes, str]:
        endpoint = f"{self.config.kokoro_base_url}/v1/audio/speech"
        parsed = urllib.parse.urlparse(endpoint)
        payload = json.dumps(
            {
                "model": self.config.kokoro_model,
                "input": text,
                "voice": voice,
                "speed": speed,
                "response_format": response_format,
            }
        ).encode("utf-8")

        conn_cls = (
            http.client.HTTPSConnection if parsed.scheme == "https" else http.client.HTTPConnection
        )
        host = parsed.hostname or "127.0.0.1"
        port = parsed.port or (443 if parsed.scheme == "https" else 80)
        req_path = parsed.path or "/v1/audio/speech"
        conn = conn_cls(host, port, timeout=self.config.kokoro_timeout)
        try:
            conn.request(
                "POST",
                req_path,
                body=payload,
                headers={"Content-Type": "application/json", "Accept": f"audio/{response_format}"},
            )
            resp = conn.getresponse()
            data = resp.read()
            if resp.status >= 400:
                body_str = data.decode("utf-8", errors="replace")[:300]
                raise TTSError(
                    f"Kokoro server error (HTTP {resp.status}): {body_str or resp.reason}",
                    status=502,
                    code="kokoro_http_error",
                )
            if not data:
                raise TTSError("Kokoro returned empty audio.", status=502, code="kokoro_empty_audio")
            content_type = resp.getheader("Content-Type") or (
                "audio/pcm" if response_format == "pcm" else ("audio/mpeg" if response_format == "mp3" else "audio/wav")
            )
            return data, content_type
        except TTSError:
            raise
        except (OSError, http.client.HTTPException, TimeoutError) as exc:
            raise TTSError(
                f"Kokoro local API is not running at {endpoint}. "
                "Start your local Kokoro server (for example Kokoro-FastAPI or kokoro-onnx on port 8880), "
                "or switch engine to 'macos-say' for built-in voice preview.",
                status=503,
                code="kokoro_unavailable",
            ) from exc
        finally:
            conn.close()

    def _synthesize_kokoro_cli(self, text: str, *, voice: str, speed: float) -> bytes:
        if not voice or voice.startswith("-") or not re.fullmatch(r"[A-Za-z0-9_.\- ]{1,64}", voice):
            raise TTSError("Invalid voice name.", status=400, code="invalid_voice")
        fd, out_path = tempfile.mkstemp(prefix="skydive-kokoro-", suffix=".wav")
        os.close(fd)
        try:
            raw_parts = shlex.split(self.config.kokoro_cli_cmd)
            safe_text = (" " + text) if text.startswith("-") else text
            cmd = [
                part.format(text=safe_text, voice=voice, speed=f"{speed:.2f}", output=out_path)
                for part in raw_parts
            ]
            proc = subprocess.run(
                cmd,
                capture_output=True,
                text=True,
                timeout=self.config.kokoro_timeout,
                check=False,
            )
            if proc.returncode != 0:
                stderr = (proc.stderr or proc.stdout or "").strip()[:300]
                raise TTSError(f"Kokoro CLI failed: {stderr}", status=502, code="kokoro_cli_error")
            data = Path(out_path).read_bytes()
            if not data:
                raise TTSError("Kokoro CLI wrote an empty audio file.", status=502, code="kokoro_empty_audio")
            return data
        except FileNotFoundError as exc:
            raise TTSError(f"Kokoro CLI command not found: {exc}", status=503, code="kokoro_unavailable") from exc
        except subprocess.TimeoutExpired as exc:
            raise TTSError("Kokoro CLI timed out.", status=504, code="kokoro_timeout") from exc
        finally:
            try:
                os.unlink(out_path)
            except OSError:
                pass

    def _synthesize_macos_say(self, text: str, *, voice: str | None, speed: float) -> bytes:
        if not os.path.exists(self._say):
            raise TTSError("macOS 'say' command is unavailable.", status=503, code="macos_say_missing")

        chosen_voice = voice if (voice and not voice.startswith(("af_", "am_", "bf_", "bm_"))) else self.config.macos_voice
        if (
            not chosen_voice
            or chosen_voice.startswith("-")
            or not re.fullmatch(r"[A-Za-z0-9_.\- ()]{1,64}", chosen_voice)
        ):
            chosen_voice = self.config.macos_voice
        rate_wpm = max(110, min(400, int(round(190 * speed))))
        fd, out_path = tempfile.mkstemp(prefix="skydive-say-", suffix=".wav")
        os.close(fd)
        try:
            # Feed speech via stdin (`-f -`) so text starting with `--` can never be parsed as a CLI option.
            cmd = [
                self._say,
                "-v",
                chosen_voice,
                "-r",
                str(rate_wpm),
                "--file-format=WAVE",
                "--data-format=LEI16@22050",
                "-o",
                out_path,
                "-f",
                "-",
            ]
            proc = subprocess.run(cmd, input=text, capture_output=True, text=True, timeout=30, check=False)
            if proc.returncode != 0 and chosen_voice != self.config.macos_voice:
                cmd = [
                    self._say,
                    "-r",
                    str(rate_wpm),
                    "--file-format=WAVE",
                    "--data-format=LEI16@22050",
                    "-o",
                    out_path,
                    "-f",
                    "-",
                ]
                proc = subprocess.run(cmd, input=text, capture_output=True, text=True, timeout=30, check=False)
            if proc.returncode != 0:
                stderr = (proc.stderr or "").strip()[:300]
                raise TTSError(f"macOS say failed: {stderr}", status=500, code="macos_say_error")
            return Path(out_path).read_bytes()
        finally:
            try:
                os.unlink(out_path)
            except OSError:
                pass


@dataclass
class _SynthJob:
    generation: int
    seq: int
    text: str
    seam_before: str
    engine: str
    voice: str | None
    target_speed: float
    response_format: str
    allow_fallback: bool | None
    enqueued_at: float


@dataclass
class _PlayJob:
    generation: int
    seq: int
    text: str
    seam_before: str
    audio_bytes: bytes
    content_type: str
    playback_rate: float
    target_speed: float
    used_engine: str
    used_fallback: bool
    synth_ms: float
    enqueued_at: float


class SpeechQueueManager:
    """Two-stage FIFO pipeline with zero-gap AVAudioEngine scheduling and afplay fallback."""

    MAX_BUFFERED_AUDIO = 5

    def __init__(
        self,
        backend: TTSBackend,
        player: AudioPlayer,
        *,
        stream_player: StreamAudioPlayer | None = None,
        on_speaking_change: Callable[[bool], None] | None = None,
    ) -> None:
        self.backend = backend
        self.player = player
        self.stream_player = stream_player
        self._on_speaking_change = on_speaking_change
        self._lock = threading.Lock()
        self._synth_cond = threading.Condition(self._lock)
        self._play_cond = threading.Condition(self._lock)
        self._shutdown = False

        self._generation = 0
        self._seq_counter = 0
        self._pending_synth: deque[_SynthJob] = deque()
        self._pending_play: deque[_PlayJob] = deque()
        self._stream_in_flight: dict[tuple[int, int], str] = {}
        self._synthesizing = False
        self._playing = False
        self._last_chunk_tail_token: str = ""

        self._tracker = IncrementalSessionTracker()
        self._session_start_ts: float | None = None
        self._last_first_onset_ms: float | None = None
        self._last_engine: str | None = None
        self._last_error: str | None = None
        self._completed_chunks: list[str] = []
        self._enqueued_chunks_total = 0

        self._synth_thread = threading.Thread(target=self._synth_loop, name="speech-synth", daemon=True)
        self._play_thread = threading.Thread(target=self._play_loop, name="speech-play", daemon=True)
        self._synth_thread.start()
        self._play_thread.start()

    def _use_stream_player(self) -> bool:
        return (
            not self.player.has_custom_player
            and self.stream_player is not None
            and self.stream_player.available
        )

    def handle_stream_event(self, evt: dict[str, Any]) -> None:
        kind = evt.get("event")
        gen = int(evt.get("gen", -1))
        seq = int(evt.get("seq", -1))
        notify_speaking: bool | None = None

        with self._lock:
            if kind == "started":
                if gen == self._generation:
                    self._playing = True
                    if self._last_first_onset_ms is None and self._session_start_ts is not None:
                        self._last_first_onset_ms = round((time.monotonic() - self._session_start_ts) * 1000.0, 1)
                    notify_speaking = True
            elif kind == "done":
                text = self._stream_in_flight.pop((gen, seq), None)
                if gen == self._generation and text is not None:
                    self._completed_chunks.append(text)
                    if len(self._completed_chunks) > 50:
                        self._completed_chunks = self._completed_chunks[-50:]
                self._synth_cond.notify_all()
            elif kind == "drained":
                if gen == self._generation:
                    self._playing = False
                    if self._is_idle_locked():
                        self._tracker.reset()
                        self._last_chunk_tail_token = ""
                        notify_speaking = False
                    self._synth_cond.notify_all()

        if notify_speaking is not None and self._on_speaking_change is not None:
            try:
                self._on_speaking_change(notify_speaking)
            except Exception:
                pass

    def prewarm_audio(self) -> None:
        if self._use_stream_player() and self.stream_player is not None:
            self.stream_player.prewarm(pre_roll_ms=45)

    def current_generation(self) -> int:
        with self._lock:
            return self._generation

    def close(self) -> None:
        self.stop()
        with self._lock:
            self._shutdown = True
            self._synth_cond.notify_all()
            self._play_cond.notify_all()
        self._synth_thread.join(timeout=2.0)
        self._play_thread.join(timeout=2.0)
        if self.stream_player is not None:
            self.stream_player.close()

    def _is_idle_locked(self) -> bool:
        return (
            not self._synthesizing
            and not self._playing
            and not self._pending_synth
            and not self._pending_play
            and not self._stream_in_flight
        )

    def enqueue(
        self,
        text: str,
        *,
        engine: str = "kokoro",
        voice: str | None = None,
        speed: float | None = None,
        response_format: str = "wav",
        allow_fallback: bool | None = None,
        chunked: bool = True,
    ) -> dict[str, Any]:
        if not text.strip():
            raise TTSError("Text is empty.", status=400, code="empty_text")
        chosen_speed = self.backend.config.kokoro_speed if speed is None else float(speed)
        if not (0.5 <= chosen_speed <= 2.0):
            raise TTSError("Speed must be between 0.5 and 2.0.", status=400, code="invalid_speed")
        fmt = response_format.lower().strip()
        if fmt not in {"wav", "mp3", "pcm"}:
            raise TTSError("response_format must be 'wav', 'mp3', or 'pcm'.", status=400, code="invalid_format")
        if engine not in {"kokoro", "macos-say"}:
            raise TTSError(
                f"Unsupported engine '{engine}'. Use 'kokoro' or 'macos-say'.",
                status=400,
                code="invalid_engine",
            )

        now = time.monotonic()
        need_prewarm = False
        with self._lock:
            if self._is_idle_locked() or self._session_start_ts is None:
                self._generation += 1
                self._seq_counter = 0
                self._tracker.reset()
                self._last_chunk_tail_token = ""
                self._session_start_ts = now
                self._last_first_onset_ms = None
                self._last_error = None
                self._completed_chunks = []
                self._enqueued_chunks_total = 0
                need_prewarm = True

            delta = self._tracker.extract_delta(text)
            if not delta.delta_text:
                return {
                    "ok": True,
                    "mode": "queue",
                    "generation": self._generation,
                    "enqueued_chunks": [],
                    "skipped_duplicate": delta.skipped_duplicate,
                    "prefix_trimmed": delta.prefix_trimmed,
                    "queue_depth": self._queue_depth_locked(),
                    "spoken_text": "",
                }

            chunk_objs: list[SpeechChunk] = (
                split_speech_chunks_with_seams(delta.delta_text)
                if chunked
                else [SpeechChunk(text=delta.delta_text, seam_before="start")]
            )

            for i, cobj in enumerate(chunk_objs):
                seam = cobj.seam_before
                if i == 0 and self._seq_counter > 0:
                    # Seam from the previous incremental part in the same active session.
                    tail = self._last_chunk_tail_token.rstrip("\"'”’)]}")
                    if tail and tail[-1] in ".!?":
                        seam = "sentence"
                    elif tail and tail[-1] in ",;:":
                        seam = "clause"
                    else:
                        seam = "continuation"
                self._seq_counter += 1
                self._enqueued_chunks_total += 1
                self._pending_synth.append(
                    _SynthJob(
                        generation=self._generation,
                        seq=self._seq_counter,
                        text=cobj.text,
                        seam_before=seam,
                        engine=engine,
                        voice=voice,
                        target_speed=chosen_speed,
                        response_format=fmt,
                        allow_fallback=allow_fallback,
                        enqueued_at=now,
                    )
                )
                words = cobj.text.split()
                if words:
                    self._last_chunk_tail_token = words[-1]

            depth = self._queue_depth_locked()
            gen = self._generation
            chunk_texts = [c.text for c in chunk_objs]
            self._synth_cond.notify_all()

        if need_prewarm:
            self.prewarm_audio()

        return {
            "ok": True,
            "mode": "queue",
            "generation": gen,
            "enqueued_chunks": chunk_texts,
            "skipped_duplicate": False,
            "prefix_trimmed": delta.prefix_trimmed,
            "queue_depth": depth,
            "spoken_text": delta.delta_text,
        }

    def stop(self) -> tuple[bool, int, int]:
        """Stop active playback immediately and flush all queued chunks."""
        with self._lock:
            cancelled = len(self._pending_synth) + len(self._pending_play) + len(self._stream_in_flight)
            if self._synthesizing:
                cancelled += 1
            was_playing = self._playing or bool(self._stream_in_flight)
            self._generation += 1
            gen = self._generation
            self._pending_synth.clear()
            self._pending_play.clear()
            self._stream_in_flight.clear()
            self._playing = False
            self._tracker.reset()
            self._last_chunk_tail_token = ""
            self._session_start_ts = None
            self._last_first_onset_ms = None
            self._completed_chunks = []
            self._enqueued_chunks_total = 0
            self._last_error = None
            self._synth_cond.notify_all()
            self._play_cond.notify_all()

        stopped_stream = False
        if self.stream_player is not None:
            stopped_stream = self.stream_player.stop(gen) and was_playing
        stopped_afplay = self.player.stop()
        if self._on_speaking_change is not None:
            try:
                self._on_speaking_change(False)
            except Exception:
                pass
        return (stopped_stream or stopped_afplay), cancelled, gen

    def record_replace_onset(self, onset_ms: float, engine: str, spoken_text: str) -> None:
        with self._lock:
            self._last_first_onset_ms = round(onset_ms, 1)
            self._last_engine = engine
            self._last_error = None
            self._completed_chunks = [spoken_text]

    def _queue_depth_locked(self) -> int:
        in_flight = len(self._stream_in_flight) if self._stream_in_flight else (1 if self._playing else 0)
        return (
            len(self._pending_synth)
            + len(self._pending_play)
            + (1 if self._synthesizing else 0)
            + in_flight
        )

    def status(self) -> dict[str, Any]:
        with self._lock:
            active = not self._is_idle_locked() or self.player.is_playing()
            return {
                "ok": True,
                "generation": self._generation,
                "active": active,
                "playing": self._playing or bool(self._stream_in_flight) or self.player.is_playing(),
                "synthesizing": self._synthesizing,
                "pending_synth": len(self._pending_synth),
                "pending_play": len(self._pending_play) + len(self._stream_in_flight),
                "queue_depth": self._queue_depth_locked(),
                "enqueued_total": self._enqueued_chunks_total,
                "completed_chunks": list(self._completed_chunks),
                "playback_engine": "avaudioengine" if self._use_stream_player() else "afplay",
                "last_engine": self._last_engine,
                "last_first_onset_ms": self._last_first_onset_ms,
                "last_error": self._last_error,
            }

    def _synth_loop(self) -> None:
        while True:
            with self._lock:
                while not self._shutdown and (
                    not self._pending_synth
                    or (len(self._pending_play) + len(self._stream_in_flight)) >= self.MAX_BUFFERED_AUDIO
                ):
                    self._synth_cond.wait()
                if self._shutdown:
                    return
                job = self._pending_synth.popleft()
                if job.generation != self._generation:
                    continue
                self._synthesizing = True

            use_stream = self._use_stream_player()
            if job.engine == "kokoro" and use_stream:
                model_speed, playback_rate = split_kokoro_speed(job.target_speed, use_time_pitch=True)
                req_fmt = "pcm"
            else:
                model_speed, playback_rate = job.target_speed, 1.0
                req_fmt = job.response_format

            t0 = time.monotonic()
            error_msg: str | None = None
            result: tuple[bytes, str, str, bool] | None = None
            try:
                result = self.backend.synthesize(
                    job.text,
                    engine=job.engine,
                    voice=job.voice,
                    speed=model_speed,
                    response_format=req_fmt,
                    allow_fallback=job.allow_fallback,
                )
            except TTSError as exc:
                error_msg = exc.message
            except Exception as exc:
                error_msg = str(exc)
            synth_ms = (time.monotonic() - t0) * 1000.0

            with self._lock:
                self._synthesizing = False
                if job.generation != self._generation:
                    self._synth_cond.notify_all()
                    continue
                if error_msg is not None or result is None:
                    self._last_error = error_msg or "Synthesis failed."
                    if self._is_idle_locked():
                        self._tracker.reset()
                    self._synth_cond.notify_all()
                    continue

                audio_bytes, content_type, used_engine, used_fallback = result
                self._last_engine = used_engine
                self._pending_play.append(
                    _PlayJob(
                        generation=job.generation,
                        seq=job.seq,
                        text=job.text,
                        seam_before=job.seam_before,
                        audio_bytes=audio_bytes,
                        content_type=content_type,
                        playback_rate=playback_rate,
                        target_speed=job.target_speed,
                        used_engine=used_engine,
                        used_fallback=used_fallback,
                        synth_ms=synth_ms,
                        enqueued_at=job.enqueued_at,
                    )
                )
                self._play_cond.notify_all()

    def _play_loop(self) -> None:
        while True:
            with self._lock:
                while not self._shutdown and not self._pending_play:
                    self._play_cond.wait()
                if self._shutdown:
                    return
                job = self._pending_play.popleft()
                if job.generation != self._generation:
                    self._synth_cond.notify_all()
                    continue
                use_stream = self._use_stream_player() and job.content_type in {"audio/pcm", "audio/wav"}
                if use_stream:
                    # Register in-flight BEFORE releasing lock so Stop can never race ahead of scheduling.
                    self._stream_in_flight[(job.generation, job.seq)] = job.text
                    self._playing = True
                else:
                    self._playing = True
                session_start = self._session_start_ts or job.enqueued_at
                self._synth_cond.notify_all()

            if use_stream and self.stream_player is not None:
                try:
                    if job.content_type == "audio/pcm":
                        pcm16, sample_rate = job.audio_bytes, 24000
                    else:
                        pcm16, sample_rate = wav_to_pcm16(job.audio_bytes)
                    gap_ms = seam_gap_ms(job.seam_before, job.target_speed)
                    ok = self.stream_player.schedule_pcm(
                        gen=job.generation,
                        seq=job.seq,
                        rate=job.playback_rate,
                        gap_before_ms=gap_ms,
                        sample_rate=sample_rate,
                        pcm16=pcm16,
                    )
                    if ok:
                        continue
                except Exception:
                    pass
                # Fallback to afplay if stream player died mid-chunk.
                with self._lock:
                    self._stream_in_flight.pop((job.generation, job.seq), None)

            def _mark_started(gen: int = job.generation, start_ts: float = session_start) -> None:
                with self._lock:
                    if self._generation == gen and self._last_first_onset_ms is None:
                        self._last_first_onset_ms = round((time.monotonic() - start_ts) * 1000.0, 1)
                if self._on_speaking_change is not None:
                    try:
                        self._on_speaking_change(True)
                    except Exception:
                        pass

            completed = False
            try:
                wav_bytes = job.audio_bytes
                suffix = ".mp3" if "mpeg" in job.content_type else ".wav"
                if job.content_type == "audio/pcm":
                    buf = io.BytesIO()
                    with wave.open(buf, "wb") as wf:
                        wf.setnchannels(1)
                        wf.setsampwidth(2)
                        wf.setframerate(24000)
                        wf.writeframes(job.audio_bytes)
                    wav_bytes = buf.getvalue()
                    suffix = ".wav"
                completed = self.player.play_bytes_blocking(
                    wav_bytes, suffix=suffix, on_started=_mark_started
                )
            except Exception as exc:
                with self._lock:
                    if job.generation == self._generation:
                        self._last_error = str(exc)

            still_queued = False
            with self._lock:
                self._playing = False
                if completed and job.generation == self._generation:
                    self._completed_chunks.append(job.text)
                    if len(self._completed_chunks) > 50:
                        self._completed_chunks = self._completed_chunks[-50:]
                still_queued = bool(self._pending_play)
                if self._is_idle_locked():
                    self._tracker.reset()
                    self._last_chunk_tail_token = ""
                self._synth_cond.notify_all()
            if not still_queued and self._on_speaking_change is not None:
                try:
                    self._on_speaking_change(False)
                except Exception:
                    pass


class SpotifyDucker:
    """Non-blocking gentle Spotify ducking client for Hammerspoon.

    Works out of the box via ``hammerspoon://skydive-duck`` when Hammerspoon is running
    (with ``hammerspoon/spotify_ducking.lua`` loaded), or via an optional local HTTP
    endpoint when ``SKYDIVE_SPOTIFY_DUCK_URL`` is configured.
    """

    def __init__(
        self,
        *,
        url: str | None = None,
        token: str | None = None,
        factor: float = 0.75,
        ttl_s: int = 25,
        sender: Callable[[dict[str, Any]], None] | None = None,
    ) -> None:
        raw_url = (url if url is not None else os.environ.get("SKYDIVE_SPOTIFY_DUCK_URL", "")).strip()
        if raw_url:
            parsed = urllib.parse.urlparse(raw_url)
            if parsed.scheme not in {"http", "https"} or (parsed.hostname or "").lower() not in {"127.0.0.1", "localhost", "::1"}:
                raw_url = ""
        self.url = raw_url
        self.token = (token if token is not None else os.environ.get("SKYDIVE_SPOTIFY_DUCK_TOKEN", "")).strip()
        self.factor = max(0.15, min(0.85, float(factor)))
        self.ttl_s = max(5, min(45, int(ttl_s)))
        self._custom_sender = sender
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._speaking = False
        self._dirty = False
        self._shutdown = False
        self._last_sent_state: bool | None = None
        self._last_on_sent_at: float = 0.0
        self._thread = threading.Thread(target=self._loop, name="spotify-ducker", daemon=True)
        self._thread.start()

    def set_speaking(self, speaking: bool) -> None:
        want = bool(speaking)
        with self._lock:
            if self._shutdown:
                return
            if want != self._speaking or self._last_sent_state != want:
                self._speaking = want
                self._dirty = True
                self._cond.notify_all()

    def close(self) -> None:
        with self._lock:
            was_on = self._speaking or self._last_sent_state is True
            self._speaking = False
            self._shutdown = True
            self._cond.notify_all()
        if was_on:
            self._send({"on": False, "factor": self.factor, "ttl": self.ttl_s})

    @staticmethod
    def _hammerspoon_running() -> bool:
        try:
            proc = subprocess.run(
                ["/usr/bin/pgrep", "-qx", "Hammerspoon"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=0.5,
                check=False,
            )
            return proc.returncode == 0
        except Exception:
            return False

    def _send(self, payload: dict[str, Any]) -> None:
        if self._custom_sender is not None:
            try:
                self._custom_sender(payload)
            except Exception:
                pass
            return

        if self.url:
            headers = {"Content-Type": "application/json"}
            if self.token:
                headers["Authorization"] = f"Bearer {self.token}"
            body = json.dumps(payload).encode("utf-8")
            req = urllib.request.Request(self.url, data=body, headers=headers, method="POST")
            try:
                with urllib.request.urlopen(req, timeout=1.5):
                    pass
            except Exception:
                pass
            return

        if not self._hammerspoon_running():
            return

        qs = urllib.parse.urlencode(
            {
                "on": "1" if payload.get("on") else "0",
                "factor": f"{float(payload.get('factor', self.factor)):.2f}",
                "ttl": str(int(payload.get("ttl", self.ttl_s))),
            }
        )
        try:
            subprocess.Popen(
                ["/usr/bin/open", "-g", f"hammerspoon://skydive-duck?{qs}"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except Exception:
            pass

    def _loop(self) -> None:
        refresh_every = max(4.0, self.ttl_s * 0.55)
        while True:
            payload: dict[str, Any] | None = None
            with self._lock:
                while not self._shutdown and not self._dirty:
                    if self._speaking:
                        wait_s = max(0.5, refresh_every - (time.monotonic() - self._last_on_sent_at))
                        self._cond.wait(timeout=wait_s)
                        if not self._shutdown and self._speaking and (time.monotonic() - self._last_on_sent_at) >= refresh_every:
                            self._dirty = True
                    else:
                        self._cond.wait()
                if self._shutdown:
                    return
                want = self._speaking
                self._dirty = False
                self._last_sent_state = want
                if want:
                    self._last_on_sent_at = time.monotonic()
                payload = {"on": want, "factor": self.factor, "ttl": self.ttl_s}
            if payload is not None:
                self._send(payload)


class SkydiveVoiceHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True

    def __init__(
        self,
        server_address: tuple[str, int],
        config: ServerConfig,
        *,
        player: AudioPlayer | None = None,
        use_stream_player: bool = True,
    ) -> None:
        self.config = config
        self.backend = TTSBackend(config)
        self.player = player or AudioPlayer(afplay_volume=config.afplay_volume)
        self.usage = UsageRecorder(config.usage_db_path)

        stream_helper: StreamAudioPlayer | None = None
        if use_stream_player and not self.player.has_custom_player and os.path.exists(config.stream_player_bin):
            stream_helper = StreamAudioPlayer(
                config.stream_player_bin,
                volume=config.afplay_volume,
            )

        enable_spotify_duck = (
            os.environ.get("SKYDIVE_SPOTIFY_DUCK", "1") != "0"
            and not self.player.has_custom_player
        )
        duck_factor = float(os.environ.get("SKYDIVE_SPOTIFY_DUCK_FACTOR", "0.75"))
        self.spotify_ducker: SpotifyDucker | None = (
            SpotifyDucker(factor=duck_factor)
            if enable_spotify_duck
            else None
        )

        def _on_speaking_change(speaking: bool) -> None:
            self.usage.notify_companion_speaking(speaking)
            if self.spotify_ducker is not None:
                self.spotify_ducker.set_speaking(speaking)

        self.queue_manager = SpeechQueueManager(
            self.backend,
            self.player,
            stream_player=stream_helper,
            on_speaking_change=_on_speaking_change,
        )
        if stream_helper is not None:
            stream_helper._on_event = self.queue_manager.handle_stream_event
        super().__init__(server_address, SkydiveVoiceHandler)

    def server_close(self) -> None:
        self.queue_manager.close()
        self.player.stop()
        if self.spotify_ducker is not None:
            self.spotify_ducker.close()
        self.usage.close()
        super().server_close()


class SkydiveVoiceHandler(BaseHTTPRequestHandler):
    server: SkydiveVoiceHTTPServer

    def log_message(self, format: str, *args: Any) -> None:
        if os.environ.get("SKYDIVE_VOICE_QUIET") == "1":
            return
        super().log_message(format, *args)

    def _send_json(self, payload: dict[str, Any], status: int = 200) -> None:
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def _send_bytes(
        self,
        data: bytes,
        *,
        content_type: str,
        status: int = 200,
        extra_headers: dict[str, str] | None = None,
    ) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _validate_local_request(self, *, require_json: bool = False) -> bool:
        """Protect localhost endpoints against DNS rebinding and cross-site CSRF."""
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
            self._send_json({"ok": False, "error": "Forbidden host", "code": "forbidden_host"}, status=403)
            return False

        sec_fetch_site = (self.headers.get("Sec-Fetch-Site") or "").strip().lower()
        if sec_fetch_site == "cross-site":
            self._send_json({"ok": False, "error": "Cross-site requests are blocked", "code": "forbidden_origin"}, status=403)
            return False

        origin = (self.headers.get("Origin") or "").strip().lower()
        if origin:
            allowed_origins = {
                f"http://127.0.0.1:{port}",
                f"http://localhost:{port}",
                f"http://[::1]:{port}",
            }
            if origin not in allowed_origins:
                self._send_json({"ok": False, "error": "Forbidden origin", "code": "forbidden_origin"}, status=403)
                return False

        if require_json:
            ctype = (self.headers.get("Content-Type") or "").split(";", 1)[0].strip().lower()
            if ctype != "application/json":
                self._send_json(
                    {"ok": False, "error": "Content-Type must be application/json", "code": "unsupported_media_type"},
                    status=415,
                )
                return False
        return True

    def _read_json_body(self) -> dict[str, Any]:
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError as exc:
            raise TTSError("Invalid Content-Length.", status=400, code="invalid_content_length") from exc
        if length < 0:
            raise TTSError("Invalid Content-Length.", status=400, code="invalid_content_length")
        if length == 0:
            return {}
        if length > MAX_BODY_BYTES:
            raise TTSError("Request body too large (max 100 KB).", status=413, code="body_too_large")
        raw = self.rfile.read(length)
        try:
            data = json.loads(raw.decode("utf-8"))
        except json.JSONDecodeError as exc:
            raise TTSError(f"Invalid JSON: {exc.msg}", status=400, code="invalid_json") from exc
        if not isinstance(data, dict):
            raise TTSError("JSON body must be an object.", status=400, code="invalid_json")
        return data

    def do_GET(self) -> None:
        if not self._validate_local_request(require_json=False):
            return
        path = self.path.split("?", 1)[0]
        if path in {"/", "/index.html"}:
            if WEB_UI_PATH.exists():
                self._send_bytes(WEB_UI_PATH.read_bytes(), content_type="text/html; charset=utf-8")
            else:
                self._send_json({"error": "web_ui.html missing"}, status=404)
            return

        if path == "/usage":
            if USAGE_UI_PATH.exists():
                self._send_bytes(USAGE_UI_PATH.read_bytes(), content_type="text/html; charset=utf-8")
            else:
                self._send_json({"error": "usage_ui.html missing"}, status=404)
            return

        if path == "/usage/summary":
            qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            try:
                days = int((qs.get("days") or ["7"])[0])
            except ValueError:
                self._send_json({"ok": False, "error": "days must be an integer", "code": "invalid_days"}, status=400)
                return
            days = max(1, min(365, days))
            self._send_json(self.server.usage.summary(days=days))
            return

        if path == "/usage/config":
            self._send_json({"ok": True, "config": self.server.usage.get_config()})
            return

        if path == "/health":
            kokoro_status = self.server.backend.probe_kokoro()
            q_status = self.server.queue_manager.status()
            self._send_json(
                {
                    "ok": True,
                    "service": "skydive-voice-companion-api",
                    "kokoro": kokoro_status,
                    "fallback_available": os.path.exists(self.server.backend._say),
                    "playing": q_status["playing"],
                    "playback_engine": q_status["playback_engine"],
                    "queue": {
                        "active": q_status["active"],
                        "playing": q_status["playing"],
                        "queue_depth": q_status["queue_depth"],
                        "last_first_onset_ms": q_status["last_first_onset_ms"],
                        "last_error": q_status["last_error"],
                    },
                    "defaults": {
                        "engine": "kokoro",
                        "voice": self.server.config.kokoro_voice,
                        "speed": self.server.config.kokoro_speed,
                        "allow_fallback": self.server.config.allow_fallback,
                    },
                }
            )
            return

        if path == "/queue":
            self._send_json(self.server.queue_manager.status())
            return

        if path in {"/voices", "/v1/audio/voices"}:
            self._send_json(self.server.backend.list_voices())
            return

        self._send_json({"error": "Not found", "path": path}, status=HTTPStatus.NOT_FOUND)

    def do_POST(self) -> None:
        if not self._validate_local_request(require_json=True):
            return
        path = self.path.split("?", 1)[0]
        try:
            if path == "/usage/config":
                body = self._read_json_body()
                cfg = self.server.usage.update_config(
                    auto_stop_enabled=body.get("auto_stop_enabled"),
                    idle_timeout_seconds=body.get("idle_timeout_seconds"),
                    require_hid_idle_seconds=body.get("require_hid_idle_seconds"),
                )
                self._send_json({"ok": True, "config": cfg})
                return

            if path == "/skydive/state":
                body = self._read_json_body()
                state = str(body.get("state") or "not_listening")
                hid_idle_s = float(body.get("hid_idle_s", 0.0))
                if not math.isfinite(hid_idle_s) or hid_idle_s < 0:
                    raise ValueError("hid_idle_s must be a non-negative finite number.")
                source = str(body.get("source") or "hammerspoon")
                prev_status = self.server.usage.live_status()
                prev_active = prev_status.get("session_active", False)
                live = self.server.usage.observe_state(state, hid_idle_s=hid_idle_s, source=source)
                if not prev_active and live.get("session_active"):
                    self.server.queue_manager.prewarm_audio()
                auto_stop_now = self.server.usage.should_auto_stop()
                self._send_json({"ok": True, "live": live, "auto_stop_now": auto_stop_now})
                return

            if path == "/skydive/event":
                body = self._read_json_body()
                event = str(body.get("event") or "")
                hid_idle_s = float(body.get("hid_idle_s", 0.0))
                if not math.isfinite(hid_idle_s) or hid_idle_s < 0:
                    raise ValueError("hid_idle_s must be a non-negative finite number.")
                source = str(body.get("source") or "hotkey")
                live = self.server.usage.record_event(event, hid_idle_s=hid_idle_s, source=source)
                if event == "hotkey_start":
                    self.server.queue_manager.prewarm_audio()
                self._send_json({"ok": True, "live": live})
                return

            if path == "/skydive/stop":
                if not SpotifyDucker._hammerspoon_running():
                    self._send_json(
                        {"ok": False, "error": "Hammerspoon is not running (required for remote Skydive stop).", "code": "hammerspoon_offline"},
                        status=503,
                    )
                    return
                subprocess.Popen(
                    ["/usr/bin/open", "-g", "hammerspoon://skydive-stop"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )
                self._send_json({"ok": True, "requested": True})
                return

            if path == "/stop":
                stopped, cancelled, gen = self.server.queue_manager.stop()
                self._send_json(
                    {
                        "ok": True,
                        "stopped": stopped or cancelled > 0,
                        "stopped_audio": stopped,
                        "cancelled_chunks": cancelled,
                        "generation": gen,
                    }
                )
                return

            if path == "/v1/audio/speech":
                body = self._read_json_body()
                raw_text = str(body.get("input") or body.get("text") or "")
                clean_md = bool(body.get("clean_markdown", True))
                spoken_text = clean_reply_text(raw_text, clean_markdown=clean_md)
                engine = str(body.get("engine") or "kokoro")
                voice = body.get("voice")
                speed = body.get("speed")
                fmt = str(body.get("response_format") or "wav")
                allow_fallback = body.get("allow_fallback")

                audio, content_type, used_engine, used_fallback = self.server.backend.synthesize(
                    spoken_text,
                    engine=engine,
                    voice=str(voice) if voice is not None else None,
                    speed=float(speed) if speed is not None else None,
                    response_format=fmt,
                    allow_fallback=bool(allow_fallback) if allow_fallback is not None else None,
                )
                self._send_bytes(
                    audio,
                    content_type=content_type,
                    extra_headers={
                        "X-TTS-Engine": used_engine,
                        "X-TTS-Fallback": "1" if used_fallback else "0",
                    },
                )
                return

            if path in {"/speak", "/enqueue"}:
                t0 = time.monotonic()
                body = self._read_json_body()
                raw_text = str(body.get("text") or body.get("input") or "")
                clean_md = bool(body.get("clean_markdown", True))
                spoken_text = clean_reply_text(raw_text, clean_markdown=clean_md)
                engine = str(body.get("engine") or "kokoro")
                voice = body.get("voice")
                speed = body.get("speed")
                fmt = str(body.get("response_format") or "wav")
                play = bool(body.get("play", True))
                allow_fallback = body.get("allow_fallback")
                mode = "queue" if path == "/enqueue" else str(body.get("mode") or "replace").lower().strip()
                if mode not in {"replace", "queue"}:
                    raise TTSError("mode must be 'replace' or 'queue'.", status=400, code="invalid_mode")

                if mode == "queue" and play:
                    chunked = bool(body.get("chunked", True))
                    res = self.server.queue_manager.enqueue(
                        spoken_text,
                        engine=engine,
                        voice=str(voice) if voice is not None else None,
                        speed=float(speed) if speed is not None else None,
                        response_format=fmt,
                        allow_fallback=bool(allow_fallback) if allow_fallback is not None else None,
                        chunked=chunked,
                    )
                    self._send_json(res)
                    return

                if mode == "queue" and not play:
                    chunked = bool(body.get("chunked", True))
                    chunks = split_into_speech_chunks(spoken_text) if chunked else [spoken_text]
                    if not chunks:
                        raise TTSError("Text is empty.", status=400, code="empty_text")
                    total_bytes = 0
                    first_ms = 0
                    used_engine = engine
                    used_fallback = False
                    for idx, chunk in enumerate(chunks):
                        c_t0 = time.monotonic()
                        audio, _, used_engine, used_fallback = self.server.backend.synthesize(
                            chunk,
                            engine=engine,
                            voice=str(voice) if voice is not None else None,
                            speed=float(speed) if speed is not None else None,
                            response_format=fmt,
                            allow_fallback=bool(allow_fallback) if allow_fallback is not None else None,
                        )
                        total_bytes += len(audio)
                        if idx == 0:
                            first_ms = int((time.monotonic() - c_t0) * 1000)
                    elapsed_ms = int((time.monotonic() - t0) * 1000)
                    self._send_json(
                        {
                            "ok": True,
                            "mode": "queue",
                            "engine": used_engine,
                            "fallback_used": used_fallback,
                            "playing": False,
                            "chunks": chunks,
                            "audio_bytes": total_bytes,
                            "first_chunk_latency_ms": first_ms,
                            "latency_ms": elapsed_ms,
                            "spoken_text": spoken_text,
                        }
                    )
                    return

                # Full-text replace mode: stop current queue and capture generation so a Stop during
                # synthesis cannot be raced by stale audio starting late.
                _, _, my_gen = self.server.queue_manager.stop()
                chosen_speed = self.server.config.kokoro_speed if speed is None else float(speed)
                use_stream = play and engine == "kokoro" and self.server.queue_manager._use_stream_player()
                if use_stream:
                    model_speed, playback_rate = split_kokoro_speed(chosen_speed, use_time_pitch=True)
                    req_fmt = "pcm"
                else:
                    model_speed, playback_rate = chosen_speed, 1.0
                    req_fmt = fmt

                audio, content_type, used_engine, used_fallback = self.server.backend.synthesize(
                    spoken_text,
                    engine=engine,
                    voice=str(voice) if voice is not None else None,
                    speed=model_speed,
                    response_format=req_fmt,
                    allow_fallback=bool(allow_fallback) if allow_fallback is not None else None,
                )

                if play and self.server.queue_manager.current_generation() != my_gen:
                    self._send_json(
                        {
                            "ok": True,
                            "mode": "replace",
                            "cancelled": True,
                            "playing": False,
                            "audio_bytes": 0,
                            "latency_ms": int((time.monotonic() - t0) * 1000),
                            "spoken_text": spoken_text,
                        }
                    )
                    return

                onset_ms = (time.monotonic() - t0) * 1000.0
                if play:
                    if use_stream and self.server.queue_manager.stream_player is not None:
                        pcm16, sr = (audio, 24000) if content_type == "audio/pcm" else wav_to_pcm16(audio)
                        self.server.queue_manager.stream_player.schedule_pcm(
                            gen=my_gen,
                            seq=1,
                            rate=playback_rate,
                            gap_before_ms=0,
                            sample_rate=sr,
                            pcm16=pcm16,
                        )
                        onset_ms = (time.monotonic() - t0) * 1000.0
                        self.server.queue_manager.record_replace_onset(onset_ms, used_engine, spoken_text)
                    else:
                        suffix = ".mp3" if "mpeg" in content_type else ".wav"
                        def _on_start() -> None:
                            self.server.queue_manager.record_replace_onset(
                                (time.monotonic() - t0) * 1000.0, used_engine, spoken_text
                            )
                        self.server.player.play_bytes(audio, suffix=suffix, on_started=_on_start)
                        onset_ms = (time.monotonic() - t0) * 1000.0

                self._send_json(
                    {
                        "ok": True,
                        "mode": "replace",
                        "engine": used_engine,
                        "fallback_used": used_fallback,
                        "playing": play,
                        "audio_bytes": len(audio),
                        "latency_ms": int(onset_ms),
                        "spoken_text": spoken_text,
                    }
                )
                return

            self._send_json({"error": "Not found", "path": path}, status=HTTPStatus.NOT_FOUND)
        except TTSError as exc:
            self._send_json({"ok": False, "error": exc.message, "code": exc.code}, status=exc.status)
        except ValueError as exc:
            self._send_json({"ok": False, "error": str(exc), "code": "invalid_value"}, status=400)


def main() -> None:
    parser = argparse.ArgumentParser(description="Skydive Voice Companion local desktop TTS API")
    parser.add_argument("--host", default=None)
    parser.add_argument("--port", type=int, default=None)
    parser.add_argument("--kokoro-url", default=None)
    args = parser.parse_args()

    cfg = ServerConfig.from_env()
    if args.host:
        cfg.host = args.host
    if args.port:
        cfg.port = args.port
    if args.kokoro_url:
        cfg.kokoro_base_url = args.kokoro_url.rstrip("/")

    if cfg.host not in {"127.0.0.1", "localhost", "::1"} and os.environ.get("SKYDIVE_VOICE_ALLOW_REMOTE") != "1":
        raise SystemExit(
            f"Refusing to bind unauthenticated local API to non-loopback host '{cfg.host}'. "
            "Use 127.0.0.1 (default) or set SKYDIVE_VOICE_ALLOW_REMOTE=1."
        )

    server = SkydiveVoiceHTTPServer((cfg.host, cfg.port), cfg)
    print(
        f"Skydive Voice Companion API listening on http://{cfg.host}:{cfg.port} "
        f"(Kokoro upstream: {cfg.kokoro_base_url}, player: {server.queue_manager.status()['playback_engine']})",
        flush=True,
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
