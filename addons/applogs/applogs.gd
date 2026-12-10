extends Node
## AppLogs for Godot: send your game's logs to https://app-logs.com
##
## Registered as the `AppLogs` autoload by the plugin. Configure it in
## Project Settings (applogs/*), with environment variables
## (APPLOGS_API_KEY, APPLOGS_ENDPOINT) or from code with AppLogs.configure().
##
## Protocol (same as the JavaScript SDK):
##   1. POST {endpoint} with the x-api-key header -> {"success": true, "ingestUrl": "..."}
##   2. POST {ingestUrl} with a JSON array of log entries.

const VERSION := "0.2.0"
const SOURCE := "godot-sdk"
const MAX_MESSAGE_LENGTH := 10000
const MAX_BATCH := 100
const MAX_PERSISTED := 1000
const INGEST_URL_TTL_MSEC := 3600 * 1000
const QUEUE_FILE := "user://applogs_queue.jsonl"
const PENDING_FILE := "user://applogs_pending.jsonl"
const SESSION_FILE := "user://applogs_session.json"
const SESSION_WRITE_SEC := 10.0
const MAX_CRUMB_MESSAGE := 200
const KEEPALIVE_MAX_BYTES := 60000
const LEVEL_RANK := {"debug": 0, "info": 1, "warn": 2, "error": 3, "fatal": 4}
const NON_RETRYABLE := [400, 401, 403, 404]

const CaptureLogger := preload("res://addons/applogs/capture_logger.gd")

## Emitted when a batch was delivered.
signal flushed(count: int)
## Emitted when a batch could not be delivered (after all retries), or when the
## SDK is misconfigured (batch_size is 0).
signal error_occurred(message: String, batch_size: int)
signal _send_finished

var api_key := ""
var endpoint := ""
var min_level := "info"
var capture_output := true
var enable_in_editor := false
var batch_size := 20
var flush_interval := 5.0
var max_retries := 3
var retry_delay := 1.0
var max_queue_size := 2000
var max_logs_per_second := 50
var persist_offline := true
var request_timeout := 15.0
## Sent as the x-app-id header. Native builds have no browser Origin, so a key
## restricted to app ids (API Keys tab) matches on this, e.g. your bundle id.
var app_id := ""
## Release identification, sent as first-class metadata (release, build, commit).
## `release` falls back to application/config/version.
var release := ""
var build: Variant = ""
var commit := ""
## Keep the last N log calls (all levels, print() included) in memory and attach
## them to every log at warn or above as metadata.breadcrumbs. 0 disables.
var breadcrumbs := 20
## Called when an error or fatal log is created: func() -> Dictionary. The result
## is merged into the log's context under "live". Called on the main thread when
## possible, otherwise the value cached from the last main-thread call is used.
var context_provider := Callable()
## func(entry: Dictionary) -> Variant. Return the entry (modified or not) to send
## it, or null to drop it. Runs on whichever thread created the log.
var before_send := Callable()
## Send error and fatal logs straight away and keep the queue on disk.
var flush_on_error := false
## Identical logs (level, message, top stack frame) within this many seconds are
## sent once with metadata.log_metadata.repeat_count. 0 disables.
var dedupe_window := 10.0
## Stop sending after this many logs in one run. 0 = unlimited.
var max_logs_per_session := 0
## On start, report "Previous run ended abnormally" if the last run never closed.
var report_previous_crash := true
## Web export: forward window errors and failed asset loads.
var capture_web_errors := true

var enabled := false
var last_error := ""

var _mutex := Mutex.new()
var _queue: Array[Dictionary] = []
var _context := {}
var _trace_id := ""
var _session_id := ""
var _environment := "release"
var _base_meta := {}
var _tokens := 0.0
var _tokens_at := 0
var _dropped := 0
var _overflow := 0

var _logger: Logger
var _http: HTTPRequest
var _timer := 0.0
var _sending := false
var _ingest_url := ""
var _ingest_url_at := 0
var _retry_at := 0
var _failures := 0
var _persisted_pending := false
var _user := {}
var _crumbs: Array[Dictionary] = []
var _live_cache := {}
var _in_hook := false
var _recent := {}
var _session_count := 0
var _cap_notified := false
var _device := {}
var _session_timer := 0.0
var _web_timer := 0.0
var _web_ready := false
var _pagehide_cb: Variant = null


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_load_settings()
	if api_key != "" and endpoint != "":
		start()


## Apply options from a Dictionary and start. Keys match the property names:
## api_key, endpoint, min_level, capture_output, enable_in_editor, batch_size,
## flush_interval, max_retries, retry_delay, max_queue_size, max_logs_per_second,
## persist_offline, app_id, release, build, commit, breadcrumbs, context_provider,
## before_send, flush_on_error, dedupe_window, max_logs_per_session,
## report_previous_crash, capture_web_errors.
func configure(options: Dictionary) -> void:
	for key in options:
		if key in self and key != "enabled":
			set(key, options[key])
	start()


func start() -> void:
	if enabled:
		stop()
	if api_key == "" or endpoint == "":
		last_error = "AppLogs: api_key and endpoint are required"
		error_occurred.emit(last_error, 0)
		return
	if OS.has_feature("editor") and not enable_in_editor:
		return
	if not LEVEL_RANK.has(min_level):
		min_level = "info"
	_session_id = Crypto.new().generate_random_bytes(8).hex_encode()
	_environment = "editor" if OS.has_feature("editor") else ("debug" if OS.is_debug_build() else "release")
	if release == "":
		release = str(ProjectSettings.get_setting("application/config/version", ""))
	_base_meta = _build_base_meta()
	_device = _build_device()
	_recent.clear()
	_crumbs.clear()
	_session_count = 0
	_cap_notified = false
	_tokens = float(max_logs_per_second)
	_tokens_at = Time.get_ticks_msec()
	if _http == null:
		_http = HTTPRequest.new()
		_http.timeout = request_timeout
		add_child(_http)
	enabled = true
	if capture_output and _logger == null:
		_logger = CaptureLogger.new()
		_logger.sink = _capture
		OS.add_logger(_logger)
	if report_previous_crash:
		_report_previous_session()
	_write_session("running")
	_setup_web()
	_load_persisted()


## Stop capturing and sending. Pending logs are saved to disk (if persist_offline).
func stop() -> void:
	if enabled:
		_write_session("closed")
	enabled = false
	if _logger != null:
		OS.remove_logger(_logger)
		_logger = null
	_save_queue_to_disk()


# ---------------------------------------------------------------- public API

func debug(message: String, context: Dictionary = {}) -> void:
	log_message("debug", message, context)


func info(message: String, context: Dictionary = {}) -> void:
	log_message("info", message, context)


func warn(message: String, context: Dictionary = {}) -> void:
	log_message("warn", message, context)


func error(message: String, context: Dictionary = {}) -> void:
	log_message("error", message, context)


func fatal(message: String, context: Dictionary = {}) -> void:
	log_message("fatal", message, context)


func log_message(level: String, message: String, context: Dictionary = {}) -> void:
	_enqueue(level, message, context, {})


## Record a breadcrumb: something that happened, kept in memory and attached to
## the next warn/error/fatal logs. Nothing is sent on its own.
func breadcrumb(message: String, data: Dictionary = {}) -> void:
	_record_crumb("crumb", message, _safe(data) as Dictionary)


## Who is playing. Use an opaque id, never a name or e-mail.
## Sent as metadata.user on every log: AppLogs.set_user({"id": "p_123"}).
func set_user(user: Dictionary) -> void:
	_mutex.lock()
	_user = _safe(user) as Dictionary
	_mutex.unlock()


func clear_user() -> void:
	set_user({})


## Global context sent with every log (e.g. player id, level name, build number).
func set_context(context: Dictionary) -> void:
	_mutex.lock()
	_context = _safe(context) as Dictionary
	_mutex.unlock()


func add_context(context: Dictionary) -> void:
	_mutex.lock()
	_context.merge(_safe(context) as Dictionary, true)
	_mutex.unlock()


func remove_context(keys: Array) -> void:
	_mutex.lock()
	for k in keys:
		_context.erase(str(k))
	_mutex.unlock()


func clear_context() -> void:
	set_context({})


func get_context() -> Dictionary:
	_mutex.lock()
	var c := _context.duplicate(true)
	_mutex.unlock()
	return c


## Group logs under a custom trace id (defaults to a per-launch session id).
func set_trace_id(trace_id: String) -> void:
	_trace_id = trace_id.substr(0, 255)


func get_session_id() -> String:
	return _session_id


func get_status() -> Dictionary:
	_mutex.lock()
	var queued := _queue.size()
	_mutex.unlock()
	return {"enabled": enabled, "queued": queued, "sending": _sending, "last_error": last_error, "session_id": _session_id}


## Send queued logs now. Awaitable: `await AppLogs.flush()` returns once the
## queued logs were delivered or the attempt failed (a send already in flight is
## waited for first).
func flush() -> void:
	if not enabled:
		return
	while _sending:
		await _send_finished
	if not enabled:
		return
	var batch := _take_batch()
	if batch.is_empty():
		return
	_sending = true
	_timer = 0.0
	var result := await _deliver(batch)
	_sending = false
	if result.ok:
		_failures = 0
		last_error = ""
		_clear_pending_if_idle()
		flushed.emit(batch.size())
		if _persisted_pending:
			_load_persisted()
	else:
		_failures += 1
		last_error = result.error
		_retry_at = Time.get_ticks_msec() + int(min(60000.0, 5000.0 * pow(2.0, _failures - 1)))
		_persist_batch(batch)
		error_occurred.emit(result.error, batch.size())
	_send_finished.emit()


# ------------------------------------------------------------------ internals

func _load_settings() -> void:
	api_key = _setting("applogs/api_key", api_key)
	endpoint = _setting("applogs/endpoint", endpoint)
	min_level = _setting("applogs/min_level", min_level)
	capture_output = _setting("applogs/capture_output", capture_output)
	enable_in_editor = _setting("applogs/enable_in_editor", enable_in_editor)
	batch_size = _setting("applogs/batch_size", batch_size)
	flush_interval = _setting("applogs/flush_interval", flush_interval)
	max_logs_per_second = _setting("applogs/max_logs_per_second", max_logs_per_second)
	persist_offline = _setting("applogs/persist_offline", persist_offline)
	app_id = _setting("applogs/app_id", app_id)
	release = _setting("applogs/release", release)
	build = _setting("applogs/build", build)
	commit = _setting("applogs/commit", commit)
	breadcrumbs = _setting("applogs/breadcrumbs", breadcrumbs)
	flush_on_error = _setting("applogs/flush_on_error", flush_on_error)
	dedupe_window = _setting("applogs/dedupe_window", dedupe_window)
	max_logs_per_session = _setting("applogs/max_logs_per_session", max_logs_per_session)
	report_previous_crash = _setting("applogs/report_previous_crash", report_previous_crash)
	capture_web_errors = _setting("applogs/capture_web_errors", capture_web_errors)
	if OS.get_environment("APPLOGS_RELEASE") != "":
		release = OS.get_environment("APPLOGS_RELEASE")
	if OS.get_environment("APPLOGS_ENABLE_IN_EDITOR") in ["1", "true"]:
		enable_in_editor = true
	if OS.get_environment("APPLOGS_API_KEY") != "":
		api_key = OS.get_environment("APPLOGS_API_KEY")
	if OS.get_environment("APPLOGS_ENDPOINT") != "":
		endpoint = OS.get_environment("APPLOGS_ENDPOINT")


func _setting(name: String, fallback: Variant) -> Variant:
	return ProjectSettings.get_setting(name, fallback)


func _process(delta: float) -> void:
	if not enabled:
		return
	# Main thread: refresh the live context so logs created on other threads see
	# values that are at most a second old, and keep the session marker fresh.
	_session_timer += delta
	_web_timer += delta
	if context_provider.is_valid() and _web_timer >= 1.0:
		_collect_live()
	if _session_timer >= SESSION_WRITE_SEC:
		_session_timer = 0.0
		_write_session("running")
	if _web_timer >= 1.0:
		_web_timer = 0.0
		_drain_web_errors()
	if _sending:
		return
	_timer += delta
	if Time.get_ticks_msec() < _retry_at:
		return
	_mutex.lock()
	var queued := _queue.size()
	_mutex.unlock()
	if queued > 0 and (_timer >= flush_interval or queued >= batch_size):
		flush()


func _exit_tree() -> void:
	stop()


func _notification(what: int) -> void:
	# Mobile: the OS may kill the app while it is in the background.
	if not enabled:
		return
	if what == NOTIFICATION_APPLICATION_PAUSED:
		_write_session("background")
		_save_queue_to_disk()
	elif what == NOTIFICATION_APPLICATION_RESUMED:
		_write_session("running")
	elif what == NOTIFICATION_WM_CLOSE_REQUEST:
		_write_session("closed")
		_save_queue_to_disk()


## Called by the capture logger. Godot may call this from ANY thread (the thread
## that logged), so everything it touches is guarded by `_mutex`.
func _capture(level: String, message: String, details: Dictionary) -> void:
	_enqueue(level, message.strip_edges(false, true), {}, details)


func _enqueue(level: String, message: String, local_context: Dictionary, details: Dictionary) -> void:
	if not enabled or message == "" or _in_hook:
		return
	if not LEVEL_RANK.has(level):
		level = "info"
	if message.length() > MAX_MESSAGE_LENGTH:
		message = message.substr(0, MAX_MESSAGE_LENGTH - 1) + "…"
	var rank: int = LEVEL_RANK[level]
	var local: Dictionary = _safe(local_context)
	var extra: Dictionary = _safe(details)
	# Breadcrumbs come from before this log, and from every level, so they exist
	# even when min_level drops the log that would have been the breadcrumb.
	var crumbs: Array = _crumb_snapshot() if rank >= LEVEL_RANK["warn"] else []
	_record_crumb(level, message, local)
	if rank < LEVEL_RANK[min_level]:
		return
	var live := _collect_live() if rank >= LEVEL_RANK["error"] else {}
	var timestamp := _now_iso()
	var key := _dedupe_key(level, message, extra)

	_mutex.lock()
	if dedupe_window > 0.0 and _absorb_repeat(key, timestamp):
		_mutex.unlock()
		return
	if max_logs_per_session > 0 and _session_count >= max_logs_per_session:
		if not _cap_notified:
			_cap_notified = true
			_queue.append(_entry("warn", "AppLogs: session log cap reached (%d), further logs are dropped" % max_logs_per_session, timestamp, {}, _base_meta.duplicate(true), {}))
		_mutex.unlock()
		return
	if max_logs_per_second > 0:
		var now := Time.get_ticks_msec()
		_tokens = minf(float(max_logs_per_second), _tokens + float(now - _tokens_at) / 1000.0 * max_logs_per_second)
		_tokens_at = now
		if _tokens < 1.0:
			_dropped += 1
			_mutex.unlock()
			return
		_tokens -= 1.0
	_session_count += 1
	var ctx := _context.duplicate(true)
	ctx.merge(local, true)
	if not live.is_empty():
		ctx["live"] = live
	var meta := _base_meta.duplicate(true)
	meta.merge(extra, true)
	var top := _top_level_meta(rank, crumbs)
	_mutex.unlock()

	var entry := _entry(level, message, timestamp, ctx, meta, top)
	if before_send.is_valid():
		_in_hook = true
		var result: Variant = before_send.call(entry)
		_in_hook = false
		if typeof(result) != TYPE_DICTIONARY:
			return
		entry = _safe(result) as Dictionary

	_mutex.lock()
	_queue.append(entry)
	if dedupe_window > 0.0:
		_recent[key] = {"entry": entry, "count": 1, "at": Time.get_ticks_msec(), "sent": false}
	while _queue.size() > max_queue_size:
		_queue.pop_front()
		_overflow += 1
	_mutex.unlock()
	if flush_on_error and rank >= LEVEL_RANK["error"]:
		call_deferred("_flush_on_error")


func _entry(level: String, message: String, timestamp: String, ctx: Dictionary, meta: Dictionary, top: Dictionary = {}) -> Dictionary:
	var metadata := {
		"context": ctx,
		"sdk": {"version": VERSION, "environment": _environment},
		"log_metadata": meta,
	}
	metadata.merge(top, true)
	return {
		"level": level,
		"message": message,
		"timestamp": timestamp,
		"source": SOURCE,
		"traceId": _trace_id if _trace_id != "" else _session_id,
		"metadata": metadata,
	}


## Release, user, breadcrumbs and (for warn and above) device: first-class fields
## the dashboard filters and groups on. Call with `_mutex` held.
func _top_level_meta(rank: int, crumbs: Array) -> Dictionary:
	var top := {}
	if release != "":
		top["release"] = release
	if str(build) != "":
		top["build"] = _safe(build)
	if commit != "":
		top["commit"] = commit
	if not _user.is_empty():
		top["user"] = _user.duplicate(true)
	if not crumbs.is_empty():
		top["breadcrumbs"] = crumbs
	if rank >= LEVEL_RANK["warn"] and not _device.is_empty():
		top["device"] = _device
	return top


func _flush_on_error() -> void:
	_write_pending_snapshot()
	if enabled and not _sending and Time.get_ticks_msec() >= _retry_at:
		flush()


# --------------------------------------------------------------- breadcrumbs

func _record_crumb(level: String, message: String, data: Dictionary) -> void:
	if breadcrumbs <= 0:
		return
	var crumb := {"t": _now_iso(), "level": level, "message": message.substr(0, MAX_CRUMB_MESSAGE)}
	if not data.is_empty():
		crumb["data"] = data
	_mutex.lock()
	_crumbs.append(crumb)
	while _crumbs.size() > breadcrumbs:
		_crumbs.pop_front()
	_mutex.unlock()


func _crumb_snapshot() -> Array:
	if breadcrumbs <= 0:
		return []
	_mutex.lock()
	var out := _crumbs.duplicate(true)
	_mutex.unlock()
	return out


# ------------------------------------------------------------- live context

func _collect_live() -> Dictionary:
	if not context_provider.is_valid():
		return {}
	if OS.get_thread_caller_id() == OS.get_main_thread_id() and not _in_hook:
		_in_hook = true
		var value: Variant = context_provider.call()
		_in_hook = false
		var fresh: Dictionary = (_safe(value) as Dictionary) if typeof(value) == TYPE_DICTIONARY else {}
		_mutex.lock()
		_live_cache = fresh
		_mutex.unlock()
		return fresh
	_mutex.lock()
	var cached := _live_cache.duplicate(true)
	_mutex.unlock()
	return cached


# -------------------------------------------------------------- repeat logs

func _dedupe_key(level: String, message: String, details: Dictionary) -> String:
	var frame := ""
	var frames: Variant = details.get("frames", null)
	if typeof(frames) == TYPE_ARRAY and not (frames as Array).is_empty() and typeof(frames[0]) == TYPE_DICTIONARY:
		frame = "%s@%s" % [frames[0].get("function", ""), frames[0].get("file", "")]
	elif details.has("function"):
		frame = "%s@%s:%s" % [details.get("function", ""), details.get("file", ""), details.get("line", "")]
	return "%s|%s|%s" % [level, message.substr(0, 300), frame]


## True when this log repeats one sent or queued within the window: it is counted
## on that entry instead of being sent again. Call with `_mutex` held.
func _absorb_repeat(key: String, timestamp: String) -> bool:
	var now := Time.get_ticks_msec()
	if _recent.size() > 200:
		for k in _recent.keys():
			if now - int(_recent[k].at) >= int(dedupe_window * 1000.0):
				_recent.erase(k)
	var rec: Variant = _recent.get(key, null)
	if rec == null or now - int(rec.at) >= int(dedupe_window * 1000.0):
		return false
	rec.count += 1
	if not rec.sent:
		rec.entry.metadata.log_metadata["repeat_count"] = rec.count
		return true
	# The first occurrence already left: report the repeats as a fresh entry so
	# a log that keeps looping still shows its count once per window.
	var follow: Dictionary = (rec.entry as Dictionary).duplicate(true)
	follow["timestamp"] = timestamp
	follow.metadata.log_metadata["repeat_count"] = 1
	_queue.append(follow)
	_recent[key] = {"entry": follow, "count": 1, "at": now, "sent": false}
	return true


func _take_batch() -> Array[Dictionary]:
	_mutex.lock()
	if _dropped > 0 or _overflow > 0:
		var parts: Array[String] = []
		if _dropped > 0:
			parts.append("%d dropped by the rate limit (%d/s)" % [_dropped, max_logs_per_second])
		if _overflow > 0:
			parts.append("%d dropped because the queue was full" % _overflow)
		_queue.append(_entry("warn", "AppLogs: " + ", ".join(parts), _now_iso(), {}, _base_meta.duplicate(true), {}))
		_dropped = 0
		_overflow = 0
	var n := mini(_queue.size(), MAX_BATCH)
	var batch: Array[Dictionary] = []
	batch.assign(_queue.slice(0, n))
	_queue = _queue.slice(n)
	for k in _recent:
		for e in batch:
			if is_same(_recent[k].entry, e):
				_recent[k].sent = true
				break
	_mutex.unlock()
	return batch


func _deliver(batch: Array[Dictionary]) -> Dictionary:
	var body := JSON.stringify(batch)
	var last := {"ok": false, "code": 0, "error": "unknown error"}
	for attempt in range(1, max_retries + 1):
		var url := await _resolve_ingest_url()
		if url != "":
			last = await _request(url, body)
			if last.ok:
				return last
		else:
			last = {"ok": false, "code": _last_resolve_code, "error": _last_resolve_error}
		if last.code in NON_RETRYABLE:
			_ingest_url = ""
			return last
		if attempt < max_retries:
			var wait := retry_delay * pow(2.0, attempt - 1)
			if last.code == 429 and last.get("retry_after", 0.0) > 0.0:
				wait = last.retry_after
			await get_tree().create_timer(wait).timeout
	return last


var _last_resolve_code := 0
var _last_resolve_error := ""


func _resolve_ingest_url() -> String:
	if _ingest_url != "" and Time.get_ticks_msec() - _ingest_url_at < INGEST_URL_TTL_MSEC:
		return _ingest_url
	var res := await _request(endpoint, "")
	if not res.ok:
		_last_resolve_code = res.code
		_last_resolve_error = "could not resolve ingest url: " + res.error
		return ""
	var data: Variant = JSON.parse_string(res.body)
	if typeof(data) != TYPE_DICTIONARY or not data.get("success", false) or str(data.get("ingestUrl", "")) == "":
		_last_resolve_code = 400
		_last_resolve_error = "invalid endpoint response (missing ingestUrl)"
		return ""
	_ingest_url = str(data.ingestUrl)
	_ingest_url_at = Time.get_ticks_msec()
	return _ingest_url


func _request(url: String, body: String) -> Dictionary:
	var headers := PackedStringArray(["Content-Type: application/json", "x-api-key: " + api_key])
	if app_id != "":
		headers.append("x-app-id: " + app_id)
	if not OS.has_feature("web"):
		headers.append("User-Agent: app-logs.com Godot SDK/" + VERSION)
	var err := _http.request(url, headers, HTTPClient.METHOD_POST, body)
	if err != OK:
		return {"ok": false, "code": 0, "error": "request failed to start (%s)" % error_string(err)}
	var out: Array = await _http.request_completed
	var code: int = out[1]
	var ok: bool = out[0] == HTTPRequest.RESULT_SUCCESS and code >= 200 and code < 300
	var text: String = (out[3] as PackedByteArray).get_string_from_utf8()
	var retry_after := 0.0
	for h in (out[2] as PackedStringArray):
		if h.to_lower().begins_with("retry-after:"):
			retry_after = h.get_slice(":", 1).strip_edges().to_float()
	var message := "HTTP %d" % code if out[0] == HTTPRequest.RESULT_SUCCESS else "network error (result %d)" % out[0]
	return {"ok": ok, "code": code, "body": text, "error": message, "retry_after": retry_after}


# ----------------------------------------------------------- offline storage

func _persist_batch(batch: Array[Dictionary]) -> void:
	if not persist_offline or batch.is_empty():
		return
	var existing := _read_persisted()
	existing.append_array(batch)
	if existing.size() > MAX_PERSISTED:
		existing = existing.slice(existing.size() - MAX_PERSISTED)
	_write_persisted(existing)
	_persisted_pending = true


func _save_queue_to_disk() -> void:
	if not persist_offline:
		return
	_mutex.lock()
	var pending := _queue.duplicate()
	_queue.clear()
	_mutex.unlock()
	if pending.is_empty():
		return
	var typed: Array[Dictionary] = []
	typed.assign(pending)
	_persist_batch(typed)


func _load_persisted() -> void:
	_persisted_pending = false
	var stored := _read_persisted()
	# Errors snapshotted by flush_on_error that never got sent (the app died first).
	stored.append_array(_read_persisted(PENDING_FILE))
	if stored.is_empty():
		return
	DirAccess.remove_absolute(ProjectSettings.globalize_path(QUEUE_FILE))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(PENDING_FILE))
	_mutex.lock()
	stored.append_array(_queue)
	_queue.clear()
	_queue.assign(stored.slice(maxi(0, stored.size() - max_queue_size)))
	_mutex.unlock()


func _read_persisted(path: String = QUEUE_FILE) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	if not FileAccess.file_exists(path):
		return out
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return out
	while not f.eof_reached():
		var line := f.get_line()
		if line == "":
			continue
		var parsed: Variant = JSON.parse_string(line)
		if typeof(parsed) == TYPE_DICTIONARY:
			out.append(parsed)
	return out


func _write_persisted(entries: Array[Dictionary], path: String = QUEUE_FILE) -> void:
	var f := FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		return
	for e in entries:
		f.store_line(JSON.stringify(e))


## Keep the whole queue on disk while an error waits to be sent.
func _write_pending_snapshot() -> void:
	if not persist_offline or not enabled:
		return
	_mutex.lock()
	var snapshot: Array[Dictionary] = []
	snapshot.assign(_queue.duplicate())
	_mutex.unlock()
	if not snapshot.is_empty():
		_write_persisted(snapshot, PENDING_FILE)


func _clear_pending_if_idle() -> void:
	_mutex.lock()
	var idle := _queue.is_empty()
	_mutex.unlock()
	if idle and FileAccess.file_exists(PENDING_FILE):
		DirAccess.remove_absolute(ProjectSettings.globalize_path(PENDING_FILE))


# ------------------------------------------------------------ crash detection

## The marker records whether the last run ended cleanly: running (killed or
## crashed), background (probably killed by the OS) or closed.
func _write_session(state: String) -> void:
	if not report_previous_crash:
		return
	var f := FileAccess.open(SESSION_FILE, FileAccess.WRITE)
	if f == null:
		return
	f.store_string(JSON.stringify({
		"session_id": _session_id,
		"state": state,
		"updated_at": _now_iso(),
		"started_at": _base_meta.get("started_at", ""),
		"release": release,
		"context": get_context(),
		"breadcrumbs": _crumb_snapshot(),
	}))


func _report_previous_session() -> void:
	if not FileAccess.file_exists(SESSION_FILE):
		return
	var parsed: Variant = JSON.parse_string(FileAccess.get_file_as_string(SESSION_FILE))
	if typeof(parsed) != TYPE_DICTIONARY:
		return
	var state := str(parsed.get("state", ""))
	var previous_id := str(parsed.get("session_id", ""))
	if state == "" or state == "closed" or previous_id == "" or previous_id == _session_id:
		return
	var in_background := state == "background"
	var message := "Previous run ended in the background (likely killed by the OS)" if in_background else "Previous run ended abnormally"
	var ctx: Dictionary = parsed.get("context", {})
	var top := {"previous_session": {
		"session_id": previous_id,
		"state": state,
		"started_at": parsed.get("started_at", ""),
		"last_seen": parsed.get("updated_at", ""),
	}}
	if str(parsed.get("release", "")) != "":
		top["release"] = parsed.release
	var crumbs: Variant = parsed.get("breadcrumbs", [])
	if typeof(crumbs) == TYPE_ARRAY and not (crumbs as Array).is_empty():
		top["breadcrumbs"] = crumbs
	var meta := _base_meta.duplicate(true)
	meta["abnormal_exit"] = true
	var entry := _entry("warn" if in_background else "error", message, str(parsed.get("updated_at", _now_iso())), ctx, meta, top)
	entry["traceId"] = previous_id  # lines up with the dead session's own logs
	_mutex.lock()
	_queue.append(entry)
	_mutex.unlock()


# ----------------------------------------------------------------------- web

func _setup_web() -> void:
	if not OS.has_feature("web") or _web_ready:
		return
	_web_ready = true
	if capture_web_errors:
		JavaScriptBridge.eval("""
			window.__applogsErrors = window.__applogsErrors || [];
			if (!window.__applogsHooked) {
				window.__applogsHooked = true;
				var push = function (o) { var a = window.__applogsErrors; a.push(o); if (a.length > 20) a.shift(); };
				window.addEventListener('error', function (e) {
					var t = e.target;
					if (t && t !== window && (t.src || t.href)) {
						push({message: 'Failed to load ' + (t.src || t.href), kind: 'resource'});
					} else {
						push({message: String(e.message || 'Script error'), kind: 'js', source: String(e.filename || ''), line: e.lineno || 0, col: e.colno || 0, stack: (e.error && e.error.stack) ? String(e.error.stack) : ''});
					}
				}, true);
				window.addEventListener('unhandledrejection', function (e) {
					var r = e.reason;
					push({message: 'Unhandled promise rejection: ' + String((r && r.message) || r), kind: 'promise', stack: (r && r.stack) ? String(r.stack) : ''});
				});
			}
		""", true)
	_pagehide_cb = JavaScriptBridge.create_callback(_on_pagehide)
	JavaScriptBridge.get_interface("window").addEventListener("pagehide", _pagehide_cb)


func _drain_web_errors() -> void:
	if not _web_ready or not capture_web_errors:
		return
	var raw: Variant = JavaScriptBridge.eval("(function(){var a=window.__applogsErrors||[];window.__applogsErrors=[];return JSON.stringify(a);})()", true)
	var list: Variant = JSON.parse_string(str(raw))
	if typeof(list) != TYPE_ARRAY:
		return
	for item in list:
		if typeof(item) != TYPE_DICTIONARY:
			continue
		var details := {"kind": "web", "web_kind": item.get("kind", "js")}
		for field in ["source", "line", "col", "stack"]:
			if item.has(field) and str(item[field]) != "":
				details[field] = item[field]
		_enqueue("error", "Web: " + str(item.get("message", "error")), {}, details)


## The tab is closing: the engine cannot finish an HTTPRequest now, but a fetch
## with keepalive survives the page, so deliver what fits right away and keep
## the rest on disk for the next visit.
func _on_pagehide(_args: Array) -> void:
	if not enabled:
		return
	_write_session("closed")
	if _ingest_url == "":
		_save_queue_to_disk()
		return
	_mutex.lock()
	var batch: Array = []
	var size := 2
	while not _queue.is_empty() and batch.size() < MAX_BATCH:
		var bytes := JSON.stringify(_queue[0]).to_utf8_buffer().size() + 1
		if size + bytes > KEEPALIVE_MAX_BYTES:
			break
		size += bytes
		batch.append(_queue.pop_front())
	_mutex.unlock()
	if not batch.is_empty():
		JavaScriptBridge.eval("fetch(%s,{method:'POST',keepalive:true,headers:{'Content-Type':'application/json','x-api-key':%s},body:%s}).catch(function(){})" % [
			JSON.stringify(_ingest_url), JSON.stringify(api_key), JSON.stringify(JSON.stringify(batch))], true)
	_save_queue_to_disk()


# ------------------------------------------------------------------- helpers

func _build_base_meta() -> Dictionary:
	var meta := {
		"platform": "godot",
		"engine_version": Engine.get_version_info().get("string", ""),
		"os": OS.get_name(),
		"build": _environment,
		"game": str(ProjectSettings.get_setting("application/config/name", "")),
		"game_version": str(ProjectSettings.get_setting("application/config/version", "")),
		"session_id": _session_id,
	}
	var gpu := RenderingServer.get_video_adapter_name()
	if gpu != "":
		meta["gpu"] = gpu
	meta["started_at"] = _now_iso()
	if OS.has_feature("web"):
		# The browser does not let us set User-Agent, so report it here.
		meta["user_agent"] = str(JavaScriptBridge.eval("navigator.userAgent", true))
	return meta


## Hardware and OS facts, attached to warn and above only to keep info logs small.
func _build_device() -> Dictionary:
	var device := {
		"model": OS.get_model_name(),
		"os_version": OS.get_version(),
		"locale": OS.get_locale(),
		"arch": Engine.get_architecture_name(),
		"renderer": RenderingServer.get_current_rendering_method(),
	}
	var ram: Variant = OS.get_memory_info().get("physical", -1)
	if typeof(ram) == TYPE_INT and ram > 0:
		device["ram_mb"] = ram / 1048576
	var screen := DisplayServer.screen_get_size()
	if screen.x > 0:
		device["screen"] = "%dx%d" % [screen.x, screen.y]
		device["dpi"] = DisplayServer.screen_get_dpi()
	return device


func _now_iso() -> String:
	var t := Time.get_unix_time_from_system()
	var secs := int(t)
	return "%s.%03dZ" % [Time.get_datetime_string_from_unix_time(secs), int((t - secs) * 1000.0)]


## Convert any Variant tree into something JSON can carry.
func _safe(value: Variant, depth := 0) -> Variant:
	match typeof(value):
		TYPE_NIL, TYPE_BOOL, TYPE_INT, TYPE_STRING:
			return value
		TYPE_FLOAT:
			return value if is_finite(value) else str(value)
		TYPE_DICTIONARY:
			var out := {}
			if depth > 6:
				return out
			for k in value:
				out[str(k)] = _safe(value[k], depth + 1)
			return out
		TYPE_ARRAY:
			var arr := []
			if depth > 6:
				return arr
			for v in value:
				arr.append(_safe(v, depth + 1))
			return arr
		_:
			return str(value)
