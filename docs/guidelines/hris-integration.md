# HRIS Integration Standards

> How to work with HRIS adapters, configure role/level mappings per tenant, add new providers, and test the sync.
> For the architecture background, see [docs/architecture/integrations.md](../architecture/integrations.md).

## File structure

```
app/
  integrations/
    hris/
      base_adapter.rb                  # Abstract interface (Hris::BaseAdapter)
      field.rb                         # Hris::Field — one catalogue field: id, name, :list or :text
      field_rows.rb                    # Hris::FieldRows — a field's values beside the rows they land on
      dev_name_whimsifier.rb           # Dev-only deterministic name pseudonymizer
      hibob/
        client.rb                      # Hris::Hibob::Client — Faraday HTTP
        adapter.rb                     # Hris::Hibob::Adapter — the passes of a sync
        response_mapper.rb             # Hris::Hibob::ResponseMapper — pure mapping
        email_claims.rb                # Hris::Hibob::EmailClaims — who holds each email during Pass 1
        errors.rb                      # Hris::Hibob::Errors::{AuthenticationError,RateLimitError,ApiError,UnexpectedResponseError}
        webhook_validator.rb           # HMAC-SHA512 signature verification
  models/
    hris_config.rb                     # StoreModel for Tenant.hris_config
    hris_role_mapping.rb               # StoreModel — title → role + optional level
    hris_field_mapping.rb              # StoreModel — optional field-level overrides
  jobs/
    hris_sync_job.rb                   # Per-tenant background sync
    hris_sync_all_tenants_job.rb       # Recurring fan-out job
```

## Key conventions

- **No global state.** Every `Client` instance takes `service_user_id`, `api_token`, and optional `level_field_id` in the constructor. Adapters read `tenant.hris_secrets` (an `HrisCredentials` — its `inspect` never prints a value) per sync. Never use class-level config.
- **Credentials are set on the integrations page.** Provider, sync options and the write-only credential fields (service user id, API token, webhook secret) save through `Tenant#update_hris!` on `/tenant/integrations/hris` — a blank field keeps the stored value, and nothing echoes one. Secret writes are web-only (the feedback-exchange precedent): MCP keeps read-only status. **Disconnect** on the same page removes the credentials and turns the sync off, keeping the mappings (`Tenant#disconnect_hris!`).
- **Namespace style.** Use `class Hris::Hibob::X` not nested modules (per [rails-controllers.md](rails-controllers.md) style). The `app/integrations/` directory is a Zeitwerk root — files map to `Hris::*` directly (no `Integrations::` prefix).
- **Errors namespaced under `Errors` module.** Zeitwerk expects one constant per file; the errors module holds all error classes in a single `errors.rb`: `Hris::Hibob::Errors::AuthenticationError`.
- **Tenant metadata on RES commands.** When dispatching PersonDevelopment commands (assign/change role/change level) from an adapter, wrap the loop in `Rails.configuration.event_store.with_metadata(tenant_id: tenant.id)`. The projection reads this to set `ActsAsTenant` context.
- **Record people and write Org Graph differences (Pass 2b).** After managers resolve, the adapter hands each touched person's title, HiBob level label (only with a level column), manager, site, FTE (`payroll.employment.fte`, a percentage, stored as a fraction), employment type (`payroll.employment.type`, HiBob's own label), start date, termination date (`internal.terminationDate`) and employment status to `OrgGraph::CommandHandler#sync_person`, inside `with_hris_event_context`. One load per person. A person the Org Graph has not seen gets `PersonRecorded` with those facts, an inactive one as `left`; after that a change in status writes `PersonLeft` or `PersonReturned`, and each differing fact writes its event, provider `hibob`, effective today. A leaver's facts are not compared. A join is effective on the start date and a leaving on the termination date; someone HiBob shows active before their start date stays `pending`. `ResponseMapper#org_graph_facts` reports a fact only when HiBob sends its field: HiBob silently drops a field the service user can't read, and that fact is then never compared, while a field sent blank is recorded as absent. Each command is refused unless `hibob` holds the fact, as the structure stream's `FactProviderSet` events have it (never `org_fact_providers`, which a Structure rebuild empties), and the person carries a `hibob` external id; connecting the HRIS and predeploy's `org_graph:claim_hris_facts` hand it `OrgGraph::StructureAggregate::HRIS_FACTS`, and a refused person lands in the result's `errors` without stopping the run. A fact the sync starts writing joins that list in the same change. Country is always absent until the field mapping (6.4). Rolling it out to an existing tenant: [org-graph-first-sync.md](../runbooks/org-graph-first-sync.md). The manager comes from the row's `reportsTo`, so an explicit null records a lost manager, while a withheld or unreadable `reportsTo` (`ResponseMapper#manager_supplied?`) or a manager Espalia does not know is left uncompared. Person Development is untouched unless the tenant is fed (story 9.1 below). Cost centre joins with the field mapping (6.4). See [org-graph-design.md](../team-planning/org-graph-design.md#how-the-sync-writes). **New providers must do the same.**
- **Leave people the response no longer holds (Pass 2c).** Every HiBob person whose `external_id` is missing from the response goes to `OrgGraph::CommandHandler#record_absence`, inside `with_hris_event_context`: `PersonLeft`, provider `hibob`, effective on the first sync that misses them. Someone already left, or never recorded, gets nothing, so later syncs write nothing. A failed request, a response without an `employees` list, or one carrying a `cursor` raises in `Client#search_people` before any pass runs. HiBob returns every person in one response and never pages it, so the client makes one call. A returner matches by `external_id`, so they keep their Person and stream, and Pass 2b writes `PersonReturned`. A write that fails is reported in the result's errors and does not hold up Pass 3. The next sync, still missing them, writes the `PersonLeft`, dated that day, and the feed offboards them then (story 1.4 below). The pass loads one stream per absent HiBob person on every sync. **New providers must do the same.**
- **Brake on mass leaving (Passes 2b, 2c and 3).** Before Pass 2b, `Hris::BaseAdapter#hold_leavings?` counts the active people missing from the response together with the active people it marks inactive. When they are more than both numbers in `ABSENCE_BRAKE`, 10% of the provider's active people and 5 people, nobody leaves this run: Pass 2b skips the rows it would leave, and Passes 2c and 3 get no absent people. Their other facts wait for the next sync too. Passes 2c and 3 read one absent set, `#absent_people`, so `Person.status` and the Org Graph agree on who left; it is empty when the response is empty (a failed sync), and it runs the brake itself, keeping the first verdict of the run, so a provider that calls only `#absent_people` is braked on the people missing. A partial response, such as a service user who lost sight of a department, looks like a mass leaving, and a `PersonLeft` stays in history. Either refusal adds one error that names nobody; a tripped brake also logs a warning with the counts. The next sync decides afresh, so a lasting partial response, or a real mass leaving, trips it on every sync until someone acts. A trip also records one `HrisSyncIssue` of kind `leavings_held` for the tenant, holding the counts alone (`would_leave`, `missing`, `inactive`, `employed`) and the days it first and last held. An empty response records it too, with every active person missing, whatever the organisation's size, unless nobody is active. A run the brake weighs and lets through clears it, unless that run cannot write its leavings (during an Org Graph rebuild). An empty response with nobody active clears it too, as does disconnecting or saving another HRIS account (which voids a pending confirmation). While the HRIS doesn't supply employment status, no leaving can be written, so the brake counts no one and records nothing. A provider says so by overriding `#writes_leavings?`, which is true by default. While the sync is on, admins see it on the HRIS page above the configuration, which still shows the last sync, as the other facts did sync; MCP clients read it as `leavings_held` from `integrations_hris_sync_issues`. An admin of the organisation can let one hold through once, from the HRIS page or with `integrations_confirm_hris_leavings`. A platform admin can too, from the HRIS page, which they reach without a membership; MCP needs one. The row keeps the confirmer's user id either way; a platform admin with no membership reads as "A platform admin", never by name or address. The confirmation binds to the hold's row, counts, first day and `held_version`, and queues a sync. That sync, or a later one, marks those people as left only if the HRIS still shows the same people leaving, in the same counts, whatever the employed total. It leaves only the people confirmed as missing, so anyone else who drops out of the response during that run waits for the next sync to weigh. If it writes only some of them, the hold stays, marked with that confirmation's id (`shortfall_of`), and the page says how many it wrote. Nobody can confirm that hold until the next sync weighs the rest and records it again, which clears the mark. No confirmation is offered for an empty response, so the issue says to check the connection, or for a hold recorded without a digest, which the next sync records again so it can be confirmed then. If the HRIS later shows a confirmed leaver employed, they come back without their teams. They rejoin an open cycle only in the framework their job title maps to. **New providers must call `#absent_people`, and `#hold_leavings?` first when their response can mark people inactive. They override `#writes_leavings?` when they can lose employment status.**
- **Never write a forgotten person back (story 8.2).** A row `OrgGraph::Forgetting` erased keeps only `forgotten_external_id_digest`, an HMAC of `tenant:source:external_id`. Pass 1 computes the digest for any id no live row holds. A match HiBob shows as not employed, or employed but not yet started, is skipped and counted in the result's `forgotten_skipped`, naming nobody. A match back at work gets a new Person with a new id, and the digest moves off the old row in the same transaction, so the two are never linked. If any row holds a digest and the key is missing, the sync raises `OrgGraph::Forgetting::KeyMissing` before writing anything. The forgetting run also calls the adapter's `active_external_ids` to spare anyone the HRIS still holds. Operating it: [org-graph-forgetting.md](../runbooks/org-graph-forgetting.md). **New providers must do the same.**
- **Leave the projected columns to the Org Graph (story 1.4).** The sync refuses a tenant without `org_graph_people_projected_at` (`Hris::SyncRefused`, below). Pass 1 sets `job_title` and `status` only on a row it inserts, no pass sets a manager, and Pass 3 marks no one inactive: Pass 2c's `PersonLeft` does it through the projection, and Pass 3 records anyone never recorded as having left, dated by the same evidence a cut-over reads (`OrgGraph::PeopleCutover.leaving`): the termination date their stored HiBob record holds, when it falls on or before the sync's day and not before the record's start date, else the sync's day, with the source in `left_on_source`. Their row was active, so its last update is no evidence. Nothing works around a failed Pass 2c write: the person stays active, the error is reported, and the next sync writes the `PersonLeft`, so offboarding waits one sync. Pass 2b's events write all three through `OrgGraph::Projections::PeopleColumns`, so Pass 2b reads HiBob's status from the response, never from the row. A new person's row still starts with HiBob's title and status. The whole sync runs inside `OrgGraph::PeopleCutover.hold_off(tenant)`, since it reads the flag once and a cut-over must not land mid-sync. Cutting a tenant over, for good: [org-graph-people-cutover.md](../runbooks/org-graph-people-cutover.md). **New providers must do the same.**
- **Feed Person Development from the Org Graph, never from the sync (story 9.1).** The sync assigns, moves and offboards no one. It refuses a tenant without `person_development_fed_at` or `org_graph_people_projected_at`: it raises `Hris::SyncRefused` before asking the HRIS for anyone, and again as the first line inside `hold_off`, before anything is written, and `HrisSyncJob` logs one error line naming the tenant and the runbooks to follow. The HRIS page tells admins in plain words that the sync is off, with no runbook paths, and disables Sync now; `integrations_hris_sync_issues` returns the message and its runbooks as `sync_refused`. A tenant's first sync cuts it over before that point, so it is fed by then (below). `OrgGraph::SyncHandlers::PersonDevelopmentFeed` follows each `PersonRecorded`, `TitleChanged`, `LevelChanged`, `ManagerChanged`, `PersonLeft` and `PersonReturned`, and `OrgGraph::PersonDevelopmentFeed#reconcile` reads the person's Org Graph stream and Person Development stream and issues only the difference: assign, one role change (title and level together), a level change, a withdrawal then unassignment for a leaver, a reassignment for a returner, and the reporting manager, which is the authoritative source for manager-rating authority (`RecordedReportingManager`, see [authorization.md](authorization.md#assessment-permissions)). It resolves through `Integrations::HrisTitleResolution#target`, so it maps titles exactly as the integrations page lists them. Only HRIS-held people are placed, from the framework the title mapping resolves into; a leaver is withdrawn and unassigned even once forgotten and gets nothing more after that, and an unmapped title keeps the current assignment. The reporting manager is recorded in every framework the person is assigned in, for HRIS-held people and for people Espalia holds (source `org_graph`); an Espalia-held person gets the manager step only, keeps it once they leave, and gets nothing once forgotten. A manager is cleared only when whoever supplies the fact said there is none (`PersonAggregate#fact_supplier`); a fact a person was recorded without, or a withheld field, clears nothing. A person recorded with no manager therefore keeps a manager Person Development already held until a provider names a new one; the cut-over's dry run cannot count them. Each reconcile runs in a savepoint, so a refusal is logged and counted under `errors` without failing the sync. The result's `person_development` counts what the handler did, and `HrisSyncJob` then enqueues `OrgGraph::PersonDevelopmentSweepJob`, which reconciles every HRIS-held person and the manager of every assigned person Espalia holds, one short transaction each, so a mapping edited between syncs lands too. It then withdraws and unassigns every inactive person Espalia holds who still takes part (`PersonDevelopmentFeed#offboard_espalia_held`), as no Org Graph change ever reaches them. It writes the same events, with the same provenance, as the sync's own offboarding once did. `OrgGraph::PersonDevelopmentDailySweepJob` runs the same sweep once a day in every fed tenant, with or without an HRIS, so a manager change dated ahead becomes the rater on its date; it skips a tenant whose cut-over holds the lock (`PeopleCutover.clear_to_hold?`) until the next day. A reconcile plans from the assignments, enrollments and published framework, so it raises `ProjectionVersion::Rebuilding` while any of their projections (`PersonDevelopmentFeed::PLANNED_FROM`) is rebuilt. The sweep picks its people from the assignments and enrollments too, so during one of those rebuilds it skips everyone, HRIS-held and Espalia-held, and counts them under `skipped_while_rebuilding`. During a structure rebuild a fed tenant's held-back leaver keeps their assignment, since the Org Graph still has them employed; the next sync writes `PersonLeft` and the feed offboards them. The flag is read inside `hold_off`, like the people cut-over's. `OrgGraph::PersonDevelopmentCutover` expects two kinds of change and refuses any other: a manager clear, and the withdrawal and unassignment of someone whose Org Graph stream says they left, which its apply makes through the feed; with `ACCEPT_FEED=1` it also makes, once listed and confirmed, the assignments, role and level changes and manager records the feed computes. It lists HRIS-held people only and its apply issues nothing for people Espalia holds; the sweep after the cut-over brings their reporting managers into line. Feeding a tenant, for good: [org-graph-person-development-cutover.md](../runbooks/org-graph-person-development-cutover.md). **New providers get this for free once they write the Org Graph.**
- **Cut a never-synced tenant over on its first sync.** When `Tenant#hris_first_sync?` holds (no sync has finished, no one came from an HRIS, and neither flag is set), the adapter checks the Org Graph structure is not rebuilding, fetches everyone from HiBob, then cuts the tenant over in one short transaction of database work only. It tries the cut-over key, takes the Org Graph structure's lock, locks the tenant row, checks `hris_first_sync?` again, and runs `OrgGraph::PeopleCutover` and then `OrgGraph::PersonDevelopmentCutover`. Once that commits, the passes run as any cut-over tenant's sync would. Everyone already there is recorded as Espalia's, and Pass 1 adopts those the HRIS holds by email, so the tenant's people arrive fed and no sync runs unfed. A sync that fails after the commit leaves a tenant cut over but never synced, and the next sync handles it like any fed tenant's: it finds the flags set and takes the ordinary path. Each cut-over's own rollback joins the short transaction and is swallowed there, so the adapter checks `applied` and raises `Hris::SyncRefused`, which undoes both; `HrisSyncJob` logs and drops it, and notes `first_sync_stopped` on the HRIS config. The first sync raises `Hris::SyncDeferred` while a sweep or an erasure holds off cut-overs, and while a projection the cut-over writes is rebuilding. During a structure rebuild it raises it before calling HiBob, rather than run without the Org Graph, since a sync that recorded HRIS people would never be first again. `HrisSyncJob` tries it again ten minutes later, up to six times, then notes `first_sync_stopped`. While the tenant's first sync is still to come, the HRIS page shows either note in plain words, with the runbook, and a sync that finishes clears it. No HiBob call runs inside a transaction the sync opens. A hand-entered manager the HRIS replaces on that day leaves no reporting-line entry. What to do when it refuses: [org-graph-people-cutover.md → When the first HRIS sync refuses](../runbooks/org-graph-people-cutover.md#when-the-first-hris-sync-refuses). **New providers must do the same.**

## Development PII guard — whimsical pseudonyms

Dev environments sync against **real** HRIS accounts to validate the
integration, so `Hris::DevNameWhimsifier` (applied in the adapter's Pass 1,
development env only) deterministically replaces every person's name with a
whimsical pseudonym ("Clementine Puddleduck") before it touches the local
database. Key properties:

- **Deterministic** — the pseudonym is a pure function of the HRIS external id
  (SHA-256 → curated word lists), so re-syncs map the same employee to the
  same name, and the manager's name inside a report's `reportsTo` raw payload
  matches the manager's own record.
- **Uniform and collision-resistant** — lists are power-of-two sized (no
  modulo bias) and surnames are composed stem + ending (32 × 16 = 512), so
  duplicate surnames — which read as family relations — stay rare even for
  large orgs.
- **Covers the raw payload too** — `firstName` / `surname` / `displayName` are
  scrubbed in `hris_raw_data` (top level and `work.reportsTo`), not just the
  mapped `name`.
- **Emails are NOT scrambled** — TenantUser auto-linking (Pass 4) and SSO both
  match on email; changing them would break dev sign-in. Emails remain the one
  piece of real PII in a dev database.
- A dev database seeded before this guard existed still holds real names —
  re-running the sync (`bin/rails db:seed` or `HrisSyncJob`) rewrites them.
- Outside development `.call` is a pass-through; test/production data is
  untouched. Bump `DIGEST_PREFIX` to reshuffle all pseudonyms.
- **New providers must apply it too** — a future adapter (BambooHR, …) wraps
  its own mapped attrs the same way: `Hris::DevNameWhimsifier.call(attrs)`.

## Configuring role/level mappings

`Tenant.hris_config.role_mappings` is an array of `HrisRoleMapping` StoreModel entries.

**Tenant admins edit them on the HRIS integration page** (`/tenant/integrations/hris`): an "Unmapped titles" card lists every title active HRIS people hold that no mapping covers, and a shared modal maps, remaps or removes one title at a time. MCP clients use the same three Operations: `integrations_hris_titles` (read), `integrations_map_hris_title` and `integrations_unmap_hris_title` (both `:in_app`). Nothing is reassigned when a mapping changes — the next sync applies it, and each write previews what that sync will do.

Edits are **title-centric**: `HrisConfig#map_title` moves one title out of whichever mapping held it and into the group for its `(role code, level_ordinal)`, creating it if needed; `#unmap_title` removes it and drops a group it empties. So the stored shape is unchanged and a title can never be listed twice. Mappings are tenant data, entered on the integrations page — the seed writes none.

### Mode 1 — title carries the level

Use when HRIS titles like "Senior Software Engineer" directly imply a framework level:

```ruby
HrisRoleMapping.new(
  hris_titles: ["Senior Software Engineer"],
  framework_role_code: "E",
  level_ordinal: 5
)
```

No `level_field_id` needed. The mapping's fixed `level_ordinal` wins even if the HRIS also has a level column.

### Mode 2 — level from a separate HRIS custom column

Use when the HRIS has a "Level" field populated with the ordinal (e.g. a HiBob custom column `work.customColumns.column_1234567890123` containing values `"1"` through `"10"`):

```ruby
# On HrisConfig, the catalogue id the picker saves:
level_field_id: "work.customColumns.column_1234567890123"

# In role_mappings — no level_ordinal:
HrisRoleMapping.new(
  hris_titles: ["Engineering Manager", "Senior Engineering Manager"],
  framework_role_code: "EM"
)
```

The `Client` adds the level field to the requested fields; `ResponseMapper#level_label` reads the same path under `humanReadable` (APPEND mode gives the display string, which should be the ordinal number). The HiBob sync records that value as the person's level fact and writes no level to the `people` row. When `mapping.level_ordinal` is nil, the resolution reads the level fact through `OrgGraph::PersonLevels`, so a workspace that set another provider for levels resolves by that provider's value ([integrations.md](../architecture/integrations.md)).

**The admin chooses the level field by name** on the connection form ([#67](https://github.com/espaliahq/espalia/issues/67)). `Views::Integrations::HrisLevelFieldFrame` is a lazy frame inside that form, loaded from `Tenant::HrisLevelFieldsController#show`, which reads `field_catalogue` and offers each field by name, marked list or text, with None first. The page never waits on the HRIS. Until the frame loads, and whenever the HRIS can't be read or no credentials are stored, it carries the current value in a hidden field and says why, so saving the connection keeps it. A stored field the catalogue no longer lists stays selected, marked "no longer in the HRIS". The frame is web-only like the rest of the connection form.

**One stored form: the catalogue id**, the field's full path. A level field saved before [#67](https://github.com/espaliahq/espalia/issues/67) was a bare custom-column id (`column_…`); the `StoreHrisLevelFieldAsCatalogueId` migration gives it the `work.customColumns.` prefix. `Hris::Hibob::Client.field_path` reads either form (only a `column_…` id gains the prefix), and the client, the mapper and the picker all go through it, so the sync requests and reads the same field whether the migration or the code lands first. The mapper reads a `root.*` field at the top of `humanReadable`, where HiBob puts it. A form whose picker failed to render posts no level field, and the connection keeps the stored one.

### Mixed mode

Both modes can coexist in one tenant's mappings — some titles carry their level explicitly, others rely on the column.

### Title normalization

Titles are matched case-insensitively after `downcase.strip` — `HrisRoleMapping.normalize_title` is the one definition, and `HrisConfig#title_lookup` / `#mapping_for` the one lookup the adapter, the integrations page and the Operations share. Everything inside the title is significant: "Engineering Manager (EM3)" does **not** match a mapping for "Engineering Manager". Duplicates across mappings are rejected by `HrisConfig` validation.

### Unmapped titles

Skipped by the feed, and **the person keeps whatever assignment an earlier title gave them** — the sync neither moves nor unassigns them. That is how a renamed HiBob title leaves someone on the wrong ladder for weeks without anyone noticing (once, "Engineering Manager (EM3)" stayed on E3).

Three places now surface it:

- The integrations page's "Unmapped titles" card, which calls out each holder still on an assignment from an earlier title (`Integrations::HrisPersonRow#stale_assignment?`).
- `HrisSyncJob` logs `unmapped_titles`, `missing_roles`, `missing_levels` and `missing_ordinals` as a warning after every sync that had any. It reads them from `Integrations::HrisTitleResolution#skipped_assignments`, the resolution the page lists, so the line names the page's gaps for the current people and holds titles, codes and levels only.
- `integrations_hris_titles` over MCP.

`Integrations::HrisTitleResolution` is the one resolution of title → role and level. The feed places people by it (`#target`), and the integrations page, the MCP tools and a mapping's preview read the same rows — so a change to the rules lands in one place, and nothing can describe a sync that does something else. It resolves assignments within the framework the feed assigns into (`FrameworkState::Framework.first`).

### The sync must not save the config it read at the start

A sync runs for a while, and a mapping can change underneath it. The adapter stamps `last_synced_at` on a freshly locked, reloaded tenant (`stamp_last_synced`) rather than saving the `config` it read up front, which would write the old mappings back. Any new write to `hris_config` from a long-running path must do the same; the mapping Operations lock the tenant row too.

## The field catalogue

`adapter.field_catalogue` returns the HRIS's fields as `Hris::Field`s, so a settings screen can offer them by name and nobody pastes a field id ([org-graph-design.md → Which HRIS field a fact comes from](../team-planning/org-graph-design.md#which-hris-field-a-fact-comes-from)). Each field has:

- **`id`**: the path the people API takes. For HiBob that is the field's `jsonPath`, such as `work.department` or `work.customColumns.column_1700000000001`. `HrisConfig#level_field_id` holds this id too (see Mode 2).
- **`name`**: the label HiBob shows.
- **`kind`**: `:list` when the value comes from a named list and so has an id of its own (HiBob types `list`, `multi-list`, `hierarchy-list`), else `:text`. Dates, numbers and employee references are `:text`, since their values carry no id.
- **`values`**: a list field's `Hris::Field::Value`s (`id`, `name`), read from `GET /company/named-lists` by the field's `typeData.listId`. A hierarchy list is flattened, an archived value is dropped with its children, and a value with no id is dropped. The named lists are fetched only when some field is a list. A list HiBob did not return leaves the field a list with no values.

The base adapter caches the catalogue per tenant and HRIS account for an hour (`FIELD_CATALOGUE_TTL`), as plain hashes under a key that names `Hris::Field::SHAPE`, so a deploy that changes the shape never reads an old entry; providers implement only the uncached `fetch_field_catalogue`. **An HRIS failure raises** (the client's `Errors::*`, or `Errors::UnexpectedResponseError` for a body of the wrong shape) **and caches nothing**, so a caller never mistakes an outage for a tenant with no fields. HiBob documents the named lists as an array of `{ name, items }`; the adapter also reads an object keyed by list name, and a list's entries under `values` when it has no `items`, since no live response has confirmed the shape yet. A list with neither array raises. Test with `test/fixtures/files/hibob/people_fields_response.json` and `named_lists_response.json`; the test environment's null cache store means a caching test swaps in a `MemoryStore`.

## Which fields a sync asks for

Every HiBob people search asks for this fixed set, `Hris::Hibob::Client::BASE_FIELDS`, and nothing else unless an admin chose it:

```text
root.id
root.email
root.firstName
root.surname
root.displayName
root.isActive
work.title
work.department
work.reportsTo
work.site
work.startDate
work.isManager
payroll.employment.fte
payroll.employment.type
internal.terminationDate
```

The code chooses these, so the rule below doesn't apply to them. `client_test.rb` reads the block above and fails when the constant differs, so a new base field means editing both, on purpose. Give HiBob's service user what this set and the work section need and nothing more: the two `payroll.employment` fields are the only payroll fields a sync reads, and it reads no personal field beyond the names and address above.

An admin's choices are the level field (`HrisConfig#level_field_id`), each fact's fields (`OrgFactProvider.fields_for`) and each mirrored structure level's field (`OrgTaxonomyLevel#provider_field`). A choice joins the search only when the catalogue lists it with category `work` and a type in `Hris::Field::SELECTABLE_FIELD_TYPES`, the test `Hris::Field#selectable?` makes. Every write that stores a choice, and the field preview, refuses one that fails (`Hris::SelectableField#selectable_field!`). The field pickers on the HRIS page and on Org Graph Settings list only fields that pass, plus the stored one when it fails, marked *left out by the sync*. Saving the connection checks only a newly chosen level field. A field stored before the rule, or one HiBob has since moved or dropped, is checked again on every sync by `Hris::StoredFieldCheck`, before anyone's record is read:

- **A field that fails is left out of the request.** Its level, fact or structure level stays as it was, and everything else syncs. A site travels with its country, so a country field left out leaves a recorded person's site uncompared too, and records a newcomer with the site and no country. The adapter passes the facts with a part left out as `sync_person`'s `withheld:`, and the handler decides under the person's lock whether they are recorded.
- **Each one left out is a `refused_field` sync issue**, naming the setting, the field's id and its label, never a value. The HRIS page lists them under *Fields the sync leaves out*, and `integrations_hris_sync_issues` returns them as `refused_fields`. An issue clears once a sync finds the field passes or no longer stored.
- **A catalogue that can't be read passes nothing.** The sync still runs on the base set, the result's `errors` says why every stored field was left out, and the issues already recorded stand.

Custom fields in the `work` category are allowed, and `SELECTABLE_CATEGORIES` stays `work` only. The category check is the second fence. HiBob's service user should hold no payroll or personal permission beyond what the base set above needs, so HiBob itself withholds any other pay or personal field.

## Previewing a field

Before an admin chooses the field a level or a fact comes from, `Integrations::HrisFieldPreview` shows what it would give ([#107](https://github.com/espaliahq/espalia/issues/107)). For a level: the units it would make, with their labels and head counts. For a fact (`cost_centre`, `country`): who has a value and who would change from what the Org Graph holds. Both count the people the field is blank for and those whose record withholds it.

- **It writes nothing.** `adapter.read_field(field_id, kind:, alongside:)` asks the HRIS for that one field beside each current person's id, live and uncached, since `hris_raw_data` holds only the fields the last sync asked for.
- **One reader with the mirror.** Each record goes through `ResponseMapper#field_value`, which gives a `Hris::FieldValue`: `:value` with a list item's id and label (or a text field's text), `:blank` for a field sent empty, `:withheld` for a record that leaves it out, `:unreadable` for a value in a shape Espalia does not know, list or text (a hash or an array, or a flat wrapper with no `"value"`), and for a country whose site is unreadable. Unreadable says nothing, as withheld does: it never ends a membership, and the sync writes no site, country or cost centre for it, so the preview's unreadable count is exactly the people the sync skips. A site and country travel together, so either one unreadable skips both. The preview counts it on its own. Units are told apart by `#key`, the list id before the label, so two items sharing a label stay two units, as the mirror (6.7) makes them.
- **The people the next sync places, and no one else.** `read_field` runs the sync's own first pass, `Hris::Hibob::Adapter#first_pass`, with `write: false`, so the preview and the mirror count the same people ([#174](https://github.com/espaliahq/espalia/issues/174), [#198](https://github.com/espaliahq/espalia/issues/198)). The walk matches each person by HRIS id, adopts a row with no HRIS id by email, skips a forgotten person not back at work, or refuses: an email another HRIS id holds, a move onto an email another row holds, or a row that fails `Person` validation, such as a newcomer with no email or name. `Hris::Hibob::EmailClaims` tracks who holds each email in response order, so a dry run reaches the decisions a writing one would. Each walk reads its rows and email holders in one query each. A dry run leaves `hris_raw_data` alone, because the preview reads only a few fields and its payload would mark every held row changed. It asks HiBob for everyone, since HiBob's own active filter would also drop people on leave and hires yet to start. After the walk it leaves out a leaver (`isActive: false`), who still claims and frees emails during it, and a leaver HiBob shows rehired whose new start date is still ahead (the Org Graph holds them as left until then, as `OrgLeaver` records). `read_field_rows` gives each value beside the row it lands on, the adopted one included, or no row for a newcomer, who is compared as holding no fact. A withheld or unreadable person is never compared. A new rule for Pass 1 goes in `upsert_person`, and the preview follows it; `adapter_test.rb` runs every `read_field` case both ways and fails if they differ.
- **A pair waits for both halves here too.** The sync writes a country only beside a site, so the query passes `alongside: "site"` for `country` and the adapter reads anyone whose record withholds `work.site` as withheld.
- **"Would change" reads the person's stream** (`OrgGraph::PersonAggregate#fact`), because `org_fact_ages` keeps only facts Espalia provides. That is one stream read per person, fine for a preview an admin asks for.
- MCP clients call `integrations_hris_field_preview`, which returns counts and unit labels, never who is in a unit. A label is the field's own value, so a field that names people names them. A refused credential or a rate limit comes back as a parameter error with the same sentence the web shows.
- On the web, `Tenant::HrisFieldPreviewsController` renders `Views::Integrations::HrisFieldPreviewFrame` at `/tenant/integrations/hris/field_preview?field_id=…&target=…`, the panel the Org Graph settings screen loads in an eager frame for each fact and each empty level ([#126](https://github.com/espaliahq/espalia/issues/126)). `frame_id:` and `heading_level:` let each caller give it its own id and fit it under its own heading. A plain visit wraps it in a page of its own. Each HRIS error becomes a sentence in the frame, as the level field picker does; anything the Operation does not name is reported and shown as "did not answer".

## Adding a new HRIS field to the sync

To pull an additional field (e.g. employment type, cost center, location) through into `Person`:

1. **Migration** — generate a new migration (`bin/rails generate migration AddXyzToPeople xyz:string`), run `bin/rails db:migrate`.
2. **Client** — add the field to `BASE_FIELDS` in `Hris::Hibob::Client`, and to the list in [Which fields a sync asks for](#which-fields-a-sync-asks-for), whose test holds the two together. Only a work field belongs there. For custom columns, add a constructor parameter like `level_field_id` and include it via `default_fields`.
3. **ResponseMapper** — extract from the raw or humanReadable hash and add to the attrs hash returned by `#call`. Use `dig_human_readable_work` for list-type fields, `dig_work` for plain strings. A list field whose item id matters (it survives a rename, the label doesn't) also goes in `#list_values`, which pairs the id with the label from either payload shape: nested `work.<field>`, or flat `"/work/<field>" => { "value" => id }`.
4. **Tests** — add a case to `response_mapper_test.rb` with fixture data. Update `test/fixtures/files/hibob/people_search_response.json` if needed.
5. **Adapter** — no changes needed if you just want the field on Person. If the field affects assignment, change `Integrations::HrisTitleResolution`, which the feed places people by.

### A field the tenant's mapping names

An Org Graph fact can be read from a field each tenant chooses. The choice lives beside the fact's provider: `FactProviderSet` carries `fields`, the HRIS path for each part of the fact, and `OrgFactProvider.fields_for(provider)` reads them back. Setting a field always sets its provider in the same event, so a fact Espalia holds never has one. Moving the fact to another provider clears its fields.

The HiBob adapter passes `fields_for("hibob")` to the client, which requests each path beside `BASE_FIELDS`, and to `ResponseMapper#org_graph_facts`, which reads each part from its path. Only the parts in `OrgGraph::StructureAggregate::MAPPABLE_FIELDS` can be mapped: `cost_centre`, and a site's `country`. To make another part mappable, add it there and read it in `#org_graph_facts`. Keep the rule that a fact is reported only when HiBob sends its field, and that a pair waits for both halves. A fact with more than one part needs no rule of its own for a part whose field is left out: `withheld:` covers it. `adapter_test.rb` fails if a refused part doesn't withhold its fact, and `command_handler_test.rb` fails if a withheld fact with several parts is still compared.

Take each path from the catalogue (`#field_catalogue`), never typed, so the search names only fields HiBob knows.

### A structure level read from a field

A level the HRIS provides can name its field: `LevelProviderSet` carries `field`, projected as `OrgTaxonomyLevel#provider_field`. `Hris::LevelMirror.levels(provider)` lists those levels, the client requests each field, and after the people are recorded the adapter hands `Hris::LevelMirror` the catalogue and each current person's `ResponseMapper`. The mirror reads a person's value through `ResponseMapper#field_value`, which tells a value, a blank and a withheld field apart; keep that distinction in any new provider's mapper, since a withheld field must change nothing. Units are referenced as `"<field path>/<value id or text>"`. The rules are in [org-graph-design.md → How a sync mirrors a level](../team-planning/org-graph-design.md#how-a-sync-mirrors-a-level-67). The mirror is provider-agnostic: a new adapter calls it the same way. The mirror plans from the units and members Espalia holds, so it raises `ProjectionVersion::Rebuilding` while either projection is rebuilt. The adapter rescues it, writes no unit or membership, and adds the levels to the result's `levels_skipped_while_rebuilding`, kept apart from `errors` so a deploy that rebuilds raises no alert. Every Org Graph write also checks who provides a fact (`OrgFactProvider`), and the mirror reads its levels, from `org_graph/structure`'s tables, and a write is refused while any table its events feed rebuilds. So the sync holds the guard of the structure and of every reader of the events it writes from before it reads the levels to the end (`#unless_org_graph_rebuilding`). A sync that starts during one of those rebuilds still runs Passes 1 and 4, writes nothing to the Org Graph, and counts the people it skipped in `people_skipped_while_rebuilding`. A leaver's row still reads active, and they keep their assignment, until the next sync writes `PersonLeft` and the feed offboards them. A new adapter must do the same; see [projection-rebuild.md → Writes that refuse during a rebuild](../runbooks/projection-rebuild.md#writes-that-refuse-during-a-rebuild).

**A unit inside a declared structure is left where it is** ([#494](https://github.com/espaliahq/espalia/issues/494)). The HRIS's types belong to the organisation's structure, so the mirror never writes a parent that sits inside a unit's own structure. A new unit is created with no parent, and an existing one keeps its own. Each skip lands in the result's `units_in_structures` and persists as an `HrisSyncIssue` (kind `in_structure`), which keeps the day it was first seen and goes once a sync no longer reports the unit, or once its level is handed back to Espalia. Admins see them on the HRIS page and in the unit's drawer; MCP clients read them through `integrations_hris_sync_issues`.

**A person's login moves with their address.** When a sync changes a person's `email`, `LoginFollowsAddress` moves each login linked to them to the new address and replaces its credentials, so its sessions, reset link, Google link and MCP access end and the person signs in again at the new address. It takes the person's row, then the logins in id order. A login that can't move (another login holds the new address, or another person it is linked to keeps the old one) stays linked and keeps its role. Unless another person it is linked to still holds its address, its credentials are replaced too. The sync records an `HrisSyncIssue` of kind `login_address`, naming the login and the person by id only. Admins see it on the HRIS page under *Sign-ins to settle* until the login's address is its person's again; MCP clients read it as `sign_ins` from `integrations_hris_sync_issues`. The sync never changes a grant: an operator settles what remains with [login-addresses.md](../runbooks/login-addresses.md). A dry run touches no login.

**A tenant left with no admitted admin is recorded and reported once.** `HrisSyncIssue.check_no_admin` runs, under the grants lock, after a sync, a role change, a new account, a link or unlink, a destroyed membership, an admin's personless membership ending and a marked leaving or return, and daily for every tenant in `OrgGraph::ForgetDueLeaversJob` before and after any forgetting. While the tenant has at least one admitted member but no admitted admin, it holds one `no_admin` issue, naming nothing, and on first recording reports `HrisSyncIssue::NoAdmin`, handled, with the tenant id alone. It clears once an admitted admin exists or no admitted member is left. An operator restores one with [no-admitted-admin.md](../runbooks/no-admitted-admin.md).

**A tenant with one admin tells that admin, each time it becomes true.** The same checks run `HrisSyncIssue.check_one_admin`. With one admitted admin and another admitted member with a person, it records one `one_admin` issue per tenant, naming that admin's login and no unit, and after commit sends that admin alone `SoleAdminNotifier`, in the app and by Slack when on. A later check tells no one while the row names the same admin; finding another, it moves the row to them and tells them. The row clears when a second admin appears or no admin or other member is left, so each return to one admin tells them again. Meanwhile the members page tells that admin so. Read in another tenant, the notice has no link; a click marks it read and goes back to the referring page, or to the inbox without a same-site referrer.

### Handing a level over

A level Espalia holds moves to a field through `Hris::LevelHandover` (6.8): `#compare` reads the field live and sets it against the level's units, `#hand_over!` switches it as one cause in one transaction, and `#hand_back!` returns it. Each unit's value is suggested by name and confirmed by an admin; every unit left over must be succeeded or retired first, and a value can match only one unit. A leftover unit that can't retire today, because it has live sub-units or a change dated later, blocks the switch until someone moves them. A member whose list item the HRIS no longer offers reads as withheld, as the mirror reads it, and keeps Espalia's membership. Handing back also forgets the parents the mirror was reading for the level's units. The switch runs the mirror with `cause_id:` and `brake: false`, because the admin has already confirmed what it ends: over the brake, the operation needs the comparison's two counts. Both switches carry the comparison's fingerprint and are `:in_app` over MCP. The rules are in [org-graph-design.md → Handing a level over, and back](../team-planning/org-graph-design.md#handing-a-level-over-and-back-68).

## Adding a new HRIS provider

Subclass `Hris::BaseAdapter` under `app/integrations/hris/<provider>/`:

```ruby
# app/integrations/hris/bamboohr/adapter.rb
class Hris::Bamboohr::Adapter < Hris::BaseAdapter
  def provider_name = "bamboohr"

  def sync_people
    # Reuse the Pass 1-5 pattern from Hris::Hibob::Adapter
  end

  def fetch_employees
    client.list_employees
  end

  def fetch_field_catalogue
    # Map the provider's field metadata to Hris::Field, each :list or :text
  end

  private

  def client
    @client ||= Hris::Bamboohr::Client.new(
      service_user_id: tenant.hris_secrets.service_user_id,
      api_token: tenant.hris_secrets.api_token
    )
  end
end
```

Then register the provider in `HrisConfig::PROVIDERS` and add a branch in `Hris::BaseAdapter.for`, which the sync job and the level field picker both use. A provider that needs credential fields beyond `HrisCredentials::KEYS` extends that list, the connection form and `Tenant#update_hris!` together.

Each provider has its own Client, ResponseMapper, errors, and webhook validator. Do NOT try to abstract across providers — their APIs differ too much. Share conventions, not code.

## Testing HRIS adapters

### Client tests — use Faraday test adapter

```ruby
setup do
  @stubs = Faraday::Adapter::Test::Stubs.new
  @client = Hris::Hibob::Client.new(service_user_id: "u", api_token: "t")
  stubbed = Faraday.new(url: Hris::Hibob::Client::BASE_URL) do |f|
    f.request :json
    f.response :json
    f.response :raise_error
    f.adapter :test, @stubs
    f.headers["Authorization"] = "Basic #{Base64.strict_encode64('u:t')}"
  end
  @client.instance_variable_set(:@connection, stubbed)
end

should "fetch every employee in one response" do
  @stubs.post("/v1/people/search") { [200, {}, fixture_hash] }
  employees = @client.search_people
  @stubs.verify_stubbed_calls
end
```

Stub paths include the full `/v1/` prefix because Faraday resolves relative paths against `BASE_URL`.

### ResponseMapper tests — pure function, JSON fixtures

Load `test/fixtures/files/hibob/people_search_response.json` and assert against the returned attrs hash. No database, no mocks. Add new employees to the fixture for edge cases.

### Adapter tests — stub the client, use real DB

```ruby
setup do
  @tenant = create(:tenant, :with_hibob_config)
  ActsAsTenant.current_tenant = @tenant
  @fixture = JSON.parse(File.read(Rails.root.join("test/fixtures/files/hibob/people_search_response.json")))
end

def build_adapter(employees)
  adapter = Hris::Hibob::Adapter.new(@tenant)
  mock_client = Minitest::Mock.new
  mock_client.expect(:search_people, employees, show_inactive: true)
  adapter.instance_variable_set(:@client, mock_client)
  adapter
end
```

**No test reaches the live HiBob API.** `test/support/offline_hibob.rb` makes an unstubbed client raise the error an unreachable HRIS gives, so a system test that opens the HRIS page shows the level field frame's "did not answer" state. To show the picker, stub `Hris::BaseAdapter.for` with an object that answers `field_catalogue`, and keep the stub active until the frame is `[complete]` (`test/system/hris_level_field_system_test.rb`).

For tests of the feed or the title resolution, seed `FrameworkState::Framework` + `Role` + `Level` via factories in `test/factories/framework_states.rb` before running the sync. The feed finds the framework via `FrameworkState::Framework.first` within the tenant scope.

Most adapter tests build a tenant the Org Graph does not feed, so `build_adapter` syncs past the refusal through one seam, `PastTheRefusal`. Pass `past_the_refusal: false` to test the refusal itself.

### Factory trait

`test/factories/tenants.rb` has a `:with_hibob_config` trait that seeds sample `role_mappings` and `level_field_id`. Extend it when adding new mapping fields:

```ruby
trait :with_hibob_config do
  hris_config do
    HrisConfig.new(
      provider: "hibob",
      sync_enabled: true,
      level_field_id: "work.customColumns.column_test_id",
      role_mappings: [
        HrisRoleMapping.new(hris_titles: ["Software Engineer"], framework_role_code: "E"),
        HrisRoleMapping.new(hris_titles: ["Engineering Manager"], framework_role_code: "EM")
      ]
    )
  end
  hris_credentials { { "service_user_id" => "u", "api_token" => "t" } }
end
```

## Dev seeding

`db/seeds.rb` seeds the Null Island demo tenant with synthetic people and no HRIS connection. To exercise a real HiBob sync in development, enter the credentials and mappings on `/tenant/integrations/hris` (they live encrypted on the tenant) and press Sync now — the framework must exist first, or the feed places no one.

A dev server whose tenant has an HRIS provider set calls the real HRIS, whatever the credentials. To see the HRIS screens, run their system tests, which stub the adapter in-process; never point a dev tenant at a provider just to preview them.

## Anti-patterns

```ruby
# Bad — global credentials
class Hris::Hibob::Client
  @@service_user_id = ENV["HIBOB_USER"]
end

# Bad — hardcoded custom column
DEFAULT_FIELDS = [..., "work.customColumns.column_0000000000000"]

# Bad — nested module style
module Integrations
  module Hris
    class BaseAdapter; end
  end
end

# Bad — dispatching PersonDevelopment commands without tenant metadata
command_handler.assign_to_framework(person_id, fw_id, role_id, level_id)
# projection fails: no tenant_id in event metadata

# Good — wrap in with_metadata
Rails.configuration.event_store.with_metadata(tenant_id: tenant.id) do
  command_handler.assign_to_framework(person_id, fw_id, role_id, level_id)
end

# Bad — re-calling assign_to_framework on an already-assigned person
adapter.assign_to_framework(person_id, fw_id, role_id, level_id)
# raises "Person already assigned to this framework"

# Good — check the projection and dispatch the right command
case existing_assignment
when nil           then command_handler.assign_to_framework(...)
when same_role_and_level then skip
when different_role      then command_handler.change_person_role(...)
else                          command_handler.change_person_level(...)
end
```
