"""Scan every release file and path, including hidden and untracked files."""
import hashlib
import os
from pathlib import Path
import re
import sys
import unicodedata

ROOT = Path(__file__).resolve().parents[1]
RULES = {
    "home path": r"/(?:users|home)/[^/\s]+",
    "personal address": r"[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}",
    "private network": r"\b(?:tail[0-9a-f]{5,}|[\w-]+\.ts\.net|[\w-]+-mac-mini|macbook-pro-\d+)\b",
    "network address": r"\b(?:\d{1,3}\.){3}\d{1,3}\b",
    "private key": r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----",
    "access key": r"\b(?:sk-[a-z0-9_-]{16,}|gh[pousr]_[a-z0-9_]{20,}|github_pat_\w{20,}|"
                  r"xox[baprs]-[\w-]{12,}|AKIA[A-Z0-9]{16}|AIza[\w-]{30,}|eyJ[\w-]{8,}\.[\w-]+\.[\w-]+)",
    "auth header": r"\b(?:bearer|basic)\s+[a-z0-9._+/=-]{12,}|\b(?:cookie|authorization):\s*\S{5,}",
    "embedded secret": r"""\b(?:password|secret|api[_-]?key|session[_-]?key|(?:access|refresh)[_-]?token|cookie)["']?\s*[:=]\s*["']?[\w+./=-]{8,}""",
    "URL credentials": r"https?://[^/\s]+:[^/\s]+@",
    "private DNS": r"\b[\w-]+\.tail[a-f0-9]{5,}\b",
    "private identifier": r"\bcom\.(?!aiusagebar\.app\b)[\w-]+\.aiusage[\w.-]*",
    "opaque value": r"(?<![\w-])[A-Za-z0-9+/=_-]{64,}(?![\w-])",
}
ARTIFACTS = {".venv", ".pytest_cache", "__pycache__", "build", ".build", "dist", ".DS_Store",
             "config.json", "usage.json", "history.json", "refresh.lock"}
SUFFIXES = (".app", ".pyc", ".pyo", ".dSYM", ".o", ".db", ".pem", ".key", ".sqlite", ".log")


def scan(root, extra=()):
    patterns = {kind: re.compile(pattern, re.I) for kind, pattern in RULES.items()}
    terms = [term.casefold() for term in extra if term]
    count = errors = 0
    for path in sorted(root.rglob("*")):
        relative = path.relative_to(root)
        # A normal clone contains Git's own metadata outside the source tree.
        if relative.parts[0] == ".git":
            continue
        name = relative.as_posix()
        if path.is_symlink() or path.name in ARTIFACTS or path.name.startswith(".env") or path.name.endswith(SUFFIXES):
            print(f"Disallowed file or directory: {name}")
            errors += 1
            continue
        content = ""
        if not path.is_dir():
            count += 1
            try:
                content = path.read_text(encoding="utf-8")
                if "\x00" in content:
                    raise ValueError
            except (UnicodeError, ValueError):
                print(f"Unexpected binary: {name}")
                errors += 1
                continue
        if name == "README.md":
            # Exempt the exact public clone command once, never an arbitrary URL.
            command = next((line for line in content.splitlines() if line.startswith("git clone ")), "")
            allowed = ("b8d4bfbde8e4b7f000af672ba0576425"
                       "8011452c809ad90441145e56f572dbb1")
            if hashlib.sha256(command.encode()).hexdigest() == allowed:
                content = content.replace(command, "", 1)
        data = unicodedata.normalize("NFKC", name + "\n" + content)
        for label, pattern in patterns.items():
            match = pattern.search(data)
            if match:
                print(f"{name}:{data.count(chr(10), 0, match.start())} {label}")
                errors += 1
        folded = data.casefold()
        if any(term in folded for term in terms):
            print(f"{name} contains a locally restricted term")
            errors += 1
    print(f"Privacy scan: {count} files, {errors} findings")
    return errors


if __name__ == "__main__":
    deny = os.environ.get("AIUSAGE_PRIVACY_TERMS")
    extra = Path(deny).read_text().splitlines() if deny else ()
    sys.exit(bool(scan(ROOT, extra)))
