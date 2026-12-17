#!/usr/bin/env python3
"""Reproducible time-to-first-playback benchmark for Skydive Voice Companion.

Measures end-to-end onset latency from HTTP submission to audio playback start
(using real local Kokoro synthesis at 1.75x speed, af_heart voice).
Supports both baseline (full-text single shot) and redesigned (incremental/chunked)
modes so before-and-after numbers are directly comparable.
"""

from __future__ import annotations

import argparse
import json
import statistics
import subprocess
import tempfile
import time
import urllib.request
from pathlib import Path

TEST_CASES = [
    (
        "medium_2sent_26w",
        "Sure, I checked the logs and found why the deploy slowed down. "
        "The worker waited for the full response before starting playback, which added noticeable delay.",
        [
            "Sure, I checked the logs,",
            "and found why the deploy slowed down.",
            "The worker waited for the full response before starting playback, which added noticeable delay.",
        ],
    ),
    (
        "long_3sent_48w",
        "Sure, I checked the logs and found why the deploy slowed down. "
        "The worker waited for the full response before starting playback, which added noticeable delay at the start. "
        "If we split the opening phrase first and queue the rest behind it, Skydive can start speaking much faster.",
        [
            "Sure, I checked the logs,",
            "and found why the deploy slowed down.",
            "The worker waited for the full response before starting playback, which added noticeable delay at the start.",
            "If we split the opening phrase first and queue the rest behind it, Skydive can start speaking much faster.",
        ],
    ),
]


def http_json(url: str, method: str = "GET", body: dict | None = None) -> dict:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"} if body is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode("utf-8"))


def measure_full_text_baseline(api_url: str, text: str, speed: float, runs: int) -> list[float]:
    """Measures full-text synthesis + temp WAV write + silent afplay launch."""
    timings: list[float] = []
    for _ in range(runs):
        t0 = time.monotonic()
        req = urllib.request.Request(
            f"{api_url}/v1/audio/speech",
            data=json.dumps({"input": text, "engine": "kokoro", "voice": "af_heart", "speed": speed}).encode("utf-8"),
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        wav_bytes = urllib.request.urlopen(req, timeout=30).read()
        with tempfile.NamedTemporaryFile(prefix="bench-", suffix=".wav", delete=False) as tf:
            tf.write(wav_bytes)
            tmp_path = Path(tf.name)
        proc = subprocess.Popen(["/usr/bin/afplay", "-v", "0", str(tmp_path)])
        onset_ms = (time.monotonic() - t0) * 1000.0
        timings.append(onset_ms)
        proc.terminate()
        try:
            proc.wait(timeout=1.0)
        except subprocess.TimeoutExpired:
            proc.kill()
        tmp_path.unlink(missing_ok=True)
    return timings


def measure_queue_mode(
    api_url: str, parts: list[str], speed: float, runs: int, inter_part_delay_s: float = 0.0
) -> list[float]:
    """Measures true server-side time-to-first-playback in incremental/chunked queue mode."""
    timings: list[float] = []
    for _ in range(runs):
        http_json(f"{api_url}/stop", method="POST", body={})
        # Ensure any cancelled background synthesis from the previous run has drained
        # so each benchmark run measures an independent fresh utterance.
        drain_deadline = time.monotonic() + 5.0
        while time.monotonic() < drain_deadline:
            q_idle = http_json(f"{api_url}/queue")
            if not q_idle.get("synthesizing") and not q_idle.get("playing"):
                break
            time.sleep(0.01)

        res = http_json(
            f"{api_url}/speak",
            method="POST",
            body={"text": parts[0], "engine": "kokoro", "voice": "af_heart", "speed": speed, "mode": "queue", "play": True},
        )
        gen = res["generation"]

        # Enqueue any subsequent parts while chunk 1 is synthesizing/playing
        for extra in parts[1:]:
            if inter_part_delay_s > 0:
                time.sleep(inter_part_delay_s)
            http_json(
                f"{api_url}/speak",
                method="POST",
                body={"text": extra, "engine": "kokoro", "voice": "af_heart", "speed": speed, "mode": "queue", "play": True},
            )

        # Wait until first playback starts for this generation
        onset_ms = None
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            q = http_json(f"{api_url}/queue")
            if q.get("generation") == gen and q.get("last_first_onset_ms") is not None:
                onset_ms = float(q["last_first_onset_ms"])
                break
            time.sleep(0.01)

        http_json(f"{api_url}/stop", method="POST", body={})
        if onset_ms is None:
            raise RuntimeError(f"Timed out waiting for first playback (gen={gen})")
        timings.append(onset_ms)
    return timings


def main() -> None:
    parser = argparse.ArgumentParser(description="Benchmark Skydive Voice Companion time-to-first-playback")
    parser.add_argument("--api", default="http://127.0.0.1:8765")
    parser.add_argument("--mode", choices=["baseline", "after"], required=True)
    parser.add_argument("--speed", type=float, default=1.75)
    parser.add_argument("--runs", type=int, default=3)
    args = parser.parse_args()

    print(f"Benchmark mode={args.mode} speed={args.speed}x runs={args.runs} api={args.api}")
    for name, full_text, incremental_parts in TEST_CASES:
        if args.mode == "baseline":
            ms = measure_full_text_baseline(args.api, full_text, args.speed, args.runs)
            print(f"  {name:18s} [full-text baseline]       median={statistics.median(ms):6.1f} ms  runs={[round(x, 1) for x in ms]}")
        else:
            ms_full_auto = measure_queue_mode(args.api, [full_text], args.speed, args.runs)
            ms_inc = measure_queue_mode(args.api, incremental_parts, args.speed, args.runs, inter_part_delay_s=0.05)
            ms_replace = measure_full_text_baseline(args.api, full_text, args.speed, args.runs)
            print(f"  {name:18s} [replace/full-text]        median={statistics.median(ms_replace):6.1f} ms  runs={[round(x, 1) for x in ms_replace]}")
            print(f"  {name:18s} [auto-chunked single post] median={statistics.median(ms_full_auto):6.1f} ms  runs={[round(x, 1) for x in ms_full_auto]}")
            print(f"  {name:18s} [incremental multi-part]   median={statistics.median(ms_inc):6.1f} ms  runs={[round(x, 1) for x in ms_inc]}")


if __name__ == "__main__":
    main()
