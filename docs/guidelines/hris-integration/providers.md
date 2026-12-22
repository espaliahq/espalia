# HRIS Integration: Adding a Provider

> Part of the [hris-integration.md](../hris-integration.md) guide set. Read this when: adding an HRIS provider, or changing the development name pseudonyms.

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
