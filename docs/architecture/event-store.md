# RES Event Store Configuration

> Read this when: configuring event subscriptions, adding new projections, working with snapshots, debugging event streams, or setting up new async handlers.

RES uses its own migrations. No custom event store tables needed.

```bash
rails generate rails_event_store_active_record:migration
rails db:migrate
```

This creates `event_store_events` and `event_store_events_in_streams` tables. Optimistic concurrency via stream version.

## Contexts and streams

Each event-sourced context lives in `app/contexts/<context>/`. `EventStreamNaming` builds every stream name, each prefixed `tenant-{tenant_id}/`.

| Context | Stream | Holds |
|---|---|---|
| `frameworks` | `Framework-{framework_id}` | One career framework: roles, capabilities, expectations, versions, suggestions |
| `person_development` | `PersonDev-{person_id}-{framework_id}` | One person's journey against one framework |
| `assessment_cycles` | `AssessmentCycle-{cycle_id}`, `CalibrationSession-{session_id}` | A cycle and its enrollments; a calibration session |
| `org_graph` | `Person-{person_id}`, `OrgStructure` | One person's operational facts; the tenant's unit tree |
| `team_planning` | `Plan-{plan_id}` | One plan's scenarios and every change in them |
| `tenant_settings` | `TenantSettings` | The tenant's retention period and scheduled forgetting |
| `account_grants` | `TenantAccountGrants` | Who was made an Org Graph editor or a planner, and each account's role. The older `AccountGrants` stream still takes the lock and a link to every grant, for a release that reads it |
| `tenant_planning_inputs` | `TenantPlanningInputs` | The figures plans are costed with: pay bands, exchange rates, budget lines, rule defaults |

`tenant_streams` is no context of its own: it holds the repository and reconciliation the three one-stream-per-tenant contexts share.

---

## Configuration

```ruby
# config/initializers/rails_event_store.rb
Rails.configuration.to_prepare do
  event_store = RailsEventStore::JSONClient.new(
    repository: RailsEventStoreActiveRecord::EventRepository.new(serializer: JSON),
    dispatcher: RubyEventStore::ComposedDispatcher.new(
      RubyEventStore::ImmediateAsyncDispatcher.new(
        scheduler: RailsEventStore::ActiveJobScheduler.new(serializer: JSON)
      ),
      RubyEventStore::Dispatcher.new
    )
  )

  # Synchronous projections
  event_store.subscribe(
    Frameworks::Projections::PublishedState.new,
    to: Frameworks::Events.all_content_events
  )
  event_store.subscribe(
    PersonDevelopment::Projections::CurrentAssessment.new,
    to: PersonDevelopment::Events.all_rating_events
  )
  event_store.subscribe(
    PersonDevelopment::Projections::GrowthPlan.new,
    to: PersonDevelopment::Events.all_growth_events
  )
  event_store.subscribe(
    PersonDevelopment::Projections::EvidenceCollection.new,
    to: PersonDevelopment::Events.all_evidence_events
  )

  # Async handlers (via Solid Queue)
  event_store.subscribe(
    Integrations::Notifications::AssessmentNotifier,
    to: [PersonDevelopment::Events::SelfRated,
         PersonDevelopment::Events::FullAlignmentCompleted]
  )
  event_store.subscribe(
    Reporting::Projections::GapAnalysis,
    to: [PersonDevelopment::Events::FullAlignmentCompleted]
  )

  Rails.configuration.event_store = event_store
end
```

---

## Loading Aggregates

Most repositories load an aggregate by replaying its whole stream, which stays cheap while a stream is one person's or one framework's. No repository uses `AggregateRoot::SnapshotRepository`.

A Person Development write that another write to the same stream beat raises `PersonDevelopment::Repository::VersionConflict`, a `WrongExpectedEventVersion`, and stores nothing. Every operation refuses it as `Operations::Base::ConflictError` with a message asking the person to try again, which MCP answers as -32602 ([#651](https://github.com/espaliahq/espalia/issues/651)).

The Org Graph structure stream is the exception. It holds a tenant's whole unit tree, and every structure command loads it, so each process keeps the aggregate it last loaded per tenant in `OrgGraph::StructureCache` ([#506](https://github.com/espaliahq/espalia/issues/506)). A load then reads only the events written since.

- **What an entry holds.** The aggregate's Marshal bytes, the stream version they reflect, and the id of the event at that version. Nothing leaves the process, and a restart empties it.
- **How a load trusts it.** It asks the event store, in the caller's own transaction, whether that event still sits at that version. A rolled-back write, a write another transaction can't see yet, and a change that removes or moves that last event all fail the check, and the load drops the entry and replays in full. So does any other error loading from the entry, which is reported unless the event is simply gone. A database error is the exception: it reaches the caller as it is, with the entry kept and no replay, since a replay in a transaction the database has failed would hide it. A load in a REPEATABLE READ or SERIALIZABLE snapshot replays without dropping the entry, since an entry newer than that snapshot fails the check the same way. The check sees only where that last event sits. Deleting or moving an earlier event leaves it there, and so does changing any event in place, that last one included. A process can go on serving the old structure to reads and commands alike, and a command appends events planned from it. So any change to the structure stream other than an append is an operator step, never a migration or a predeploy task. It's made with the cache turned off in every process. The change runs in one transaction that holds the structure stream's exclusive lock, so no command in flight appends a decision made on the old history ([projection-rebuild.md](../runbooks/projection-rebuild.md) has the steps).
- **What a caller gets.** Its own aggregate, loaded from the bytes, so changing it never changes the entry. The repository stores at the version it loaded, so a write that another landed first still fails with `WrongExpectedEventVersion`.
- **Limits.** Eight tenants per process, the least recently loaded dropped first, and no entry over 16 MB (`config.x.org_graph_structure_cache`).
- **What it may hold.** Structure events carry no field a person can ask to forget, so an entry never outlives an erase. `test/contexts/org_graph/structure_cache_test.rb` fails if one gains a `shreddable_fields` declaration.

**Turning it off.** The deployment's operator sets `ORG_GRAPH_STRUCTURE_CACHE=off`, restarts the web and worker services, and closes any console or runner started before; the value is read at boot. Before relying on it, they wait until no instance started earlier is still running. While it's off, each structure load replays the whole stream, as it did before the cache.

---

## RES Browser

Mount for debugging (restricted to global admins in production):

```ruby
# config/routes.rb
Rails.application.routes.draw do
  authenticate :user, ->(u) { u.global_admin? } do
    mount RailsEventStore::Browser => "/res"
  end
end
```
