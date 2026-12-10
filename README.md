# AppLogs for Godot

[![CI](https://github.com/app-logs/godot-sdk/actions/workflows/ci.yml/badge.svg)](https://github.com/app-logs/godot-sdk/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Watch your Godot game's logs, warnings and errors in real time on [app-logs.com](https://app-logs.com): live tail, search, alerts, and one trace per play session.

- **Zero code to start.** Everything your game already prints (`print`, `printerr`, `push_warning`, `push_error`, script and shader errors with backtraces) is captured automatically.
- **Structured logging** with `AppLogs.info("Level started", {"level": "forest"})`.
- **Built for games.** Batched, rate limited, never blocks the main thread, and keeps logs on disk while the player is offline.
- **Pure GDScript.** No native modules. Works on desktop, mobile and web exports.
- **Godot 4.5 or newer** (it uses the engine's `Logger` API).

## Install

**From the Godot Asset Library:** search for "AppLogs" in the AssetLib tab.

**Manually:** copy `addons/applogs/` into your project's `addons/` folder.

Then enable it under **Project > Project Settings > Plugins**. This registers the `AppLogs` autoload and adds an `applogs/` section to your Project Settings.

## Configure

1. Create a project on [app-logs.com](https://app-logs.com) and choose **Godot**.
2. Open the project's **Setup** tab and copy your endpoint and API key.
3. Paste them in **Project Settings > applogs** (`applogs/endpoint`, `applogs/api_key`).

That's it. Run your game and your output shows up in the Logs tab.

Prefer code? Skip the settings and call `configure` once, as early as possible:

```gdscript
func _ready() -> void:
	AppLogs.configure({
		"api_key": "YOUR_API_KEY",
		"endpoint": "https://app-logs.com/api/projects/YOUR_PROJECT_ID/ingest-endpoint",
	})
```

You can also set the `APPLOGS_API_KEY` and `APPLOGS_ENDPOINT` environment variables (they win over Project Settings), which is handy for local development and CI.

> **About your API key.** A key shipped inside a game can be extracted by players. Use a dedicated key per game, never reuse a key from a server project, and revoke it from the dashboard if it leaks. Avoid committing real keys: use the environment variables above in development.

## Use

```gdscript
AppLogs.info("Player joined", {"player_id": 42})
AppLogs.warn("Low memory", {"free_mb": 120})
AppLogs.error("Save failed", {"path": "user://save.dat"})
AppLogs.debug("Spawned enemy")
AppLogs.fatal("Unrecoverable state")

# Context added to every following log
AppLogs.set_context({"build": "1.4.2", "platform": OS.get_name()})
AppLogs.add_context({"level": "forest"})

# Group logs under your own trace id (default: one id per launch)
AppLogs.set_trace_id("match-7f3a")

# Send right now (optional; logs are sent automatically every few seconds)
await AppLogs.flush()
```

Plain `print()` and `push_error()` calls are captured on their own:

| Godot call | AppLogs level |
|---|---|
| `print()` | `info` |
| `printerr()` | `error` |
| `push_warning()` | `warn` |
| `push_error()`, script and shader errors | `error` (with file, line and backtrace) |

Every log also carries the game name and version, Godot version, OS, GPU, build type (`editor`, `debug` or `release`) and a session id.

## Settings

| Setting | Default | |
|---|---|---|
| `applogs/api_key` | | Your project API key |
| `applogs/endpoint` | | Your project's ingest endpoint (Setup tab) |
| `applogs/min_level` | `info` | `debug`, `info`, `warn`, `error` or `fatal` |
| `applogs/capture_output` | `true` | Capture `print`, `push_error` and engine errors |
| `applogs/enable_in_editor` | `false` | Send logs when running from the editor |
| `applogs/batch_size` | `20` | Send as soon as this many logs are queued |
| `applogs/flush_interval` | `5.0` | Seconds between sends |
| `applogs/max_logs_per_second` | `50` | Burst protection for `print` inside `_process`. `0` disables it |
| `applogs/persist_offline` | `true` | Keep unsent logs in `user://` and retry on next launch |

More options (`max_retries`, `retry_delay`, `max_queue_size`) can be passed to `AppLogs.configure({...})`.

## Signals and status

```gdscript
AppLogs.error_occurred.connect(func(message, count): push_warning("AppLogs: %s" % message))
AppLogs.flushed.connect(func(count): pass)
print(AppLogs.get_status())  # { enabled, queued, sending, last_error, session_id }
```

The SDK never prints or pushes errors itself, so it cannot create logging loops.

## How it works

1. `POST {endpoint}` with your `x-api-key` returns the ingest URL (cached for an hour).
2. Logs are queued in memory and `POST`ed to that URL as a JSON array, the same protocol as the [JavaScript SDK](https://github.com/app-logs/javascript-sdk).
3. On failure it retries with exponential backoff (honoring `Retry-After`), then writes the batch to `user://applogs_queue.jsonl` and re-sends it later. Unsent logs are also saved when the game quits.

## Development

```bash
godot --headless --path . --import
godot --headless --path . -s test/run_tests.gd
```

The tests start a mock AppLogs server inside Godot, so they need no network.

## License

MIT
