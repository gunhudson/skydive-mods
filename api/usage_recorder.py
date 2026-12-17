"""SQLite activity recorder, timeout efficiency evaluator, and guarded auto-idle tracker.

Stores only state transitions, timings, and idle durations (never stores spoken or
on-screen text). Evaluates candidate idle timeouts against real recorded sessions
to measure wasted listening time saved vs false-cut risk.
"""

from __future__ import annotations

import sqlite3
import statistics
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

DEFAULT_DB_PATH = Path(__file__).resolve().parents[1] / "data" / "usage.db"
CANDIDATE_TIMEOUTS_S = [60, 120, 180, 240, 300, 480, 600]
VALID_STATES = {"not_listening", "listening_idle", "working", "speaking"}


def _fmt_timeout(seconds: int) -> str:
    if seconds % 60 == 0:
        return f"{seconds // 60}m"
    return f"{seconds}s"


@dataclass
class AutoIdleConfig:
    auto_stop_enabled: bool = False  # Default: Record & Evaluate first
    idle_timeout_seconds: int = 300
    require_hid_idle_seconds: int = 60

    def to_dict(self) -> dict[str, Any]:
        return {
            "auto_stop_enabled": self.auto_stop_enabled,
            "idle_timeout_seconds": self.idle_timeout_seconds,
            "require_hid_idle_seconds": self.require_hid_idle_seconds,
        }


class UsageRecorder:
    """Thread-safe Skydive session recorder + timeout efficiency evaluator."""

    def __init__(self, db_path: Path | str = DEFAULT_DB_PATH) -> None:
        self.db_path = Path(db_path)
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._lock = threading.Lock()
        self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False)
        self._conn.row_factory = sqlite3.Row
        self._init_schema()

        self._config = self._load_config()

        # Live runtime state
        self._active_session_id: int | None = None
        self._session_started_at: float | None = None
        self._current_state: str = "not_listening"
        self._base_skydive_state: str = "not_listening"
        self._companion_speaking: bool = False
        self._last_state_ts: float = time.time()
        self._last_hid_idle_s: float = 0.0
        self._last_source: str = "init"

        self._active_seconds: float = 0.0
        self._idle_listening_seconds: float = 0.0
        self._longest_pause_seconds: float = 0.0
        self._turns_count: int = 0

        self._idle_streak_start: float | None = None
        self._idle_streak_max_hid: float = 0.0
        self._had_active_turn: bool = False
        self._last_auto_stop_attempt_ts: float = 0.0

        # Track most recent auto-stopped session to measure actual avoided idle time.
        self._pending_saved_session_id: int | None = None
        self._pending_saved_ended_at: float | None = None

    def close(self) -> None:
        with self._lock:
            now = time.time()
            if self._active_session_id is not None:
                self._end_session_locked(now, stop_reason="companion_shutdown", source="shutdown")
            self._conn.close()

    def _init_schema(self) -> None:
        cur = self._conn.cursor()
        cur.executescript(
            """
            CREATE TABLE IF NOT EXISTS config (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );

            CREATE TABLE IF NOT EXISTS sessions (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                started_at REAL NOT NULL,
                ended_at REAL,
                start_trigger TEXT NOT NULL DEFAULT 'detected',
                stop_reason TEXT NOT NULL DEFAULT 'active',
                active_seconds REAL NOT NULL DEFAULT 0,
                idle_listening_seconds REAL NOT NULL DEFAULT 0,
                longest_pause_seconds REAL NOT NULL DEFAULT 0,
                trailing_idle_seconds REAL NOT NULL DEFAULT 0,
                turns_count INTEGER NOT NULL DEFAULT 0,
                estimated_saved_seconds REAL NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id INTEGER,
                ts REAL NOT NULL,
                state TEXT NOT NULL,
                hid_idle_s REAL NOT NULL DEFAULT 0,
                source TEXT NOT NULL DEFAULT ''
            );

            CREATE TABLE IF NOT EXISTS pause_gaps (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                session_id INTEGER NOT NULL,
                ts REAL NOT NULL,
                kind TEXT NOT NULL,
                duration_s REAL NOT NULL,
                max_hid_idle_s REAL NOT NULL DEFAULT 0
            );

            CREATE INDEX IF NOT EXISTS idx_sessions_started ON sessions(started_at);
            CREATE INDEX IF NOT EXISTS idx_gaps_ts ON pause_gaps(ts);
            """
        )
        # Close any orphaned 'active' sessions left behind by an unclean previous exit.
        cur.execute(
            """
            UPDATE sessions
            SET ended_at = COALESCE(ended_at, started_at + active_seconds + idle_listening_seconds),
                stop_reason = 'interrupted'
            WHERE ended_at IS NULL
            """
        )
        self._conn.commit()

    def _load_config(self) -> AutoIdleConfig:
        rows = dict(self._conn.execute("SELECT key, value FROM config").fetchall())
        return AutoIdleConfig(
            auto_stop_enabled=rows.get("auto_stop_enabled", "0") == "1",
            idle_timeout_seconds=int(rows.get("idle_timeout_seconds", "300")),
            require_hid_idle_seconds=int(rows.get("require_hid_idle_seconds", "60")),
        )

    def get_config(self) -> dict[str, Any]:
        with self._lock:
            return self._config.to_dict()

    def update_config(
        self,
        *,
        auto_stop_enabled: bool | None = None,
        idle_timeout_seconds: int | None = None,
        require_hid_idle_seconds: int | None = None,
    ) -> dict[str, Any]:
        with self._lock:
            if auto_stop_enabled is not None:
                self._config.auto_stop_enabled = bool(auto_stop_enabled)
            if idle_timeout_seconds is not None:
                val = int(idle_timeout_seconds)
                if not (30 <= val <= 3600):
                    raise ValueError("idle_timeout_seconds must be between 30 and 3600.")
                self._config.idle_timeout_seconds = val
            if require_hid_idle_seconds is not None:
                val = int(require_hid_idle_seconds)
                if not (0 <= val <= 1800):
                    raise ValueError("require_hid_idle_seconds must be between 0 and 1800.")
                self._config.require_hid_idle_seconds = val

            cur = self._conn.cursor()
            cur.execute(
                "INSERT OR REPLACE INTO config (key, value) VALUES (?, ?)",
                ("auto_stop_enabled", "1" if self._config.auto_stop_enabled else "0"),
            )
            cur.execute(
                "INSERT OR REPLACE INTO config (key, value) VALUES (?, ?)",
                ("idle_timeout_seconds", str(self._config.idle_timeout_seconds)),
            )
            cur.execute(
                "INSERT OR REPLACE INTO config (key, value) VALUES (?, ?)",
                ("require_hid_idle_seconds", str(self._config.require_hid_idle_seconds)),
            )
            self._conn.commit()
            return self._config.to_dict()

    def record_event(
        self,
        event: str,
        *,
        hid_idle_s: float = 0.0,
        source: str = "hotkey",
        now: float | None = None,
    ) -> dict[str, Any]:
        """Handle explicit trigger events like hotkey_start, hotkey_stop, auto_idle_stop."""
        ts = time.time() if now is None else float(now)
        with self._lock:
            self._last_hid_idle_s = max(0.0, float(hid_idle_s))
            self._last_source = source
            if event == "hotkey_start":
                if self._active_session_id is None:
                    self._start_session_locked(
                        ts,
                        trigger="hotkey",
                        initial_state="listening_idle",
                        source=source,
                    )
                else:
                    self._transition_state_locked("listening_idle", ts, source=source)
            elif event in {"hotkey_stop", "manual_stop", "auto_idle_stop"}:
                reason = {
                    "hotkey_stop": "hotkey",
                    "manual_stop": "manual",
                    "auto_idle_stop": "auto_idle",
                }[event]
                if self._active_session_id is not None:
                    self._end_session_locked(ts, stop_reason=reason, source=source)
            return self._live_status_locked(ts)

    def observe_state(
        self,
        state: str,
        *,
        hid_idle_s: float = 0.0,
        source: str = "hammerspoon",
        now: float | None = None,
    ) -> dict[str, Any]:
        """Record a periodic or change-driven Skydive state observation."""
        ts = time.time() if now is None else float(now)
        norm_state = state if state in VALID_STATES else "not_listening"
        with self._lock:
            self._last_hid_idle_s = max(0.0, float(hid_idle_s))
            self._last_source = source
            self._base_skydive_state = norm_state

            # If we recently auto-stopped and user activity resumes (HID idle dropped back near 0),
            # finalize the measured away/saved duration for that session.
            if (
                self._pending_saved_session_id is not None
                and self._pending_saved_ended_at is not None
                and norm_state == "not_listening"
                and self._last_hid_idle_s < 10.0
                and (ts - self._pending_saved_ended_at) >= 15.0
            ):
                self._finalize_saved_seconds_locked(ts)

            effective = self._effective_state_locked()
            if effective == "not_listening":
                if self._active_session_id is not None:
                    self._end_session_locked(ts, stop_reason="manual", source=source)
                else:
                    self._current_state = "not_listening"
                    self._last_state_ts = ts
            else:
                if self._active_session_id is None:
                    self._start_session_locked(ts, trigger="detected_manual", initial_state=effective, source=source)
                else:
                    self._transition_state_locked(effective, ts, source=source)

            return self._live_status_locked(ts)

    def notify_companion_speaking(self, speaking: bool, *, now: float | None = None) -> None:
        """Mark companion speech as active time whenever a Skydive session is open."""
        ts = time.time() if now is None else float(now)
        with self._lock:
            self._companion_speaking = bool(speaking)
            if self._active_session_id is None:
                return
            effective = self._effective_state_locked()
            if effective != "not_listening":
                self._transition_state_locked(effective, ts, source="companion_speech")

    def should_auto_stop(self, *, now: float | None = None) -> bool:
        """Check whether guarded auto-idle stop should fire right now."""
        ts = time.time() if now is None else float(now)
        with self._lock:
            if not self._config.auto_stop_enabled:
                return False
            if self._active_session_id is None:
                return False
            if self._current_state != "listening_idle":
                return False
            if self._idle_streak_start is None:
                return False
            if (ts - self._last_auto_stop_attempt_ts) < 15.0:
                return False
            idle_streak = ts - self._idle_streak_start
            if idle_streak < self._config.idle_timeout_seconds:
                return False
            if self._config.require_hid_idle_seconds > 0 and self._last_hid_idle_s < self._config.require_hid_idle_seconds:
                return False
            self._last_auto_stop_attempt_ts = ts
            return True

    def live_status(self, *, now: float | None = None) -> dict[str, Any]:
        ts = time.time() if now is None else float(now)
        with self._lock:
            return self._live_status_locked(ts)

    def _effective_state_locked(self) -> str:
        if self._base_skydive_state == "not_listening":
            # Only keep session alive if explicitly started via hotkey and waiting for panel to appear
            if self._active_session_id is not None and self._companion_speaking:
                return "speaking"
            return "not_listening"
        if self._companion_speaking:
            return "speaking"
        return self._base_skydive_state

    def _accumulate_elapsed_locked(self, ts: float) -> None:
        dt = max(0.0, ts - self._last_state_ts)
        if dt <= 0.0 or self._active_session_id is None:
            self._last_state_ts = ts
            return
        if self._current_state in {"working", "speaking"}:
            self._active_seconds += dt
        elif self._current_state == "listening_idle":
            self._idle_listening_seconds += dt
            if self._last_hid_idle_s > self._idle_streak_max_hid:
                self._idle_streak_max_hid = self._last_hid_idle_s
        self._last_state_ts = ts

    def _start_session_locked(self, ts: float, *, trigger: str, initial_state: str, source: str) -> None:
        if self._pending_saved_session_id is not None:
            self._finalize_saved_seconds_locked(ts)

        cur = self._conn.cursor()
        cur.execute(
            "INSERT INTO sessions (started_at, start_trigger, stop_reason) VALUES (?, ?, 'active')",
            (ts, trigger),
        )
        self._active_session_id = int(cur.lastrowid)
        self._session_started_at = ts
        self._current_state = initial_state
        self._base_skydive_state = initial_state if initial_state != "speaking" else "listening_idle"
        self._last_state_ts = ts
        self._active_seconds = 0.0
        self._idle_listening_seconds = 0.0
        self._longest_pause_seconds = 0.0
        self._turns_count = 1 if initial_state in {"working", "speaking"} else 0
        self._had_active_turn = initial_state in {"working", "speaking"}
        self._idle_streak_start = ts if initial_state == "listening_idle" else None
        self._idle_streak_max_hid = self._last_hid_idle_s if initial_state == "listening_idle" else 0.0

        cur.execute(
            "INSERT INTO events (session_id, ts, state, hid_idle_s, source) VALUES (?, ?, ?, ?, ?)",
            (self._active_session_id, ts, initial_state, self._last_hid_idle_s, source),
        )
        self._conn.commit()

    def _transition_state_locked(self, new_state: str, ts: float, *, source: str) -> None:
        self._accumulate_elapsed_locked(ts)
        if new_state == self._current_state:
            self._sync_live_session_row_locked()
            return

        prev = self._current_state
        # Idle -> Active: record an internal between_turns pause gap (if there was already an active turn).
        if prev == "listening_idle" and new_state in {"working", "speaking"}:
            if self._idle_streak_start is not None and self._had_active_turn:
                gap_s = max(0.0, ts - self._idle_streak_start)
                if gap_s >= 1.0:
                    self._conn.execute(
                        "INSERT INTO pause_gaps (session_id, ts, kind, duration_s, max_hid_idle_s) VALUES (?, ?, 'between_turns', ?, ?)",
                        (self._active_session_id, ts, gap_s, self._idle_streak_max_hid),
                    )
                    if gap_s > self._longest_pause_seconds:
                        self._longest_pause_seconds = gap_s
            self._idle_streak_start = None
            self._idle_streak_max_hid = 0.0
            self._had_active_turn = True
            self._turns_count += 1
        elif new_state == "listening_idle" and prev in {"working", "speaking"}:
            self._idle_streak_start = ts
            self._idle_streak_max_hid = self._last_hid_idle_s

        self._current_state = new_state
        self._conn.execute(
            "INSERT INTO events (session_id, ts, state, hid_idle_s, source) VALUES (?, ?, ?, ?, ?)",
            (self._active_session_id, ts, new_state, self._last_hid_idle_s, source),
        )
        self._sync_live_session_row_locked()
        self._conn.commit()

    def _end_session_locked(self, ts: float, *, stop_reason: str, source: str) -> None:
        self._accumulate_elapsed_locked(ts)
        trailing_idle = 0.0
        if self._current_state == "listening_idle" and self._idle_streak_start is not None:
            trailing_idle = max(0.0, ts - self._idle_streak_start)
            if trailing_idle >= 1.0:
                self._conn.execute(
                    "INSERT INTO pause_gaps (session_id, ts, kind, duration_s, max_hid_idle_s) VALUES (?, ?, 'trailing_idle', ?, ?)",
                    (self._active_session_id, ts, trailing_idle, self._idle_streak_max_hid),
                )

        sid = self._active_session_id
        self._conn.execute(
            """
            UPDATE sessions
            SET ended_at = ?,
                stop_reason = ?,
                active_seconds = ?,
                idle_listening_seconds = ?,
                longest_pause_seconds = ?,
                trailing_idle_seconds = ?,
                turns_count = ?
            WHERE id = ?
            """,
            (
                ts,
                stop_reason,
                round(self._active_seconds, 2),
                round(self._idle_listening_seconds, 2),
                round(self._longest_pause_seconds, 2),
                round(trailing_idle, 2),
                self._turns_count,
                sid,
            ),
        )
        self._conn.execute(
            "INSERT INTO events (session_id, ts, state, hid_idle_s, source) VALUES (?, ?, 'not_listening', ?, ?)",
            (sid, ts, self._last_hid_idle_s, source),
        )
        self._conn.commit()

        if stop_reason == "auto_idle":
            self._pending_saved_session_id = sid
            self._pending_saved_ended_at = ts

        self._active_session_id = None
        self._session_started_at = None
        self._current_state = "not_listening"
        self._base_skydive_state = "not_listening"
        self._idle_streak_start = None
        self._idle_streak_max_hid = 0.0
        self._had_active_turn = False
        self._last_state_ts = ts

    def _finalize_saved_seconds_locked(self, ts: float) -> None:
        if self._pending_saved_session_id is None or self._pending_saved_ended_at is None:
            return
        # Cap measured avoided idle per auto-stop at 60 minutes to stay conservative.
        saved_s = min(3600.0, max(0.0, ts - self._pending_saved_ended_at))
        self._conn.execute(
            "UPDATE sessions SET estimated_saved_seconds = ? WHERE id = ?",
            (round(saved_s, 1), self._pending_saved_session_id),
        )
        self._conn.commit()
        self._pending_saved_session_id = None
        self._pending_saved_ended_at = None

    def _sync_live_session_row_locked(self) -> None:
        if self._active_session_id is None:
            return
        self._conn.execute(
            """
            UPDATE sessions
            SET active_seconds = ?,
                idle_listening_seconds = ?,
                longest_pause_seconds = ?,
                turns_count = ?
            WHERE id = ?
            """,
            (
                round(self._active_seconds, 2),
                round(self._idle_listening_seconds, 2),
                round(self._longest_pause_seconds, 2),
                self._turns_count,
                self._active_session_id,
            ),
        )

    def _live_status_locked(self, ts: float) -> dict[str, Any]:
        active_s = self._active_seconds
        idle_s = self._idle_listening_seconds
        current_idle_streak = 0.0
        if self._active_session_id is not None:
            dt = max(0.0, ts - self._last_state_ts)
            if self._current_state in {"working", "speaking"}:
                active_s += dt
            elif self._current_state == "listening_idle":
                idle_s += dt
                if self._idle_streak_start is not None:
                    current_idle_streak = max(0.0, ts - self._idle_streak_start)

        return {
            "session_active": self._active_session_id is not None,
            "session_id": self._active_session_id,
            "state": self._current_state,
            "session_active_s": round(active_s, 1),
            "session_idle_s": round(idle_s, 1),
            "current_idle_streak_s": round(current_idle_streak, 1),
            "hid_idle_s": round(self._last_hid_idle_s, 1),
            "turns_count": self._turns_count,
            "source": self._last_source,
            "config": self._config.to_dict(),
        }

    def summary(self, *, days: int = 7, now: float | None = None) -> dict[str, Any]:
        """Compute 7-day usage metrics, pause stats, and timeout efficiency table."""
        ts = time.time() if now is None else float(now)
        since = ts - (max(1, int(days)) * 86400)

        with self._lock:
            live = self._live_status_locked(ts)
            sessions = self._conn.execute(
                """
                SELECT * FROM sessions
                WHERE started_at >= ?
                ORDER BY started_at DESC
                """,
                (since,),
            ).fetchall()
            gaps = self._conn.execute(
                """
                SELECT session_id, kind, duration_s, max_hid_idle_s
                FROM pause_gaps
                WHERE ts >= ?
                ORDER BY ts ASC
                """,
                (since,),
            ).fetchall()

        total_active_s = sum(float(r["active_seconds"]) for r in sessions)
        total_idle_s = sum(float(r["idle_listening_seconds"]) for r in sessions)
        # Include live ongoing seconds if an active session exists
        if live["session_active"] and sessions and sessions[0]["id"] == live["session_id"]:
            total_active_s += max(0.0, live["session_active_s"] - float(sessions[0]["active_seconds"]))
            total_idle_s += max(0.0, live["session_idle_s"] - float(sessions[0]["idle_listening_seconds"]))

        total_listening_s = total_active_s + total_idle_s
        efficiency_pct = round((total_active_s / total_listening_s * 100.0), 1) if total_listening_s > 0 else 0.0
        auto_stops = sum(1 for r in sessions if r["stop_reason"] == "auto_idle")
        recorded_saved_s = sum(float(r["estimated_saved_seconds"]) for r in sessions)

        between_turns = [float(g["duration_s"]) for g in gaps if g["kind"] == "between_turns"]
        trailing_tails = [float(g["duration_s"]) for g in gaps if g["kind"] == "trailing_idle"]
        completed_sessions = [r for r in sessions if r["ended_at"] is not None]

        # Pause distribution
        pause_stats = {
            "between_turns_count": len(between_turns),
            "median_pause_s": round(statistics.median(between_turns), 1) if between_turns else 0.0,
            "p90_pause_s": round(sorted(between_turns)[int(0.9 * (len(between_turns) - 1))], 1) if between_turns else 0.0,
            "max_pause_s": round(max(between_turns), 1) if between_turns else 0.0,
            "avg_trailing_idle_s": round(statistics.mean(trailing_tails), 1) if trailing_tails else 0.0,
            "max_trailing_idle_s": round(max(trailing_tails), 1) if trailing_tails else 0.0,
        }

        # Evaluate each candidate timeout threshold against recorded pauses + trailing idle tails
        eval_rows: list[dict[str, Any]] = []
        session_count_denom = max(1, len(completed_sessions))
        for t_s in CANDIDATE_TIMEOUTS_S:
            false_cut_sessions = {
                int(g["session_id"])
                for g in gaps
                if g["kind"] == "between_turns" and float(g["duration_s"]) >= t_s
            }
            false_cuts = sum(1 for d in between_turns if d >= t_s)
            trailing_saved_s = sum(max(0.0, d - t_s) for d in trailing_tails)
            total_saved_s = trailing_saved_s + recorded_saved_s
            false_cut_rate_pct = round(len(false_cut_sessions) / session_count_denom * 100.0, 1) if completed_sessions else 0.0
            eval_rows.append(
                {
                    "timeout_s": t_s,
                    "label": _fmt_timeout(t_s),
                    "false_cuts": false_cuts,
                    "sessions_interrupted": len(false_cut_sessions),
                    "false_cut_rate_pct": false_cut_rate_pct,
                    "projected_saved_min": round(total_saved_s / 60.0, 2),
                    "recommended": False,
                }
            )

        recommended_timeout_s: int | None = None
        if len(completed_sessions) < 3:
            recommendation_note = (
                f"Recorded {len(completed_sessions)} completed session(s) so far. "
                "Record at least 3 to 5 normal sessions so the evaluator can recommend the safest timeout."
            )
        else:
            # Pick shortest timeout with 0 false cuts (or <=10% interrupted sessions) that saves idle time.
            zero_cut = [r for r in eval_rows if r["false_cuts"] == 0]
            pick = zero_cut[0] if zero_cut else min(eval_rows, key=lambda r: (r["false_cut_rate_pct"], -r["projected_saved_min"]))
            pick["recommended"] = True
            recommended_timeout_s = pick["timeout_s"]
            recommendation_note = (
                f"Recommended timeout: {pick['label']} "
                f"(0 false cuts on {len(completed_sessions)} sessions, projected {pick['projected_saved_min']} min saved; "
                f"longest in-session pause was {int(round(pause_stats['max_pause_s']))}s)."
                if pick["false_cuts"] == 0
                else f"Recommended timeout: {pick['label']} "
                f"({pick['false_cut_rate_pct']}% false-cut rate, projected {pick['projected_saved_min']} min saved)."
            )

        recent_sessions = [
            {
                "id": r["id"],
                "started_at": r["started_at"],
                "ended_at": r["ended_at"],
                "start_trigger": r["start_trigger"],
                "stop_reason": r["stop_reason"],
                "active_s": round(float(r["active_seconds"]), 1),
                "idle_s": round(float(r["idle_listening_seconds"]), 1),
                "longest_pause_s": round(float(r["longest_pause_seconds"]), 1),
                "trailing_idle_s": round(float(r["trailing_idle_seconds"]), 1),
                "turns_count": int(r["turns_count"]),
                "saved_s": round(float(r["estimated_saved_seconds"]), 1),
            }
            for r in sessions[:25]
        ]

        return {
            "ok": True,
            "days": days,
            "live": live,
            "totals": {
                "sessions_count": len(sessions),
                "completed_sessions": len(completed_sessions),
                "total_listening_min": round(total_listening_s / 60.0, 2),
                "active_min": round(total_active_s / 60.0, 2),
                "idle_listening_min": round(total_idle_s / 60.0, 2),
                "efficiency_pct": efficiency_pct,
                "auto_stops": auto_stops,
                "estimated_saved_min": round(recorded_saved_s / 60.0, 2),
            },
            "pause_stats": pause_stats,
            "recommended_timeout_s": recommended_timeout_s,
            "recommendation_note": recommendation_note,
            "timeout_evaluation": eval_rows,
            "recent_sessions": recent_sessions,
        }
