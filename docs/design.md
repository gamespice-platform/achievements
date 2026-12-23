# Design

Why GameSpice Achievements is shaped the way it is, and why the obvious alternative is wrong in each case.

## What this is, and what it is not

A **stat** is a number about a player; gs-stats has those. An **achievement** is a condition over one or more of them, plus what it is called and what it is worth. Nothing here counts anything: the game counts, and this decides.

The two addons do not import each other, and this one carries its own values rather than GameSpice Stats' `GSStatsValues`, for the family reason (naming an absent `class_name` fails to parse) and for a real one: these are **lifetime** numbers and GameSpice Stats' are a **session**.

## The merge, borrowed on purpose

`GSAchievementRule.Merge` is the same four answers `GSStatsDef.Kind` gives, because the one thing every party touching a number has to agree on is what happens when a new reading meets an old one. If this addon answered it differently from the addon producing the numbers, a lifetime counter would be silently replaced by a session one. **The duplication is deliberate and both sides are tested directly**, exactly as `GSStatsDef.merge` and website-city's `PlayerStatMerge` are the same function written twice.

## The bridge is a class, not one `connect`

GameSpice Stats emits `recorded(player, stat, value)` where `value` is the player's running **session** total: its whole design is that a session is what a server counts and a delta is what it reports. Wiring that straight into `record()` adds the session total to the lifetime total on every reading: 1, then 3, then 6, then 10 after four kills.

`GSAchievementStatsLink` holds the last session value per player and stat and files the difference. A value that goes **down** is a new session, not a negative delta. Only `SUM` stats are differenced: a personal best is an absolute in both systems and differencing one would be meaningless.

A game that files stats under one key and achievements under another sets `link.key_map` (stats key to achievement key); a reading under a mapped key is filed, and differenced, under the mapped one.

## A player must be begun

`GSAchievementTracker.record` refuses a player who has not been loaded, with `CODE_STATE`. gs-stats begins a player implicitly and is right to: a session tracker starting from zero is starting from the truth. Here it would evaluate a returning player's lifetime achievements against a blank slate, awarding their first-kill achievement again and then writing that record back over the real one.

For the same reason **a store that cannot read is a failure, not an empty player**. Handing back a fresh `GSAchievementProgress` when a database is down gives a returning player a blank account and then saves it. And **a failed save leaves the dirty flag set**: clearing it is how a store that was briefly unavailable turns into progress quietly discarded at the next autosave.

## The index, and why the catalogue is a class

A reading arrives and something has to decide which achievements it could have moved. Walking the whole catalogue per reading is a hundred players times fifty stats times two hundred achievements, per second, on the busiest thing a server does. The catalogue builds `stat -> achievements` in `validate()` and the tracker evaluates only what the stat touches.

`validate()` also refuses:

- **Two achievements with one id.** The store is keyed by id, so earning either would mark both, for ever, in every save file written afterwards.
- **One stat read with two different merges.** A number cannot be both a running total and a personal best. Caught at boot, because the symptom otherwise is one of the two achievements never unlocking, for one player, on one server, with nothing erroring.
- **A tier with no series to be a tier of.**

## Details that look arbitrary and are not

- **A missing stat reads as zero**, which an `AT_MOST` rule is satisfied by. "Deaths at most zero" is earned by a player who has never been recorded dying. That is what the rule says and not always what its author meant; the self-test has a player earn a flawless-round achievement on their fifth kill so it is discovered here rather than in a bug report.
- **`AT_MOST` has no progress fraction.** "Deaths at most 0" is not 90% done at one death, and a bar drawn at 90% would be a lie. `has_progress()` says whether a bar can be drawn at all.
- **Progress with `require_all` is the mean of the requirements; without it, the best single one.** Any of them finishing is enough in the second case.
- **Hidden and secret are applied in `to_player_dictionary`, not in a UI.** A description withheld by the interface that drew it was still sent to the client, and a determined player reads it out of the packet.
- **Comparisons carry an epsilon.** A value summed a thousand times is not bit-identical to the same value summed in another order.
- **`merge_value` takes `has_current`.** A first reading of 12 seconds on a `LOWEST` stat is 12, not `min(12, 0.0)`: the bug that makes every player's best time zero the day the feature ships.
- **The stored points total is recounted on load.** It is a cache, and a catalogue whose values changed since the file was written makes it wrong.
- **The file store's name is a slug plus a hash of the whole key.** The slug alone is not unique: gs-timer once shipped exactly that, and two map names differing only in their last character shared one records file. The hash is also what stops a key of `../../etc/passwd` writing outside the directory.
- **The tracker defaults to a memory store.** A default that silently starts writing a file per player under `user://` on a dedicated server is one nobody notices until the disk is full.
- **`GSAchievementStoreFile` calls `GSWeb.sync_filesystem()` after every write**, because `user://` in a browser is an IndexedDB mirror. Otherwise nothing here is platform-specific: no socket and no thread.

## SQL storage, through GameSpice SQL

`GSAchievementStoreSql` is the store for a community whose servers share progress. It holds its driver **untyped** and asks it for `query`, `batch`, `upsert_sql`, `dialect` and `migrate`, so no file in the addon names a GameSpice SQL class and the addon parses without it. Its tables are `GSAchievementSqlSchema`'s plain-dictionary specs, rendered per dialect by the driver, and a database written by a newer build is refused at `open()` rather than read and saved back. A store that is not open fails the load with `CODE_STATE`.

- **Two narrow tables, not a JSON column.** A `progress` column holding the file store's document would be the shortest SQL store there is, and the one nobody can ask "how many have earned this" or "who was first" without parsing every row. `(achievement, unlocked_at)` is indexed for exactly that.
- **A load goes through `GSAchievementProgress.from_dictionary`**, the file store's own parser, so the two cannot disagree about what a progress is. The points total is not stored; the tracker recounts it on load.
- **A save is the whole progress, as one batch**: upsert every held number, insert-if-absent every unlock (an unlock's time is never rewritten), then delete what the progress no longer holds, which is how a revocation reaches the table. Deletes last, so a batch cut off on a driver without transactions leaves a superset rather than a player missing what they had.
- **Saves of one player are serialised**, and the snapshot is taken after the wait. The tracker saves on an unlock *without* awaiting (it is in the middle of a game's scoring) and the autosave saves the same player again; over a network the two can land in either order, and the older one landing second would delete the unlock the newer one just wrote. The suite's `SlowDriver` check fails with the wait removed.

## The backbone reporter

`GSAchievementReporter` speaks three routes that website-city serves (`src/app/api/integration/v1/achievements/*`, scopes `ACHIEVEMENTS_WRITE` and `ACHIEVEMENTS_READ`; enrolled servers get the write scope):

```
POST /api/integration/v1/achievements/define
POST /api/integration/v1/achievements/unlock
GET  /api/integration/v1/achievements/player
```

`define` sends the catalogue in this addon's own shape, `GSAchievement.to_dictionary()` (`id`, `require_all`, `icon`, rules as `{stat, op, value, merge}` with the lower-case names), and the site takes exactly that; it also accepts `key` for `id`, and ignores `app` because the credential names the owner. `unlock` uses the backbone's field names (`player`, `key`, `unlockedAt` in Unix seconds). The two sides were checked side by side: the site's schema test is fed bodies captured from this reporter over a real game's catalogue, and the reporter has been driven through GameSpice Auth's `GSBackboneClient` against a running site. Do that again after changing either side, because the family has twice found a reporter sending its own shape where a schema expected another (GameSpice Leaderboard's and GameSpice Stats'), and every request either would have made would have been refused.

Both writes are idempotent: a re-sent define changes nothing, and an unlock already on file only ever moves its time earlier. An unlock for an achievement the site has no definition for is named in `refused` on a 200 while the rest applies; `flush()` logs it at ERROR, because the tracker declares before it flushes and a refusal therefore means a define that failed or an id missing from the catalogue.

**The tracker drives the reporter; nothing else does.** With `report_to_backbone` on, `GSAchievementTracker` calls `report()` every `report_interval` seconds (10 by default): it declares the catalogue once (retried on a doubling delay while the backbone is unreachable, abandoned after a refusal it will not retry) and then flushes the queue. The tracker is the owner because it is the node a host already places and the family has no autoload to hang a timer on. Unlocks wait for the declaration: the site refuses one it has no definition for, and would never see it again. `await tracker.drain()` before shutting down, so the last round's unlocks are not left queued; GameSpice Game registers it with the server's `drain_fns`.

**Unlocks the site has not accepted survive a kill.** Every change to the queue is saved through GameSpice Core's `GSSpool`, under a hash of the integration token, and the next start with that credential sends them; the site ignores an unlock it already has. Nothing is saved without a token, on web, or where `user://` does not outlive the process.

**One bad unlock does not take its batch with it.** A batch the site calls invalid (400, 413, 422) is halved and sent again until the unlock at fault is alone, and only that one is dropped. After 16 refusals with nothing accepted between them the contract itself is broken, and batches are dropped whole.

The reporter refuses a `backbone:`-prefixed account id as a player key before it leaves the process, which is GameSpice Stats' rule and GameSpice User's reason: an operator must not be able to correlate their players across servers, and a report carrying an account uid would undo that from the reporting side.

## The points reporter

`GSPointsReporter` (a Node, configured by `GSPointsReporterConfig`) reports what happened on a dedicated server to Gamespice app points, as website-city's `docs/app-points.md` defines it:

```
POST /api/integration/v1/points/events      (POINTS_WRITE)
  { "batch": "<JSON text>", "sig": "<base64>" }
  batch = { "v": 1, "app", "server", "events": [ { "eventId", "eventKey", "player", "at", "count"?, "meta"?: { "humans"?, "vsBot"? } } ] }
```

**A game says what happened, never what it is worth.** The owner sets the amount for each event key on the site, so no amount is sent, and `report()` refuses any meta key other than `humans` and `vsBot`. Event keys, player keys, eventIds and counts are checked against the site's own patterns before anything is queued, so a mistake fails at the call that made it.

**Retries cannot pay twice.** Every event gets its eventId when it is reported (`<boot>:<seq>` unless the game passes its own, such as `match:round:seq`). Each batch is signed once and kept as the exact `{batch, sig}` pair until the site answers it, and a resend is those same bytes; the site deduplicates on (app, server, eventId). Only what the site never judged is resent: a network fault, a pause or limit of the client's own, a 408, 429 or 5xx, and the 400 `Unauthorized.` of a wrong clock (`GSAchievementReporter.should_retry`). Any other 4xx (`bad_batch`, 413 `batch_too_large`, `bad_signature`, `no_key`, `points_disabled`) would fail the same way for ever, so that batch is dropped, logged at ERROR and emitted as `batch_dropped`.

**Signing is GameSpice Cloud's.** The batch is signed with `GSCloudSignature.sign` (RSA PKCS#1 v1.5 over SHA-256, base64), found by class name at run time, so this addon still loads without GameSpice Cloud; a host can set `signer` instead. Godot has no Ed25519, so the key the owner registers must be RSA, at least 2048 bits, with alg `RSA_SHA256`. `configure()` test-signs at boot, so a bad key fails there and not on the first kill.

**Wire contract** (website-city docs/app-points.md). The reporter signs the batch text byte for byte and resends it unchanged until the site answers, so a retry is never a second payment:

```
POST /api/integration/v1/points/events                (POINTS_WRITE)
  { "batch": "<JSON text, signed byte for byte>", "sig": "<base64>" }
  batch = { "v": 1, "app": <id>, "server": <id>,
            "events": [ { "eventId", "eventKey", "player", "at",
                          "count"?, "meta"?: { "humans"?, "vsBot"? } }, ... ] }
  -> { "ok": true, "accepted": n, "duplicate": n, "refused": n,
       "results": [ { "eventId", "status", "amount"?, "ledgerId"?, "code"? }, ... ] }
```

The owner sets the amounts on the site, so no event carries one and `report()` refuses a meta key it does not know. Signing goes through GameSpice Cloud's `GSCloudSignature.sign` (RSA-SHA256), reached by name so this addon still loads without GameSpice Cloud; `signer` replaces it.

**Server only.** `report()` refuses on a web build and on a multiplayer client. Clients never report and never send amounts.

**No silent limits.** `max_batch_events` and `max_pending_events` are 0 for unlimited; negative values fail `validate()`. A full queue makes `report()` fail with `CODE_STATE` and an ERROR log, and nothing already held is dropped. Keep `max_batch_events` at or under the site's `appPoints.maxEventsPerBatch`.

**Unsent events survive a crash.** With `persist_queue` on (the default) every queued event, sealed batch and answer is appended to a journal, one JSON line each, at `queue_path` (default `user://gs_points/queue-<app>-<server>.jsonl`). The next `configure()` on the same file queues what was never answered ahead of anything new: a sealed batch as the same signed bytes, an unsealed event with the same eventId, so the site's (app, server, eventId) dedup makes a replay harmless. Appending keeps `report()` cheap while the site is away; the file is rewritten at load and removed once nothing is pending. A torn last line from a crash mid-write is skipped. A journal that cannot be written is an ERROR once and `journal_error` in `describe()`; the events are still held in memory and sent. Give each server process its own file.

**Registering the key is an owner step.** The app owner registers the server's public key (SPKI PEM, the `public` half of `GSCloudSignature.generate_keypair()`) with `POST /api/app/v1/apps/:id/points/keys` and `{serverId, alg: "RSA_SHA256", publicKey}`. Registering it automatically at enrolment is not built. The private key stays on the server: give it by `private_key_path`, or by `private_key_pem` from code. `private_key_pem` is a sensitive key and is refused from the environment and the command line.

## Deliberately not here

- **Art, toasts and a list screen.** `listing()` gives you rows; GameSpice UI gives you somewhere to put them. `icon_id` is an id this addon never resolves.
- **Counting.** The game counts, or GameSpice Stats does.
- **"Gold implies silver".** Nothing enforces that a higher tier awards the lower ones. A game that wants it states both as rules; the alternative is an achievement whose condition is another achievement, and a store holding one and not the other then disagrees with itself.
- **Cross-server totals.** A tracker is one deployment's. Two servers sharing progress share a `GSAchievementStore`, which is the seam that exists for it; `GSAchievementStoreSql` over one database is the one that ships.
- **Anti-cheat.** A server that files a reading is trusted to have meant it. Nothing here can tell an earned kill from an invented one, and pretending otherwise would be worse than saying so.
