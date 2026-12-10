# Changelog

## 0.2.0

Everything below is additive; existing setups keep working. Ingest protocol: no change (`fatal` is now accepted by the ingester; see its changelog).

- **Breadcrumbs.** `AppLogs.breadcrumb(message, data)` and `applogs/breadcrumbs` (default 20). The last log calls of every level, `print()` included and below `min_level`, are kept in memory and attached to every warn/error/fatal log as `metadata.breadcrumbs`. Nothing extra is sent.
- **Live context.** `context_provider: Callable` is called when an error or fatal log is created (on the main thread when possible, otherwise the value from the last main-thread call, refreshed every second) and merged into `context.live`.
- **Crash detection.** `applogs/report_previous_crash` (default on). A marker file records running / background / closed plus the last context and breadcrumbs; the next launch reports "Previous run ended abnormally" with the dead session id as `traceId`.
- **Repeats.** `dedupe_window` (default 10 s): identical logs are sent once with `log_metadata.repeat_count`. `max_logs_per_session` caps a run.
- **Release.** `release`, `build`, `commit` as first-class metadata (`release` falls back to `application/config/version`; `APPLOGS_RELEASE` env var). `AppLogs.set_user({"id": ...})` sends `metadata.user`.
- **Structured errors.** Engine errors carry `frames` (`[{function, file, line}]`), `error_type`, `rationale` and `code` separately.
- **Device block** (model, OS version, locale, RAM, screen, DPI, renderer, architecture) on warn and above.
- **`before_send(entry) -> Dictionary | null`**, **`flush_on_error`** (send errors straight away and keep the queue on disk), and `await AppLogs.flush()` now waits for in-flight sends.
- `error_occurred` is also emitted when the key or endpoint is missing.
- **Web.** Window errors, failed asset loads and unhandled rejections are forwarded (`capture_web_errors`); on `pagehide` queued logs are delivered with `fetch(keepalive)`; the browser user agent is reported.
- `app_id` (`applogs/app_id`): sent as `x-app-id` so an API key can be restricted to your bundle id (native builds have no browser Origin).
- `APPLOGS_ENABLE_IN_EDITOR=1` turns the SDK on for headless runs through the editor binary.

## 0.1.0

- First release.
- Captures `print`, `printerr`, `push_warning`, `push_error`, script and shader errors (with script backtraces) via Godot's `Logger` API.
- Explicit API: `AppLogs.debug/info/warn/error/fatal(message, context)`.
- Global context, trace ids (defaults to a per-launch session id) and automatic game/engine/OS/GPU metadata.
- Batching, retries with exponential backoff, `Retry-After` support, rate limiting and an offline disk queue.
