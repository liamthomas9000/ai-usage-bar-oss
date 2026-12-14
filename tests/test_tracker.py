from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from aiusage import cli, config, providers

NOW = datetime(2030, 1, 1, tzinfo=timezone.utc)
RESET = int((NOW + timedelta(days=2)).timestamp())
LIMIT = {"windowDurationMins": 10080, "usedPercent": 35, "resetsAt": RESET}
BUCKET = {"window": "weekly", "remaining_fraction": 0.75, "reset_time": RESET}
READING = {"observed_at": NOW.isoformat(), "windows": [
    {"type": "weekly", "used_percent": 23, "resets_at": RESET}]}


def usage(*buckets):
    return {"status": "SUCCESS", "command": {"data": {"groups": [
        {"name": "Unrelated", "buckets": [BUCKET]},
        {"name": "Gemini Models", "buckets": list(buckets)}
    ]}}}


class TrackerTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        home = patch.dict(os.environ, HOME=tmp.name)
        home.start()
        self.addCleanup(home.stop)
        self.root = config.directory()
        self.settings = self.root / "config.json"
        self.path = self.root / "input.json"
        self.row = {"id": "test", "provider": "claude", "path": str(self.path), "source": "snapshot"}
        config.save(self.path, READING)
        self.configure(self.row)

    def configure(self, *rows):
        config.save(self.settings, {"accounts": rows})

    def run_at(self, seconds=0, command="poll"):
        return cli.run(self.root, command, NOW + timedelta(seconds=seconds))["accounts"]

    def fake(self, script):
        self.path.write_text("#!/usr/bin/python3\nimport json, sys, os\n" + script)
        self.path.chmod(0o700)

    def test_empty_setup(self):
        self.settings.unlink()
        with patch("aiusage.providers.fetch") as probe:
            self.assertEqual(self.run_at(), [])
            self.assertEqual(config.read(self.settings)["accounts"], [])
            probe.assert_not_called()

    def test_example_disabled(self):
        self.settings.write_bytes(Path("config.example.json").read_bytes())
        self.assertEqual(self.run_at(), [])

    def test_private_modes(self):
        self.root.chmod(0o755)
        self.settings.chmod(0o644)
        config.directory()
        self.run_at()
        self.assertEqual(self.root.stat().st_mode & 0o777, 0o700)
        for file in self.root.iterdir():
            self.assertEqual(file.stat().st_mode & 0o777, 0o600)

    def test_refuse_config_symlink(self):
        self.settings.unlink()
        self.settings.symlink_to(self.path)
        with self.assertRaises(ValueError):
            self.run_at()

    def test_invalid_config(self):
        for changes in ({"provider": "unknown"}, {"path": "relative"}, {"enabled": "yes"},
                        {"source": "command"}, {"id": "../escape"}):
            self.configure({**self.row, **changes})
            with self.assertRaises(ValueError):
                self.run_at()

    def test_duplicate_id(self):
        self.configure(self.row, self.row)
        with self.assertRaises(ValueError):
            self.run_at()

    def test_multiple_profiles_and_expiry(self):
        self.configure(self.row, {**self.row, "id": "second", "hide_after": RESET},
                       {**self.row, "id": "old", "hide_after": NOW.isoformat()})
        self.assertEqual([x["id"] for x in self.run_at()], ["test", "second"])

    def test_no_read_on_status(self):
        with patch("aiusage.providers.fetch") as probe:
            self.assertEqual(self.run_at(command="status")[0]["windows"], [])
            probe.assert_not_called()

    def test_stale_and_reset(self):
        self.assertEqual(self.run_at()[0]["windows"][0]["used_fraction"], 0.23)
        old = self.run_at(301)[0]["windows"][0]
        self.assertEqual(old["stale_reason"], "reading_age")
        self.assertEqual(old["last_reading_at"], NOW.isoformat())
        self.assertEqual(self.run_at(172800)[0]["windows"], [])

    def test_cache_isolation(self):
        self.run_at()
        self.configure({**self.row, "path": "~/different.json"})
        self.assertEqual(self.run_at(command="status")[0]["windows"], [])

    def test_failure_does_not_expose_input_or_keep_old_value(self):
        self.run_at()
        self.path.write_text("untrusted response text")
        result = self.run_at(command="refresh")[0]
        self.assertEqual(result["windows"], [])
        self.assertNotIn("untrusted", str(result))
        self.assertNotIn(str(self.path), str(result))

    def test_bad_values(self):
        for number in (-1, 101, float("nan"), True, "4", None):
            with self.assertRaises(ValueError):
                providers.window("weekly", number, RESET)
        for date in (True, "not a date", "2030-01-01"):
            with self.assertRaises(ValueError):
                providers.timestamp(date)

    def test_future_timestamp(self):
        config.save(self.path, {**READING, "observed_at": RESET})
        self.assertEqual(self.run_at()[0]["windows"], [])

    def test_claude_account_and_minimization(self):
        self.configure({**self.row, "source": "native"})
        data = {"oauthAccount": {"accountUuid": "fixture-id"}, "other": "ignored-field",
                "cachedUsageUtilization": {"accountUuid": "fixture-id", "fetchedAtMs": NOW.timestamp() * 1000,
                 "utilization": {"seven_day": {"utilization": 18, "resets_at": RESET}}}}
        config.save(self.path, data)
        self.assertEqual(self.run_at()[0]["windows"][0]["used_fraction"], 0.18)
        cache = (self.root / "usage.json").read_text()
        self.assertNotIn("fixture-id", cache)
        self.assertNotIn("ignored-field", cache)
        data["oauthAccount"]["accountUuid"] = "different"
        config.save(self.path, data)
        self.assertEqual(self.run_at(125)[0]["windows"], [])

    def test_codex_slot_order_and_credits(self):
        data = {"rateLimits": {"primary": LIMIT, "secondary": {**LIMIT, "windowDurationMins": 300}},
                "rateLimitResetCredits": {"availableCount": 1, "credits": [
                    {"status": "available", "expiresAt": RESET}, {"status": "used", "expiresAt": RESET}]}}
        result = providers.chatgpt(data, NOW)
        self.assertEqual([w["type"] for w in result["windows"]], ["weekly", "rolling_5h"])
        self.assertEqual(len(result["resets"]["expires_at"]), 1)

    def test_codex_process(self):
        self.fake("""assert sys.argv[1:] == ["app-server"]
assert os.environ["CODEX_HOME"].endswith("/profile")
for method in ["initialize", "initialized", "account/rateLimits/read"]:
    assert json.loads(sys.stdin.readline())["method"] == method
print(json.dumps({"id": 1, "result": {}}))
print(json.dumps({"id": 2, "result": {"rateLimits": {"primary": %r}}}), flush=True)
sys.stdin.readline()
""" % LIMIT)
        self.configure({**self.row, "source": "native", "provider": "chatgpt", "profile": "~/profile"})
        self.assertEqual(self.run_at()[0]["windows"][0]["used_fraction"], 0.35)

    def test_gemini_filtering(self):
        data = usage({**BUCKET, "window": "5h"}, {**BUCKET, "disabled": True})
        limits = providers.gemini(data, NOW)["windows"]
        self.assertEqual([w["type"] for w in limits], ["rolling_5h"])
        with self.assertRaises(ValueError):
            providers.gemini(usage(), NOW)

    def test_gemini_process_and_throttle(self):
        self.fake('assert sys.argv[1:] == ["usage", "--json"]\nprint(json.dumps(%r))\n' % usage(BUCKET))
        self.configure({**self.row, "source": "native", "provider": "gemini"})
        self.assertEqual(self.run_at()[0]["windows"][0]["used_fraction"], 0.25)
        self.path.unlink()
        self.assertTrue(self.run_at(899, "refresh")[0]["windows"])
        self.assertFalse(self.run_at(900)[0]["windows"])

    def test_process_timeout(self):
        self.fake("import time\ntime.sleep(10)\n")
        with self.assertRaises(TimeoutError):
            providers.query({**self.row, "provider": "chatgpt"}, timeout=0.1)
