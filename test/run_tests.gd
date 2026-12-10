extends SceneTree
## Headless tests. Run with:
##   godot --headless --path . -s test/run_tests.gd
## Spins up a mock AppLogs server (endpoint + ingester) inside the test.

const AppLogsScript := preload("res://addons/applogs/applogs.gd")
const PORT := 18734

var server := TCPServer.new()
var conns: Array = []          # {peer, buf}
var requests: Array = []       # {path, headers, body}
var mode := "ok"               # ok | fail
var failures := 0
var applogs: Node


func _initialize() -> void:
	if server.listen(PORT, "127.0.0.1") != OK:
		print("FAIL: cannot listen on %d" % PORT)
		quit(1)
		return
	_run()


func _process(_delta: float) -> bool:
	while server.is_connection_available():
		conns.append({"peer": server.take_connection(), "buf": PackedByteArray()})
	for c in conns.duplicate():
		var peer: StreamPeerTCP = c.peer
		peer.poll()
		if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
			conns.erase(c)
			continue
		var avail := peer.get_available_bytes()
		if avail > 0:
			c.buf.append_array(peer.get_data(avail)[1])
		_try_respond(c)
	return false


func _try_respond(c: Dictionary) -> void:
	var text: String = (c.buf as PackedByteArray).get_string_from_utf8()
	var split := text.find("\r\n\r\n")
	if split < 0:
		return
	var head := text.substr(0, split)
	var lines := head.split("\r\n")
	var headers := {}
	for l in lines.slice(1):
		headers[l.get_slice(":", 0).to_lower()] = l.get_slice(":", 1).strip_edges()
	var length := int(headers.get("content-length", "0"))
	var body_bytes: PackedByteArray = (c.buf as PackedByteArray).slice(split + 4)
	if body_bytes.size() < length:
		return
	var path := lines[0].split(" ")[1]
	requests.append({"path": path, "headers": headers, "body": body_bytes.get_string_from_utf8()})
	var status := "200 OK"
	var payload := "{}"
	if mode == "fail":
		status = "500 Internal Server Error"
	elif path == "/endpoint":
		payload = JSON.stringify({"success": true, "ingestUrl": "http://127.0.0.1:%d/ingest" % PORT})
	else:
		payload = JSON.stringify({"success": true})
	var resp := "HTTP/1.1 %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" % [status, payload.to_utf8_buffer().size(), payload]
	(c.peer as StreamPeerTCP).put_data(resp.to_utf8_buffer())
	(c.peer as StreamPeerTCP).disconnect_from_host()
	conns.erase(c)


func check(cond: bool, label: String) -> void:
	if cond:
		print("PASS: ", label)
	else:
		print("FAIL: ", label)
		failures += 1


func ingested() -> Array:
	var out: Array = []
	for r in requests:
		if r.path == "/ingest" and r.body != "":
			var parsed: Variant = JSON.parse_string(r.body)
			if typeof(parsed) == TYPE_ARRAY:
				out.append_array(parsed)
	return out


func find_entry(msg: String) -> Dictionary:
	for e in ingested():
		if str(e.message).contains(msg):
			return e
	return {}


func wait_frames(n: int) -> void:
	for i in n:
		await process_frame


func wait_for(pred: Callable, timeout_s := 6.0) -> bool:
	var end := Time.get_ticks_msec() + int(timeout_s * 1000)
	while Time.get_ticks_msec() < end:
		if pred.call():
			return true
		await process_frame
	return false


func _run() -> void:
	await process_frame
	DirAccess.remove_absolute(ProjectSettings.globalize_path("user://applogs_queue.jsonl"))
	applogs = Node.new()
	applogs.set_script(AppLogsScript)
	root.add_child(applogs)
	applogs.configure({
		"api_key": "test-key-123",
		"endpoint": "http://127.0.0.1:%d/endpoint" % PORT,
		"enable_in_editor": true,
		"retry_delay": 0.05,
		"max_retries": 2,
		"min_level": "info",
		"max_logs_per_second": 0,
	})
	check(applogs.enabled, "starts when configured")

	# --- engine output capture
	print("hello from print")
	push_warning("careful now")
	push_error("something broke")
	applogs.info("explicit info", {"score": 42, "pos": Vector2(1, 2), "bad": INF})
	applogs.debug("filtered debug")
	applogs.fatal("fatal thing")
	applogs.set_context({"level": "forest"})
	applogs.warn("with context")
	applogs.flush()
	var got := await wait_for(func(): return not find_entry("with context").is_empty())
	await wait_for(func(): return not applogs._sending)
	check(got, "batch delivered to ingester")

	check(requests.size() >= 2 and requests[0].path == "/endpoint", "resolves ingest url first")
	check(requests[0].headers.get("x-api-key", "") == "test-key-123", "sends x-api-key")
	var e := find_entry("hello from print")
	check(not e.is_empty() and e.level == "info", "print() captured as info")
	e = find_entry("careful now")
	check(not e.is_empty() and e.level == "warn", "push_warning() captured as warn")
	e = find_entry("something broke")
	check(not e.is_empty() and e.level == "error", "push_error() captured as error")
	e = find_entry("explicit info")
	check(not e.is_empty() and e.metadata.context.score == 42, "explicit context kept")
	check(not e.is_empty() and e.metadata.context.pos == str(Vector2(1, 2)), "Vector2 serialised to string")
	check(not e.is_empty() and e.metadata.context.bad == "inf", "non-finite float made safe")
	check(not e.is_empty() and e.source == "godot-sdk" and str(e.timestamp).ends_with("Z"), "source + ISO timestamp")
	check(not e.is_empty() and e.traceId != "" and e.metadata.log_metadata.platform == "godot", "traceId + godot metadata")
	check(find_entry("filtered debug").is_empty(), "min_level filters debug")
	check(not find_entry("fatal thing").is_empty() and find_entry("fatal thing").level == "fatal", "fatal level")
	e = find_entry("with context")
	check(not e.is_empty() and e.metadata.context.level == "forest", "global context merged")
	var sdk_logs := 0
	for x in ingested():
		if str(x.message).contains("AppLogs:") and not str(x.message).contains("explicit"):
			sdk_logs += 1
	check(sdk_logs == 0, "SDK does not log about itself")

	# --- failure -> offline persistence -> recovery
	mode = "fail"
	applogs.info("offline entry one")
	await wait_for(func(): return not applogs._sending)
	await applogs.flush()
	check(FileAccess.file_exists("user://applogs_queue.jsonl"), "failed batch persisted to disk")
	check(applogs.last_error != "", "last_error set after failure")
	mode = "ok"
	applogs._retry_at = 0
	applogs.info("after recovery")
	await applogs.flush()
	applogs.flush()
	var recovered := await wait_for(func(): return not find_entry("offline entry one").is_empty())
	check(recovered, "persisted logs redelivered after recovery")
	check(not FileAccess.file_exists("user://applogs_queue.jsonl"), "disk queue cleared after redelivery")

	# --- rate limiting
	applogs.max_logs_per_second = 5
	applogs._tokens = 5.0
	applogs._tokens_at = Time.get_ticks_msec()
	for i in 30:
		applogs.info("spam %d" % i)
	check(applogs._dropped >= 20, "rate limiter drops bursts (%d dropped)" % applogs._dropped)

	# --- truncation
	applogs.max_logs_per_second = 0
	applogs.info("x".repeat(20000))
	var batch: Array = applogs._take_batch()
	var longest := 0
	for b in batch:
		longest = maxi(longest, str(b.message).length())
	check(longest <= 10000, "messages truncated to 10000 chars")

	applogs.stop()
	print("")
	print("RESULT: %s (%d failure(s))" % ["OK" if failures == 0 else "FAILED", failures])
	quit(1 if failures > 0 else 0)
