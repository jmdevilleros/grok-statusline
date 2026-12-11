#!/usr/bin/env python3
"""Grok status line: cwd, branch, model, context, weekly usage bar."""
import json
import os
import subprocess
import sys
import time

HOME = os.path.expanduser("~")
CACHE = os.path.join(HOME, ".grok", "statusline-weekly.json")
GROK = os.path.join(HOME, ".grok", "bin", "grok")
CACHE_TTL = 300
BAR_WIDTH = 16


def ellipsize(text, limit):
    if len(text) <= limit:
        return text
    if limit <= 1:
        return "…"
    return text[: limit - 1] + "…"


def basename(path):
    trimmed = path.rstrip("/")
    if not trimmed:
        return ""
    return trimmed.rsplit("/", 1)[-1]


def read_cache():
    try:
        with open(CACHE, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def write_cache(payload):
    tmp = CACHE + ".tmp"
    try:
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
        os.chmod(tmp, 0o600)
        os.replace(tmp, CACHE)
    except OSError:
        return


def fetch_weekly():
    """Plan usage via `grok usage`, which refreshes its own login."""
    binary = GROK if os.access(GROK, os.X_OK) else "grok"
    try:
        proc = subprocess.run(
            [binary, "usage", "--json"],
            capture_output=True,
            text=True,
            timeout=8,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if proc.returncode != 0 or not proc.stdout:
        return None
    try:
        body = json.loads(proc.stdout)
    except ValueError:
        return None
    if not isinstance(body, dict) or body.get("status") != "ok":
        return None
    percent = body.get("usedPercent")
    if not isinstance(percent, (int, float)):
        return None
    label = {"weekly": "week", "monthly": "month"}.get(body.get("period"))
    if label is None:
        return None
    payload = {
        "label": label,
        "percent": max(0, min(100, int(round(percent)))),
        "fetched_at": int(time.time()),
    }
    write_cache(payload)
    return payload


def session_attached_at(data, now):
    """Seconds since epoch when this process attached the session."""
    cost = data.get("cost") if isinstance(data, dict) else None
    duration = cost.get("total_duration_ms") if isinstance(cost, dict) else None
    if not isinstance(duration, (int, float)) or duration < 0:
        return None
    return now - int(duration) // 1000


def launch_already_checked(cached, attached):
    if attached is None or not isinstance(cached, dict):
        return False
    checked = cached.get("launch_checked_at")
    return isinstance(checked, int) and abs(checked - attached) < 2


def should_refresh_on_launch(cached, attached):
    """True once per process attach when the cache was written by an earlier run."""
    if attached is None or launch_already_checked(cached, attached):
        return False
    fetched = cached.get("fetched_at") if isinstance(cached, dict) else None
    if not isinstance(fetched, int):
        return True
    return fetched < attached


def mark_attempt(cached, attached):
    payload = dict(cached) if isinstance(cached, dict) else {}
    payload["attempted_at"] = int(time.time())
    if attached is not None:
        payload["launch_checked_at"] = attached
    write_cache(payload)


def weekly_segment(trigger, data):
    cached = read_cache()
    now = int(time.time())
    attached = session_attached_at(data, now)
    launch = should_refresh_on_launch(cached, attached)
    has_percent = isinstance(cached, dict) and isinstance(cached.get("percent"), int)
    attempted = cached.get("attempted_at") if isinstance(cached, dict) else None
    recent_attempt = isinstance(attempted, int) and now - attempted < CACHE_TTL
    # Busy turns re-run this script constantly. Hit the network on the timer
    # and once per launch. A failed attempt waits for the next timer.
    if trigger == "refresh_interval" or launch or (not has_percent and not recent_attempt):
        fetched = fetch_weekly()
        if fetched is not None:
            cached = fetched
        else:
            mark_attempt(cached, attached if launch else None)
            cached = read_cache()
    if not isinstance(cached, dict) or not isinstance(cached.get("percent"), int):
        return None
    percent = max(0, min(100, cached["percent"]))
    label = cached.get("label") if cached.get("label") in ("week", "month") else "week"
    filled = max(0, min(BAR_WIDTH, int(round(percent * BAR_WIDTH / 100))))
    bar = "█" * filled + "░" * (BAR_WIDTH - filled)
    color = "31" if percent >= 95 else "33" if percent >= 80 else "37"
    return f"{label} \033[{color}m{bar}\033[0m {percent}%"


def main():
    data = json.load(sys.stdin)
    workspace = data.get("workspace") or {}
    window = data.get("context_window") or {}
    parts = []
    directory = basename(data.get("cwd") or workspace.get("current_dir") or "")
    if directory:
        parts.append(ellipsize(directory, 40))
    branch = workspace.get("branch")
    if isinstance(branch, str) and branch:
        parts.append(ellipsize(branch, 40))
    model = (data.get("model") or {}).get("display_name")
    if isinstance(model, str) and model:
        parts.append(ellipsize(model, 30))
    used = window.get("used_percentage")
    if isinstance(used, bool) or not isinstance(used, (int, float)):
        used = None
    if used is not None:
        parts.append(f"{int(round(used))}% ctx")
    weekly = weekly_segment(data.get("trigger"), data)
    if weekly:
        parts.append(weekly)
    if parts:
        print(" │ ".join(parts))


if __name__ == "__main__":
    main()
