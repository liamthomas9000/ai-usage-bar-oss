<div align="center">

# AIUsageBar

**See how much Claude, ChatGPT and Gemini usage you have left, and when each limit resets.**

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-20242b?logo=apple&logoColor=white)
![Swift and SwiftUI](https://img.shields.io/badge/Swift-SwiftUI-f06c43?logo=swift&logoColor=white)
![Python 3.9+](https://img.shields.io/badge/Python-3.9%2B-4079ac?logo=python&logoColor=white)
[![MIT license](https://img.shields.io/badge/license-MIT-328569)](LICENSE)

![Illustration of the menu bar, three example usage rows, reset timers and utility tabs](assets/aiusagebar-preview.svg)

*Illustration with sample readings. Your first launch starts with no connected accounts.*

[Install](#60-second-install) · [Connect providers](#connect-providers) · [Privacy](#privacy-and-permissions) · [Run checks](#run-checks)

</div>

## A glance, a click, a forecast

The menu bar shows **weekly allowance remaining**. Click to compare five-hour and weekly windows, hover over a countdown for the exact reset time, or expand an account to see its burn-rate estimate. Pin the panel to keep it open while you work.

| Colour | What the current pace implies |
| --- | --- |
| Blue | Less than 90% used by reset |
| Green | 90% to 100% used by reset |
| Yellow | Runs out up to 30 hours early |
| Red | Runs out more than 30 hours early, or rounds to 0% left |
| Grey | No reliable forecast. An asterisk marks an old reading. Two dashes mean unavailable. |

Forecasts extrapolate the average use since the start of the window, measured at the last observation. A missing limit stays blank. Usage is never inferred from the number of messages.

### Mac utilities

- **System and Health** show CPU, memory pressure, heat, network activity and storage. Enable local warning notifications if you want them.
- **Battery** shows power draw, charging and energy use. Expand **Connected devices** for USB and Bluetooth accessories and available battery levels.
- **Sound** lets you choose devices, set levels and start an input meter. **Tailscale** checks the existing VPN service and offers connection controls when macOS and the CLI agree.
- **Clipboard** searches and restores text, links, images and file references. Capture starts paused. **FluidVoice** reads saved dictations when you open its tab.

## 60-second install

Use a Mac running macOS 13 or later with current Xcode Command Line Tools, Swift 5.9 or newer and Python 3.9+. If needed, run `xcode-select --install` first. The tracker uses the Python standard library.

```sh
git clone https://github.com/liamthomas9000/ai-usage-bar-oss.git
cd ai-usage-bar-oss
bash menubar/build.sh
open "$HOME/Applications/AIUsageBar.app"
```

The build produces a locally ad-hoc signed app for this Mac. The app bundles the tracker and icons, so you can move it after building. Set `AIUSAGE_BUILD_DIR` to choose another output folder. Quit before rebuilding. No background job is installed.

## Connect providers

1. Click **AI Setup → Open settings folder**. First launch creates `~/.config/aiusagebar/config.json` and a disabled [config.example.json](config.example.json).
2. Copy the desired entries into the `accounts` array in `config.json`. Set `enabled` to `true` for each one and check its path. Use absolute paths or paths starting with `~/`.
3. Right-click the menu bar item, choose **Quit**, then reopen the app. Use the refresh button to request another reading.

For example, this configuration enables one Claude Code cache.

```json
{
  "refresh_seconds": 120,
  "accounts": [
    {"id": "writing", "provider": "claude", "label": "Writing", "enabled": true, "path": "~/.claude.json"}
  ]
}
```

| Provider | What to set | What supplies the reading |
| --- | --- | --- |
| `claude` | Set `path` to your Claude Code JSON file. | The reader checks the cached usage account against the active account. It preserves the original fetch time. If your client has no usage cache, use snapshot mode below. |
| `chatgpt` | Use the absolute path from `command -v codex`. Set `profile` to the desired Codex home. | Codex app-server reads account rate limits and any available reset credits. The tracker never spends a reset. |
| `gemini` | Use the absolute path from `command -v agy`. Optionally set `profile` to the home directory for this CLI. | Antigravity's `agy usage --json` supplies the Gemini Models limits. Only enabled buckets count. |

Sign in through the relevant provider tool. Availability varies by plan and client version. The tracker never starts a model conversation. **Only configure executables you trust.** The app runs them with your user permissions.

Each account needs a unique `id` of 1 to 48 letters, digits, underscores or hyphens. Repeat a provider with separate paths or profiles for multiple accounts. Order controls display. Set `show` to `false` to hide an account while continuing to poll it, or `enabled` to `false` to stop reading it. An optional `hide_after` takes an ISO 8601 timestamp with a time zone.

The app checks for updates every `refresh_seconds` (30 to 3600, default 120). Scheduled reads reuse samples for two minutes. Gemini CLI reads are at least 15 minutes apart, including manual refreshes. Readings age out of forecasts after five minutes, or 20 for Gemini. A failed read clears the displayed value. Check the configured path, sign-in and client output if a row stays unavailable.

### Bring a local snapshot

For any provider, add `"source": "snapshot"` and set `path` to a JSON file maintained by your own exporter. Use current timestamps with a time zone or Unix seconds, and a percentage from 0 to 100. Replace the illustrative dates below. The supported window types are `rolling_5h` and `weekly`.

```json
{
  "observed_at": "2030-01-01T12:00:00Z",
  "windows": [
    {"type": "rolling_5h", "used_percent": 18, "resets_at": "2030-01-01T15:42:00Z"},
    {"type": "weekly", "used_percent": 26, "resets_at": "2030-01-06T03:30:00Z"}
  ]
}
```

### Terminal use

From the checkout, run `PYTHONPATH=src python3 -B -m aiusage.cli status` for cached JSON. Replace `status` with `poll` for scheduled collection or `refresh` for a manual update. To change the interpreter the app uses, set the top-level `python` field to its absolute path. The default is `/usr/bin/python3`.

## Start at login (optional)

Quit the app first. Run this once from the checkout for the default install location. The template uses a placeholder because launchd expects absolute paths.

```sh
job=com.aiusagebar.app
dest="$HOME/Library/LaunchAgents/$job.plist"
mkdir -p "$HOME/Library/LaunchAgents"
python3 - "$job" "$dest" <<'PY'
import os, pathlib, plistlib, sys
from xml.sax.saxutils import escape
os.umask(0o077)
template = pathlib.Path("launchd") / (sys.argv[1] + ".plist.example")
xml = template.read_text().replace("__HOME__", escape(str(pathlib.Path.home())))
with open(sys.argv[2], "xb") as stream:
    plistlib.dump(plistlib.loads(xml.encode()), stream)
PY
plutil -lint "$dest" && launchctl bootstrap "gui/$(id -u)" "$dest"
```

The app polls while open. For independent background collection, use `job=com.aiusagebar.poll` instead and repeat the block. The poll template uses system Python. The installer refuses to overwrite an existing job. Edit the template first if you use another interpreter or app location. To remove either job, set `job` to its label and run the following.

```sh
dest="$HOME/Library/LaunchAgents/$job.plist"
launchctl bootout "gui/$(id -u)" "$dest" && rm "$dest"
```

## Privacy and permissions

- No telemetry, embedded sign-ins, remote shell access or web server. The Python tracker reads configured local files or calls the two supported provider tools. Those tools can contact their services using existing sign-ins.
- The Claude reader parses the chosen JSON file in memory. The tracker saves only normalized usage, timing, reset data, failure flags and a source fingerprint in `usage.json`. It discards raw responses. Keep personal details and secrets out of account labels and config.
- The app's settings directory uses `0700` and its data files use `0600`. These permissions restrict other users. They do not encrypt files or block other apps running as you. macOS stores utility preferences in the app's defaults domain.
- Press play under **Clipboard** to opt in. Capture then runs in the background until paused, including after relaunch. History is session-only by default. Filtering skips concealed copies, common password managers and some secret patterns. It can miss sensitive text. Pause before copying anything confidential.
- To retain clipboard history on disk, quit and run `defaults write com.aiusagebar.app clipboardRetention -string day` or use `week`. The file is `clipboard/history.json` under the settings directory. Clear history before switching back to `session`. Old files can survive a mode change.
- Microphone metering requires consent. Changing power mode can prompt for administrator authorization. VPN and sound controls affect system settings when used.

## Run checks

```sh
bash tests/check.sh
```

The check runs serial Python tests, isolated Swift fixtures, plist and SVG validation, an ad-hoc signed build, a fresh-home tracker smoke test and source scans. Temporary builds are removed on exit. Set `AIUSAGE_PRIVACY_TERMS` to a file **outside** the checkout with one additional forbidden term per line for a private release check. Pattern matching cannot establish that every possible secret is absent.

## License

[MIT](LICENSE) © AIUsageBar Contributors. Provider names identify integrations. This independent project uses original illustrative icons.
