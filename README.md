[![Achievements - GameSpice addon](https://raw.githubusercontent.com/gamespice-platform/achievements/main/docs/banner.png)](https://moddingcommunity.com/a/36-gs-achievements)

Achievements for Godot 4.7+, kept as data. You declare rules over per-player numbers once, and a dedicated server can check what a player has earned without loading any picture, icon or scene. Part of the [GameSpice](https://github.com/gamespice-platform) family.

GameSpice Achievements is a GameSpice addon under the MIT licence, built with Claude Code. Run `res://examples/achievements_selftest.tscn` headless to test it. It is not shelf software: the games in [Zee's Games](https://zeesgames.com) are built on the GameSpice addons and run on live servers, so players earn these achievements for real.

It supports counters, bests, tiers, hidden and secret entries, progress that is never misreported, a pluggable store (memory, a file per player, or SQL), a batched reporter for the TMC back end, and a signed points event reporter for [**GameSpice**](https://gamespice.net) app points.

Why data? An achievement whose condition lives inside the code that awards it cannot be listed, shown as progress, or checked against a save file. As data, a server can validate the whole catalogue at boot.

## Install / Getting started

1. Copy `addons/gs_achievements/` `addons/gs_core/` (from [GameSpice Core](https://github.com/gamespice-platform/core)) and `addons/gs_save/` (from [GameSpice Save](https://github.com/gamespice-platform/save)) into your project.
2. Enable gs-achievements in *Project > Project Settings > Plugins*.

```bash
git clone https://github.com/gamespice-platform/achievements
cp -r achievements/addons/gs_achievements your-project/addons/   # then enable the plugin
```

Optional, and never named in the source:

| Addon | What it adds |
| --- | --- |
| [GameSpice Stats](https://github.com/gamespice-platform/stats) | The natural source of the numbers, bridged by `GSAchievementStatsLink`. |
| [GameSpice Auth](https://github.com/gamespice-platform/auth) | The back-end client for reporting. |
| [GameSpice SQL](https://github.com/gamespice-platform/sql) | SQLite, Postgres or MySQL/MariaDB storage. |
| [GameSpice Cloud](https://github.com/gamespice-platform/cloud) | The RSA signature `GSPointsReporter` signs its batches with. |

## What it does

| Class | What it does |
| --- | --- |
| `GSAchievement` | One thing a player can earn, as a document that can be checked without loading anything. |
| `GSAchievementCatalogue` | Everything a game can award, declared once. |
| `GSAchievementProgress` | One player's numbers and what they have earned. |
| `GSAchievementReporter` | Sends unlocks to the TMC backbone, in batches, through a client it never names. |
| `GSAchievementRule` | One condition over one number: "kills at least 1000", "deaths at most 0". |
| `GSAchievementSqlSchema` | The two achievement tables, their statements and their row mapping, in one place. |
| `GSAchievementStatsLink` | Feeds a [GSAchievementTracker] from a GameSpice Stats tracker, without naming one. |
| `GSAchievementStore` | Where a player's progress lives. |
| `GSAchievementStoreFile` | One JSON file per player, under a directory. |
| `GSAchievementStoreMemory` | Progress held in memory and lost on exit. |
| `GSAchievementStoreSql` | Progress in real tables, in whichever SQL a GameSpice SQL driver speaks. |
| `GSAchievementTracker` | Holds what players have done, decides what they have earned, and says so. |

## Quick start

```gdscript
var catalogue := GSAchievementCatalogue.of([
    GSAchievement.counter(&"k10",  "First Blood", &"kills", 10),
    GSAchievement.counter(&"k100", "Centurion",   &"kills", 100),
    GSAchievement.make(&"flawless", "Flawless", [
        GSAchievementRule.make(&"round_wins", 1),
        GSAchievementRule.make(&"deaths", 0, GSAchievementRule.Op.AT_MOST),
    ]),
])

var tracker := GSAchievementTracker.new()
tracker.catalogue = catalogue
tracker.store = GSAchievementStoreFile.new("user://achievements")
tracker.unlocked.connect(func(player: String, a: GSAchievement) -> void:
    hud.toast("%s unlocked" % a.display_name))
add_child(tracker)

await tracker.begin(player_key)         # loads their lifetime numbers
tracker.record(player_key, &"kills", 1)
await tracker.end(player_key)           # saves
```

`record()` merges by the kind the rule declared: a counter adds, a best keeps the better value.

## Stores

| Store | Use it for |
| --- | --- |
| `GSAchievementStoreMemory` | Tests and throwaway sessions. |
| `GSAchievementStoreFile` | One file per player on disk. |
| `GSAchievementStoreSql` | Servers that share progress. Needs a GameSpice SQL driver. |

```gdscript
var store := GSAchievementStoreSql.new(driver)   # any gs-sql driver
await store.open()                                # creates or migrates its two tables
tracker.store = store
```

The SQL store keeps one row per held number and one row per unlock (`gs_achievement_values` and `gs_achievement_unlocks`; both table names are configurable). That makes "how many players earned this" a query. Saves are batched and serialised per player.

## With Stats

```gdscript
var link := GSAchievementStatsLink.new()
link.tracker = tracker
link.stats = stats_tracker
add_child(link)
```

GameSpice Stats reports a session total, but an achievement is about a lifetime. The link remembers a baseline and files only the difference, and treats a total that goes down as a new session.

## Showing achievements

```gdscript
for row in tracker.listing(player_key):
    print(row["name"], row.get("progress", row.get("unlocked")))
```

Hidden entries are left out until earned. Secret ones are listed without their description. The filtering happens in the tracker, so a withheld description is never sent to the client.

## Points events

A dedicated server reports what happened (a kill, a round won) and the site decides what it is worth. Nothing here sends an amount.

```gdscript
var cfg := GSPointsReporterConfig.new()
cfg.app_id = 12
cfg.server_id = 34
cfg.private_key_path = "/etc/mygame/points.pem"
var loaded := cfg.load_layered("")   # GS_POINTS_* and --points-* override
var points := GSPointsReporter.new()
add_child(points)
var configured := points.configure(cfg)   # fails loudly on a bad config or key
points.report(player_key, "kill", 1, {"humans": 10, "vsBot": false})
```

`report()` returns the eventId. `events_settled(results)` carries the site's answer for each event, and `batch_dropped(event_ids, error)` names events the site refused as a whole batch.

| Key | Meaning |
| --- | --- |
| `app_id`, `server_id` | Required. The app and this server on the site. |
| `private_key_path` / `private_key_pem` | The server's RSA private key (2048 bits or more). Set one of the two. |
| `flush_interval_secs` | Seconds between flushes. 0 = no timer; call `flush()` yourself. |
| `max_batch_events` | Events per signed request. 0 = unlimited. |
| `max_pending_events` | Events held while the site is unreachable. 0 = unlimited; past it `report()` fails. |

The app owner registers the server's public key once: `POST /api/app/v1/apps/:id/points/keys` with `{serverId, alg: "RSA_SHA256", publicKey}` (SPKI PEM). See [docs/design.md](docs/design.md#the-points-reporter).

## Site catalogue file

You can export a catalogue as the site's `gs-achievement-defs` JSON, so the site owner can import it from the dashboard. Run `tools/export_site_defs.gd` from your game project:

| Option | Meaning |
| --- | --- |
| `--source` | Script that holds the static method returning your `GSAchievementCatalogue`. |
| `--method` | Name of that method. |
| `--out` | Output file. Default `deployment/achievement-defs.json`. |
| `--game` | Pin the site app id. Left out by default so one file imports into any environment. |
| `--check` | Write nothing and exit 1 if the file is stale. |

`op` in a rule is one of `at_least`, `at_most`, `equals`, `not_equals`. `merge` is one of `sum`, `latest`, `highest`, `lowest`. Importing merges by `key`: achievements the file does not mention, and all unlocks, are kept.

## Test

```bash
godot --headless --path . --import
godot --headless --path . res://examples/achievements_selftest.tscn
godot --headless --path . res://examples/points_selftest.tscn   # needs gs-cloud linked into addons/
```

These run offline and exits non-zero on any failure. To test the SQL store against real SQLite, Postgres and MariaDB, link GameSpice SQL into `addons/` and run:

```bash
../gs-sql/tools/test_live.sh . res://examples/achievements_sql_live.tscn
```

## Used by

### Zee's Games

Zee's Games is a collection of games I made on GameSpice, for demonstration and for fun. They show what the platform can do, and they run on live servers you can join. Anybody can create games on GameSpice, and each addon is its own repository and can be used separately from the games and from the rest of GameSpice.

Every game in the collection vendors it:

- [Fatal Contact](https://zeesgames.com/fatal-contact)
- [Airdrift](https://zeesgames.com/airdrift)
- [Playlot](https://zeesgames.com/playlot)
- [Hungario](https://zeesgames.com/hungario)
- [Buses From Hell](https://zeesgames.com/buses-from-hell)
- [Smash Copter](https://zeesgames.com/smash-copter)
- [Zombie Zone](https://zeesgames.com/zombie-zone)
- [Hide n Seek](https://zeesgames.com/hide-n-seek)
- [Prop Hunt](https://zeesgames.com/prop-hunt)
- [Murder Mystery](https://zeesgames.com/murder-mystery)
- [Deathrun](https://zeesgames.com/deathrun)
- [Wipeout](https://zeesgames.com/wipeout)
- [Dangerous Delivery](https://zeesgames.com/dangerous-delivery)
- [Look At Me](https://zeesgames.com/look-at-me)

The whole collection is at [zeesgames.com](https://zeesgames.com).

## Documentation

- [`docs/design.md`](docs/design.md): Design.
- [`docs/history.md`](docs/history.md): History.

## Status

GameSpice is still a big work in progress and in active development. A lot of it works, but it is not ready yet.

GameSpice and the games built on it are now over 1.5 million lines of code as a whole. There is a lot to it, and that is a big part of why things take time. It is developed by one person right now, [gamemann](https://github.com/gamemann).

Expect rough edges and breaking changes. No dates are promised. Report problems on the [issue tracker](https://github.com/gamespice-platform/achievements/issues).

## Licence

MIT. See [LICENSE](LICENSE). Only the TMC back-end web infrastructure is not open source; if you use your own back end, you build that part yourself.
