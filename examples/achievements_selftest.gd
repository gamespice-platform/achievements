extends "res://examples/achievements_selftest_rules.gd"

## Exercises gs-achievements with no backbone, no gs-stats and no art.
##
## The stats tracker is faked at the one seam that matters — a
## [code]recorded(player, stat, session_value)[/code] signal — because that signal's
## meaning is the whole reason [GSAchievementStatsLink] exists, and a link written
## against the wrong meaning parses cleanly and awards a player nine kills for their
## fourth.
##
## [codeblock]
## godot --headless --path . res://examples/achievements_selftest.tscn
## [/codeblock]

const SECTIONS := 15
const CHECKS := 196


## A stand-in for GameSpice Stats' tracker, which this addon never names.
##
## The important part is the signal's payload: GameSpice Stats emits the player's running
## SESSION total, not the reading that caused it.
class FakeStats extends Node:
	signal recorded(player_id: StringName, stat_id: StringName, value: float)

	var sessions: Dictionary = {}

	func record(player: StringName, stat: StringName, delta: float) -> void:
		var key := "%s#%s" % [String(player), String(stat)]
		var total := float(sessions.get(key, 0.0)) + delta
		sessions[key] = total
		recorded.emit(player, stat, total)

	func new_session(player: StringName) -> void:
		for key in sessions.keys():
			if str(key).begins_with(String(player) + "#"):
				sessions[key] = 0.0


## A stand-in for GameSpice Auth's GSBackboneClient.
class FakeBackbone extends RefCounted:
	var calls: Array[Dictionary] = []
	var fail: bool = false
	var retryable: bool = true
	## Answered instead of a success when set.
	var error: GSError = null

	func post_integration(path: String, body: Dictionary) -> GSResult:
		calls.append({"path": path, "body": body.duplicate(true)})
		if error != null:
			return GSResult.failure(error)
		if fail:
			var code := GSError.CODE_NETWORK if retryable else GSError.CODE_INVALID
			return GSResult.fail(code, "the backbone said no")
		return GSResult.success({"ok": true})

	func get_integration(path: String, query: Dictionary) -> GSResult:
		calls.append({"path": path, "query": query.duplicate(true)})
		return GSResult.success({"player": str(query.get("player", "")), "unlocks": []})


## A store that fails on demand, for the paths that matter most and are never run.
class FlakyStore extends GSAchievementStore:
	var inner := GSAchievementStoreMemory.new()
	var fail_loads: bool = false
	var fail_saves: bool = false
	var saves: int = 0

	func _load_progress(player: String) -> GSResult:
		if fail_loads:
			return GSResult.fail(GSError.CODE_IO, "the disk is on fire")
		return await inner.load_progress(player)

	func _save_progress(player: String, progress: GSAchievementProgress) -> GSResult:
		saves += 1
		if fail_saves:
			return GSResult.fail(GSError.CODE_IO, "the disk is still on fire")
		return await inner.save_progress(player, progress)


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	await _run()


func _run() -> void:
	_line("gs-achievements self-test")
	_line("")

	_test_rules()
	_test_achievements()
	_test_catalogue()
	_test_progress()
	_test_stores()
	await _test_tracker()
	await _test_tracker_refusals()
	await _test_listing()
	await _test_stats_link()
	await _test_reporter()
	await _test_reporter_isolates_and_saves()
	await _test_tracker_reports()
	await _test_drain()
	await _test_saving()
	await _test_default_store()
	await _test_sql_store()

	_line("")
	_line("%d sections, %d passed, %d failed" % [_section_count, _passed, _failed])

	if _section_count != SECTIONS:
		_line("ERROR: %d of %d sections ran." % [_section_count, SECTIONS])
		get_tree().quit(1)
		return

	# The total the section counter cannot be. A runtime error inside a section aborts
	# that function, and the counter is satisfied because the section had already
	# announced itself. See docs/testing.md.
	if _passed + _failed != CHECKS:
		print("ERROR: %d checks ran, %d expected. A section aborted part-way." % [
			_passed + _failed, CHECKS
		])
		get_tree().quit(1)
		return
	get_tree().quit(1 if _failed > 0 else 0)


# --- Rules -----------------------------------------------------------------


func _test_achievements() -> void:
	_section("achievements")

	var flawless := GSAchievement.make(&"flawless", "Flawless", [
		GSAchievementRule.make(&"round_wins", 1.0),
		GSAchievementRule.make(&"deaths", 0.0, GSAchievementRule.Op.AT_MOST),
	] as Array[GSAchievementRule])

	_check(flawless.validate().ok, "an achievement with rules validates")
	_check(
		flawless.evaluate({&"round_wins": 1.0, &"deaths": 0.0}),
		"all requirements met earns it"
	)
	_check(
		not flawless.evaluate({&"round_wins": 1.0, &"deaths": 1.0}),
		"one unmet does not"
	)
	_check(
		flawless.evaluate({&"round_wins": 1.0}),
		"a missing stat reads as zero, which an at_most rule is satisfied by"
	)

	var either := GSAchievement.make(&"either", "Either", [
		GSAchievementRule.make(&"a", 10.0),
		GSAchievementRule.make(&"b", 10.0),
	] as Array[GSAchievementRule])
	either.require_all = false
	_check(either.evaluate({&"a": 10.0}), "with require_all off, any one is enough")
	_check(not either.evaluate({&"a": 9.0, &"b": 9.0}), "and none is not")

	var counter := GSAchievement.counter(&"k100", "Centurion", &"kills", 100.0)
	_check(is_equal_approx(counter.progress({&"kills": 25.0}), 0.25), "progress reports")

	var mixed := GSAchievement.make(&"mixed", "Mixed", [
		GSAchievementRule.make(&"a", 100.0),
		GSAchievementRule.make(&"b", 100.0),
	] as Array[GSAchievementRule])
	_check(
		is_equal_approx(mixed.progress({&"a": 100.0, &"b": 0.0}), 0.5),
		"with require_all, progress is the mean of the requirements"
	)
	mixed.require_all = false
	_check(
		is_equal_approx(mixed.progress({&"a": 100.0, &"b": 0.0}), 1.0),
		"without it, the best single one, because any of them finishing is enough"
	)

	var empty := GSAchievement.make(&"empty", "Empty", [] as Array[GSAchievementRule])
	_check(
		not empty.validate().ok,
		"an achievement with no requirements can never be earned and is refused"
	)
	_check(not empty.evaluate({}), "and evaluates to false rather than to true")

	var tiered := GSAchievement.counter(&"t", "Tier", &"kills", 10.0)
	tiered.tier = 2
	_check(
		not tiered.validate().ok,
		"a tier with no series to be a tier of is refused"
	)

	var hidden := GSAchievement.counter(&"h", "Hidden", &"kills", 1.0)
	hidden.hidden = true
	_check(
		hidden.to_player_dictionary(false).is_empty(),
		"a hidden achievement is not listed until it is earned"
	)
	_check(
		not hidden.to_player_dictionary(true).is_empty(),
		"and is afterwards"
	)

	var secret := GSAchievement.counter(&"s", "Secret", &"kills", 1.0)
	secret.secret = true
	secret.description = "do the thing"
	var row := secret.to_player_dictionary(false)
	_check(str(row.get("name", "")) == "Secret", "a secret one shows its name")
	_check(
		not row.has("description"),
		"and withholds the description here rather than in a UI: what a UI hides was "
		+ "still sent to the client"
	)

	var back := GSAchievement.from_dictionary(flawless.to_dictionary())
	_check(back.ok, "an achievement round-trips")
	_check(
		(back.value as GSAchievement).requirements.size() == 2,
		"with its rules"
	)


# --- The tracker -----------------------------------------------------------

func _test_tracker() -> void:
	_section("tracker")

	var tracker := _tracker()
	var began: GSResult = await tracker.begin("ada")
	_check(began.ok, "a player begins")

	var unlocks: Array[String] = []
	tracker.unlocked.connect(func(player: String, a: GSAchievement) -> void:
		# A lambda captures locals by value; append to a captured Array.
		unlocks.append("%s/%s" % [player, String(a.id)]))

	var bars: Array[float] = []
	tracker.progressed.connect(
		func(_p: String, _a: GSAchievement, fraction: float) -> void:
			bars.append(fraction))

	for i in 9:
		tracker.record("ada", &"kills", 1.0)
	_check(bars.size() > 0, "progress is reported on the way")

	# Not nothing. `flawless` is "five kills and at most zero deaths", and a player
	# who has never been recorded dying holds no deaths value at all — which reads as
	# zero, which satisfies an at_most rule. That is exactly what the rule says and
	# not always what its author meant, and it is worth a player earning it on their
	# fifth kill in a suite rather than in a bug report.
	_check(
		unlocks.size() == 1 and unlocks[0] == "ada/flawless",
		"nine kills earns the flawless one, because a missing stat reads as zero"
	)

	tracker.record("ada", &"kills", 1.0)
	_check(unlocks.size() == 2, "the tenth earns the first kill tier")
	_check(unlocks.has("ada/k10"), "the right one")

	tracker.record("ada", &"kills", 1.0)
	_check(unlocks.size() == 2, "and not again")

	var progress := tracker.progress_of("ada")
	_check(is_equal_approx(progress.value_of(&"kills"), 11.0), "SUM accumulates")
	_check(tracker.points_of("ada") == 20, "points are held for both")

	tracker.record("ada", &"best_time", 30.0)
	_check(
		is_equal_approx(progress.value_of(&"best_time"), 30.0),
		"a first LOWEST reading is that reading"
	)
	tracker.record("ada", &"best_time", 40.0)
	_check(
		is_equal_approx(progress.value_of(&"best_time"), 30.0),
		"and a worse one does not replace it"
	)
	_check(not tracker.is_unlocked("ada", &"fast"), "which has not earned the fast one")

	tracker.record("ada", &"best_time", 9.0)
	_check(tracker.is_unlocked("ada", &"fast"), "a better one does, and earns it")

	# A game reports far more than a catalogue reads. Refusing every unwatched stat
	# would make the call site branch on which stats happen to have achievements.
	var unwatched := tracker.record("ada", &"shots_fired", 40.0)
	_check(unwatched.ok, "an unwatched stat is accepted and ignored")

	var manual := tracker.unlock("ada", &"opening_day", "was there")
	_check(manual.ok and bool(manual.value), "an achievement can be awarded directly")
	_check(
		tracker.unlock("ada", &"opening_day").ok
		and not bool(tracker.unlock("ada", &"opening_day").value),
		"and is not awarded twice"
	)

	_check(not tracker.unlock("ada", &"nonexistent").ok, "an unknown id is refused")

	tracker.revoke("ada", &"opening_day")
	_check(not tracker.is_unlocked("ada", &"opening_day"), "and can be taken back")

	tracker.queue_free()


func _test_tracker_refusals() -> void:
	_section("tracker: refusals")

	var tracker := _tracker()

	# The one that matters. gs-stats begins a player implicitly and is right to;
	# here it would evaluate a returning player's lifetime achievements against a
	# blank slate, award their first-kill achievement again, and write it back over
	# the real record.
	var early := tracker.record("nobody", &"kills", 1.0)
	_check(
		not early.ok and early.code() == GSError.CODE_STATE,
		"filing for a player who is not loaded is refused rather than starting them "
		+ "from zero"
	)

	_check(not tracker.unlock("nobody", &"k10").ok, "so is awarding to one")
	_check(not (await tracker.begin("")).ok, "and a player with no key")

	var flaky := FlakyStore.new()
	flaky.fail_loads = true

	var refusing := _tracker()
	refusing.store = flaky

	var failures: Array[String] = []
	refusing.load_failed.connect(func(player: String, _e: GSError) -> void:
		failures.append(player))

	var failed: GSResult = await refusing.begin("ada")
	_check(not failed.ok, "a store that cannot read is a failure, not an empty player")
	_check(failures.size() == 1, "and is announced")
	_check(
		not refusing.has("ada"),
		"the player is not loaded, so nothing can be filed for them"
	)

	var without := GSAchievementTracker.new()
	without.register_as = &""
	_check(
		not without.start().ok,
		"a tracker with no catalogue refuses to start rather than awarding nothing "
		+ "quietly"
	)

	tracker.queue_free()
	refusing.queue_free()
	without.queue_free()


func _test_listing() -> void:
	_section("listing")

	var tracker := _tracker()
	await tracker.begin("ada")

	var rows := tracker.listing("ada")
	var ids := PackedStringArray()
	for row in rows:
		ids.append(str(row.get("id", "")))

	_check(not ids.has("hidden_one"), "a hidden achievement is not listed")
	_check(ids.has("k10"), "an ordinary one is")

	for row in rows:
		if str(row.get("id", "")) == "k10":
			_check(row.has("progress"), "with a bar it can draw")

	tracker.record("ada", &"secret_deed", 1.0)
	var after := tracker.listing("ada")
	var found := false
	for row in after:
		if str(row.get("id", "")) == "hidden_one":
			found = true
			_check(bool(row.get("unlocked", false)), "and appears once it is earned")
	_check(found, "a hidden achievement is listed after it is earned")

	tracker.queue_free()


# --- The GameSpice Stats bridge --------------------------------------------------

func _test_stats_link() -> void:
	_section("the gs-stats bridge")

	var tracker := _tracker()
	await tracker.begin("ada")

	var stats := FakeStats.new()
	add_child(stats)

	var link := GSAchievementStatsLink.new()
	link.tracker = tracker
	link.stats = stats
	add_child(link)

	_check(link.describe()["connected"], "the link connects")

	# GameSpice Stats emits the SESSION total, not the reading. Wiring the signal straight
	# into record() would add 1, then 2, then 3, then 4 — ten after four kills.
	for i in 4:
		stats.record(&"ada", &"kills", 1.0)

	var progress := tracker.progress_of("ada")
	_check(
		is_equal_approx(progress.value_of(&"kills"), 4.0),
		"four kills is four, not nine: a session total is differenced, not added"
	)

	stats.new_session(&"ada")
	stats.record(&"ada", &"kills", 1.0)
	_check(
		is_equal_approx(progress.value_of(&"kills"), 5.0),
		"a session total that goes down is a new session, not a negative delta"
	)

	# A best time is an absolute in both systems. Differencing one would be
	# meaningless, so it is passed through.
	stats.record(&"ada", &"best_time", 12.0)
	_check(
		is_equal_approx(progress.value_of(&"best_time"), 12.0),
		"a LOWEST stat is passed through rather than differenced"
	)

	# A game that files stats under another key maps it; unmapped keys pass through.
	await tracker.begin("acct-1")
	link.key_map[&"plat-1"] = &"acct-1"
	stats.record(&"plat-1", &"kills", 1.0)
	stats.record(&"plat-1", &"kills", 1.0)
	_check(
		is_equal_approx(tracker.progress_of("acct-1").value_of(&"kills"), 2.0),
		"a mapped stats key is filed under the achievement key, still differenced"
	)
	_check(
		is_equal_approx(progress.value_of(&"kills"), 5.0),
		"and the unmapped player is untouched"
	)
	link.key_map.erase(&"plat-1")

	var unknown := GSAchievementStatsLink.new()
	unknown.tracker = tracker
	unknown.stats_service = &"nothing_registered"
	_check(not unknown.start().ok, "a link with nothing to listen to refuses to start")

	var wrong := GSAchievementStatsLink.new()
	wrong.tracker = tracker
	wrong.stats = RefCounted.new()
	_check(
		not wrong.start().ok,
		"and so does one pointed at something with no 'recorded' signal"
	)

	link.queue_free()
	stats.queue_free()
	tracker.queue_free()
	unknown.queue_free()
	wrong.queue_free()


func _test_reporter() -> void:
	_section("reporter")

	var backbone := FakeBackbone.new()
	var reporter := GSAchievementReporter.with_client(backbone)

	_check(reporter.is_available(), "a reporter with a client is available")

	# GameSpice User's whole design is that an operator cannot correlate their players
	# across servers. A report carrying an account uid would undo it from this side.
	var refused := reporter.queue("backbone:12345", &"k10", 1)
	_check(
		not refused.ok and refused.code() == GSError.CODE_INVALID,
		"an account id is refused as a player key before it leaves the process"
	)

	_check(reporter.queue("u_ada", &"k10", 100).ok, "a pseudonymous key is accepted")
	reporter.queue("u_ada", &"k10", 100)
	_check(reporter.pending() == 1, "the same unlock twice is queued once")

	reporter.queue("u_bo", &"k10", 101)
	var flushed: GSResult = await reporter.flush()
	_check(flushed.ok and int(flushed.value) == 2, "a flush sends everything queued")
	_check(reporter.pending() == 0, "and empties the queue")

	var body: Dictionary = backbone.calls[0]["body"]
	var unlocks: Array = body["unlocks"]
	var row: Dictionary = unlocks[0]
	_check(
		row.has("player") and row.has("key") and row.has("unlockedAt"),
		"in the backbone's field names, not this addon's file format"
	)

	backbone.fail = true
	backbone.retryable = true
	reporter.queue("u_cy", &"k10", 102)
	var failed: GSResult = await reporter.flush()
	_check(not failed.ok, "a failed flush is a failure")
	_check(
		reporter.pending() == 1,
		"and a retryable one puts the unlocks back: they are still true"
	)

	backbone.retryable = false
	await reporter.flush()
	_check(
		reporter.pending() == 0,
		"a refusal drops them instead, rather than resending them for ever"
	)

	backbone.error = GSError.make(GSError.CODE_STATE, "The backbone is failing; not asking again.")
	reporter.queue("u_di", &"k10", 103)
	await reporter.flush()
	_check(reporter.pending() == 1, "the client's own pause keeps the unlock")
	backbone.error = GSError.from_http(400, '{"error":"Unauthorized."}')
	await reporter.flush()
	_check(reporter.pending() == 1, "a clock refusal keeps the unlock")
	backbone.error = GSError.from_http(400, '{"error":"Invalid payload."}')
	await reporter.flush()
	_check(reporter.pending() == 0 and reporter.dropped > 0, "an invalid payload is dropped, not resent for ever")
	backbone.error = null
	_check(not GSAchievementReporter.is_player_key("u ada"), "a key the site would refuse is refused here")

	var homeless := GSAchievementReporter.new()
	_check(not homeless.is_available(), "a reporter with no client is not available")
	var nowhere: GSResult = await homeless.flush()
	_check(nowhere.ok, "and flushing an empty queue is not a failure")


## Refuses a whole request for one key, as the site's schema does.
class PickyBackbone extends FakeBackbone:
	var config := PickyConfig.new()
	var bad := ""

	func post_integration(path: String, body: Dictionary) -> GSResult:
		for row: Dictionary in body.get("unlocks", []):
			if row["player"] == bad:
				calls.append({"path": path, "body": body.duplicate(true)})
				return GSResult.failure(GSError.from_http(400, '{"error":"Invalid payload."}'))
		return super(path, body)


class PickyConfig extends RefCounted:
	var integration_token := "selftest-%d" % Time.get_ticks_usec()


func _test_reporter_isolates_and_saves() -> void:
	_section("one bad unlock, and a killed process")

	var picky := PickyBackbone.new()
	picky.bad = "u_7"
	var reporter := GSAchievementReporter.with_client(picky)
	for i in 20:
		reporter.queue("u_%d" % i, &"k10", 100 + i)
	var res: GSResult = await reporter.flush()
	_check(not res.ok and reporter.pending() == 0, "a refused unlock is reported and the queue empties")
	_check(reporter.sent == 19 and reporter.dropped == 1, "and only the one at fault is lost")

	picky.bad = ""
	picky.fail = true
	reporter.queue("u_ada", &"k10", 200)
	await reporter.flush()
	reporter.queue("u_bo", &"k10", 201)
	reporter.save_pending()
	_check(reporter.pending() == 2, "an outage keeps both unlocks")
	reporter = null

	picky.fail = false
	picky.calls.clear()
	var next := GSAchievementReporter.with_client(picky)
	res = await next.flush()
	_check(res.ok and int(res.value) == 2, "the next reporter sends what an ended one left")
	_check(str(picky.calls[0]["body"]["unlocks"][0]["player"]) == "u_ada", "oldest first")
	var after := GSAchievementReporter.with_client(picky)
	res = await after.flush()
	_check(res.ok and int(res.value) == 0, "and nothing is left for the one after")


func _calls_to(backbone: FakeBackbone, path: String) -> Array[Dictionary]:
	var out: Array[Dictionary] = []
	for call in backbone.calls:
		if str(call.get("path", "")) == path:
			out.append(call)
	return out


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


## The tracker drives the reporter. Nothing did until it did: with report_to_backbone on,
## every unlock was queued, nothing ever called define() or flush(), and the queue limit
## dropped them. So this goes through the tracker's own timer, to a fake backbone, and
## never calls the reporter by hand.
func _test_tracker_reports() -> void:
	_section("the tracker reports unlocks")

	var backbone := FakeBackbone.new()
	var tracker := _tracker()
	tracker.report_to_backbone = true
	tracker.report_interval = 0.05
	tracker.report_app = "selftest"
	tracker.reporter = GSAchievementReporter.with_client(backbone)

	await tracker.begin("u_ada")
	# Ten kills earn two: k10, and flawless (five kills, no deaths).
	tracker.record("u_ada", &"kills", 10.0)
	_check(tracker.reporter.pending() == 2, "the unlocks are queued")

	await _wait(0.3)

	var defines := _calls_to(backbone, GSAchievementReporter.DEFINE_PATH)
	var unlocks := _calls_to(backbone, GSAchievementReporter.UNLOCK_PATH)
	_check(
		defines.size() == 1
		and (defines[0]["body"]["achievements"] as Array).size() == tracker.catalogue.size()
		and str(defines[0]["body"].get("app", "")) == "selftest",
		"the catalogue is declared, whole, with the app id"
	)
	var keys: Array[String] = []
	if unlocks.size() == 1:
		for row in unlocks[0]["body"]["unlocks"]:
			if str(row.get("player", "")) == "u_ada":
				keys.append(str(row.get("key", "")))
	keys.sort()
	_check(
		keys.size() == 2 and keys[0] == "flawless" and keys[1] == "k10",
		"and the unlocks reach the backbone on the tracker's own timer, in one batch"
	)
	_check(
		tracker.reporter.pending() == 0 and tracker.reporter.sent == 2,
		"leaving nothing queued"
	)

	tracker.record("u_ada", &"kills", 90.0)
	await _wait(0.3)
	_check(
		_calls_to(backbone, GSAchievementReporter.DEFINE_PATH).size() == 1,
		"the catalogue is declared once, not on every send"
	)
	_check(
		_calls_to(backbone, GSAchievementReporter.UNLOCK_PATH).size() == 2
		and tracker.reporter.sent == 3,
		"a later unlock goes out on a later tick"
	)
	tracker.queue_free()

	# A backbone that is down: the declaration is retried later, and the unlock is kept.
	var down := FakeBackbone.new()
	down.fail = true
	down.retryable = true
	var patient := _tracker()
	patient.report_to_backbone = true
	patient.report_interval = 0.05
	patient.reporter = GSAchievementReporter.with_client(down)

	await patient.begin("u_bo")
	patient.unlock("u_bo", &"opening_day")
	await _wait(0.12)
	_check(
		patient.reporter.pending() == 1 and patient.reporter.sent == 0,
		"while the backbone is down the unlock stays queued"
	)

	down.fail = false
	await _wait(0.5)
	_check(
		_calls_to(down, GSAchievementReporter.DEFINE_PATH).size() >= 2,
		"the declaration is retried once it is back"
	)
	_check(
		patient.reporter.pending() == 0 and patient.reporter.sent == 1,
		"and the kept unlock is delivered"
	)
	patient.queue_free()

	# Off means off: nothing is queued and nothing is sent.
	var quiet_backbone := FakeBackbone.new()
	var quiet := _tracker()
	quiet.reporter = GSAchievementReporter.with_client(quiet_backbone)
	quiet.report_interval = 0.05
	await quiet.begin("u_cy")
	quiet.record("u_cy", &"kills", 10.0)
	await _wait(0.15)
	_check(
		quiet_backbone.calls.is_empty() and quiet.reporter.pending() == 0,
		"with report_to_backbone off, nothing is queued or sent"
	)

	# A host can send on demand, e.g. before a shutdown.
	quiet.report_to_backbone = true
	quiet.report_interval = 600.0
	quiet.record("u_cy", &"kills", 90.0)
	var sent: GSResult = await quiet.report()
	_check(
		sent.ok and int(sent.value) == 1 and quiet.reporter.sent == 1,
		"report() sends what is queued without waiting for the timer"
	)
	quiet.queue_free()


## What a quitting server awaits: a declaration waiting out its delay is tried at once.
func _test_drain() -> void:
	var backbone := FakeBackbone.new()
	backbone.fail = true
	backbone.retryable = true
	var tracker := _tracker()
	tracker.reporter = GSAchievementReporter.with_client(backbone)
	tracker.report_interval = 600.0
	tracker.report_to_backbone = true
	await tracker.begin("u_cy")
	tracker.unlock("u_cy", &"opening_day")
	await tracker.report()
	_check(tracker.reporter.pending() == 1, "a failed declaration holds the unlock")
	_check(
		(await tracker.report()).ok and backbone.calls.size() == 1,
		"and waits out its delay before asking again"
	)
	backbone.fail = false
	await tracker.drain()
	_check(tracker.reporter.pending() == 0 and tracker.reporter.sent == 1, "drain() leaves nothing queued")
	tracker.queue_free()


func _test_saving() -> void:
	_section("saving")

	var flaky := FlakyStore.new()

	var tracker := _tracker()
	tracker.store = flaky
	tracker.autosave_interval = 0.0
	tracker.save_on_unlock = false

	await tracker.begin("ada")
	tracker.record("ada", &"kills", 3.0)
	_check(tracker.progress_of("ada").dirty, "a reading marks the player dirty")

	var saved: GSResult = await tracker.flush()
	_check(saved.ok and int(saved.value) == 1, "a flush saves the dirty player")
	_check(not tracker.progress_of("ada").dirty, "and marks them clean")

	var again: GSResult = await tracker.flush()
	_check(
		int(again.value) == 0,
		"a second flush writes nothing: a server full of idle players is not "
		+ "rewriting their files every interval"
	)

	tracker.record("ada", &"kills", 1.0)
	flaky.fail_saves = true

	var save_failures: Array[String] = []
	tracker.save_failed.connect(func(player: String, _e: GSError) -> void:
		save_failures.append(player))

	await tracker.flush()
	_check(save_failures.size() == 1, "a failed save is announced")
	_check(
		tracker.progress_of("ada").dirty,
		"and leaves the player dirty, so a store that was briefly down does not "
		+ "quietly discard their progress"
	)

	flaky.fail_saves = false
	await tracker.end("ada")
	_check(not tracker.has("ada"), "ending a player forgets them")

	var reloaded: GSResult = await flaky.load_progress("ada")
	_check(
		is_equal_approx((reloaded.value as GSAchievementProgress).value_of(&"kills"), 4.0),
		"and what was saved is what they had"
	)

	tracker.queue_free()


# --- Fixtures --------------------------------------------------------------


