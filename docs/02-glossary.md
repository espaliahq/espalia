# Career Growth Framework — Glossary & Key Terminology

> Precise definitions of every domain and technical term. Consult when naming is ambiguous.

---

## Domain Concepts

### Framework
The configurable career path blueprint. Event-sourced via RES as a single stream per framework (`tenant-{id}/Framework-{id}`). Versions are points in the stream marked by `FrameworkVersionPublished` events. **Shape-changing events** (see below) accumulate in a draft phase and become visible on publish. **Editorial / shape-preserving events** apply immediately regardless of draft state.

### Shape-changing event
A framework event that alters the `(capability_stable_id, level_ordinal)` rating grid that in-flight assessment cycles depend on. Deferred in the published projection while `draft_in_progress` is true; replayed when `FrameworkVersionPublished` triggers a rebuild. Aggregate-enforced to only fire inside a draft phase via `ensure_draft_in_progress!`. Examples: `CapabilityAdded`, `CapabilityArchived`, `LevelAdded`, `LevelOrdinalChanged`, `CapabilityRoleBindingCreated`/`Removed`, `BehaviouralExpectationSet`.

### Editorial event
A framework event that rewrites or adds content without changing the rating grid. Applies immediately to the published view regardless of draft state. No draft required, no version bump. Examples: `RoleFamilyUpdated`, `CapabilityCategoryAdded`, `BehaviouralExpectationUpdated`, `CapabilityRoleBindingUpdated` (weight), all `RoleIllustration*` events.

### Bootstrap draft
The implicit v1 draft opened by `FrameworkCreated`. The aggregate emits `FrameworkCreated` followed by `DraftVersionStarted(target_version: 1, started_by: "system")` in a single `create` command. The caller populates the framework with shape-changing content and calls `publish_version` to produce v1. See ADR-5.

### Role Family
Grouping of related roles. Example: "Engineering" contains "Software Engineer" and "Engineering Manager". Enables career mobility visibility.

### Role
Job function within a role family. Has `code` (e.g. "E"), `track` (`ic` | `management` | `hybrid`).

### Level
Seniority tier within a role. Has `ordinal` (ordering), `title` (e.g. "Senior Software Engineer"), `code` (e.g. "E3"). Levels are cumulative — each includes everything from preceding levels.

### Capability
Named skill or behavioural dimension people are assessed against. Belongs to a `CapabilityCategory` (organisational grouping). Bound to specific roles via `CapabilityRoleBinding`.

### stable_id
UUID linking the "same" concept across framework versions. When a capability evolves, its `stable_id` persists. This is how trend analysis, evidence continuity, and cross-version queries work.

### CapabilityRoleBinding
Ties a capability to a role. Two critical properties:
- **weight** (decimal): How much this capability counts toward composite scoring for this role.
- **individual_tolerance** (projected as `deficit_threshold`; nil = inherit category/framework): how much weighted deficit the capability may carry before it is *blocked*. `0` marks it **Required** — any gap blocks, and nothing rated above the level counts until the level itself is consistent. A positive tolerance allows trade-offs (e.g. front-end vs back-end depth). Replaces the retired `requirement_type` (`must_have` | `flexible`).

This entity IS the capability scoping mechanism. No category-level scope exists. A capability bound to many roles is de facto org-wide; bound to one is role-specific.

### BehaviouralExpectation
The canonical, org-wide definition of what good looks like for a Capability at a Level. **One per Capability × Level. This is what people are rated against.** Example: "Assesses challenges with a critical lens, considers trade-offs, and makes sound decisions with incomplete information."

### RoleIllustration
Clarifying example of how a BehaviouralExpectation manifests in a specific role. **Multiple per BehaviouralExpectation × Role. NOT separately rated.** **Surfaced to users as an "example"** — the word "illustration" is the domain/identifier name only (see [framework-explorer.md](guidelines/framework-explorer.md), Terminology). Helps people interpret the expectation for their role context. Example for Engineers: "Evaluates technical approaches weighing maintenance cost, timeline, and team capability."

### SuggestedEdit
Atomic, inline edit suggestion on a framework entity. Rendered in context (Google Docs suggestion mode). Three kinds: **edit** (change a field), **create** (propose a new entity), **delete** (propose archiving). Flows through tiered review. Part of the Framework event stream as `EditSuggested` / `EntityCreationSuggested` / `EntityDeletionSuggested` / `SuggestionApproved` / `SuggestionRejected` events. Applied immediately on approval — continuous delivery. See [Framework Lifecycle](08-framework-lifecycle.md) for the full suggestion workflow.

### Draft-gated
A command or event that requires an active draft phase (`@draft_in_progress == true`) to execute. The aggregate enforces this via `ensure_draft_in_progress!`. Shape-changing commands called without a draft raise an error. Shape-changing *suggestions* bypass this gate by auto-opening a draft on approval.

### Auto-opened draft
A draft implicitly opened by the aggregate when a shape-changing suggestion is approved and no draft is in progress. Emits `DraftVersionStarted` with `auto_opened: true` and `started_by` set to the approver's person ID. Subsequent shape-changing approvals join the same draft. Owner/editor must publish. Enables bottom-up structural improvement without requiring admin pre-planning. See [Framework Lifecycle: Auto-opened by suggestion approval](08-framework-lifecycle.md#how-drafts-open).

### Migration mapping
Instruction telling the system what to do with ratings when a capability is archived during a version transition. Five types: `same` (ratings carry), `evolved` (ratings carry, reassessment likely), `split` (ratings blanked, reassessment required), `archived` (ratings surface for relink/dismiss), `new` (starts blank). Mandatory for all archived capabilities before `publish_version` will succeed (ADR-17).

### FrameworkCollaborator
Permission role on a framework. Eight roles: `owner` (full control + manage collaborators), `editor` (full structural/content but no collaborator management), `role_family_lead` / `role_lead` (scoped to their family/role + exclusively-bound capabilities), `capability_category_lead` / `capability_lead` (scoped to their category/capability), `collaborator` (can see drafts, suggest edits, and comment), `viewer` (published view only, no interaction). A person can hold multiple roles; permissions are the union. See architecture doc section 3.5.6 for full details.

---

## Assessment & Development Concepts

### Person Development Stream
One RES event stream per person per framework (`tenant-{id}/PersonDev-{person_id}-{framework_id}`). The unified development journey: evidence, ratings, alignment conversations, growth plans, check-ins. What was previously three aggregates (Assessment, Evidence, GrowthPlan) is one continuous narrative.

### Assessment Cycle
Time-bounded prompt for self-rating and alignment. Has `cycle_type` (`regular`, `performance_review`, `promotion_review`). Doesn't own assessments — it's a coordination mechanism generating `AssessmentCycleOpened` events across person streams.

### Self-Rating / Manager Rating / Aligned Rating
Three perspectives on a person's level for a capability. Aligned is the "official" record for reporting and trend analysis.

### Alignment
Conversation to agree on capability ratings. Three modes: `async` (comment threads), `live` (real-time), `record_only` (outcome of offline conversation).

### Alignment Lifecycle
Per-cycle state machine surfaced via the `AssessmentCycleParticipation` wrapper (composing `AssessmentCycleEnrollment` for membership and `AssessmentCycleProgress` for journey): `enrolled → started → aligning → aligned → withdrawn`. The `aligning` state begins when the manager fires `AlignmentStarted` (manager-only); from that point self/manager rating commands are rejected by both the policy and the aggregate. `aligned` is reached only via `FullAlignmentCompleted` (also manager-only) and freezes all ratings, including the agreed values themselves.

### AlignmentStarted
Manager-only event opening alignment for a cycle. Flips participant status to `aligning` and freezes individual self/manager edits. Required precondition for any `AssessmentAligned` event.

### FullAlignmentCompleted
Manager-only event marking alignment complete for a cycle. Flips participant status to `aligned` and freezes ALL ratings (including aligned values). Natural snapshot point for RES — long person-development streams will compress here when snapshotting infrastructure ships.

### Seeded Rating
A `SelfRated` / `ManagerRated` event with `source: "seeded"` and `seeded_from_cycle_id` set. Emitted automatically when a person enrols in a new cycle for a framework where they had previously completed alignment — both perspectives are pre-populated with the prior cycle's `aligned_frequency`. The participant remains in `enrolled` (seed events don't trigger `started`) until a real human revision lands. Source flips back to `"human"` on first revision.

### RatingSeedSkipped
Audit-only event emitted during seed-from-prior-cycle when a prior aligned capability's `stable_id` no longer exists in the new cycle's framework version. No projection writes a read model row today; the future framework-migration UI will replay these to surface a "use this rating" affordance against the migrated equivalent capability.

### Evidence
Feedback, observation, or documented behaviour. Has `source` (self/manager/peer), `evidence_type` (predefined enum + `other` with `custom_type_label`), optional `ExternalReference` (system, url, external_id, metadata) for linking to GitHub PRs, Linear issues, Slack threads, etc.

### Evidence Relinking
`EvidenceRelinked` event. Changes which capability/level evidence is associated with. Original link preserved in event history — full audit trail.

### ArchivedCapabilityAcknowledged
When framework versioning archives a capability with existing ratings, the person must `relink` (move context to active capability) or `dismiss`. Assessment can't complete until all resolved.

### requires_reassessment
Flag on `FrameworkMigration` mappings. Signals prior rating may no longer be meaningful. Set automatically for splits and meaningful changes. Can be set manually for any reason. Tracked via `ReassessmentFlagged` / `ReassessmentResolved` events in person streams.

---

## Growth Plan Concepts

### GrowthPlan (projected from events)
Development plan within a person's development stream. Goal + target date + focus areas + check-ins. Lifecycle: `draft` → `agreed` → `in_progress` → `reviewed` → `superseded`.

### goal_type
`close_gaps` | `next_level` | `career_mobility` | `skill_development`

### FocusArea
Development focus loosely tied to a capability (nullable for cross-cutting). Gap identified + success criteria + action plan + action type (70/20/10: on_the_job, coaching, training).

### CheckIn
Monthly touchpoint. `CheckInRecorded` event with focus areas discussed, progress, feedback, next steps. Append-only (amendments via explicit `CheckInAmended` event).

### Freshness
Derived metric: time since last `CheckInRecorded`. >30 days amber, >60 red. Powers the manager dashboard.

---

## Technical Concepts

### Event Store (RES)
RailsEventStore with `ActiveRecord`-backed repository. Tables: `event_store_events`, `event_store_events_in_streams`. Optimistic concurrency via stream version. JSON serialization.

### Stream
Ordered event sequence for an aggregate instance. Named `tenant-{id}/Framework-{id}` or `tenant-{id}/PersonDev-{person_id}-{framework_id}`. Stream name is the tenant isolation boundary in the event store.

### Projection
Read model materialised from events. Synchronous projections update in the same transaction (via RES `Dispatcher`). Async projections via `ActiveJobScheduler` + Solid Queue. Projections are standard ActiveRecord models with `acts_as_tenant :tenant`.

### Snapshot (RES)
Serialised aggregate state at a specific event version, so a load replays only the events after it. Only the Org Graph structure aggregate keeps one, in each process's memory (`OrgGraph::StructureCache`); none is stored in the event store. See [event-store.md → Loading Aggregates](architecture/event-store.md#loading-aggregates).

### Command
Value object representing an intent. Passed to a command handler which loads the aggregate, calls methods, and stores resulting events. Commands carry `person_id` (from `current_person`), never `user_id`.

### User vs Person vs TenantUser
**User** = global Devise authentication identity. Credentials, sessions, `global_admin` flag. NOT tenant-scoped — a single User can belong to multiple tenants. **TenantUser** = tenant-scoped join record linking User to Tenant. Carries role within that tenant (`member` | `admin`) and an optional link to Person via `person_id`. **Person** = domain entity. Org chart position, manager. Events reference `person_id`. Controllers translate `current_user` → `current_tenant_user` → `current_person`.

### acts_as_tenant
Row-level multi-tenancy. All tenant-scoped ActiveRecord models have `tenant_id` and `acts_as_tenant :tenant`. Set per-request via `set_current_tenant_through_filter`. **User is NOT tenant-scoped** — it is a global identity. TenantUser, Person, and all projection read models are tenant-scoped. Event store isolation is via stream name prefixes, not `acts_as_tenant`.

### EventStreamNaming
Helper module that constructs tenant-namespaced stream names. All code uses this — never hand-builds stream names.

### Solid Queue
Rails 8 default for background jobs. Powers RES async event handlers (notifications, async projections). Configured via `config/queue.yml`.

---

## Org Graph Concepts

### Org Graph
The operational facts about people and teams: who works here, their title, level and manager, and which units they belong to. Most facts are mirrored from the HRIS; Espalia holds the rest. Identity stays on the `people` row, and events carry a person only by id.

### Person stream
One RES stream per person (`tenant-{id}/Person-{person_id}`). Holds that person's facts, each with its provider and effective date, and their memberships of units.

### Structure stream
One RES stream per tenant (`tenant-{id}/OrgStructure`). Holds the taxonomy of unit kinds and every unit's life: created, renamed, moved, retired, succeeded.

### Unit
A team, squad, department or any other group in the taxonomy. A unit has a kind, a parent, owners and members. A retired unit keeps its history, unless its creation was changed back on its first day.

### Membership
A person's place in a unit, with an allocation between 0 and 1. It lives in the person's stream, since it is a fact about the person; a unit's members are a projection.

### Provider
Who supplies a kind of fact: an HRIS or Espalia. Each kind of fact has one provider, and only that provider changes it. A mirrored unit's name, parent and members come only from the HRIS.

### Succession
A stated link from one or more units to the units that carry on their work. The Org Graph never infers one.

### Fact age
How long since the Org Graph last learned or confirmed a fact. A fact goes stale after the tenant's threshold, 90 days by default.

### Effective time and learned time
Every fact in the history has both: when it took effect, and when the Org Graph learned of it. A correction adds a row with a later learned time, so the Org Graph can still say what it knew before.

### Forgetting
Erasing a leaver's identifiers from the `people` row once the retention period has passed, or on request. Their operational history stays, under an id that no longer names anyone.

---

## Team Planning Concepts

### Scenario relation
How a scenario stands to its parent. `then` is the next step, starting the day after its parent ends. `instead` is an alternative over its parent's period. `on` is the rest of a split scenario, sitting on the agreed part over the same period; only `ScenarioSplit` makes it, and the pair reads as one step.

### Split
`ScenarioSplit` moves the agreed changes of a scenario, with every earlier change they overwrite, into a new scenario that takes its place. The original keeps its id and the rest, and sits `on` the agreed part, so every scenario resolves as before.

---

## Integration Concepts

### HRIS Adapter
Pluggable interface for syncing Person data from HiBob, BambooHR, etc. Keeps identifiers on Person records and writes every other fact to the Org Graph, issuing a command only for each difference it finds; it sets title and status directly only on a row it inserts, and writes `department` to the row on every sync. The title mapping in `Tenant.hris_config` is applied when Person Development follows the Org Graph. Does NOT create User records.

### Notification Handler
RES async handler (ActiveJob) dispatched via Solid Queue. Sets tenant context from event metadata, then sends via configured adapter (Slack, Teams, email).

### ExternalReference
Value object on Evidence. `system` (github, jira, linear, slack, etc.), `url`, `external_id`, `metadata` (jsonb). Enables traceability to source systems.
