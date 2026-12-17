#!/usr/bin/env python3
"""Automated tests for Skydive Voice Companion API, chunker, and speech queue."""

from __future__ import annotations

import json
import struct
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "api"))

import server as api_server  # noqa: E402
from chunker import IncrementalSessionTracker, split_into_speech_chunks  # noqa: E402
from text_cleaner import clean_reply_text  # noqa: E402
from usage_recorder import UsageRecorder  # noqa: E402


def make_silent_wav(duration_ms: int = 80, sample_rate: int = 24000) -> bytes:
    """Build a valid minimal PCM WAV payload without external libraries."""
    num_samples = int(sample_rate * duration_ms / 1000)
    data_size = num_samples * 2
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        36 + data_size,
        b"WAVE",
        b"fmt ",
        16,
        1,
        1,
        sample_rate,
        sample_rate * 2,
        2,
        16,
        b"data",
        data_size,
    )
    return header + (b"\x00\x00" * num_samples)


class MockKokoroServer:
    """In-process mock Kokoro OpenAI-compatible HTTP server."""

    def __init__(self, synth_delay_s: float = 0.0) -> None:
        self.received_requests: list[dict] = []
        self.wav_bytes = make_silent_wav()
        self.synth_delay_s = synth_delay_s
        parent = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args) -> None:
                return

            def do_GET(self) -> None:
                if self.path == "/health":
                    body = json.dumps({"status": "ok"}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                if self.path == "/v1/audio/voices":
                    body = json.dumps({"voices": ["af_heart", "am_adam"]}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(404)
                self.end_headers()

            def do_POST(self) -> None:
                if self.path != "/v1/audio/speech":
                    self.send_response(404)
                    self.end_headers()
                    return
                length = int(self.headers.get("Content-Length", "0"))
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                parent.received_requests.append(payload)
                if parent.synth_delay_s > 0:
                    time.sleep(parent.synth_delay_s)
                # Tag audio payload length slightly by text so tests can distinguish chunks if needed.
                tag = payload.get("input", "").encode("utf-8")
                body = parent.wav_bytes + tag
                self.send_response(200)
                self.send_header("Content-Type", "audio/wav")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        self.httpd = HTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self._stopped = False

    def start(self) -> None:
        self.thread.start()

    def stop(self) -> None:
        if self._stopped:
            return
        self._stopped = True
        self.httpd.shutdown()
        self.httpd.server_close()


def http_json(
    url: str,
    method: str = "GET",
    body: dict | None = None,
    extra_headers: dict[str, str] | None = None,
) -> tuple[int, dict]:
    if body is not None:
        data: bytes | None = json.dumps(body).encode("utf-8")
        headers = {"Content-Type": "application/json"}
    elif method.upper() == "POST":
        data = b"{}"
        headers = {"Content-Type": "application/json"}
    else:
        data = None
        headers = {}
    if extra_headers:
        headers.update(extra_headers)
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        try:
            return exc.code, json.loads(exc.read().decode("utf-8"))
        finally:
            exc.close()


class TextCleanerTests(unittest.TestCase):
    def test_strips_markdown_for_speech(self) -> None:
        sample = """### Update
Here is the **fixed** [build log](https://example.com/log) using `swiftc`.

```python
print("secret")
```

- First item
- Second item
"""
        cleaned = clean_reply_text(sample, clean_markdown=True)
        self.assertIn("Update.", cleaned)
        self.assertIn("fixed build log using swiftc", cleaned)
        self.assertIn("Code block omitted.", cleaned)
        self.assertNotIn("https://", cleaned)
        self.assertNotIn("**", cleaned)
        self.assertNotIn("```", cleaned)

    def test_preserves_markdown_when_disabled(self) -> None:
        cleaned = clean_reply_text("**Bold** text", clean_markdown=False)
        self.assertEqual(cleaned, "**Bold** text")


class ChunkerAndTrackerTests(unittest.TestCase):
    def test_short_early_chunk_stays_intact(self) -> None:
        text = "Sure, I checked the logs,"
        self.assertEqual(split_into_speech_chunks(text), [text])

    def test_preserves_every_word_across_varied_inputs(self) -> None:
        samples = [
            "Sure, I checked your build logs and found why the voice sounded slightly choppy. Each chunk was launching a brand new audio player process.",
            "This is a single long sentence with no commas or periods anywhere until the very end so the chunker must split cleanly on words.",
            "Dr. Smith tested v1.0 at 3.14 seconds. It worked well! Now let's verify the next part right away.",
            "Got it. I will open the settings panel and check the audio device right now.",
        ]
        for text in samples:
            chunks = split_into_speech_chunks(text)
            self.assertGreaterEqual(len(chunks), 2)
            self.assertLessEqual(len(chunks[0].split()), 10)
            self.assertEqual(" ".join(chunks).split(), text.split())

        # Must not leave dangling connectors/verbs like "and" or "found" at end of chunk 0
        c0 = split_into_speech_chunks(samples[0])[0].lower()
        self.assertFalse(c0.endswith(" found"))
        self.assertFalse(c0.endswith(" and"))

    def test_split_kokoro_speed_keeps_model_at_clean_ceiling(self) -> None:
        self.assertEqual(api_server.split_kokoro_speed(1.0, use_time_pitch=True), (1.0, 1.0))
        self.assertEqual(api_server.split_kokoro_speed(1.25, use_time_pitch=True), (1.25, 1.0))
        self.assertEqual(api_server.split_kokoro_speed(1.75, use_time_pitch=True), (1.25, 1.4))
        self.assertEqual(api_server.split_kokoro_speed(2.0, use_time_pitch=True), (1.25, 1.6))

    def test_tracker_handles_delta_cumulative_and_duplicates(self) -> None:
        tracker = IncrementalSessionTracker()
        # Separate parts
        r1 = tracker.extract_delta("Sure, I checked the logs,")
        self.assertEqual(r1.delta_text, "Sure, I checked the logs,")
        self.assertFalse(r1.skipped_duplicate)

        # Duplicate ignored while active
        r_dup = tracker.extract_delta("Sure, I checked the logs,")
        self.assertEqual(r_dup.delta_text, "")
        self.assertTrue(r_dup.skipped_duplicate)

        # Cumulative prefix extension emits only the new suffix
        r2 = tracker.extract_delta("Sure, I checked the logs and found two bugs.")
        self.assertEqual(r2.delta_text, "and found two bugs.")
        self.assertTrue(r2.prefix_trimmed)

        # Distinct follow-up part emits in full
        r3 = tracker.extract_delta("Fixing both right now.")
        self.assertEqual(r3.delta_text, "Fixing both right now.")
        self.assertFalse(r3.prefix_trimmed)

        # Reset allows speaking the same opener again in a new session
        tracker.reset()
        r_new = tracker.extract_delta("Sure, I checked the logs,")
        self.assertEqual(r_new.delta_text, "Sure, I checked the logs,")
        self.assertFalse(r_new.skipped_duplicate)


class CompanionAPITests(unittest.TestCase):
    def setUp(self) -> None:
        self.mock_kokoro = MockKokoroServer()
        self.mock_kokoro.start()
        self.played_payloads: list[str] = []
        self.play_duration_s = 0.04
        self.play_started_evt = threading.Event()

        def fake_blocking_player(audio_bytes: bytes, suffix: str, cancel_evt: threading.Event, on_started) -> bool:
            if on_started is not None:
                on_started()
            self.play_started_evt.set()
            # Wait for simulated playback unless cancelled by Stop.
            if cancel_evt.wait(timeout=self.play_duration_s):
                return False
            # Extract appended text tag after the silent WAV header+samples.
            tag = audio_bytes[len(self.mock_kokoro.wav_bytes):].decode("utf-8", errors="replace")
            self.played_payloads.append(tag)
            return True

        self._tmp_dir = tempfile.TemporaryDirectory()
        cfg = api_server.ServerConfig(
            host="127.0.0.1",
            port=0,
            kokoro_base_url=self.mock_kokoro.base_url,
            kokoro_voice="af_heart",
            usage_db_path=str(Path(self._tmp_dir.name) / "test_usage.db"),
        )
        player = api_server.AudioPlayer(custom_blocking_player=fake_blocking_player)
        self.srv = api_server.SkydiveVoiceHTTPServer(("127.0.0.1", 0), cfg, player=player)
        self.port = self.srv.server_address[1]
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.srv.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.srv.shutdown()
        self.srv.server_close()
        self.mock_kokoro.stop()
        self._tmp_dir.cleanup()

    def test_health_reports_kokoro_online(self) -> None:
        status, data = http_json(f"{self.base_url}/health")
        self.assertEqual(status, 200)
        self.assertTrue(data["ok"])
        self.assertTrue(data["kokoro"]["reachable"])
        self.assertEqual(data["defaults"]["speed"], 1.75)

    def test_voices_reads_live_kokoro_voices(self) -> None:
        status, data = http_json(f"{self.base_url}/voices")
        self.assertEqual(status, 200)
        ids = [v["id"] for v in data["kokoro"]]
        self.assertEqual(ids, ["af_heart", "am_adam"])

    def test_v1_audio_speech_forwards_to_kokoro(self) -> None:
        req = urllib.request.Request(
            f"{self.base_url}/v1/audio/speech",
            data=json.dumps({"input": "**Hello** from Skydive", "voice": "am_adam", "speed": 1.75}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            self.assertEqual(resp.status, 200)
            self.assertEqual(resp.headers.get("X-TTS-Engine"), "kokoro-http")
            raw = resp.read()
            self.assertTrue(raw.startswith(b"RIFF"))

        self.assertEqual(len(self.mock_kokoro.received_requests), 1)
        sent = self.mock_kokoro.received_requests[0]
        self.assertEqual(sent["input"], "Hello from Skydive")
        self.assertEqual(sent["voice"], "am_adam")
        self.assertEqual(sent["speed"], 1.75)

    def test_full_text_replace_mode_still_works(self) -> None:
        status, data = http_json(
            f"{self.base_url}/speak",
            method="POST",
            body={"text": "Testing replace mode.", "engine": "kokoro", "mode": "replace", "play": False},
        )
        self.assertEqual(status, 200)
        self.assertTrue(data["ok"])
        self.assertEqual(data["mode"], "replace")
        self.assertEqual(data["engine"], "kokoro-http")
        self.assertGreater(data["audio_bytes"], 44)

    def test_incremental_queue_plays_parts_in_order_without_interruption(self) -> None:
        self.play_duration_s = 0.08
        parts = [
            "Sure, I checked the logs,",
            "and found why it slowed down.",
            "Queueing fixes the startup pause.",
        ]
        for part in parts:
            st, res = http_json(
                f"{self.base_url}/speak",
                method="POST",
                body={"text": part, "engine": "kokoro", "mode": "queue", "play": True},
            )
            self.assertEqual(st, 200)
            self.assertTrue(res["ok"])

        # Wait until queue drains cleanly.
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            _, q = http_json(f"{self.base_url}/queue")
            if not q["active"] and len(q["completed_chunks"]) == 3:
                break
            time.sleep(0.02)

        _, q = http_json(f"{self.base_url}/queue")
        self.assertFalse(q["active"])
        self.assertEqual(q["completed_chunks"], parts)
        self.assertEqual(self.played_payloads, parts)
        self.assertIsNotNone(q["last_first_onset_ms"])

    def test_incremental_queue_dedupes_cumulative_prefix_and_exact_repeat(self) -> None:
        self.play_duration_s = 0.12
        st1, r1 = http_json(
            f"{self.base_url}/speak",
            method="POST",
            body={"text": "Checking the logs,", "engine": "kokoro", "mode": "queue", "play": True},
        )
        self.assertEqual(st1, 200)
        self.assertEqual(r1["enqueued_chunks"], ["Checking the logs,"])

        # Exact repeat while active -> skipped
        st_dup, r_dup = http_json(
            f"{self.base_url}/speak",
            method="POST",
            body={"text": "Checking the logs,", "engine": "kokoro", "mode": "queue", "play": True},
        )
        self.assertEqual(st_dup, 200)
        self.assertTrue(r_dup["skipped_duplicate"])
        self.assertEqual(r_dup["enqueued_chunks"], [])

        # Cumulative prefix extension -> only new ending enqueued
        st2, r2 = http_json(
            f"{self.base_url}/speak",
            method="POST",
            body={"text": "Checking the logs and everything looks green.", "engine": "kokoro", "mode": "queue", "play": True},
        )
        self.assertEqual(st2, 200)
        self.assertTrue(r2["prefix_trimmed"])
        self.assertEqual(r2["enqueued_chunks"], ["and everything looks green."])

        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            _, q = http_json(f"{self.base_url}/queue")
            if not q["active"] and len(q["completed_chunks"]) == 2:
                break
            time.sleep(0.02)

        self.assertEqual(self.played_payloads, ["Checking the logs,", "and everything looks green."])

    def test_stop_cancels_active_playback_and_queued_chunks(self) -> None:
        self.play_duration_s = 1.5
        for part in ["First part starts playing.", "Second queued part.", "Third queued part."]:
            st, _ = http_json(
                f"{self.base_url}/speak",
                method="POST",
                body={"text": part, "engine": "kokoro", "mode": "queue", "play": True},
            )
            self.assertEqual(st, 200)

        self.assertTrue(self.play_started_evt.wait(timeout=2.0))
        st_stop, stop_res = http_json(f"{self.base_url}/stop", method="POST", body={})
        self.assertEqual(st_stop, 200)
        self.assertTrue(stop_res["stopped"])
        self.assertGreaterEqual(stop_res["cancelled_chunks"], 1)

        time.sleep(0.15)
        _, q = http_json(f"{self.base_url}/queue")
        self.assertFalse(q["active"])
        self.assertEqual(q["queue_depth"], 0)
        self.assertEqual(self.played_payloads, [])

    def test_kokoro_offline_returns_clear_503(self) -> None:
        self.mock_kokoro.stop()
        status, data = http_json(
            f"{self.base_url}/speak",
            method="POST",
            body={"text": "Hello", "engine": "kokoro", "mode": "replace", "play": False},
        )
        self.assertEqual(status, 503)
        self.assertEqual(data["code"], "kokoro_unavailable")
        self.assertIn("Kokoro", data["error"])

    def test_macos_say_preview_generates_valid_wav(self) -> None:
        req = urllib.request.Request(
            f"{self.base_url}/v1/audio/speech",
            data=json.dumps({"input": "Preview test.", "engine": "macos-say", "speed": 1.0}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=15) as resp:
            self.assertEqual(resp.status, 200)
            self.assertEqual(resp.headers.get("X-TTS-Engine"), "macos-say")
            raw = resp.read()
            self.assertTrue(raw.startswith(b"RIFF"))
            self.assertIn(b"WAVE", raw[:16])

    def test_web_ui_served(self) -> None:
        with urllib.request.urlopen(f"{self.base_url}/", timeout=5) as resp:
            self.assertEqual(resp.status, 200)
            html = resp.read().decode("utf-8")
            self.assertIn("Skydive Voice Companion", html)
            self.assertIn('<option value="1.5">1.5x</option>', html)
            self.assertIn('<option value="1.75" selected>1.75x</option>', html)
            self.assertIn('<option value="2.0">2x</option>', html)
            self.assertIn('id="incremental"', html)

    def test_extended_speed_options_and_default(self) -> None:
        status, health = http_json(f"{self.base_url}/health")
        self.assertEqual(status, 200)
        self.assertEqual(health["defaults"]["speed"], 1.75)

        for spd in (1.5, 1.75, 2.0):
            s_status, data = http_json(
                f"{self.base_url}/speak",
                method="POST",
                body={"text": f"Speed {spd} check.", "engine": "kokoro", "speed": spd, "mode": "replace", "play": False},
            )
            self.assertEqual(s_status, 200)
            self.assertTrue(data["ok"])

        sent_speeds = [req["speed"] for req in self.mock_kokoro.received_requests[-3:]]
        self.assertEqual(sent_speeds, [1.5, 1.75, 2.0])

    def test_usage_endpoints_and_dashboard(self) -> None:
        with urllib.request.urlopen(f"{self.base_url}/usage", timeout=5) as resp:
            self.assertEqual(resp.status, 200)
            html = resp.read().decode("utf-8")
            self.assertIn("Timeout Efficiency Evaluator", html)

        st, res = http_json(
            f"{self.base_url}/skydive/event",
            method="POST",
            body={"event": "hotkey_start", "hid_idle_s": 0.0, "source": "hotkey"},
        )
        self.assertEqual(st, 200)
        self.assertTrue(res["live"]["session_active"])

        st2, state_res = http_json(
            f"{self.base_url}/skydive/state",
            method="POST",
            body={"state": "working", "hid_idle_s": 0.0, "source": "ax_panel"},
        )
        self.assertEqual(st2, 200)
        self.assertFalse(state_res["auto_stop_now"])

        st3, _ = http_json(
            f"{self.base_url}/skydive/event",
            method="POST",
            body={"event": "hotkey_stop", "hid_idle_s": 1.0, "source": "hotkey"},
        )
        self.assertEqual(st3, 200)

        st4, summary = http_json(f"{self.base_url}/usage/summary?days=7")
        self.assertEqual(st4, 200)
        self.assertEqual(summary["totals"]["completed_sessions"], 1)
        self.assertEqual(summary["recent_sessions"][0]["start_trigger"], "hotkey")
        self.assertEqual(summary["recent_sessions"][0]["stop_reason"], "hotkey")

    def test_security_host_origin_content_type_and_say_stdin(self) -> None:
        # 1. Non-loopback Host header (DNS rebinding) rejected with 403
        st_host, _ = http_json(
            f"{self.base_url}/health",
            method="GET",
            extra_headers={"Host": "evil.example:8765"},
        )
        self.assertEqual(st_host, 403)

        # 2. Cross-origin Origin header rejected with 403
        st_origin, _ = http_json(
            f"{self.base_url}/stop",
            method="POST",
            body={},
            extra_headers={"Origin": "https://evil.example"},
        )
        self.assertEqual(st_origin, 403)

        # 3. Non-JSON Content-Type on POST (simple CORS CSRF) rejected with 415
        req = urllib.request.Request(
            f"{self.base_url}/speak",
            data=b'{"text":"hi"}',
            headers={"Content-Type": "text/plain"},
            method="POST",
        )
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            urllib.request.urlopen(req, timeout=5)
        self.assertEqual(ctx.exception.code, 415)
        ctx.exception.close()

        # 4. Invalid days query param returns 400 (not 500)
        st_days, _ = http_json(f"{self.base_url}/usage/summary?days=notanumber")
        self.assertEqual(st_days, 400)

        # 5. macOS say treats flag-like text literally via stdin, not as --input-file
        if Path("/usr/bin/say").exists():
            wav_flag, _, _, _ = self.srv.backend.synthesize(
                "--input-file=/etc/hosts",
                engine="macos-say",
                voice="Samantha",
                speed=1.5,
                response_format="wav",
            )
            wav_normal, _, _, _ = self.srv.backend.synthesize(
                "input file etc hosts",
                engine="macos-say",
                voice="Samantha",
                speed=1.5,
                response_format="wav",
            )
            self.assertTrue(wav_flag.startswith(b"RIFF"))
            # Reading /etc/hosts would be >5x larger than speaking the literal string
            self.assertLess(len(wav_flag), len(wav_normal) * 3)


class UsageRecorderAndEvaluatorTests(unittest.TestCase):
    def test_evaluates_timeouts_and_guards_auto_stop(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            rec = UsageRecorder(Path(tmp) / "usage.db")
            try:
                base = 1_700_000_000.0
                # Simulate 3 realistic sessions with 45s-90s between-turn pauses and 4m-7m trailing idle tails.
                for idx, (pause_s, tail_s) in enumerate([(45.0, 240.0), (90.0, 360.0), (65.0, 420.0)]):
                    t = base + idx * 1200.0
                    rec.record_event("hotkey_start", hid_idle_s=0.0, now=t)
                    rec.observe_state("working", hid_idle_s=0.0, now=t + 2.0)
                    rec.observe_state("listening_idle", hid_idle_s=2.0, now=t + 32.0)
                    rec.observe_state("working", hid_idle_s=0.0, now=t + 32.0 + pause_s)
                    rec.observe_state("listening_idle", hid_idle_s=5.0, now=t + 62.0 + pause_s)
                    rec.record_event("hotkey_stop", hid_idle_s=tail_s, now=t + 62.0 + pause_s + tail_s)

                summary = rec.summary(days=7, now=base + 5000.0)
                self.assertEqual(summary["totals"]["completed_sessions"], 3)
                self.assertEqual(summary["pause_stats"]["max_pause_s"], 90.0)
                # 1m (60s) would cause 2 false cuts (65s and 90s); 2m (120s) has 0 false cuts and saves significant trailing idle!
                by_t = {r["timeout_s"]: r for r in summary["timeout_evaluation"]}
                self.assertEqual(by_t[60]["false_cuts"], 2)
                self.assertEqual(by_t[120]["false_cuts"], 0)
                self.assertGreater(by_t[120]["projected_saved_min"], 10.0)
                self.assertEqual(summary["recommended_timeout_s"], 120)

                # Default auto_stop_enabled is False (Record & Evaluate mode)
                t_live = base + 6000.0
                rec.record_event("hotkey_start", hid_idle_s=0.0, now=t_live)
                rec.observe_state("listening_idle", hid_idle_s=500.0, now=t_live + 500.0)
                self.assertFalse(rec.should_auto_stop(now=t_live + 500.0))

                # Enable auto-stop (180s idle, require 60s HID idle)
                rec.update_config(auto_stop_enabled=True, idle_timeout_seconds=180, require_hid_idle_seconds=60)
                # Active companion speech blocks auto-stop
                rec.notify_companion_speaking(True, now=t_live + 501.0)
                self.assertFalse(rec.should_auto_stop(now=t_live + 505.0))
                rec.notify_companion_speaking(False, now=t_live + 510.0)
                # HID idle too low -> blocked
                rec.observe_state("listening_idle", hid_idle_s=10.0, now=t_live + 700.0)
                self.assertFalse(rec.should_auto_stop(now=t_live + 700.0))
                # Both idle thresholds met -> triggers auto-stop!
                rec.observe_state("listening_idle", hid_idle_s=90.0, now=t_live + 705.0)
                self.assertTrue(rec.should_auto_stop(now=t_live + 705.0))
                rec.record_event("auto_idle_stop", hid_idle_s=90.0, now=t_live + 706.0)

                # User returns 600s later -> measured saved seconds recorded
                rec.observe_state("not_listening", hid_idle_s=2.0, now=t_live + 1306.0)
                summary2 = rec.summary(days=7, now=t_live + 1310.0)
                self.assertEqual(summary2["totals"]["auto_stops"], 1)
                self.assertAlmostEqual(summary2["totals"]["estimated_saved_min"], 10.0, places=1)
            finally:
                rec.close()

    def test_spotify_ducker_gentle_duck_and_restore(self) -> None:
        events: list[dict] = []
        ducker = api_server.SpotifyDucker(factor=0.60, ttl_s=20, sender=events.append)
        try:
            ducker.set_speaking(True)
            deadline = time.monotonic() + 2.0
            while len(events) < 1 and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertEqual(len(events), 1)
            self.assertEqual(events[0]["on"], True)
            self.assertAlmostEqual(events[0]["factor"], 0.60, places=2)

            ducker.set_speaking(False)
            deadline = time.monotonic() + 2.0
            while len(events) < 2 and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertEqual(len(events), 2)
            self.assertEqual(events[1]["on"], False)
        finally:
            ducker.close()


if __name__ == "__main__":
    unittest.main()
