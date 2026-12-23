class_name GSAchievementReporter
extends RefCounted

## Sends unlocks to the TMC backbone, in batches, through a client it never names.
##
## website-city serves the three routes below, written against this class and checked
## side by side with it (its `~/types/integration/achievements.ts`, whose unit test is
## fed bodies captured from this reporter). The lesson that made that check a rule:
## GameSpice Leaderboard's and GameSpice Stats' reporters were both found sending their own file
## formats where the backbone's schemas expected something else, and every request
## either would have made would have been refused.
##
## [codeblock]
## POST /api/integration/v1/achievements/define        (ACHIEVEMENTS_WRITE)
##   { "app": "<id>", "achievements": [ <GSAchievement.to_dictionary()>, ... ] }
##   -> { "ok": true, "created": n, "updated": n, "unchanged": n, "refused"?: [...] }
##
## POST /api/integration/v1/achievements/unlock        (ACHIEVEMENTS_WRITE)
##   { "unlocks": [ { "player": "<pseudonymous key>",
##                    "key": "<achievement id>",
##                    "unlockedAt": <unix seconds> }, ... ] }
##   -> { "ok": true, "unlocked": n, "already": n, "refused"?: [...] }
##
## GET  /api/integration/v1/achievements/player?player=<key>   (ACHIEVEMENTS_READ)
##   -> { "ok": true, "player": "<key>", "points": n,
##        "unlocks": [ { "key", "name", "description", "points", "category",
##                       "icon", "unlockedAt" }, ... ] }
## [/codeblock]
##
## [code]define[/code] sends the catalogue in this addon's own shape ([code]id[/code],
## [code]require_all[/code]); the site takes it as sent, and also accepts
## [code]key[/code] for [code]id[/code]. [code]app[/code] is ignored there: the
## credential decides whose achievements these are. [code]unlock[/code] uses the
## backbone's field names, [code]key[/code] and [code]unlockedAt[/code]. Both writes
## are idempotent, so a retried batch is harmless. An unlock for an achievement the
## site has no definition for is named in [code]refused[/code] on a 200, and
## [method flush] logs it at ERROR, since those unlocks are gone.
##
## [b]A player key is a pseudonym, never an account id.[/b] Same rule GameSpice Stats
## enforces and for the same reason: GameSpice User's whole design is that an operator
## cannot correlate their players across servers, and a report that carried an
## account uid would undo it from the reporting side. An id beginning with
## [code]backbone:[/code] is refused before it leaves the process.

## A flush has its answer.
signal flush_ended(result: GSResult)

const CHANNEL := "achievements"

## The scopes an integration needs, named so a 403 can say which box to tick.
const SCOPE_WRITE := "ACHIEVEMENTS_WRITE"
const SCOPE_READ := "ACHIEVEMENTS_READ"

const DEFINE_PATH := "achievements/define"
const UNLOCK_PATH := "achievements/unlock"
const PLAYER_PATH := "achievements/player"

## Prefix of an account-shaped id this reporter refuses as a player.
const ACCOUNT_PREFIX := "backbone:"

## The characters the site accepts in a player key.
const KEY_CHARS := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-"

## GSSpool, loaded by path: an older GameSpice Core without it only means nothing is saved.
const SPOOL := "res://addons/gs_core/core/gs_spool.gd"

## Refusals in a row, with nothing accepted between, after which batches are dropped whole instead of split.
const REFUSED_RUN := 16

## The backbone client. Any object with
## [code]post_integration(String, Dictionary)[/code] — GameSpice Auth's
## [code]GSBackboneClient[/code] in practice, which is not named here.
var client: Object = null

## Registry name to find one under when [member client] is not set.
var client_service: StringName = &"gs_backbone_client"

## Unlocks per request. Matched to what a batch endpoint should reasonably cap at.
var batch_limit: int = 50

## Unlocks held between flushes. Past this the oldest is dropped.
##
## A queue with no ceiling is a memory leak with a network outage as its trigger — a
## server that cannot reach the backbone for an hour must not hold an hour of them.
var queue_limit: int = 1000

var sent: int = 0
var dropped: int = 0
var failures: int = 0
var last_error: String = ""

var _queue: Array[Dictionary] = []
## The batch in flight, out of the queue until it is answered.
var _sending: Array[Dictionary] = []
## The client a flush is waiting on. One freed mid-request never answers, so it does not count as busy.
var _posting: Object = null
## Unlocks per request while a refused batch is being narrowed down; 0 is [member batch_limit].
var _part: int = 0
var _refused_run: int = 0
var _spool: RefCounted = null
var _spool_checked: bool = false
var _save_due: bool = false
var _defined: bool = false

# Edge state for the log, so a condition that lasts is said once when it starts and
# once when it ends, rather than on every flush or every unlock while it holds.
var _failing: bool = false
var _warned_overflow: bool = false
var _warned_no_client: bool = false
var _warned_account_key: bool = false


static func with_client(p_client: Object) -> GSAchievementReporter:
	var out := GSAchievementReporter.new()
	out.client = p_client
	return out


func _client() -> Object:
	if client != null and is_instance_valid(client):
		return client

	var found := GSRegistry.get_service(client_service)
	if found != null and found.has_method("post_integration"):
		return found

	return null


func is_available() -> bool:
	return _client() != null


## Whether an id may be filed as a player.
static func is_player_key(candidate: String) -> bool:
	if candidate.strip_edges() == "" or candidate.length() > 64:
		return false
	if candidate.begins_with(ACCOUNT_PREFIX):
		return false
	# The site refuses a whole batch for one key outside this set.
	for i in candidate.length():
		if not KEY_CHARS.contains(candidate[i]):
			return false
	return true


## Whether the same request is worth sending again after [param error]: true while the site never
## judged it. No HTTP status means a network fault or the client's own limit or pause; a wrong
## clock or a reused nonce is a 400 whose body says only "Unauthorized.".
static func should_retry(error: GSError) -> bool:
	if error == null:
		return false
	var status := error.http_status
	if status == 0:
		return error.is_retryable() or error.code == GSError.CODE_STATE
	if status == 400:
		return error.detail.contains("Unauthorized.")
	return status == 408 or status == 429 or status >= 500


## Adds one unlock to the queue. Never blocks and never fails a game.
func queue(player: String, id: StringName, at: int) -> GSResult:
	if not is_player_key(player):
		# Once per reporter: the tracker drops this result, and a game passing account
		# ids is a game none of whose unlocks will ever be reported. WARN, because it is
		# an integration mistake somebody has to fix, and it will not fix itself.
		if not _warned_account_key:
			_warned_account_key = true
			GSLog.warn(CHANNEL, "refusing a player key that is not a pseudonym; unlocks for such keys are not reported", {
				"key": player.substr(0, 16),
			})
		return GSResult.fail(
			GSError.CODE_INVALID,
			"A player key must be a pseudonymous scoped key, not an account id.",
			player.substr(0, 16)
		)

	# Deduplicated against what is already queued. An unlock happens once ever, so two
	# of them in one batch is a bug on this side and the backbone should not be the
	# thing that notices.
	_attach_spool()
	if _holds(_sending, player, String(id)) or _holds(_queue, player, String(id)):
		return GSResult.success(0)

	_queue.append({
		"player": player,
		"key": String(id),
		"unlockedAt": at,
	})
	_trim()
	_save_soon()
	return GSResult.success(_queue.size())


static func _holds(list: Array[Dictionary], player: String, key: String) -> bool:
	for held in list:
		if held["player"] == player and held["key"] == key:
			return true
	return false


func _trim() -> void:
	while _queue.size() > queue_limit:
		_queue.remove_at(0)
		dropped += 1

		# Once until the next successful flush. Unlocks are being thrown away, which is
		# either an outage outlasting the queue or nothing calling flush() at all.
		if not _warned_overflow:
			_warned_overflow = true
			GSLog.warn(CHANNEL, "the unlock queue is full; the oldest are being dropped", {  # perf-lint: allow alloc once per outage
				"limit": queue_limit, "sent": sent, "failures": failures,
			})


## Saves the unlocks not yet accepted, for the next start to send if this process is killed. It runs by itself
## after every change; call it when the process is about to end.
func save_pending() -> void:
	_save_due = false
	_attach_spool()
	if _spool != null:
		_spool.call("save", {} if pending() == 0 else {"unlocks": _sending + _queue})


## One save for all the unlocks of a frame.
func _save_soon() -> void:
	if _spool != null and not _save_due:
		_save_due = true
		save_pending.call_deferred()


## Takes over what killed processes left, the first time there is a client, which names whose it is.
## The site ignores an unlock it already has, so one that was sent just before the kill is harmless.
func _attach_spool() -> void:
	var backbone := _client()
	if _spool_checked or backbone == null:
		return
	_spool_checked = true
	if not ResourceLoader.exists(SPOOL):
		return
	_spool = (load(SPOOL) as GDScript).call("for_client", "achievements", backbone)
	while _spool != null:
		var state: Dictionary = _spool.call("recover")  # perf-lint: allow untyped_array a decoded file
		if state.is_empty():
			return
		var left: Array[Dictionary] = []
		for row: Dictionary in state.get("unlocks", []):
			if not _holds(_queue, row["player"], row["key"]):
				left.append(row)
		GSLog.info(CHANNEL, "sending unlocks an ended process had not reported", {"unlocks": left.size()})
		_queue = left + _queue
		_trim()
		save_pending()


## Declares the catalogue, so a site can show an achievement nobody has earned yet.
func define(catalogue: GSAchievementCatalogue, app: String = "") -> GSResult:
	var backbone := _client()
	if backbone == null:
		return GSResult.fail(
			GSError.CODE_STATE, "No backbone client is available."
		)

	var body := {"achievements": (catalogue.to_dictionary())["achievements"]}
	if app != "":
		body["app"] = app

	var res: GSResult = await backbone.call("post_integration", DEFINE_PATH, body)
	if res.ok:
		_defined = true
	else:
		# WARN: unlocks still report without it; what is lost is a site showing the
		# achievements nobody has earned yet.
		GSLog.result(CHANNEL, "the achievement catalogue was not declared", res, GSLog.Level.WARN)

	return res


## Sends everything queued, in batches. A batch the site calls invalid is sent again in smaller ones, until the
## unlock at fault is alone and dropped; the rest still go, and that refusal is the result.
## One flush runs at a time: a call made meanwhile gets that one's result.
func flush() -> GSResult:
	if _posting != null and is_instance_valid(_posting):
		return await flush_ended
	_put_back()
	_attach_spool()
	if _queue.is_empty():
		return GSResult.success(0)

	var backbone := _client()
	if backbone == null:
		if not _warned_no_client:
			_warned_no_client = true
			GSLog.warn(CHANNEL, "unlocks are queued and there is no backbone client to send them", {
				"service": String(client_service), "pending": _queue.size(),
			})
		return GSResult.fail(
			GSError.CODE_STATE, "No backbone client is available."
		)

	_posting = backbone
	var res := await _send_all(backbone)
	_posting = null
	save_pending()
	flush_ended.emit(res)
	return res


func _send_all(backbone: Object) -> GSResult:
	var total := 0
	var lost: GSResult = null

	while not _queue.is_empty():
		var most := maxi(batch_limit, 1)
		_sending = _queue.slice(0, most if _part <= 0 else mini(_part, most))  # perf-lint: allow alloc once per batch sent
		_queue = _queue.slice(_sending.size())  # perf-lint: allow alloc once per batch sent

		var body := {"unlocks": _sending}  # perf-lint: allow alloc one request per batch
		var res: GSResult = await backbone.call("post_integration", UNLOCK_PATH, body)  # perf-lint: allow dynamic_call one request per batch

		if not res.ok:
			failures += 1
			last_error = str(res.error)  # perf-lint: allow string_build only on a failed request

			if should_retry(res.error):
				_put_back()
				_note_failing()
				return res.wrap("Could not report achievement unlocks.")

			var invalid := res.error.http_status in [400, 413, 422]
			_refused_run += 1
			if invalid and _sending.size() > 1 and _refused_run <= REFUSED_RUN:
				_part = _sending.size() / 2
				_put_back()
				continue

			_report_lost()
			lost = res.wrap("Could not report achievement unlocks.")
			if not invalid:
				return lost
			_widen()
			continue

		_report_refused(res)
		_refused_run = 0
		sent += _sending.size()
		total += _sending.size()
		_sending = []  # perf-lint: allow alloc once per batch sent
		_widen()

	if _failing:
		_failing = false
		GSLog.info(CHANNEL, "unlock reporting recovered", {"sent": total})  # perf-lint: allow alloc once per outage

	_warned_overflow = false
	_warned_no_client = false

	return lost if lost != null else GSResult.success(total)


## Puts the batch in flight back at the front, in order.
func _put_back() -> void:
	if not _sending.is_empty():
		_queue = _sending + _queue  # perf-lint: allow alloc only on a failed request
		_sending = []  # perf-lint: allow alloc once per batch sent


## Batches grow back once the unlock at fault is gone, or straight away when everything is being refused.
func _widen() -> void:
	_part = 0 if _part * 2 >= batch_limit or _refused_run > REFUSED_RUN else _part * 2


## Nothing is lost yet, so an outage is reported on its edges: WARN when it starts, DEBUG while it repeats.
func _note_failing() -> void:
	var level := GSLog.Level.DEBUG if _failing else GSLog.Level.WARN
	_failing = true
	GSLog.at(level, CHANNEL, "unlock reporting is failing; the batch will be retried", {  # perf-lint: allow alloc only on a failed request
		"pending": pending(), "error": last_error,
	})


## A 200 can still carry refusals: the backbone names every unlock whose achievement it has no definition for
## and applies the rest. Those are gone, and nothing else on this side would ever say so.
func _report_refused(res: GSResult) -> void:
	if res.value is Dictionary and (res.value as Dictionary).get("refused") is Array:
		GSLog.error(CHANNEL, "the backbone refused some unlocks; declare the catalogue first", {
			"refused": (res.value as Dictionary)["refused"], "defined": _defined,
		})


## Drops the batch in flight. ERROR every time: these unlocks are gone, and a refusal the backbone
## will not retry is usually a contract or a scope the operator can fix.
func _report_lost() -> void:
	dropped += _sending.size()
	GSLog.error(CHANNEL, "the backbone refused unlocks; they were dropped", {
		"dropped": _sending.size(), "error": last_error, "scope": SCOPE_WRITE,
	})
	_sending = []


## Reads a player's unlocks back from the backbone.
func fetch_player(player: String) -> GSResult:
	var backbone := _client()
	if backbone == null:
		return GSResult.fail(GSError.CODE_STATE, "No backbone client is available.")

	if not backbone.has_method("get_integration"):
		return GSResult.fail(
			GSError.CODE_UNSUPPORTED, "That client cannot make integration reads."
		)

	if not is_player_key(player):
		return GSResult.fail(
			GSError.CODE_INVALID, "That is not a player key."
		)

	var res: GSResult = await backbone.call(
		"get_integration", PLAYER_PATH, {"player": player}
	)
	return res


func pending() -> int:
	return _queue.size() + _sending.size()


func describe() -> Dictionary:
	return {
		"available": is_available(),
		"defined": _defined,
		"pending": pending(),
		"sent": sent,
		"dropped": dropped,
		"failures": failures,
		"last_error": last_error,
	}


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()
	out.append("achievement reporter: %d pending, %d sent, %d dropped, %d failures" % [
		pending(), sent, dropped, failures
	])
	if not is_available():
		out.append("  no backbone client; nothing is being reported")
	if last_error != "":
		out.append("  last error: %s" % last_error)
	return out
