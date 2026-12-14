"""Configuration and small, owner-only JSON files."""
import json
import os
from pathlib import Path
import re
import stat
import tempfile


def directory():
    root = Path.home() / ".config" / "aiusagebar"
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError("Invalid settings directory")
    root.chmod(0o700)
    return root


def read(path, private=False):
    if private:
        info = path.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise ValueError("Invalid local file")
        path.chmod(0o600)
    if not path.is_file():
        raise ValueError("Expected a file")
    with path.open("rb") as stream:
        raw = stream.read(8_388_609)
    if len(raw) > 8_388_608:
        raise ValueError("Input too large")
    obj = json.loads(raw)
    if not isinstance(obj, dict):
        raise ValueError("Expected an object")
    return obj


def save(path, data):
    fd, name = tempfile.mkstemp(dir=path.parent, prefix=".new-")
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(data, stream, indent=2, allow_nan=False)
            stream.write("\n")
        os.replace(name, path)
    finally:
        Path(name).unlink(missing_ok=True)


def absolute(value):
    if not isinstance(value, str) or not value.startswith(("/", "~/")):
        raise ValueError("Use an absolute or home-relative path")
    return Path(value).expanduser()


def accounts(root):
    path = root / "config.json"
    if not path.exists() and not path.is_symlink():
        save(path, {"accounts": [], "refresh_seconds": 120})
    config = read(path, private=True)
    rows = config["accounts"]
    if not isinstance(rows, list):
        raise ValueError("Expected accounts")
    seen = set()
    enabled = []
    for row in rows:
        if not isinstance(row, dict) or type(row.get("enabled", True)) is not bool:
            raise ValueError("Invalid account")
        if not row.get("enabled", True):
            continue
        key = row["id"]
        if not re.fullmatch(r"[a-zA-Z0-9_-]{1,48}", key) or key in seen:
            raise ValueError("Expected unique IDs")
        seen.add(key)
        if row["provider"] not in ("claude", "chatgpt", "gemini"):
            raise ValueError("Unknown provider")
        if row.get("source", "native") not in ("native", "snapshot"):
            raise ValueError("Unknown reader")
        if not isinstance(row.get("label", key), str):
            raise ValueError("Invalid label")
        absolute(row["path"])
        if "profile" in row:
            absolute(row["profile"])
        enabled.append(row)
    return enabled
