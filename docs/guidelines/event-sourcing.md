# Event-Sourcing Standards

**Production data is live as of 2026-05-20.** Past events are real history. Read this before modifying events, aggregates, projections, sync handlers, or read models.

> **See also:**
> - [docs/runbooks/projection-rebuild.md](../runbooks/projection-rebuild.md) — operational steps for rebuilds
> - [docs/architecture/event-store.md](../architecture/event-store.md) — subscription/snapshot architecture
> - [docs/architecture/framework-aggregate.md](../architecture/framework-aggregate.md), [docs/architecture/person-development-aggregate.md](../architecture/person-development-aggregate.md) — aggregate-specific design

## Events are immutable

Once an event is published in production, its class, name, and payload shape are **frozen forever**.

- **Never** rename a field on an existing event.
- **Never** remove a field. New consumers can ignore it.
- **Never** rename or delete an event class.
- To evolve an event's shape, add a `RubyEventStore::Mappers::PipelineMapper` upcaster configured in [config/initializers/rails_event_store.rb](../../config/initializers/rails_event_store.rb). The upcaster reads the old shape and presents the new shape to handlers.

Adding a NEW event type is always safe. Adding a NEW field to a NEW event type is safe. Adding a field to an existing event is safe only if consumers tolerate its absence on older instances.

**When a new field narrows what an event means, its absence must keep the old meaning — in every consumer.** Per-role alignment (ADR-22) added `role_id` and `cell_keys` to `AlignmentStarted`: a new start freezes only its role's cells, but a historical one, carrying neither, froze the whole assessment. The aggregate's `on` handler replays a missing `cell_keys` as "every cell", and the projection writes `whole_assessment: true` so the read side agrees — otherwise every open cycle that had started alignment would silently thaw on its next load. Test it by replaying the old event shape, not by constructing new events with the field set to nil.

## Tenant metadata invariant

Every command dispatch in production code MUST wrap in:

```ruby
Rails.configuration.event_store.with_metadata(tenant_id: tenant.id) do
  # …command handler call…
end
```

All four aggregate repositories ([frameworks](../../app/contexts/frameworks/repository.rb), [person_development](../../app/contexts/person_development/repository.rb), [assessment_cycles](../../app/contexts/assessment_cycles/repository.rb), [org_graph](../../app/contexts/org_graph/repository.rb)) already do this. Projections and the rebuild Replayer rely on `event.metadata[:tenant_id]` to scope operations. An event without it is invisible to per-tenant rebuilds.

Tests must obey the same invariant — either via the repository (which wraps automatically), or by passing `metadata: { tenant_id: @tenant.id }` when constructing raw events.

## Attribution invariant — every event carries provenance

Every event MUST be attributable to *who* triggered it, *how*, and *as part of which logical operation*. This is non-negotiable: an unattributed event is a permanent hole in the audit trail — events are immutable, so provenance not captured at write time can never be back-filled.

There are **two layers**, and the distinction is load-bearing — put each fact in the right place:

### 1. Provenance → RES metadata (universal, automatic)

Cross-cutting "who/how/which-request" provenance lives in **metadata**, set once at the request/job boundary via [`AuditMetadata`](../../app/services/audit_metadata.rb) and applied to *every* event automatically — no per-event or per-handler wiring:

| Metadata key | Meaning | Seeded by |
|---|---|---|
| `acting_via` | `web` / `mcp` / `hris` / `slack` / `feedback_exchange` / `system` — the surface (`slack` = the feedback modal's submission; `feedback_exchange` = feedback imported from a peer system, written as its real author; `system` = a scheduled job acting on its own, e.g. the evidence-request reminder sweep) | `ApplicationController`, `Mcp::ServerController`, HRIS adapter, `Slack::Feedback`, `FeedbackExchange::Importer`, sweep jobs |
| `actor_id` | uuid of the Person who triggered the write (nil for system syncs) | same |
| `client_application_id` | Doorkeeper application uuid (MCP only) | `Mcp::ServerController` |
| `correlation_id` | id shared by every event one request/sync produced | request id (web/MCP) · job id or fresh uuid (HRIS) |

`Operations::Base#call` wraps `perform` in `AuditMetadata.wrap_event_store`, so any event a command handler publishes inside an Operation inherits all four. **You almost never touch this layer** — it already covers all events. Symbols are stringified at the event-store boundary (RES `Metadata` rejects Symbol values).

### 2. Domain attribution → event payload (selective, explicit)

When the actor is also a **first-class domain fact a read model surfaces** — e.g. *which manager* rated you, who authored evidence, who approved a suggestion — model it ADDITIONALLY as an explicit payload field (`rated_by_id`, `author_id`, `reviewer_id`, `started_by_id`, …) and a read-model column. Reasons it goes in payload, not just metadata:

- Projections read `event.data`, not metadata — a column the UI renders must be fed from payload.
- It's domain history with real weight, not ops telemetry, and should survive independently of the provenance layer.
- Metadata `actor_id` is absent on non-request paths (replay, rake, seeds); a domain command should know its actor explicitly.

The well-attributed events to copy: Evidence (`author_id`/`edited_by_id`/`relinked_by_id`/`withdrawn_by_id`), Comments (`author_id`/`edited_by_id`/`deleted_by_id`), Suggestions (`author_id`/`reviewer_id`), collaborator + cycle-lifecycle + alignment-milestone events (`added_by`, `defined_by`, `started_by_id`, `completed_by_id`).

**Adding a payload attribution field to an existing event is additive-safe** (older instances simply lack it) — projections and views MUST tolerate nil for historical events (fall back to a generic label like "Manager", never crash). Pure structural framework events (`CapabilityAdded`, `LevelAdded`, …) stay metadata-only — they have no read-model actor surface.

When you add a new event or command, decide deliberately: metadata provenance is automatic; add a payload actor field iff a read model will surface it.

## Projection contract (replayable projections)

Every projection in [lib/projections/registry.rb](../../lib/projections/registry.rb) declares:

| Member | Purpose |
|---|---|
| `PROJECTION_NAME` (constant) | Stable identifier — natural key in `projection_versions.name`. Don't rename. |
| `CODE_VERSION` (constant, integer) | Bumped when reset!/replay would produce different state than before. |
| `.handled_events` | Array of event classes — drives both live subscription and replay's `of_type` filter. |
| `.reset!(tenant:)` | Idempotent truncation of every read model the projection writes, scoped to one tenant. One variant: `org_graph/people_columns` writes each person's end state in `reset!` and writes nothing in replay mode, so no step of its rebuild passes through an earlier state. |
| `#call(event)` | Same method the live subscriber uses. Must be idempotent for safe replay. |

**Each read-model table has exactly one projection writer.** This is the load-bearing rule for replays to be self-contained: dropping the table and replaying that projection's events must reproduce the same state — which is only true if no other projection contributes writes to the same table. See the anti-pattern entry below.

**`config/write_ownership.yml` says who writes each table, and CI holds every write to it.** A new table fails `test/db/write_ownership_test.rb` until it has an entry. CI's `test` and `system-test` jobs record their suites' writes (`WRITE_CATALOGUE=1`), and `bin/rails write_ownership:check` then fails on a write from a file the entry doesn't name. In `lint`, `Espalia/WritesMustBeDeclared` flags a persistence call in operations, controllers, jobs, integrations, contexts, queries, policies, views and components (projections aside), in a file no entry names, so a write on an untested path fails too. It matches only a direct call's method name, in `.rb` files, so a write made another way (a library method, a call with no receiver, a symbol or `send`, `delete` or `insert` on an association, an ERB template) is the recorded check's to catch, on a path a test runs. [direct-writes.md](../architecture/direct-writes.md#declaring-a-table-or-a-writer) says how to write an entry. `bin/rails development:write_catalogue` still reports, from the same run, every write to a projection's table or column made outside that projection.

**Never decide a row from another projection's mutable table.** A rebuild replays your events against that table as it *ended*, not as it stood when each event was written, so an event from before a change is judged by the state after it. `CurrentAssessment` once read the enrollment snapshot to decide which alignment was the home one; after a mid-cycle transfer a rebuild re-homed history that live had filed correctly. Track the fact from your own events instead, as the projection now tracks `home_role_id`. A fact that never changes after it is written, such as a cycle's framework, is safe to read. Prove it with a round-trip test that moves the other table to its final state before the rebuild.

`reset!` ownership rules:
- Truncate every table the projection writes to. Each table is owned exclusively, so no other projection's `reset!` will touch it.
- Use `destroy_all` when you need Rails `dependent: :destroy` cascades. Use `delete_all` for flat tables (faster, skips callbacks).

Rebuild ordering:

- **`rebuild_all`** uses `Projections::GlobalReplayer.replay_all` — truncate everything up front, replay all events in global insertion order. Order in `Projections::Registry::REPLAYABLE` is conventional only; correctness comes from the live event order.
- **Sequential selective rebuilds** (running `rebuild[name]` back-to-back, or `REBUILD_ON_DEPLOY=a,b`): no semantic ordering requirement today because each projection owns its tables. The registry order is preserved as a defensive convention.

**A projection lock's hold keeps its connection.** `ProjectionSessionLocks::KeepsHeldConnection` (`config/initializers/projection_session_locks.rb`) wraps Rails' `ConnectionPool#release_connection`: while a hold runs on a thread's connection, a release waits, and the last hold to end makes it, so no other thread can take the connection and share its locks. If a transaction is still open on the connection then, the thread keeps it until its next release ([#934](https://github.com/espaliahq/espalia/issues/934)). On every path through the pool's release, every hold keeps four rules. They are written where `ProjectionVersion.holding` is defined, and `test/models/projection_version_hold_invariant_test.rb` walks them over shapes of two nested holds, asking Postgres which locks each connection holds:

1. While any hold runs on a connection, only the thread that started it leases the connection and runs SQL for the holds; a test's pinned connection counts as that thread's.
2. A release of that connection waits until no hold on it runs, and the last hold to end makes it, unless a transaction is still open on it.
3. Each hold's session locks go on its connection as the hold ends, or, for a hold that waits for its transaction, as the outermost transaction a write can join ends. An interrupt that cuts a release short leaves its locks to the connection's next checkin.
4. A connection the pool counts idle carries no session lock unless its checkin was reported, and no outer hold's lock goes while its block runs. A checkin is reported when a hold still runs on the connection, or when a transaction is open on it while it carries a lock.

A checkin that skips the release breaks rules 1 and 2, and is reported: a release by the connection's next owner can wait on the holds and go unmade. Only tests do that: no caller in the app, or in Rails' request, job or reload cycle, checks a connection in directly while a hold runs. The holds then run no more SQL on that connection, and its locks go no later than its first checkin after the last of them ends.

The holds rely on these Rails internals besides `release_connection`. On a Rails upgrade, read each; `test/initializers/projection_session_locks_test.rb` fails if one is renamed or takes other arguments, so read what each does as well:

- the pool's `active_connection` and `discarded?`, and `checkin` doing nothing for a test's pinned connection;
- the adapter's `pinned` (only a test's fixtures set it), `owner`, `transaction_manager`, `current_transaction` and `throw_away!`, and `ActiveSupport::IsolatedExecutionState.context`, which `owner` is compared with;
- the transaction manager's `@stack`, and each transaction's `joinable?`, `after_commit` and `after_rollback`: a transaction under a joinable one hands its `after_commit` callbacks to it but runs its `after_rollback` ones at its own rollback, and a finished one refuses both;
- the adapter's `:checkin` callback, which runs under the pool's lock before the pool counts the connection idle, including when the pool's own maintenance hands it back;
- the executor's release at the end of a request or job, which leaves a connection a joinable transaction is open on.

## Moving a plain table onto a tenant stream

A table a release writes directly becomes a projection's read model in three pieces, all under `app/contexts/tenant_streams/` and `lib/projections/`.

- **The stream.** A tenant that keeps one aggregate in one stream subclasses `TenantStreams::Repository`, naming the aggregate and the stream from `EventStreamNaming`. Writes take the stream's advisory lock; a projection's `reset!` reads through `reading_locked`, so no command lands between its read and its write. `AccountGrants::Repository` is the example.
- **The reconciler.** A subclass of `TenantStreams::Reconciliation` says what the table holds and what the stream holds, keyed alike, and how to record each difference. The table is the truth: an entry only in the table becomes an `already_held` event, an entry only in the stream becomes a removal, neither names an actor, and a forgotten row is left alone. A second run writes nothing.
- **Rows that change in place.** By default an entry held on both sides counts as equal, which suits a grant: it is held or it isn't. A table whose rows change, such as a pay band whose figures move, also defines `changed?(row, recorded)` and `record_changed`, and an entry that differs becomes a change, again with no actor. The report counts it under `changed`, and a second run still writes nothing. `changed?` must compare what `held_in_stream` reads back, cast as the table reads it: a figure the stream holds as `"120000.0"` against the table's `120000.00` would differ on every run. `TenantPlanningInputs::Reconciliation` is the example.
- **The list.** One line in `Projections::Reconcilers::LIST` names the reconciler and the projections it adopts. Predeploy runs every entry through `events:reconcile` at step 2b, before any rebuild, and again at step 6 to record what the previous release, still serving, wrote since. Anything it writes after step 6 waits for the next deploy.

**Renaming a stream links its events; it never moves or rewrites them.** RailsEventStore can index one event in two streams, and replays read events by type, so a link can't count an event twice. Move in two releases. In the first, while the release before it may still serve, the repository keeps the old stream's lock, links what only the old stream holds before it loads, and links back what it appends, of the types that release knows. An event the previous release writes reaches the new stream at the next command or reconcile, so a read without the lock reads the old stream, which holds every event of those types. Once that release is live, the second stops the linking back and reads the new stream without the lock. It keeps the old lock name and the forward link, since the first release still writes during its deploy. `AccountGrants::Repository` moved this way to `TenantAccountGrants`, and its test rehearses both releases writing in turn. Event classes and the context's module keep their names.

**A new event type ships its class and its handler one release before its first write.** The release still serving during a deploy loads the streams that predeploy writes to, and RailsEventStore can't load an event whose class that release lacks, so every command on that stream fails until the deploy ends, and rolling back leaves it failing. So the first release adds the class and an `on` handler and writes none. The next release, deployed only onto one that holds the first, writes them. The same goes for linking an event into a stream an older release reads: link only the types it knows. `AccountGrants` shipped its role and link events this way ([#539](https://github.com/espaliahq/espalia/issues/539) Track B).

**Adoption** spares the first deploy a rebuild. Once every reconciler has run for every tenant without failing, the table is what a replay of the stream would write, so `events:reconcile` stamps each adopted projection that has no stamp yet, without a reset. A projection stamped at an older version is never adopted: it still needs its rebuild. Prove each adoption honest with a test that reconciles, rebuilds, and finds the table unchanged, as `test/tasks/events_reconcile_task_test.rb` does for grants.

## Externally-addressable read-model identity must be deterministic

**Any read-model row addressed from outside by its primary key — a REST route param, an MCP resource URI (`assessment://<id>`), a bookmark, an id an MCP client cached — MUST have a PK that is a pure function of event-sourced data, so `reset!` + replay reproduces the same id.** A row whose PK is minted fresh at projection time (the default `SecureRandom.uuid_v7` from `ApplicationRecord`) gets a *new* id on every rebuild; every URL that captured the old id then 404s. This caused a production incident (evidence POSTed to a now-stale `PersonFrameworkAssignment` id surfaced as a 500).

Two compliant patterns:

1. **PK == an event-carried id.** The creating event carries an id minted at command time (`EvidenceItem` ← `evidence_id`, `PersonDevelopmentComment` ← `comment_id`); the projection sets `find_or_initialize_by(id: event.data[:…])`.
2. **PK derived deterministically from the natural key** via the [`DeterministicId`](../../app/models/concerns/deterministic_id.rb) concern — `deterministic_id_from :person_id, :framework_id` → `id = UUIDv5(namespace, "Model:val/val")`. Use when there's no single event id but the natural key is stable and singular (`PersonFrameworkAssignment`, `ManagerAssessmentDelegation`).

A read model addressed only by an **event-sourced domain column** (`framework_id`, `capability_id`, `cycle_id`, …) is already stable — routes use that column, not the surrogate PK, so the random PK never escapes.

When adding a read model, decide its external-identity strategy deliberately. The `DeterministicId` derivation (namespace, attribute set, order, format) is **frozen once any row exists in production** — historical rows' ids depend on it, so changing it reissues them on the next rebuild. Treat it like an immutable event shape.

**Enforced by the round-trip guard.** `ProjectionReplayHelpers#rows(scope, stable_id: true)` includes `id` in the snapshot for stable-PK tables, and the projection round-trip tests assert the snapshot is identical across `reset!` + replay. A reverted concern or a new addressable table with a random PK fails CI rather than silently reissuing ids.

## Rating reads are role-scoped

A rating belongs to a cell, not a role (ADR-22), so `assessment_level_ratings` has no role column. Any query over it outside the `CurrentAssessment` projection must pass through `AssessmentLevelRating.within(Assessments::RoleScope…)` or announce `.across_all_roles`; the `Espalia/RatingsMustBeRoleScoped` cop enforces it. The rule and its exemptions live in [assessments/role-lens.md → Role-scoped reads](assessments/role-lens.md). A new read model that stores rating-derived state inherits the rule: decide which role it reads for before writing the projection.

## Re-keying on `FrameworkVersionMigrated` merges on collision

Any read model keyed by `capability_stable_id` under a unique index must merge on collision in its `FrameworkVersionMigrated` handler. An `evolved` survivor can already be rated/linked by the same person at the same natural key, so a plain `update_all` re-key trips the index and rolls back the publish. The two existing handlers resolve it differently, so copy the one that matches your model: `rekey_ratings` keeps the colliding rating under the retiring id, flagged `capability_merged`; `rekey_links` keeps (or revives) the survivor link and removes the retiring one as `framework_migration_merged`. See ADR-17 in [adrs.md](../architecture/adrs.md).

## Replay-mode side-effect suppression

Replay must not produce side effects beyond writing read models — no Turbo broadcasts, no job enqueuing, no ActionCable, no outbound HTTP.

```ruby
def broadcast_assessment_sync(event)
  return if Projections::Replayer.replay_mode?

  ActiveRecord.after_all_transactions_commit do
    Live::AssessmentChannel.broadcast_replace(event.metadata[:tenant_id], ..., target:, html:)
  rescue Live::Channel::UnnamedStream
    raise
  rescue => e
    Rails.logger.warn("[MyProjection] Broadcast failed: #{e.class}")
  end
end
```

A synchronous handler can run inside the write's transaction, so send a broadcast only once it commits. Otherwise a page can refetch before the rows land, or after a rollback for rows that never will. Outside a transaction the block runs at once. Re-raise `UnnamedStream`, a bug that should fail loudly, and log only the class of any other error, since a message can carry record data.

`Projections::Replayer.replay_mode?` is a thread-local flag set by [lib/projections/replayer.rb](../../lib/projections/replayer.rb) around the replay loop. Currently used by `CurrentAssessment` and `EvidenceCollection`. Any new side-effect-emitting projection handler must add the same guard.

A projection that reads the event store while it folds, such as a stream it refolds or an event it looks up by id, reads `Projections::Replayer.event_store`, never `Rails.configuration.event_store`. During a replay that is the store the replay reads, which may not be the app's own. Outside one it is the app's own. The replayers run an own-reset projection's `reset!` under the replay's store too, though not in replay mode, since the reset is what writes. The reset folds the replay's store only if it reads `Projections::Replayer.event_store`: the three that fold through `TenantStreams::Repository` don't yet ([#1230](https://github.com/espaliahq/espalia/issues/1230)).

## Live updates

A page subscribes with `live_stream_from Live::SomeChannel, *parts`; a projection broadcasts with `Live::SomeChannel.broadcast_replace(*parts, target:, html:)`. Each channel under `app/channels/live/` checks the viewer's rights when they subscribe and again before every message, so a viewer who loses the right stops receiving. Pick the channel whose rule matches who may see the content, or add one with its own rule and tests (`test/channels/live/`).

- **Take the tenant from the event's metadata or the record**, never `ActsAsTenant.current_tenant`: projections run outside requests. A blank part raises `Live::Channel::UnnamedStream` in development and test.
- **Never use Turbo's `turbo_stream_from` or `Turbo::StreamsChannel` names.** Turbo's channel accepts any name it signed and checks no rights. `test/integration/live_stream_sources_test.rb` fails on one.

## `CODE_VERSION` bump rules

Bump when **any** of these is true and there are past events in production to which the new logic would apply differently:

1. `reset!`'s truncate set changes (new read model owned; old one removed).
2. Any `handle_*` method computes a different read-model value for the same event payload.
3. A new event type is added to `handled_events` and past events of that type exist in the stream.
4. The serialized shape of any read-model column the projection writes is restructured.

Do **not** bump for:

- Pure additions of new handlers for new event types where no past events exist.
- Refactors that produce identical read-model state (extracted method, renamed variable, etc.).
- DB-schema-only changes (column addition with a default; index addition).
- A table leaving `reset!`'s truncate set when no handler writes it. Replay still writes the same rows to every table the projection keeps.

**A pre-deploy reconcile may stand in for a bump, but only when all three hold:**

- It lives in the projection that owns the table, is idempotent, and runs at predeploy (listed in `Projections::Reconcilers::LIST`, so `events:reconcile` runs it) before the new code serves. Its writes fall outside the projection's `call` and `reset!`, so `config/write_ownership.yml` lists its file among the table's writers, with the reason.
- A test proves equality: for a store holding the past events, the table after the reconcile equals the table after a full rebuild with the new code.
- The PR body names the rule item it answers and says a rebuild remains correct at any later time.

Otherwise, bump. `EvidenceSuggestions::ForgottenReconciliation` is the example: it answers item 3 for `PersonForgotten` ([#590](https://github.com/espaliahq/espalia/issues/590)). Its test asserts the equality for rows the streams record: after the reconcile, the table equals a full rebuild's. The equality holds for every row the streams can rebuild. A row with no stream event behind it is the one named exception, for this example only: the reconcile closes it if it is pending, and a rebuild deletes it. That difference predates this rule, and the [forgetting runbook](../runbooks/org-graph-forgetting.md) records it ([#608](https://github.com/espaliahq/espalia/issues/608)).

**A brand-new registered projection is "stale" too, but predeploy stamps it when it has nothing to replay.** `verify` treats a projection with no `projection_versions` row as never rebuilt. Just before it, predeploy runs `events:projections:stamp_if_no_events`. For every never-stamped projection none of whose `handled_events` exist in the store, it does what a rebuild would: resets each tenant, replays nothing, stamps. So a new projection over new event types deploys on its own. It still needs `REBUILD_ON_DEPLOY=<name>` when an event of its types already exists, and the task stamps nothing while another projection is stale. A `CODE_VERSION` bump is never stamped this way. If historical events must populate a table, bump the owning projection's `CODE_VERSION` and rebuild it.

When you do bump, the predeploy guard (`events:projections:verify`) will fail the next deploy until the projection is rebuilt. See the runbook for the resolution flow (`REBUILD_ON_DEPLOY` env var, two-stage deploy).

## Sync handlers must not be replayed

Cross-stream handlers that dispatch domain commands — currently `AssessmentCycles::SyncHandlers::PersonEnrollmentSync`, `AssessmentCycles::SyncHandlers::AutoEnrollNewAssignments`, `AssessmentCycles::SyncHandlers::FrameworkVersionRollSync`, `Frameworks::SyncHandlers::FrameworkVersionMigrationSync`, `OrgGraph::SyncHandlers::PersonDevelopmentFeed` and `PersonDevelopment::SyncHandlers::ForgottenRequesteeSync` — are deliberately NOT in `Projections::Registry::REPLAYABLE`. Replaying them would re-fire enrollments / re-roll cycles / re-migrate person streams against already-applied state. The aggregates each carry their own idempotency guard so an accidental replay is mostly a no-op, but the registry guard at `test/lib/projections/registry_test.rb` keeps them out at the source.

If you add another sync-style cross-stream handler:

1. Subscribe it in [config/initializers/rails_event_store.rb](../../config/initializers/rails_event_store.rb) under the "cross-stream sync handlers" section.
2. Add a comment stating it must NOT be registered as a projection.
3. Do NOT add it to `Projections::Registry::REPLAYABLE`.
4. The `Projections::Registry` test ([test/lib/projections/registry_test.rb](../../test/lib/projections/registry_test.rb)) asserts the forbidden classes stay out — add yours there.

## Aggregate `on` handlers read the event alone

An aggregate's state is whatever replaying its stream produces. A command loads it by replay, or, for the Org Graph structure, from a copy `OrgGraph::StructureCache` kept from an earlier replay. An `on` handler that reads the clock, the database, configuration or a projection gives different state from the same events, depending on when and where it ran, so a full replay and a cached copy can disagree. The aggregate then accepts or refuses a later command on facts its stream never recorded. Put anything a handler needs in the event when the command publishes it.

## Aggregate `on` handler / payload key drift

From Hard-Won Lesson 15 in [framework-explorer.md](framework-explorer.md):

> Aggregate `on(EventClass) { ... }` handlers must read the same payload keys the events were published with.

This is invisible while the aggregate is only a write-side validator (handlers' state is never read). The moment any code reads the aggregate's in-memory state — directly, or via a snapshot builder like `ExplorerGraph` — drift between published payload keys and consumed payload keys becomes a silent data bug.

Whenever you touch an aggregate handler or an event payload, audit both ends.

## A forgotten person's stream takes no new facts

Open a Person Development stream for writing only through
`PersonDevelopment::Repository#with_person_development`. It refuses a forgotten
subject before it loads the aggregate. To let a write through anyway, pass
`forgotten:` with a reason from `Repository::FORGOTTEN_ALLOWED`, and only for an
event that carries nothing about the person, since it can land after the erase.
Never free text. Four reasons exist: a framework migration, a cycle ending,
offboarding, and an author withdrawing their own feedback. See
[person-development-aggregate.md → Writes to a forgotten person's stream](../architecture/person-development-aggregate.md#writes-to-a-forgotten-persons-stream).

## Production data rules

**Production data is live.** Any destructive operation requires:

1. **Fresh Postgres snapshot** via Render dashboard. Verify the timestamp before proceeding. Do not rely on the daily auto-backup.
2. **Round-trip test locally**, OR rehearse on staging seeded from a recent prod snapshot when staging is available. There is no staging environment today — until one exists, lean harder on the local round-trip helpers (`test/support/projection_replay.rb`) and the canary-tenant step below.
3. **Canary tenant first** for projection rebuilds: `events:projections:rebuild[name,<canary_tenant_id>]`. Verify UI/API surfaces before global rebuild.
4. **Operator sign-off** for any new `CODE_VERSION` bump that touches a high-volume projection (`PublishedState`, `CurrentAssessment`).

See [docs/runbooks/projection-rebuild.md](../runbooks/projection-rebuild.md) for the full procedure.

## Schema vs logic changes

| Type | Predeploy handles? | Rebuild needed? |
|---|---|---|
| Schema migration (column add, index, table create) | Yes (`db:prepare`) | No |
| Backfill new column from past events | No | Yes — bump `CODE_VERSION` |
| Handler logic change | No | Usually yes — bump `CODE_VERSION` |
| New projection added, its event types already in the store | No | Yes — initial backfill |
| New projection added, no event of its types yet | Yes (`stamp_if_no_events`) | No |
| New event type, no past events | No | No (additive) |
| Existing event's payload shape | Use an upcaster, not a rebuild | No |

When in doubt, run the round-trip test for the affected projection locally and diff before/after read models. When staging exists, prefer rebuilding against a prod snapshot there.

## Anti-patterns

```ruby
# Bad — two projections writing to the same read-model table
class AssessmentCycles::Projections::CurrentState
  def handle_person_enrolled(event)
    Participant.upsert(cycle_id:, person_id:, enrolled_at: ...) # creates the row
  end
end

class PersonDevelopment::Projections::CurrentAssessment
  def handle_alignment_started(event)
    Participant.find_by(...).update!(alignment_started_at: ...) # updates same row
  end
end
# Replays now need manual ordering, each `reset!` can only truncate part of
# the table, and a fresh rebuild of either projection in isolation produces
# incomplete state. Model overlapping data as two tables joined at read
# time (e.g. `Enrollment` + `Progress` joined via a wrapper) so each table
# has a single writer.

# Bad — modifying a published event class
class Frameworks::Events::FrameworkCreated < RailsEventStore::Event
  # Renaming :name to :title here breaks every event ever published
end

# Bad — dispatching a command without tenant metadata
command_handler.create_framework(name: "X")
# Projection won't get tenant_id, replay can't find the event

# Bad — broadcast in projection without replay guard
def broadcast_assessment_sync(event)
  Live::AssessmentChannel.broadcast_replace(...)  # fires during rebuilds — spams users
end

# Bad — reset! that's not idempotent
def self.reset!(tenant:)
  FrameworkState::Framework.first.destroy  # depends on row count
end

# Bad — adding a sync command-dispatching handler to REPLAYABLE
REPLAYABLE = {
  ...,
  "person_enrollment_sync" => "AssessmentCycles::SyncHandlers::PersonEnrollmentSync"
  # Replaying this re-dispatches JoinAssessmentCycle → aggregate raises
}

# Bad — bumping CODE_VERSION without actually changing handler/reset logic
CODE_VERSION = 2  # nothing changed; just thrashes the deploy guard
```
