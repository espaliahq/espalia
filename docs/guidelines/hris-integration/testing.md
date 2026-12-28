# HRIS Integration: Testing and Dev Seeding

> Part of the [hris-integration.md](../hris-integration.md) guide set. Read this when: writing or changing an HRIS client, mapper or adapter test, the factory trait, or dev seeding.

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
