"""Read-only status, scheduled polling and manual refresh for the menu bar."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import os
import sys

from . import config, providers

INVALID = (OSError, ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError)


def source_key(row):
    # A renamed label can reuse a reading. A different profile or input cannot.
    fields = [row.get(k) for k in ("id", "provider", "source", "path", "profile")]
    return hashlib.sha256(json.dumps(fields).encode()).hexdigest()


def collect(row, previous, command, now):
    if command == "status":
        return previous
    interval = 900 if row["provider"] == "gemini" and row.get("source") != "snapshot" else 120
    if "checked" in previous and (command == "poll" or interval == 900):
        age = (now - providers.timestamp(previous["checked"])).total_seconds()
        if 0 <= age < interval:
            return previous
    record = {"checked": now.isoformat()}
    try:
        reading = providers.fetch(row, now)
        if providers.timestamp(reading["observed_at"]) > now:
            raise ValueError("Future reading")
        record["reading"] = reading
    except INVALID:
        # Never pass a path, provider response, or exception text to the UI.
        record["failed"] = True
    return record


def account_report(row, record, now):
    account = {"id": row["id"], "label": row.get("label", row["id"]), "windows": []}
    if not record.get("reading"):
        account["quota_error"] = ("Check source path and sign-in" if record.get("failed")
                                  else "Waiting for first refresh")
        return account
    reading = record["reading"]
    observed = providers.timestamp(reading["observed_at"])
    age = (now - observed).total_seconds()
    max_age = 1200 if row["provider"] == "gemini" else 300
    for item in reading["windows"]:
        reset = providers.timestamp(item["resets_at"])
        if age < 0 or reset <= now:
            continue
        stale = age > max_age
        account["windows"].append({
            "type": item["type"], "unit": "percent", "used_fraction": item["used_percent"] / 100,
            "duration_seconds": item["duration_seconds"], "resets_at": reset.isoformat(),
            "last_reading_at": observed.isoformat(), "max_age_seconds": max_age,
            "stale": stale, "stale_reason": "reading_age" if stale else None,
        })
    if not account["windows"]:
        account["quota_error"] = "Waiting for a new usage window"
    if "resets" in reading:
        account["resets"] = reading["resets"]
    return account


def run(root, command, now=None):
    lock = os.open(root / "refresh.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(lock, "r+") as handle:
        os.fchmod(handle.fileno(), 0o600)
        fcntl.flock(handle, fcntl.LOCK_EX)
        now = now or datetime.now(timezone.utc)
        rows = [row for row in config.accounts(root)
                if not row.get("hide_after") or providers.timestamp(row["hide_after"]) > now]
        path = root / "usage.json"
        try:
            cache = config.read(path, private=True)
        except (FileNotFoundError, json.JSONDecodeError):
            cache = {}
        keys = [source_key(row) for row in rows]

        def update(pair):
            row, key = pair
            return collect(row, cache.get(key, {}), command, now)

        with ThreadPoolExecutor(max_workers=2) as pool:
            records = list(pool.map(update, zip(rows, keys)))
        current = dict(zip(keys, records))
        if command != "status" and current != cache:
            config.save(path, current)
        return {"accounts": [account_report(row, record, now) for row, record in zip(rows, records)]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["status", "poll", "refresh"])
    args = parser.parse_args()
    os.umask(0o077)
    try:
        report = run(config.directory(), args.command)
        print(json.dumps(report, allow_nan=False))
    except INVALID:
        print("Check config.json and local file permissions.", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
