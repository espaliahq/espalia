# HRIS Integration: Role and Level Mappings

> Part of the [hris-integration.md](../hris-integration.md) guide set. Read this when: changing how HRIS titles map to roles and levels, the Unmapped titles card, or title normalization.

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

The `Client` adds the level field to the requested fields; `ResponseMapper#level_label` reads the same path under `humanReadable` (APPEND mode gives the display string, which should be the ordinal number). The HiBob sync records that value as the person's level fact and writes no level to the `people` row. When `mapping.level_ordinal` is nil, the resolution reads the level fact through `OrgGraph::PersonLevels`, so a workspace that set another provider for levels resolves by that provider's value ([integrations.md](../../architecture/integrations.md)).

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
