extends SceneTree
## Manual end-to-end check against a real AppLogs project:
##   APPLOGS_API_KEY=... APPLOGS_ENDPOINT=... godot --headless --path . -s test/live_check.gd

func _initialize() -> void:
	_run()


func _run() -> void:
	await process_frame
	ProjectSettings.set_setting("applogs/enable_in_editor", true)
	var applogs := Node.new()
	applogs.set_script(load("res://addons/applogs/applogs.gd"))
	root.add_child(applogs)
	if not applogs.enabled:
		print("LIVE: not enabled: ", applogs.last_error)
		quit(2)
		return
	print("live check: print() line from Godot")
	push_warning("live check: push_warning from Godot")
	push_error("live check: push_error from Godot")
	applogs.set_context({"scene": "live_check"})
	applogs.info("live check: explicit info", {"score": 42, "pos": Vector2(3, 4)})
	applogs.error("live check: explicit error", {"code": "E_LIVE"})
	var done := false
	applogs.flushed.connect(func(n): print("LIVE: flushed %d logs" % n); done = true)
	applogs.error_occurred.connect(func(m, n): print("LIVE: FAILED %s (%d logs)" % [m, n]); done = true)
	applogs.flush()
	var end := Time.get_ticks_msec() + 15000
	while not done and Time.get_ticks_msec() < end:
		await process_frame
	applogs.stop()
	quit(0 if done and applogs.last_error == "" else 1)
