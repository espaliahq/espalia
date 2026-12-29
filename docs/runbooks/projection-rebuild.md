# Runbook: Rebuilding a Projection

Use this when a code change makes a projection's current read model state inconsistent with how the projection *would* now compute it from the event stream. Predeploy migrations handle schema; rebuilds handle **logic**.

> **Production data is live.** Read [Production safety](#production-safety) before running any rebuild against production.

> **See also:** [docs/guidelines/event-sourcing.md](../guidelines/event-sourcing.md) for the projection contract, `CODE_VERSION` bump rules, and the upcaster-vs-rebuild decision.

## Production safety

| Rule | What to do |
|---|---|
| **Snapshot first, always** | Take a manual Postgres snapshot via the Render dashboard before any `reset!` / `rebuild`. Verify the timestamp. The daily auto-backup may be up to 24h stale — do not rely on it as the sole line of defence. |
| **Rehearse before running on prod** | If a staging environment exists, run the same rebuild there against a recent prod snapshot. Today there is no staging — instead, run the projection's round-trip test locally (`test/support/projection_replay.rb` helpers) and rely on the canary-tenant step below. Stand up staging before any high-risk rebuild. |
| **Canary tenant first** | Run `events:projections:rebuild[<name>,<canary_tenant_id>]` against one low-impact tenant. Eyeball their UI / API surfaces. Only then run the global form. Single-tenant rebuild does **not** stamp `projection_versions`; the global form does. |
| **Quiesce writes for high-churn projections** | For `PublishedState` / `CurrentAssessment` under load, pause command handlers or run during a quiet window. Live events arriving mid-replay get projected by the live subscriber *and* counted by the task — same event applied twice. |
| **Rollback is restore-from-snapshot** | Events are immutable; the event store doesn't need rolling back. Read models do. Rollback = restore the snapshot you took in step 1. The round-trip test (per projection) guarantees a clean rebuild reproduces identical state. |
| **No `mark_rebuilt` without rebuilding** | The escape valve writes the current `CODE_VERSION` to the DB *without* doing the rebuild. Footgun. Only use when you have verifiably rebuilt by other means (e.g. via a one-off data migration). |
| **RES event store integrity check** | Before any rebuild: `Rails.configuration.event_store.read.limit(1).count > 0` and a sample event has `:tenant_id` in metadata. A corrupted event store produces garbage read models AND stamps a clean version row — a trap. |

## How the predeploy guard works

Every replayable projection declares `CODE_VERSION` (integer). The `projection_versions(name PK, version, applied_at)` table records the last version each projection was rebuilt at. Predeploy ([bin/render-predeploy](../../bin/render-predeploy)) runs `events:projections:verify` after migrations — if any projection's `CODE_VERSION` constant differs from the row in `projection_versions`, behind it or ahead of it, predeploy exits non-zero and Render aborts the deploy.

Just before `verify`, `events:projections:stamp_if_no_events` resets and stamps any never-stamped projection while none of its handled events exist in the store. A rebuild would replay nothing, so a newly registered projection over new event types needs no deploy step. It stamps nothing while another projection is stale, and never stamps a `CODE_VERSION` bump.

Earlier, at step 2b, `events:reconcile` adopts a projection whose table a release used to write directly: once its reconciler has made the stream hold what the table holds, for every tenant, the projection is stamped without a reset. Like `stamp_if_no_events`, it stamps only a projection with no stamp at all. See [event-sourcing.md](../guidelines/event-sourcing.md#moving-a-plain-table-onto-a-tenant-stream).

**A failed predeploy stops only the service that runs it.** The web service's predeploy runs the migrations and the steps above. The worker's, [bin/render-worker-predeploy](../../bin/render-worker-predeploy), only waits until no migration is pending, so a worker release never runs against a schema it predates. Render may start the two deploys in either order, so the worker checks every 15 seconds for up to 25 minutes, under Render's 30-minute pre-deploy cap. Migrations land at step 2, before any rebuild, so a long rebuild never makes the worker wait longer. On a deploy with no migrations the check passes at once. The script cuts off a check that hangs with coreutils `timeout` (`gtimeout` where Homebrew installs it), and refuses to start on a host with neither.

If web's verify fails after its migrations, the worker goes live on the new commit while web stays on the old one. Each later commit retries and fails the same way until the stamp is fixed. Migrations have run by then, so the old web release must work against the new schema, which an additive migration allows.

**When the worker's wait runs out**, its deploy fails and the worker keeps running its last good release. The check also fails when the app can't boot or the database can't be reached, and then it waits the full 25 minutes too. Read the lines the worker log prints at the end. Each database not ready gets a line: how many migrations are pending and the first one, that no schema is loaded yet, or that it can't be reached yet. A check that hangs is cut off at the limit, and the log says the check was still running. Any other failure shows its own error. To recover:

1. If the log shows an error other than pending migrations, fix that and redeploy the worker. Otherwise, find out why web's migrations didn't land: its deploy failed before step 2, it is still queued behind another deploy, or step 1 or 2 ran long.
2. Fix web's deploy and let it finish.
3. Redeploy the worker on the same commit from the Render dashboard, or let the next commit deploy it.

The version is a human-decided signal: bump it when handler logic or `reset!` semantics change in a way that requires reprocessing past events. See [event-sourcing.md](../guidelines/event-sourcing.md) for bump rules.

## When you need a rebuild

| Change | Rebuild needed? |
|---|---|
| Added a column to a read model, populated by future events only | No — backfill via SQL or skip |
| Added a column whose value depends on past events | Yes — bump `CODE_VERSION` |
| Changed handler logic (different field written, new derivation) | Yes — bump `CODE_VERSION` |
| Added a new projection that needs historical state | Yes — initial backfill |
| Added a new projection whose event types have no events yet | No — predeploy stamps it |
| Renamed an event field | No — add an upcaster |
| New read-model index | No — DDL only, predeploy covers it |

If you're not sure, run the projection's round-trip test locally (`test/support/projection_replay.rb`) — it snapshots read-model state, replays, and diffs. When staging exists, prefer rebuilding there against a prod snapshot.

A rebuild reads the event store and writes read models, so it never needs the Org Graph structure cache touched. A task that changes the structure stream other than by appending to it needs the cache turned off in every process: deleting, moving or rewriting an event (`overwrite`, or SQL on its data). Each process checks only where its entry's last event sits, so it misses any such change, a rewrite of that event included. It can go on serving the old structure to reads and commands alike, and a command appends events planned from it. So such a task is an operator step, never a migration or a predeploy task ([event-store.md → Loading Aggregates](../architecture/event-store.md#loading-aggregates)):

1. Set `ORG_GRAPH_STRUCTURE_CACHE=off` and restart the web and worker services. Wait until no instance started before is still running, and close every console or runner started before. In a fresh console, `Rails.configuration.x.org_graph_structure_cache[:enabled]` should be `false`; only the exact value `off` turns it off.
2. Make the change from a Rails process started with the variable off, inside one transaction that first takes the structure stream's exclusive lock. The lock is a transaction-level advisory lock and the stream is per tenant, so set the tenant, then open the transaction, then take the lock:

   ```ruby
   ActsAsTenant.with_tenant(tenant) do
     ActiveRecord::Base.transaction do
       OrgGraph::Repository.new.lock_structure
       # the change
     end
   end
   ```

   Every structure command takes that lock before it loads the stream, so none can load before your change and append after it, planned from the old history. Raw SQL alone takes no lock and leaves that gap. Most of that tenant's person-fact writes take the same lock shared, so they wait for your whole transaction. Keep the change short.

   Editing a person's stream in the Org Graph follows the same rule, in the order the code takes the locks: in the same transaction, take the structure lock first (`lock_structure(shared: true)` is enough when you change only that person's stream), then `OrgGraph::Repository.new.lock_person(person_id)`.
3. Rebuild the Org Graph projections the change touches.
4. Remove the variable and restart the services.

## When you must NOT rebuild

The sync handlers in [config/initializers/rails_event_store.rb](../../config/initializers/rails_event_store.rb) marked with `MUST NOT be registered as a projection` (`PersonEnrollmentSync`, `AutoEnrollNewAssignments`) dispatch domain commands. Replaying them would re-fire enrollments against already-enrolled people and raise from the aggregate. The `Projections::Registry::REPLAYABLE` allowlist excludes them by design.

## Writes that refuse during a rebuild

A rebuild empties a projection's tables for each tenant, then replays them. A write that planned from those tables meanwhile would decide from an empty or half-built list. Retiring a unit once ended nobody's membership this way, because the member list it read was still being replayed ([#173](https://github.com/espaliahq/espalia/issues/173)).

So the writers that plan from those tables refuse while the projection they read is rebuilt. Each takes a shared advisory lock on the same key a rebuild holds exclusively (`ProjectionVersion.unless_rebuilding`):

| Writer | Refuses while rebuilding |
|---|---|
| Retiring a unit, applying a succession | `org_graph/members` |
| The HRIS level mirror, handing a level over or back | `org_graph/members` or `org_graph/structure` |
| An HRIS sync's Org Graph writes (people, leavings, the mirror) | `org_graph/structure` |
| Writing the upcoming leaving dates on their day (`OrgGraph::ApplyUpcomingLeavingsJob`), which skips the tenant until the next run | `org_graph/upcoming_leavings` or `org_graph/structure` |
| Any change to the unit types: adding, renaming or removing one, saying where it can sit, or changing its provider | `org_graph/history` or `org_graph/structure` |
| Giving a unit its own structure, withdrawing it, changing either back, or moving a unit into one | `org_graph/history` or `org_graph/structure` |
| Changing a plan's unit: its name, type or place (`team_planning_set_unit`) | `org_graph/structure` |
| Adding, ending or moving a membership, or confirming one | `org_graph/structure` |
| Feeding Person Development from the Org Graph: each reconcile, the sweep, the cut-over | `person_development/current_assessment`, `assessment_cycles/current_state` or `frameworks/published_state` |

So:

- a write during a rebuild refuses at once. A person sees "The Org Graph is being rebuilt; try again in a minute." over the web or MCP.
- during a structure rebuild, the Units view, each of its drawers and the unit and structure write tools give everyone that message, admins and Org Graph editors included, since the view and the rights it checks read the owners and units the rebuild replays. A rebuild that starts after that check can still refuse a later step of the same request; trying again once it ends succeeds.
- during a structure rebuild, an admin or an Org Graph editor can still confirm a person fact that reads no unit, such as a level. Anyone else, a unit owner included, gets the message, since their right to confirm reads the owners the rebuild replays. Confirming a membership gives everyone the message.
- during a structure rebuild, an admin or an Org Graph editor who opens someone they could mark as left lands on the leaving page (`/tenant/org_graph/people/:id/leaving/new`) instead of the drawer, and can record the leaving there. The page reads no unit. Anyone else, and anyone opening a person already marked as left, gets the message as before. `org_graph_record_leaving` works for the same people over MCP.
- a tool that needs approval in the app, such as `org_graph_add_level`, still returns its review link during a rebuild. The refusal comes when the person approves it, and the approval stays pending, to approve again once the rebuild ends.
- a refused write answers 503 with `Retry-After: 60` to a JSON request, a Turbo Frame or a rating cell, which says why in place. A full page goes back with the message as an alert. MCP answers with the message as a parameter error.
- a framework page still loads while a rebuild holds its stream: building a missing explorer graph only reads the framework's events.
- an HRIS sync during a rebuild still updates people's rows, and counts what it held back apart from the errors: `levels_skipped_while_rebuilding` for a mirror refused by a members rebuild, `people_skipped_while_rebuilding` for the people it wrote nothing for during a structure rebuild, and `leavings_held_while_rebuilding` for the leavers the absence brake held back meanwhile. A leaver HiBob holds keeps their assignment until the next sync writes `PersonLeft` and the feed offboards them.
- a fed tenant's reconcile during one of those three rebuilds is refused. When an Org Graph change set it off, the handler queues `OrgGraph::PersonDevelopmentReconcileJob` once the write commits, one job per refused event. The job runs again about once a minute until the rebuild ends, 60 runs at most. A job still refused on its last run gives up with one error report, which is expected. In an HRIS sync, the result's `person_development` counts each refused event under `retried`. A sweep skips everyone and counts them under `skipped_while_rebuilding`. The first sweep after the rebuild, after a sync or the daily one, catches up anyone left behind. The Person Development cut-over refuses to start.
- a plan's unit type check skips during a structure rebuild, and says so. `team_planning_attention` lists `misfits` under `unchecked`, and the Checks tab reads "Unit types not checked: the Org Graph is being rebuilt. Try again in a minute." in place of "Everything fits". `team_planning_units` and `team_planning_scenario_map` list `unit_types` under `unchecked` and give each unit the type the plan holds, which can be its type on the base date ([#515](https://github.com/espaliahq/espalia/issues/515)).
- a rebuild that starts during a write waits for it, up to a limit, then stops. A structure rebuild waits for a running HRIS sync, HiBob fetch included. See [When a rebuild stops](#when-a-rebuild-stops).

**The guard covers only rebuilds that start after it ships.** A rebuild that runs in the same deploy as the guard, through `REBUILD_ON_DEPLOY`, runs while the old release still serves traffic, and the old release takes no lock. Rebuild `org_graph/members` or `org_graph/structure` in a quiet window until one deploy carrying the guard has gone out.

## When a rebuild stops

A rebuild never queues for a lock. Postgres makes a later shared request wait behind a queued exclusive one, so a queued rebuild would refuse every write for as long as it waited. It tries instead, backing off between tries, and stops with `ProjectionVersion::LockUnavailable` when its limit runs out. The message says what it had already changed. A stop never moves the stamp, so the predeploy guard still sees the projection as stale.

| Lock | Limit | Who holds it | What a stop leaves |
|---|---|---|---|
| A projection's own lock (`with_operation_lock`), and a global replay's lock on a tenant's streams | 10 minutes (`REBUILD_WAIT`) | Another rebuild, or a write that plans from the projection. An HRIS sync holds it through its HiBob fetch. | Nothing reset |
| One stream's lock, in a rebuild that goes a stream at a time (`person_development/current_assessment`, `frameworks/published_state`) | 30 seconds per stream (`STREAM_WAIT`) | A write to that stream. A framework publish or a cycle close holds every stream it writes to until its transaction commits. | Streams already rebuilt keep their new rows, and the rest keep their old |

Run the rebuild again once the write that held the lock has ended: after the sync, the publish or the cycle close. A stream-at-a-time rebuild resets and replays each stream whole, so the streams it already rebuilt come out the same the second time.

A replay that fails after the own-reset projections ran leaves them rebuilt; rerun it.

A global replay holds its tenant's streams lock on its database connection. If its process is cut off without closing that connection, the tenant's writes keep refusing until the database drops the connection.

### An orphan cycle

A `person_development/current_assessment` rebuild stops with `ArgumentError` when it finds a person's cycle progress for a cycle whose stream has no `CycleDefined` event. That is an orphan cycle: its rows name a cycle the event store never defined, so the rebuild can't tell which stream's lock covers them, and it won't delete them without one. Streams already rebuilt keep their new rows, the orphan's rows stay, and the stamp is unchanged. Clearing an orphan cycle's rows is a production write: don't make it without the maintainer's word.

## Deploy choreography

Because predeploy hard-fails on a stale projection, a `CODE_VERSION` bump can't ship until the rebuild has stamped the version row. Render's pre-deploy phase runs against the **new image**; the Shell tab and one-off jobs run against the **currently-deployed image**. Three viable paths:

### Path A — single deploy with `REBUILD_ON_DEPLOY` (default)

Use when the rebuild fits comfortably inside the predeploy window (small to medium projections).

1. PR bumps `CODE_VERSION` and ships the handler change.
2. **Before triggering the deploy**, set the env var on the Render web service:
   ```
   REBUILD_ON_DEPLOY=frameworks/published_state
   ```
   Comma-separated for multiple projections.
3. Trigger the deploy. Predeploy script:
   - Runs migrations.
   - Sees `REBUILD_ON_DEPLOY`, runs `events:projections:rebuild_if_stale[<name>]` for each (against the new image): a rebuild only when the stamped version is behind `CODE_VERSION`. This stamps `projection_versions`.
   - Runs `events:projections:verify` — passes.
   - Traffic swaps.
4. **Remove the env var** after deploy succeeds (it lives in the `espalia-shared` env group on Render (an existing deployment may keep an older group name)). A forgotten variable is inert once the stamp is current, but keep the group honest.

**The rebuild is a visible outage window.** Predeploy runs against the production database while the previous release is still serving traffic, and a rebuild starts by truncating the projection's tables. For `person_development/current_assessment` that is every rating, assignment and progress row: for the one to two minutes the replay takes, every assessment in the app reads as empty, then fills back in. Schedule a deploy that rebuilds accordingly, and never leave the variable set — it was once left for four deploys and each one blanked assessments (2026-09-15).

**A name the release doesn't register is skipped, unless the store has stamped it.** `rebuild_if_stale` warns `Skipping <name>: this release doesn't register it`, lists the registered names, and goes on to the next name, so a typo or a name set ahead of its release doesn't block the deploy. A name with a row in `projection_versions` fails the deploy instead, as a rollback. See [A name the release doesn't register](#a-name-the-release-doesnt-register).

**An event the old release projects after the rebuild escapes it.** `events:projections:rebuild` stamps `projection_versions` as soon as its last tenant's replay ends, but the old release keeps serving, and keeps projecting with its old handlers, until it stops. An event recorded in that gap is projected the old way under the new stamp. Later deploys don't replay it: `events:projections:rebuild_if_stale` skips a projection whose stamp matches `CODE_VERSION`, and `verify` passes. So run the rebuild when nobody is writing the event types the change touches. Once the old release has stopped, count every event the projection handles recorded since the rebuild started. Count them all, not only the types whose handler changed: an old handler can get an unchanged type wrong too, as when it inserts a row without a column the new code fills.

```
bin/rails runner 'puts Rails.configuration.event_store.read
  .of_type(Projections::Registry.fetch("<name>").handled_events)
  .newer_than(<when the rebuild started, in UTC>).count'
```

Zero means nothing to do. Otherwise rebuild once more on the new release, in a quiet window: `bin/rails "events:projections:rebuild[<name>]"`. That rebuild is an outage window like the first.

**Once the rebuild stamps the new version, the previous release can't deploy to web again.** Web's predeploy finds a stamp ahead of its own `CODE_VERSION`: `rebuild_if_stale` leaves a newer stamp alone, and `verify` refuses the mismatch. That holds even when the new release fails after the stamp and before traffic swaps; then, once a fixed release is live, count and rebuild that projection as above, since its stamp no longer prompts a rebuild. A previous release already serving keeps serving, but a redeploy of it stops at web's predeploy. The worker's predeploy runs no `verify` ([a failed predeploy stops only the service that runs it](#how-the-predeploy-guard-works)), so the same redeploy puts the previous release live on the worker, where its jobs project with the old handlers under the new stamp, and no later deploy's `rebuild_if_stale` replays those rows. Don't roll back. To recover, deploy a release that holds the new handlers, then count the projection's events since the rebuild began, as above, and if there are any run `bin/rails "events:projections:rebuild[<name>]"` on that release. So each new rollout record says where its rollback stops: at the stamp, as here, or later, when the new release writes something the old one can't read.

**A rebuild that fails part-way leaves some tenants rebuilt.** `events:projections:rebuild` goes a tenant at a time, and `Projections::Replayer.rebuild` commits each tenant on its own, so a failure keeps the tenants already finished on their new rows and the rest on their old. A projection that rebuilds a stream at a time (`Projections::Replayer::EXCEPTIONS`) splits the same way within a tenant. The stamp doesn't move, so `verify` fails. The service that runs the rebuild stays on the old release, but any service that doesn't run it goes live on the new one ([a failed predeploy stops only the service that runs it](#how-the-predeploy-guard-works)). Until the rerun, a reader of the old release sees each finished tenant as the new handlers project it and every other tenant as before. Anything the old release computes from the projection, beyond its rows, still follows the old rules, so the two can disagree on a finished tenant. Both releases project new events meanwhile, each with its own handlers and onto whichever rows the tenant holds: the old handlers onto a finished tenant's new rows, and the new handlers onto an unfinished tenant's old ones. Fix the cause and deploy again: the stamp is still behind, so `rebuild_if_stale` rebuilds every tenant from the start, and the count above runs from that rebuild's start.

#### Recorded: `person_development/evidence_collection` v4 and `person_development/evidence_suggestions` v3 (evidence on an archived capability stays, waiting to be placed, [#616](https://github.com/espaliahq/espalia/issues/616))

Path A: `REBUILD_ON_DEPLOY=person_development/evidence_collection,person_development/evidence_suggestions`, removed once the deploy is live. No migration. Before v4, a publish that archived the capability holding an item's last link withdrew the item as orphaned. Now the item stays active with no link, so it is unplaced, and its origin columns keep the cell it was first given on until its next placement, which becomes the origin. That cell is not always the retired one, so reads take the retired cell from the archived link. The rebuild brings back every item withdrawn that way: each shows again on its person's Feedback to place list on the hub and in the assessment's unplaced notice. An item a split left with no link is still withdrawn. The suggestions rebuild closes every open suggestion on a capability an earlier publish archived or split, so neither the hub nor `assessments_evidence_suggestions_list` shows one that accepting would refuse. A dismissal or an acceptance recorded after the publish still stands, with its reason. A peer system that already took in a restored item as withdrawn keeps its copy withdrawn, as its importer never revives one ([#1287](https://github.com/espaliahq/espalia/issues/1287)). Nothing else changes here.

**Once the stamp moves, roll forward, not back,** as for every bump above.

#### Recorded: `org_graph/history` v10 (an end move naming a withdrawal of a withdrawal, [#1225](https://github.com/espaliahq/espalia/issues/1225))

Path A: `REBUILD_ON_DEPLOY=org_graph/history`, removed once the deploy is live. No migration. Before v9, a change back that withdrew a same-day withdrawal began a period of its own, and end moves written then name it. v9 folds it as bringing back the change that withdrawal took, so no period carries that name, and the end move fell back to the first period ending on its day. Now it moves the period of the change brought back, or else the latest ending on that day, which is the period the end move was written for. It moves none once that change back is itself withdrawn, and an end move changing back a cap moves the period the cap moved, whatever period it names. Values change only for a unit with two periods ending on one day, where an end move written before v9 names such a change back. An end move naming no period still moves the first. Members rows hold no ended period, so Members keeps v5.

**Once the stamp moves, roll forward, not back,** as for every bump above.

#### Recorded: `org_graph/history` v9 and `org_graph/members` v5 (changing back a change back that withdrew a part restored on a later day, [#1045](https://github.com/espaliahq/espalia/issues/1045))

Path A: `REBUILD_ON_DEPLOY=org_graph/history,org_graph/members`, removed once the deploy is live. No migration. Values change for one shape only: a change back that withdraws a same-day change back, where the part that one withdrew had been restored on a later day. The previous release refuses to write one, so a stream holds one only where it was written before that refusal. History also changes the event a row names on any chain where a change back withdraws a same-day change back, restored later or not. The row names the change brought back, where it named the change back that brought it. Its values and dates stay as they are. Members rows hold no event, so every stream without the later-day shape rebuilds to the members rows it holds now.

The two rebuild one after the other, and each refuses the writes the History v5 and Members v4 entry lists while it runs.

**Once such a change back has been written, roll forward, not back.** The previous release folds it as a fresh change: the membership would start on its date, and History would keep the restoration's steps the change back brought back. Rolling back the image while the new stamps stand fails predeploy. To recover, deploy a release that holds this one's fold, then run `bin/rails "events:projections:rebuild[org_graph/history]"` and `bin/rails "events:projections:rebuild[org_graph/members]"`.

#### Recorded: `org_graph/upcoming_leavings` v1 (a leaving date sent before its day, [#1149](https://github.com/espaliahq/espalia/issues/1149))

Path A: `REBUILD_ON_DEPLOY=org_graph/upcoming_leavings`, removed once the deploy is live. The projection is new and writes `org_upcoming_leavings`. It handles `PersonLeft`, `PersonReturned` and `PersonForgotten` to clear a row, and the store already holds those, so `stamp_if_no_events` won't stamp it and `verify` fails until it is rebuilt. The table starts empty, and no stored event adds a row: only `UpcomingLeavingDateRecorded` does, and nothing writes it until the release after this one ([#943](https://github.com/espaliahq/espalia/issues/943)). So the rebuild leaves the table empty.

#### Recorded: `account_grants/account_flags` v3 ties an unlinked account to its person

Path A: `REBUILD_ON_DEPLOY=account_grants/account_flags`, removed once the deploy is live. The projection now also writes `tenant_users.tied_person_id`: an unlink with reason `cleared` or `forgotten` ties the account to the person it was linked to, an admin's unlink clears the tie, and `AccountTiedToPerson` sets one. Its reset writes each tie as the stream holds it, cleared included, as nothing else writes the column. The rebuild ties every account a past unlink left with no person, so one tied to someone the tenant no longer admits stops being admitted as the rebuild reaches its tenant.

**Before you deploy it,** run `bin/rails accounts:tied_memberships` with this release's code against the database, from a one-off shell. It needs no migration and writes nothing. It reads the grants streams in a read-only transaction and prints, per tenant, how many memberships with no person the rebuild stops admitting, how many of them are admins, whether that leaves the tenant no admitted admin, and their ids. It prints `none` when the rebuild stops admitting no one. If a tenant would be left with no admitted admin, give it one first, then run the task again and see `an admitted admin remains` for it. Either make an admitted member an admin, or link the admin membership to an admitted person. Saving the person's address does not link it. `Person#ensure_user!` in this release reads `tenant_users.tied_person_id`, so add the column first: run `bin/rails db:migrate` with this release's code from a one-off shell. It only adds the column and its index, empty until the rebuild fills them, and the previous release ignores it. Then, from a one-off shell, give the person the login's address and run `Person#ensure_user!` on them, which links the membership as `provisioned`. Check that it returned the membership's login, and that `TenantUser.find(<id>)` now has their `person_id` and is in `TenantUser.admitted`. A membership tied to someone forgotten, or whose row is gone, can't be linked: `Person#ensure_user!` ends it and links a fresh plain member in its place, so make that member, or another admitted member, an admin.

The previous release writes no tie. An unlink it records after the rebuild leaves its account untied until the next rebuild, so count the gap's events as above.

#### Recorded: `org_graph/people_columns` resets to where each stream ends, with no bump

No `CODE_VERSION` bump and no `REBUILD_ON_DEPLOY`. The reset folds each recorded person's stream through the handlers' own code and writes the three columns in one statement. Its replay then writes nothing, and a rebuild ends on the same columns as before. The replayer still counts every event it reads, but for this projection the reset writes the columns and the replay writes none of them.

A rebuild shares the Org Graph structure's lock, then takes one person's, in a short transaction per person. Each person's columns go from their old values straight to where their stream ends, so no step admits someone the rebuild ends by refusing. A change to the structure holds the rebuild back until it commits.

The people cut-over folds the same way inside its own transaction, holding the structure's lock exclusively until it commits. No write to anyone's stream lands while it runs, so none is lost, and Org Graph writes in that tenant wait for it. Measured locally, a cut-over of 300 recorded people took 3.2 seconds (100 took 1.1 and 500 took 5.0), about 10 ms a person. On a tenant's first sync the lock lasts through the whole first-sync transaction, the Person Development cut-over included.

#### Recorded: planning inputs stop the catch-up, then drop `updated_by_id` ([#539](https://github.com/espaliahq/espalia/issues/539) a4 and a4b), 2026-11-25

No rebuild and no `CODE_VERSION` bump. a4 changes what commands do, not what the projection writes from an event.

**a4** removes the catch-up a command ran before it decided, and the `pay_bands:<tenant>` lock. The models ignore `updated_by_id`. Deploy it only onto a release that holds a1, which went live at 03:27Z on 2026-11-25. While the previous release still serves, it takes the list lock and then the stream lock; a4 takes the stream lock alone, so neither waits on the other in a cycle. The reconciler still runs at steps 2b and 6. A row that still names an account in `updated_by_id` is recorded under that account's person, and the reconciler then clears the column. An account that has been forgotten, or has no membership in the tenant, has no person to record, so the row reads "Changed on" with a date and no name, as the screens show any change no one is named on. We accept that: the account is gone, and naming no one beats naming the wrong person. Only `events:reconcile` names the column, so a4 keeps serving once a4b drops it.

**Before a4b**, once a4 is live, you can check that no row still names an account. This prints one count per table and nothing else:

```bash
bin/rails runner 'TenantPlanningInputs::Rows::TABLES.each_key { |t| puts "#{t}: #{TenantPlanningInputs::Rows.model(t).where.not(updated_by_id: nil).count}" }'
```

Every count should be 0. If one isn't, run `bin/rails events:reconcile`: it records each such row under its account's person and clears the column. The count is optional, since a4b's migration counts the same rows and refuses to drop anything while one remains. A refused predeploy leaves a4 serving with the column intact; run `events:reconcile` on a4 and deploy again.

**a4b** drops `updated_by_id`, its foreign keys and its indexes from the five tables. Deploy it only once a4 is live. It also removes the reconciler's read and clearing of the column, the one thing a4 keeps for legacy rows.

**After a4b deploys, never roll back to a4 or a release before it.** Releases before a4 name `updated_by_id` while they serve, and the column is gone. a4 itself serves without it, but its predeploy `events:reconcile` reads the column, so a redeploy of a4 stops at predeploy with a4b still serving. To undo a4b, roll forward with a fix.

**The release after a4b** ([#583](https://github.com/espaliahq/espalia/issues/583)) stops the models ignoring `updated_by_id`. Deploy a4b first and confirm its migration ran; do not skip to this release. A deployment that jumps from before a4b straight to it can have the migration refuse while its worker goes live without the ignore, which is the hazard the ignore was kept for.

#### Recorded: `org_graph/history` v4 (a corrected return replaces the one before it, [#856](https://github.com/espaliahq/espalia/issues/856))

Path A: `REBUILD_ON_DEPLOY=org_graph/history`, removed once the deploy is live. History writes different rows for three shapes: two returns in a row, where the later one replaces the earlier; a return dated before the person's pending record, which holds them employed from the return; and a return dated before an earlier absence, which now erases that absence along with the leaving it follows. Each shape needs a `PersonReturned`, and every stream without one rebuilds to the rows it holds now. While it runs, History's readers see the old rows until the new ones commit. Every write that stores an event History reads refuses: people's status and facts, memberships, units, and an HRIS sync's Org Graph writes, as well as the unit type and structure changes in [Writes that refuse during a rebuild](#writes-that-refuse-during-a-rebuild).

#### Recorded: `org_graph/history` v5 and `org_graph/members` v4 (withdrawing a change withdraws its change backs, [#1005](https://github.com/espaliahq/espalia/issues/1005))

Path A: `REBUILD_ON_DEPLOY=org_graph/history,org_graph/members`, removed once the deploy is live. Both write different rows for one shape: a change back dated on its target's day, where the target had been changed back and restored before. The restoration is now withdrawn with the target, so the fact reads as it did before the target: History's rows carry the event that put that value, and a membership keeps the start it had. A withdrawn change that changed nothing now withdraws its own change backs in Members too, as it already did in History. Every stream without such a chain rebuilds to the rows it holds now.

The two rebuild one after the other, and each refuses only while it runs:

- While History rebuilds, every write that stores an event History reads refuses, as for History v4, along with the writers [Writes that refuse during a rebuild](#writes-that-refuse-during-a-rebuild) lists for it.
- While Members rebuilds, a write refuses only if it stores a membership event (a membership set, ended, moved or end moved), or it is a writer that table lists for `org_graph/members`: retiring a unit, applying a succession, and the HRIS level mirror or a level handover. Other Org Graph writes, such as a title or status change, go through.

**Deploy when nobody is changing Org Graph facts back.** The rule that [an event the old release projects after the rebuild escapes it](#path-a--single-deploy-with-rebuild_on_deploy-default) applies, with one narrowing: count only change backs. History v5 and Members v4 change only how a change back is projected and add no column, so every other event projects the same on both releases. The previous release still accepts change backs one at a time, and for whole requests of other shapes. Once the previous release has stopped, count those recorded since the History rebuild started. The command only reads:

```
bin/rails runner 'names = %w[org_graph/history org_graph/members]
  types = names.flat_map { Projections::Registry.fetch(it).handled_events }.uniq
  puts Rails.configuration.event_store.read.of_type(types)
    .newer_than(<when the History rebuild started, in UTC>)
    .count { it.data[:changed_back_id].present? }'
```

Zero means nothing to do. Otherwise rebuild both on the new release, in a quiet window: `bin/rails "events:projections:rebuild[org_graph/history]"`, then `bin/rails "events:projections:rebuild[org_graph/members]"`. `rebuild_if_stale` won't do it, since both stamps are current. Do the same if the Members rebuild fails and a retry skips the History rebuild already stamped: count from that first History rebuild's start.

**Once a request's change back over a restored part has been accepted, roll forward, not back.** v3's Members fold reads such a change back's last inverse as a fresh membership, so the membership would start on the change back's date. It isn't only a rebuild that does this: Members refolds a person from their stream at every change back that withdraws something, so the previous release rewrites the start at that person's next one. `verify` passes, since the code is behind the stamp, not ahead of it. If a rollback can't be avoided, restore the snapshot, and once this release serves again, run `bin/rails "events:projections:rebuild[org_graph/members]"` by hand.

#### Recorded: `org_graph/history` v6 (a period that begins on the day the one before it ended shows in full, [#1009](https://github.com/espaliahq/espalia/issues/1009))

Path A: `REBUILD_ON_DEPLOY=org_graph/history`, removed once the deploy is live. History writes different rows for one shape: a person set in a unit, or moved into it, on the day their earlier period there ended. The later period now runs its whole length, where before it ended after its first day. Every stream without that shape rebuilds to the rows it holds now. Members stays at v4: an end move never changes a membership someone holds, so its rows don't change. If one deploy carries this and History v5 together, one rebuild covers both, and both counts after it apply. An end move that names its period (`period_entered_by`) is new with this release, so no stored event carries it. A stored end move that changes back a cap reads as moving the period that cap moved, and any other reads by the day it moves from, as before. So a change back the previous release records while both serve replays to the right period here. While it runs, History's readers see the old rows until the new ones commit, and the writes listed under [Writes that refuse during a rebuild](#writes-that-refuse-during-a-rebuild) refuse.

**A retirement the previous release records while both serve misses a cap.** That release doesn't cap a period whose cap would land on the last day of another of the person's periods in the unit, which happens when the period began on the day the earlier one ended. No rebuild adds the missing event.

**A change back the previous release records while both serve can end a period early.** When it changes back a retirement whose caps this release wrote, that release lifts an earlier period no later than two days before the person's next period in the unit began, where this release lifts it to the end its cap recorded. So when the next period began the day after the earlier one ended, the earlier one ends a day short. The lift stores that day, so no rebuild corrects it.

Once the previous release has stopped, count the retirements and reinstatements recorded since the rebuild started. It reads and writes nothing else:

```
bin/rails runner 'puts Rails.configuration.event_store.read
  .of_type(OrgGraph::Events::UnitRetired, OrgGraph::Events::UnitReinstated)
  .newer_than(<when the rebuild started, in UTC>).count'
```

Zero means nothing to do. Take each reinstatement found to the maintainers. For each retirement found, change the retirement back from its unit's activity, then retire the unit again on the same day; this release caps every period through the normal commands. The unit is live between the two commands, so run the second straight after the first, and check the unit's activity shows the new retirement. If that retirement is refused, the refusal names what stands in the way, such as a unit or member someone added in between. Move or end that through the normal commands, then retire the unit again on the same day. If the change back is refused, the refusal names what stands in the way, such as a later change to the unit. Change that back first, newest first, then the retirement, retire the unit again and redo the later changes. If any of them is refused too, leave the retirement as it is and take it to the maintainers. Never edit the stored events.

**Once this release has capped two of a person's periods to one day, roll forward, not back.** It caps both when a person rejoined a unit on the day their earlier period there ended and the unit was retired on or before that day. The previous release finds an end move's period by the day it moves from, so when the retirement is changed back it reads the later period's lift as moving the earlier one, which ends on the same day: the earlier period takes the later one's end, and the later one stays capped. History shows those rows, and the previous release's next end move for that person and unit starts from them. Members is unaffected, since no held membership changes. The stored events stay right, because this release reads each lift by the cap it changes back. If a rollback can't be avoided, run `bin/rails "events:projections:rebuild[org_graph/history]"` by hand once this release serves again, and take any end move the previous release wrote for such a pair to the maintainers. That includes a corrected leaving date: the previous release names no period when it moves an end to one, so the move lands on the earlier period, and no rebuild can tell which period it meant.

#### Recorded: suggestions stop the catch-up ([#539](https://github.com/espaliahq/espalia/issues/539) c5), with no bump

No rebuild and no `CODE_VERSION` bump. c5 removes the catch-up a suggestion command and a framework migration ran before they decided, and the `evidence_suggestions` reconciler leaves `events:reconcile`. Deploy it only onto a release that holds c3's writes, where nothing writes `evidence_placement_suggestions` outside its projection.

**Never upgrade to c5 straight from a release before c3's writes ([#577](https://github.com/espaliahq/espalia/pull/577)).** Their reconciler was the only step that recorded the table's rows on the streams and adopted `person_development/evidence_suggestions` without a reset. Without it, a database with no suggestion events yet has the projection reset and stamped at step 4, which deletes every suggestion and dismissal reason. One that has some fails `verify` and keeps the previous release serving. Deploy c3's writes or c4 first, then c5.

#### Recorded: no linking back to `AccountGrants` ([#539](https://github.com/espaliahq/espalia/issues/539) b3), with no bump

No `CODE_VERSION` bump and no `REBUILD_ON_DEPLOY`. `AccountGrants::Repository` stops linking grants back into the old stream and reads `TenantAccountGrants` without the lock. Linking an account no longer records what the column says first.

**Deploy this only onto a release that holds [PR #566](https://github.com/espaliahq/espalia/pull/566), and confirm that release is serving before you start.** An older release reads the old stream without the lock and writes links only to the column, which this one would no longer record before linking.

While the previous release still serves, its editor and planner lists read the old stream, so they miss a grant this release gives or takes back until that release next writes one. Nothing authorizes from those lists. A rollback heals at the previous release's next grant command, which links the missing grants back.

#### Recorded: `account_grants/account_flags` v2 takes the link to a person ([#539](https://github.com/espaliahq/espalia/issues/539) b2), 2026-11-24

Path A: `REBUILD_ON_DEPLOY=account_grants/account_flags`, removed once the deploy is live. The projection now also writes `tenant_users.person_id` from `AccountLinkedToPerson` and `AccountUnlinkedFromPerson`. Its reset sets a link the stream records and keeps one it doesn't. A link to a person since destroyed stays as the table has it, which is clear.

The order matters. Step 2b runs the new `account_links` reconciler, which records every live link as `already_held`. Step 3 then rebuilds, and its reset leaves every link where the table has it. The previous release changes a link in only three ways, and a reset between steps 2b and 3 keeps each as the table has it. It links an account with no person, which the stream doesn't record, so the reset keeps it. It erases an account, which marks the account forgotten, and the reset touches only live accounts. And it destroys a person, which clears the column, and the reset finds no person to restore. Step 6 then records each: an erased link as an unlink with reason `forgotten`. No quiet window is needed. One race remains: the previous release's `Person#ensure_user!` saves a link without rereading the account, so if step 2b records another link to that account in between, the reset puts the recorded link back. That release loses one of the two links in this race anyway, and the table and the stream still agree afterwards.

**After any direct fix to `tenant_users.person_id`, run `events:reconcile` before anything links that person.** A link checks the stream, not the column. Until the reconciler records the fix, a link to that person still finds the account the stream names and refuses with `LinkTaken`.

**Deploy this only onto a release that holds [PR #561](https://github.com/espaliahq/espalia/pull/561).** That release loads both link events and ignores them in `AccountFlags`, so it keeps serving while step 2b writes them.

**If this deploys together with [#550](https://github.com/espaliahq/espalia/issues/550),** set `REBUILD_ON_DEPLOY=person_development/current_assessment,account_grants/account_flags`. That deploy blanks every assessment while it runs, as the #550 entry below says. If #550 deployed first and the variable was removed, set it again to `account_grants/account_flags`.

#### Recorded: `person_development/current_assessment` v11 (agreeing a cell vets its carried ratings, [#550](https://github.com/espaliahq/espalia/issues/550))

Path A: `REBUILD_ON_DEPLOY=person_development/current_assessment`, removed once the deploy is live. `AssessmentAligned` and `AlignmentCleared` now refresh the completion stamps when the cell is at the assessed level and a side is carried. The rebuild stamps `self_completed_at` and `manager_completed_at` on a participation whose carried cells were agreed, at the time of the agreement that completed the side. Nothing else changes: no rating, status or alignment row differs.

Coverage is counted against the role's cells as the framework stands today, as it already is for a rating event. So a participation agreed under an earlier framework version stays unstamped if its role has since gained a capability at that level, and the cohort funnel reads it the same way.

This projection's rebuild blanks every assessment while it runs, as above. Deploy in a quiet window and take the snapshot first. Until the rebuild, a participation agreed before this release keeps empty stamps. Everything that reads them shows it as unfinished: the Team Assessments chips and the Home card's "Ready for alignment" after a lens start, the calibration population badge, and the `self_completed_at` / `manager_completed_at` that `assessments_get`, `reporting_cycle_cohort` and `assessments_timeline` report. The cohort funnel and the calibration readiness card read the ratings, so they already count it.

**Nobody may start alignment, agree a cell or clear an agreed value from the start of the deploy until traffic swaps.** The rebuild runs in predeploy while the previous release still serves. That release's handlers don't refresh the stamps, and nothing replays an event it projects after the rebuild has passed it. So an agreement or a clear on a carried cell in that window leaves that participation's stamps as they were. Nothing blocks those writes: the quiet window is the safeguard, and this is a rule for the operator, not a guard in the code.

After the swap, count what slipped through, from the time the deploy started:

```
bin/rails runner 'puts Rails.configuration.event_store.read
  .of_type([PersonDevelopment::Events::AssessmentAligned, PersonDevelopment::Events::AlignmentCleared])
  .newer_than(Time.utc(2026, 11, 24, 6, 0)).count'
```

Zero means nothing to do. Otherwise the stamps of those participations may be stale. One refreshes at its next rating or at its next agreement on a carried cell; to settle them all, rebuild again from the Shell on the new release, in the next quiet window: `bin/rails "events:projections:rebuild[person_development/current_assessment]"`. A stale stamp misreports only what the paragraph above lists; no rating or agreed value is affected.

Measured on the seeded dev database (194 handled events, one tenant): 4.7 s, Rails boot included.

#### Recorded: `account_grants/account_flags` takes the role, with no bump ([#540](https://github.com/espaliahq/espalia/issues/540)), 2026-11-24

No `CODE_VERSION` bump and no `REBUILD_ON_DEPLOY`. The projection now also writes `tenant_users.role` from `AccountRoleSet`, and its reset keeps a role the stream doesn't record. No role event exists before this deploy, and the `account_roles` reconciler records every account's role at step 2b and again at step 6. A rebuild at step 3 would gain nothing, and would undo a role the previous release changed between steps 2b and 3. Step 6 records that change instead.

**Deploy this only onto a release that holds [PR #560](https://github.com/espaliahq/espalia/pull/560), and confirm that release is serving before you start.** Step 2b writes role events to `TenantAccountGrants` while the previous release still serves. A release without #560 has no class for them, so every grant command it runs fails until the deploy ends, and rolling back leaves it failing.

#### Recorded: `account_grants/account_flags` v1 (grants as events, [#539](https://github.com/espaliahq/espalia/issues/539)), 2026-11-23

Path A: `REBUILD_ON_DEPLOY=account_grants/account_flags`, removed once the deploy is live. The projection is new and now the only writer of `tenant_users.org_graph_editor` and `tenant_users.team_planner`.

Predeploy step 2b, `account_grants:reconcile` (since renamed `events:reconcile`), first records each flag already set as an `already_held` event with no grantor, an account with no person included. The rebuild's reset then sets both flags on every live account to what the stream holds, in one statement, and its replay changes nothing. So no grant is ever cleared, and a rebuild that stops part way leaves the flags right. Step 6 runs the task again and records any grant the previous release gave or took back after the rebuild. If the task fails for any tenant, it fails the deploy before the rebuild.

**On this first deploy, nobody may add or remove an editor or a planner between step 2b and step 3.** The previous release writes only the flag, and the reset sets the flags from the events step 2b wrote, so a change in those seconds is undone. After step 3 it is safe: step 6 records it, and a later command on that account first records what its flag says. Later deploys don't need the rule, since the release they replace writes events.

Forgetting the variable is safe. Step 4 finds events for a projection that was never stamped, so it resets nothing, `verify` fails and the previous release keeps serving. Set the variable and deploy again.

**Since `events:reconcile`, a database that still lacks this stamp needs neither the variable nor the rule.** Step 2b records the flags and then adopts the projection, stamping it without a reset, so step 3 logs that it is already current and skips the rebuild. Step 6 records any change the previous release made in between.

#### Recorded: `tenant_settings/retention` v1 (retention settings as events, [#539](https://github.com/espaliahq/espalia/issues/539)), 2026-11-24

No variable. The projection is new and the only writer of `tenant_retention_settings`. Step 2b records whatever each tenant's `org_graph_config` holds for retention and scheduled forgetting as `already_held` events with no actor, then adopts the projection, so step 3 has nothing to rebuild. A tenant still at the defaults gets no events and no row, which is what a replay writes. Step 6 records any change the previous release made in between, and a command in the new release records it first too. Track C's c2b removed that reconciler and the keys it read, so a deploy from c2b on records nothing at step 2b.

Forgetting reads only the `tenant_retention_settings` row. While c1 served, it asked both the row and the JSON, and scheduled a tenant only when both said so, by the longer period; c2 stopped reading the JSON. See [org-graph-forgetting.md → Where the settings live](org-graph-forgetting.md#where-the-settings-live).

#### Recorded: `org_graph/structure` v4 (a move or type change withdrawn on its own day, [#1019](https://github.com/espaliahq/espalia/issues/1019))

Path A: `REBUILD_ON_DEPLOY=org_graph/structure`, removed once the deploy is live. No migration. A move or type change changed back on its own day is now withdrawn with every change back traced to it, as History reads it, so its unit's row takes the parent and type the rest of its events give. The rebuild changes two kinds of row. A unit whose move or type change was changed back on its own day, then restored, can take a different parent or type. A unit whose move was changed back on its own day, restored or not, dates its parent (`parent_effective_on`) from its creation or its last standing move, where before it took the day of the change back. Every other row is unchanged. To check, count `org_units` by `parent_id` and `level_id` before and after: the counts differ only for the first kind. They don't show the second, as the parent stays the same.

**Don't roll back past this release once it has rebuilt.** The previous release can't read a withdrawn chain. Replayed there, a move changed back on its own day, restored on a later day and then changed back again on its first day keeps the unit under the restored parent, which this release withdraws. Rolling back the image while the v4 stamp stands fails predeploy instead, and restoring a read-model snapshot doesn't help, since the next replay reads the same events. To recover, deploy a release that holds this one's fold, and rebuild from the event stream.

No pause is needed, for the reasons the v3 entry gives: the serving release refuses unit type and structure writes while it rebuilds, and an HRIS sync skips the people it would write.

#### Recorded: `org_graph/structure` v3 (a copied type remembers its source, [#494](https://github.com/espaliahq/espalia/issues/494))

Path A: `REBUILD_ON_DEPLOY=org_graph/structure`, removed once the deploy is live. The migration adds `org_taxonomy_levels.copied_from_level_id`, and the rebuild fills it from each declaration that copied a structure. A plan then names the copy a misfit unit would take: "Here its type would be Crew". Every other column is unchanged.

No pause is needed. The serving release already refuses every unit type and structure write with "The Org Graph is being rebuilt; try again in a minute.", and an HRIS sync skips the people it would write and counts them under `people_skipped_while_rebuilding`. Changing a plan's unit refuses only from this release on, so a plan edit in the window between predeploy and traffic swap decides from a half-built type list.

Writers that neither refuse nor skip, and why that is safe:

- creating, renaming, moving or retiring an Org Graph unit that declares no structure. The aggregate decides from its own events.
- retiring a plan's unit, or setting its succession. Neither judges a type.
- creating a plan with a scope, or changing one. A unit still being replayed is refused as unknown, so these refuse more, never accept wrongly.

While it runs:

- a plan's Checks tab judges unit types from a half-built list, and doesn't say so: the previous release serves it, and has no "not checked" line. A later rebuild of this projection, served by this release, reads "Unit types not checked" instead.
- Settings and the unit drawer can show no unit types until it ends.
- `org_graph_sources` can misname a type's provider.

Measured on the seeded dev database (20 handled events, every tenant): about 2 s, Rails boot included.

#### Recorded: `frameworks/published_state` v4 (a rebuild stops at each publish)

Path A: `REBUILD_ON_DEPLOY=frameworks/published_state`, removed once the deploy is live. A replayed publish used to rebuild the framework from its whole stream, so a framework whose stream ends in an open draft took that draft's shape changes (a new level, an added or archived capability) into its published version. Each publish now rebuilds only up to itself, and this rebuild drops what earlier rebuilds leaked; every other framework is unchanged. Measured on the seeded dev database (271 handled events, one tenant): about 3 s, Rails boot included. While it runs, frameworks read as empty.

#### Recorded: `team_planning/scenarios` v3 and `team_planning/history` v3 (removed scenarios, [#340](https://github.com/espaliahq/espalia/issues/340); split dates, [#426](https://github.com/espaliahq/espalia/issues/426))

Path A: `REBUILD_ON_DEPLOY=team_planning/scenarios,team_planning/history`, removed once the deploy is live. The scenarios rebuild records every past removal in `team_planning_removed_scenarios`; the history rebuild counts what each held into `team_planning_removed_scenario_tallies`, and moves a split step's date edits to its agreed part. Don't remove a scenario or split a step from the start of the deploy until traffic swaps. The previous release's v2 handlers record no removal and leave a split step's date edits on the original scenario, so a removal or split made in that window stays wrong until a later rebuild. Other writes need not pause: both projections are synchronous, and each handler applies an event once, however often it sees it. While the scenarios rebuild runs, plan pages show no scenarios, so deploy when nobody is planning. Both need `active_record_encryption`, as v2 did.

#### Recorded: `team_planning/plans` v2 and `team_planning/scenarios` v2 (sealed names, [#209](https://github.com/espaliahq/espalia/issues/209))

Path A: `REBUILD_ON_DEPLOY=team_planning/plans,team_planning/scenarios`, removed once the deploy is live. The migration turns both `name` columns into jsonb and marks every name removed; the rebuild seals each name under its plan's key. A baseline scenario stores no name and reads "Baseline".

Plan and scenario names are now encrypted, so creating, renaming, forking or listing a plan, and this rebuild, need `active_record_encryption` in the credentials, as HRIS credentials already do. Without them the rebuild raises `PlanKeyStore::Unavailable` and the predeploy stops.

The predeploy changes the columns while the previous release still serves. Until traffic swaps, that release shows plan names as `{"removed"=>true}`, and creating, renaming or forking a plan fails. Plan lists read as empty while the rebuild runs. Deploy when nobody is planning.

Names written before [#209](https://github.com/espaliahq/espalia/issues/209) sit in the event store in clear. After the deploy, run `bin/rails team_planning:names:dry_run` for the counts, then `bin/rails team_planning:names:seal` while no one is renaming a plan: the task takes no lock a rename waits on. It seals them in place and rebuilds both projections per tenant itself. See "The one rewrite" in [shreddable-fields-design.md](../team-planning/shreddable-fields-design.md). Rolling back past this deploy is unsafe once the task has run: an older release reads a sealed name as Base64.

#### Recorded: `org_graph/members` v3 (withdrawn changes leave the member list, [#165](https://github.com/espaliahq/espalia/issues/165))

Path A: `REBUILD_ON_DEPLOY=org_graph/members`, removed once the deploy is live. The rebuild changes only memberships whose history holds a change-back dated on the day of the change it reverses. Such a membership now reads as though the change never happened: its terms are the ones history shows for today, its `effective_on` is the date of the last change that still stands, and a changed-back ending keeps `member_since` from before the ending. Row ids derive from the person and the unit, so they stay put. Every other row is unchanged. The projection reads only person streams, so the window scales with each tenant's membership history; while it runs, member lists read as empty.

#### Recorded: `org_graph/unit_activity` v3 (a handover in the unit's feed, [#122](https://github.com/espaliahq/espalia/issues/122))

Path A: `REBUILD_ON_DEPLOY=org_graph/unit_activity`, removed once the deploy is live. The rebuild adds one entry for each `UnitHandedOver` already in the store, under its handover's cause, and changes no other row: entry ids derive from the event and the unit, so they stay put. The new entry changes how that cause reads. A handover that read "changed the terms of 5 people" now reads "handed it to HiBob, read from work.team", since moving members to the new provider on the same terms earns no phrase of its own. A tenant that has never handed a level over reads exactly as before. The seeded dev database holds no Org Graph events, so there was nothing to time; the projection reads only Org Graph streams, so the window scales with each tenant's Org Graph history, not its assessments. While it runs, unit feeds read as empty.

#### Recorded: `org_graph/unit_activity` v4 (a corrected return reads as a correction, [#1073](https://github.com/espaliahq/espalia/issues/1073))

Path A: `REBUILD_ON_DEPLOY=org_graph/unit_activity`, removed once the deploy is live. The rebuild rewrites each return someone marked in Espalia that replaced an earlier one, and changes no other row: entry ids derive from the event and the unit, so they stay put. Such an entry now reads "Corrected X's return from 2 Mar 2026 to 9 Mar 2026" in place of "Marked X as returned on 9 Mar 2026". The earlier date shows only when the return it replaced has an entry of its own; for a return a provider supplied it reads "Corrected X's return to 9 Mar 2026". A forgotten person's correction keeps no earlier date. While it runs, the organisation's feed reads as empty, and the forgetting run skips anyone due, who stay due for the next run.

[An event the previous release projects after the rebuild escapes it](#path-a--single-deploy-with-rebuild_on_deploy-default). Here that means a person the previous release forgets in that window keeps the replaced date on their corrected return, since that release's handlers don't clear it. A corrected return the previous release records in that window reads as a plain return too. Once the previous release has stopped, count every event the projection handles recorded since the rebuild began, as above, not only `PersonForgotten`; if there are any, run `bin/rails "events:projections:rebuild[org_graph/unit_activity]"` again on the new release, in a quiet window, which rewrites them. Whoever deploys makes sure nobody forgets a person by hand until the previous release has stopped.

Rollback stops at the stamp, [as for any version bump](#path-a--single-deploy-with-rebuild_on_deploy-default): once the rebuild has stamped v4, a redeploy of the previous release stops at web's predeploy but goes live on the worker. If that happens, roll forward, and have nobody forget a person by hand until the count and rebuild above have run on that release.

#### Recorded: `person_development/current_assessment` v8 (per-role alignment, ADR-22)

Path A: `REBUILD_ON_DEPLOY=person_development/current_assessment`, removed from the shared env group once the deploy is live. What the rebuild changes:

- It **backfills `assessment_cycle_role_alignments`** — one row per historical alignment, all of them the home role's, marked `whole_assessment` (they froze every cell and still do). Without the rows the read side would freeze only the home role's cells while the aggregate freezes all of them, and a lens-only pill would render editable over a write the aggregate refuses — `events:projections:verify` blocks exactly that deploy.
- It **re-derives `started`**: a participation whose only human ratings were made through a lens (`via_role_id`, phase 2) on cells the home role doesn't read goes back to `enrolled`. Ratings made on the record keep starting it whatever the framework says today. The cohort report and the list's chips read it.

Measured on the seeded dev database (7,298 handled events, one tenant): **~45 s wall** for `events:projections:rebuild[person_development/current_assessment]`, Rails boot included (about 6 ms an event; the `started` check adds a role-scope read only until a participation has started). Scale that by the production event count (pre-flight step 4) before choosing Path A: every assessment reads as empty for that long while the previous release serves traffic, so deploy in a quiet window.

#### Recorded: `person_development/current_assessment` v9 (home role at the join)

Path A, as v8. The rebuild fills `assessment_cycle_progress.joined_role_id` / `joined_level_id` from the assignment at each `JoinedAssessmentCycle`, then files a role-less (pre-ADR-22) alignment start, completion or re-open under that role and level, as the aggregate does. Only a participant whose role or level changed mid-cycle in a cycle with such an event reads differently: their historical alignment row moves to the role and level they joined at, still `home`. A progress row with no `joined_role_id` falls back to the enrollment snapshot, the v8 behaviour.

Measured on the seeded dev database (7,734 handled events, one tenant): **57 s wall**, Rails boot included.

#### Recorded: `person_development/current_assessment` v10 (home pinned at alignment)

Path A, as v8. The rebuild fills `assessment_cycle_progress.home_role_id` / `home_level_id` and `person_framework_assignments.current_cycle_id` from the projection's own events: the home starts at the join and moves with each transfer or promotion until the cycle's first alignment starts. Every alignment and rating is judged against that home as it stood at the event, never against the enrollment snapshot. Only a participant with a mid-cycle role or level change reads differently:

- **A transfer or promotion before alignment:** a role-less (pre-ADR-22) alignment now belongs to the new role and level. v9 filed it under the join role.
- **A transfer after alignment started:** the alignment stays the home one, and the progress row follows it. v9 judged it against the final snapshot, so it went to `home: false` and progress missed the start.
- **A lens rating before a transfer:** it is judged against the home at the time, so `started` matches what live wrote.

`joined_role_id` / `joined_level_id` are ignored from v10 and dropped once no deployed release writes them.

**After the deploy, check that the snapshot agrees.** Before v10, `ParticipantRoleSync` moved the enrollment snapshot even after alignment had started. Any such participation still has a snapshot naming the new role while the aggregate and the projection hold the alignment's. Readers of the snapshot (`RoleScope.home_role_ids`, `AssessmentPolicy#home_role?`, `Disclosure`, the command handler's default role) then disagree with the record. This lists them; it should return nothing:

```sql
SELECT e.tenant_id, e.cycle_id, e.person_id, e.role_id AS snapshot_role_id, p.home_role_id
FROM assessment_cycle_enrollments e
JOIN assessment_cycle_progress p ON p.cycle_id = e.cycle_id AND p.person_id = e.person_id
JOIN assessment_cycles c ON c.cycle_id = e.cycle_id
WHERE c.status = 'open' AND e.status = 'enrolled' AND p.home_role_id IS DISTINCT FROM e.role_id;
```

For each row it returns, move the snapshot back to the record's home. The aggregate's guards still apply (cycle open, person enrolled), and `ParticipantRoleSync` is not involved:

```ruby
ActsAsTenant.with_tenant(Tenant.find(tenant_id)) do
  progress = AssessmentCycleProgress.find_by!(cycle_id: cycle_id, person_id: person_id)
  AssessmentCycles::CommandHandler.new.update_participant_role(
    cycle_id, person_id, progress.home_role_id, progress.home_level_id, reason: "home_pinned"
  )
end
```

Measured on the seeded dev database (7,734 handled events, one tenant): **63–83 s wall** over three runs, Rails boot included; main's v9 took 65 s on the same run, so v10 costs nothing extra.

### A name the release doesn't register

`REBUILD_ON_DEPLOY` lives in a shared env group and is set ahead of a deploy, so it can name a projection the deploying release doesn't register. `rebuild_if_stale` checks `projection_versions` for that name, and does one of two things.

**No row: it skips the name.** The log shows `Skipping <name>: this release doesn't register it, and nothing has stamped it`, then the registered names. Step 3 goes on to the next name, and `verify` still fails the deploy if any registered projection isn't stamped at its `CODE_VERSION`, so a skip can't let a stale projection through. This is a misspelled name, or one a later release adds. Correct the spelling, or leave the name for the release that registers it; nothing needs recovering.

**A row: it fails the deploy.** The log shows `<name> is stamped at version <n>, but this release doesn't register it`. A newer release registered that projection and stamped it, so the data is newer than the release and this deploy is a rollback. Step 3 exits non-zero and Render aborts web's deploy before `verify`. Web keeps serving its previous release, but the worker still goes live on the commit being deployed ([a failed predeploy stops only the service that runs it](#how-the-predeploy-guard-works)), and its jobs don't project that projection's events. Step 3 runs the names in order, so a stale name listed before this one has already been rebuilt and stamped. To recover:

1. Deploy a release that registers the projection: the newer release, or a fix on top of it.
2. Once the older worker has stopped, run `bin/rails "events:projections:rebuild[<name>]"` for each projection the newer release stamped. A count can't stand in here: a projection that `stamp_if_no_events` or `events:reconcile` stamped had no rebuild to count from, and the older worker never projected its events.
3. If a stale name came before this one, its stamp is now current, so later deploys won't rebuild it, but the previous web release went on projecting its events with the old handlers. Once the fixed deploy is live and the previous web release has stopped, find the first failed deploy whose log shows `rebuilding.` for that name, count the projection's events recorded since that line, as [the escape note under Path A](#path-a--single-deploy-with-rebuild_on_deploy-default) says, and if there are any run `bin/rails "events:projections:rebuild[<name>]"`.

**To roll back on purpose**, remove the name from `REBUILD_ON_DEPLOY` first, then deploy the older release. The guard only reads the variable, so the deploy then goes through, and while the older release serves, nothing projects that projection's events. When the newer release returns, its stamp is still current, so neither `rebuild_if_stale` nor `verify` rebuilds it: run `bin/rails "events:projections:rebuild[<name>]"` once the older worker has stopped. A rollback with the name absent from the variable passes the same way, so check every projection the newer release added before rolling back past it.

The same failure follows a release that removed a projection from the registry, since its row stays in `projection_versions`: drop the name from the variable.

### Path B — two-stage deploy (large rebuilds)

Use when the rebuild won't fit in predeploy's window (Render's default is generous but not unlimited; check Render docs for your plan).

1. **PR 1**: ship the handler change with **no `CODE_VERSION` bump**. Predeploy passes (no mismatch). New code goes live.
2. Open Render Shell against the new web container, run:
   ```bash
   bin/rails "events:projections:rebuild[<name>]"
   ```
   This stamps `projection_versions` at the current (still-old) version. Live events between code-swap and rebuild-complete get projected by the new code; replay reapplies them idempotently. This is the one rebuild — and the one outage window — Path B costs.
3. **Promote the stamp** to the version PR 2 will declare, in the same shell:
   ```bash
   bin/rails "events:projections:mark_rebuilt[<name>,<new CODE_VERSION>]"
   ```
   The rebuilt state was produced by the handler code PR 2 ships, so it *is* that version's state; the stamp just says so before the constant catches up. Stamps only move forward, so a typo cannot regress one.
4. **PR 2**: bump `CODE_VERSION` to the promoted value. Predeploy's `verify` sees stamp == code and passes. Do **not** set `REBUILD_ON_DEPLOY` — with the stamp promoted, `rebuild_if_stale` would skip anyway, but leaving the variable off keeps the env group honest.

Skipping step 3 is safe but expensive: PR 2's predeploy would then find the stamp behind and run the whole rebuild again inside the deploy window — the second outage Path B exists to avoid.

### Path C — surgical single-tenant rebuild

For targeted fixes (data corruption on one tenant, framework-specific bug), use the two-arg form:

```bash
bin/rails "events:projections:rebuild[<name>,<tenant_id>]"
```

This does NOT stamp `projection_versions` — it's an operational fix, not a "production-grade rebuild for this version". A subsequent global rebuild stamps as normal.

### Path D — rebuild everything (bulk recovery)

For full recovery after a major event-store restore, a fresh environment seed, or a sweeping refactor that touches every projection:

```bash
bin/rails events:projections:rebuild_all
```

Under the hood this calls `Projections::GlobalReplayer.replay_all`: it truncates every projection's read models up front, then makes a **single pass** over the event store filtered by `of_type(<every handled event class>)`, dispatching each event to every interested projection in global insertion order. After all tenants are processed, it stamps `projection_versions` for every projection.

Why one pass beats N passes:

- Cross-projection causality is structural. `PersonEnrolled` (cycles) is applied before any PD event that depends on cycle state, because that's the order they were persisted live. No "rebuild dependency order" mental model required.
- Reads the event store once, not four times. At scale this is the dominant cost.
- Each read-model table has exactly one projection writer (see `docs/guidelines/event-sourcing.md`), so truncate-everything-up-front is structurally safe — no projection's reset cascades into another projection's tables.

When to prefer Path D over Path A:

- A schema-altering migration changed read-model tables across multiple projections.
- The event store was restored from a backup and you want to rebuild reads from scratch.
- You bumped `CODE_VERSION` on three or four projections in the same release and don't want to type each name.

When NOT to use Path D:

- Only one projection's logic changed. Use Path A (`REBUILD_ON_DEPLOY=<name>` for one name) — much cheaper, leaves the other three stamps untouched.
- Targeted single-tenant fix. Use Path C.

Path D is still a heavy operation. Production rules apply — fresh snapshot first, quiet window, monitoring on.

## Pre-flight checks

Before running any rebuild on production, in a Rails console on the target environment:

```ruby
# 1. Projection class loads and lists the events you expect
Frameworks::Projections::PublishedState.handled_events.size

# 2. Contract is implemented
Frameworks::Projections::PublishedState::PROJECTION_NAME
Frameworks::Projections::PublishedState::CODE_VERSION
Frameworks::Projections::PublishedState.respond_to?(:reset!)

# 3. Currently stamped version
ProjectionVersion.find_by(name: "frameworks/published_state")&.version

# 4. Estimate event volume for the projection's types
Rails.configuration.event_store
  .read
  .of_type(Frameworks::Projections::PublishedState.handled_events)
  .count

# 5. Event store integrity — sample one event, verify tenant_id metadata
sample = Rails.configuration.event_store.read.limit(1).first
sample&.metadata&.[](:tenant_id)
```

If steps 3 + 4 suggest the rebuild will take longer than predeploy allows, use Path B.

## Failure modes

| Symptom | Likely cause | Action |
|---|---|---|
| `KeyError: Unknown projection` from rake task | Projection not in `Projections::Registry::REPLAYABLE` | Add it (or check spelling) |
| `<name> is stamped at version <n>, but this release doesn't register it` from predeploy | `REBUILD_ON_DEPLOY` names a projection a newer release stamped: the deploy is a rollback | See [A name the release doesn't register](#a-name-the-release-doesnt-register) |
| `NoMethodError: undefined method 'reset!'` | Contract not implemented for this projection | Add `reset!` per [event-sourcing.md](../guidelines/event-sourcing.md) |
| Round-trip test fails after `reset!` change | `reset!` not truncating a table the projection writes; or write to a new column not yet covered | Audit owned read models; fix `reset!` or `snapshot_read_models` |
| Duplicate rows after replay | `reset!` didn't truncate everything; or two projections fighting over a shared row | Re-examine ownership; document in [event-sourcing.md](../guidelines/event-sourcing.md) |
| Replay runs forever | Very large stream history | Use Path B; consider chunking via `BatchEnumerator` |
| Read model wrong after replay | Event payload differs across history; old events have old shape | Add an RES upcaster, then rebuild |
| Live users see Turbo channel thrashing during rebuild | A side-effect handler (broadcast, ActionCable, job) missing `Projections::Replayer.replay_mode?` guard | Add the guard; redeploy before the next rebuild |
| "The Org Graph is being rebuilt" while no rebuild runs | A process still holds the projection's lock: a rebuild left running, or a stuck console | Find the holder in `pg_locks` (`locktype = 'advisory'`) and end that session |
| Predeploy fails after deploy looked clean | Version bumped in code but `projection_versions` not stamped | Use Path A or B above; do NOT use `mark_rebuilt` without verifying state |
