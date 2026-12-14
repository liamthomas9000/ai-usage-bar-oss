"""Project provider responses onto a small whitelist of quota fields."""
from datetime import datetime, timezone
from pathlib import Path
import json
import os
import selectors
import signal
import subprocess
import time

from .config import absolute, read

DURATIONS = {"rolling_5h": 18000, "weekly": 604800}


def timestamp(value):
    if type(value) in (float, int):
        return datetime.fromtimestamp(value, timezone.utc)
    if not isinstance(value, str):
        raise ValueError("Invalid timestamp")
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("Missing timezone")
    return parsed.astimezone(timezone.utc)


def number(value, upper):
    if type(value) not in (int, float) or not 0 <= value <= upper:
        raise ValueError("Quota outside range")
    return value


def window(kind, used, reset):
    return {"type": kind, "used_percent": number(used, 100),
            "resets_at": timestamp(reset).isoformat(), "duration_seconds": DURATIONS[kind]}


def sample(observed, windows, resets=None):
    if not windows or len({w["type"] for w in windows}) != len(windows):
        raise ValueError("Missing or repeated windows")
    result = {"observed_at": timestamp(observed).isoformat(), "windows": windows}
    if resets is not None:
        result["resets"] = resets
    return result


def snapshot(data):
    return sample(data["observed_at"], [
        window(w["type"], w["used_percent"], w["resets_at"]) for w in data["windows"]
    ])


def claude(data):
    cache = data["cachedUsageUtilization"]
    owner = data["oauthAccount"]["accountUuid"]
    if not isinstance(owner, str) or not owner or cache["accountUuid"] != owner:
        raise ValueError("Cache belongs to another account")
    usage = cache["utilization"]
    windows = []
    for name, kind in (("five_hour", "rolling_5h"), ("seven_day", "weekly")):
        entry = usage.get(name)
        if entry is not None:
            windows.append(window(kind, entry["utilization"], entry["resets_at"]))
    return sample(number(cache["fetchedAtMs"], 10**14) / 1000, windows)


def chatgpt(data, now):
    windows = []
    for slot in ("primary", "secondary"):
        entry = data["rateLimits"].get(slot) or {}
        kind = {300: "rolling_5h", 10080: "weekly"}.get(entry.get("windowDurationMins"))
        if kind:
            windows.append(window(kind, entry["usedPercent"], entry["resetsAt"]))
    summary = data.get("rateLimitResetCredits")
    resets = None
    if summary and type(summary.get("availableCount")) is int:
        dates = [timestamp(c["expiresAt"]).isoformat() for c in summary.get("credits") or []
                 if c.get("status") == "available" and c.get("expiresAt")]
        resets = {"available": number(summary["availableCount"], 1000000), "expires_at": sorted(dates)}
    return sample(now.timestamp(), windows, resets)


def gemini(data, now):
    if data["status"] != "SUCCESS":
        raise ValueError("Usage unavailable")
    windows = []
    for group in data["command"]["data"]["groups"]:
        if group.get("name") != "Gemini Models":
            continue
        for bucket in group["buckets"]:
            kind = {"5h": "rolling_5h", "weekly": "weekly"}.get(bucket.get("window"))
            if kind and not bucket.get("disabled"):
                remaining = number(bucket["remaining_fraction"], 1)
                windows.append(window(kind, (1 - remaining) * 100, bucket["reset_time"]))
    return sample(now.timestamp(), windows)


def query(row, timeout=12):
    """Run a fixed usage command. Bound time and bytes even for a silent server."""
    binary = absolute(row["path"])
    codex = row["provider"] == "chatgpt"
    args = ["app-server"] if codex else ["usage", "--json"]
    env = {"HOME": str(absolute(row["profile"])) if not codex and "profile" in row else str(Path.home()),
           "PATH": f"{binary.parent}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
           "LANG": "en_US.UTF-8"}
    if codex and "profile" in row:
        env["CODEX_HOME"] = str(absolute(row["profile"]))
    proc = subprocess.Popen([str(binary), *args], env=env, cwd="/", start_new_session=True,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        if codex:
            messages = [
                {"id": 1, "method": "initialize", "params": {"clientInfo": {"name": "aiusagebar", "version": "1"}}},
                {"method": "initialized", "params": {}},
                {"id": 2, "method": "account/rateLimits/read", "params": {}},
            ]
            proc.stdin.write(b"".join(json.dumps(m).encode() + b"\n" for m in messages))
            proc.stdin.flush()
        else:
            proc.stdin.close()
        deadline = time.monotonic() + timeout
        buf = b""
        size = 0
        with selectors.DefaultSelector() as selector:
            selector.register(proc.stdout, selectors.EVENT_READ)
            while time.monotonic() < deadline and selector.select(max(0, deadline - time.monotonic())):
                chunk = os.read(proc.stdout.fileno(), 65536)
                size += len(chunk)
                if size > 2097152:
                    raise ValueError("Oversized response")
                if not chunk:
                    if not codex and proc.wait(timeout=max(0, deadline - time.monotonic())) == 0:
                        return json.loads(buf)
                    raise ValueError("Usage unavailable")
                buf += chunk
                while codex and b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    reply = json.loads(line)
                    if reply.get("id") == 2:
                        return reply["result"]
        raise TimeoutError("Usage timed out")
    finally:
        if proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
                proc.wait(timeout=1)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait()
            except ProcessLookupError:
                proc.wait()
        proc.stdout.close()
        proc.stdin.close()


def fetch(row, now):
    if row.get("source") == "snapshot":
        return snapshot(read(absolute(row["path"])))
    if row["provider"] == "claude":
        return claude(read(absolute(row["path"])))
    response = query(row)
    return (chatgpt if row["provider"] == "chatgpt" else gemini)(response, now)
