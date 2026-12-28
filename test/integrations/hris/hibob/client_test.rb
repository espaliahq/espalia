# frozen_string_literal: true

require "test_helper"

class Hris::Hibob::ClientTest < ActiveSupport::TestCase
  setup do
    @stubs = Faraday::Adapter::Test::Stubs.new
    @client = Hris::Hibob::Client.new(
      service_user_id: "test-user",
      api_token: "test-token"
    )

    # Replace the client's connection with a stubbed one
    stubbed_connection = Faraday.new(url: Hris::Hibob::Client::BASE_URL) do |f|
      f.request :json
      f.response :json
      f.response :raise_error
      f.adapter :test, @stubs
      f.headers["Authorization"] = "Basic #{Base64.strict_encode64("test-user:test-token")}"
      f.headers["Accept"] = "application/json"
    end
    @client.instance_variable_set(:@connection, stubbed_connection)
  end

  context "#search_people" do
    should "fetch all employees from a single page" do
      fixture = JSON.parse(
        File.read(Rails.root.join("test/fixtures/files/hibob/people_search_response.json"))
      )

      @stubs.post("/v1/people/search") { [ 200, { "Content-Type" => "application/json" }, fixture ] }

      employees = @client.search_people
      assert_equal 3, employees.size
      assert_equal "bob-001", employees[0]["id"]
      @stubs.verify_stubbed_calls
    end

    should "take one response as the whole list, with no cursor" do
      @stubs.post("/v1/people/search") { [ 200, { "Content-Type" => "application/json" }, { "employees" => [ { "id" => "bob-001" } ] } ] }

      assert_equal [ "bob-001" ], @client.search_people.pluck("id")
      @stubs.verify_stubbed_calls
    end

    [ nil, "" ].each do |cursor|
      should "take one response as the whole list when its cursor is #{cursor.inspect}" do
        calls = 0
        @stubs.post("/v1/people/search") do
          calls += 1
          [ 200, { "Content-Type" => "application/json" }, { "employees" => [ { "id" => "bob-001" } ], "cursor" => cursor } ]
        end

        assert_equal [ "bob-001" ], @client.search_people.pluck("id")
        assert_equal 1, calls
      end
    end

    should "raise when a response carries a cursor, since HiBob never pages this list" do
      @stubs.post("/v1/people/search") do
        [ 200, { "Content-Type" => "application/json" }, { "employees" => [ { "id" => "bob-001" } ], "cursor" => "next-page-token" } ]
      end

      assert_raises(Hris::Hibob::Errors::UnexpectedResponseError) { @client.search_people }
    end

    should "raise when the response has no employee list" do
      @stubs.post("/v1/people/search") { [ 200, { "Content-Type" => "application/json" }, {} ] }

      assert_raises(Hris::Hibob::Errors::UnexpectedResponseError) { @client.search_people }
    end

    should "raise AuthenticationError on 401" do
      @stubs.post("/v1/people/search") { raise Faraday::UnauthorizedError }

      assert_raises(Hris::Hibob::Errors::AuthenticationError) do
        @client.search_people
      end
    end

    should "raise RateLimitError on 429" do
      @stubs.post("/v1/people/search") do
        raise Faraday::TooManyRequestsError.new(
          nil,
          { status: 429, headers: { "retry-after" => "30" }, body: "" }
        )
      end

      error = assert_raises(Hris::Hibob::Errors::RateLimitError) do
        @client.search_people
      end
      assert_equal 30, error.retry_after
    end
  end

  should "ask for exactly the base fields the HRIS guide lists" do
    guide = Rails.root.join("docs/guidelines/hris-integration/fields.md").read
    listed = guide[/^## Which fields a sync asks for\n.*?^```text\n(.*?)^```/m, 1]

    assert listed, "the guide's list of base fields is missing"
    assert_equal listed.split, Hris::Hibob::Client::BASE_FIELDS
  end

  should "keep the response body out of an API error's message, and on the error" do
    error = Hris::Hibob::Errors::ApiError.new(status: 503, body: "secret-body")

    assert_equal "HiBob API error 503", error.message
    assert_equal "secret-body", error.body
  end

  context "#default_fields" do
    should "not include custom level column when level_field_id is nil" do
      client = Hris::Hibob::Client.new(service_user_id: "u", api_token: "t")
      assert_not_includes client.default_fields, "work.customColumns.any"
      assert_includes client.default_fields, "work.title"
    end

    should "request the employment fields and the termination date" do
      fields = Hris::Hibob::Client.new(service_user_id: "u", api_token: "t").default_fields

      assert_includes fields, "payroll.employment.fte"
      assert_includes fields, "payroll.employment.type"
      assert_includes fields, "internal.terminationDate"
    end

    should "include the custom level column when level_field_id is set" do
      client = Hris::Hibob::Client.new(
        service_user_id: "u",
        api_token: "t",
        level_field_id: "column_test_id"
      )
      assert_includes client.default_fields, "work.customColumns.column_test_id"
    end

    should "request each field the tenant's mapping names, once" do
      client = Hris::Hibob::Client.new(service_user_id: "u", api_token: "t",
                                       mapped_fields: { "cost_centre" => "column_cc", "country" => "address.country",
                                                        "other" => "work.site" })

      assert_includes client.default_fields, "work.customColumns.column_cc"
      assert_includes client.default_fields, "address.country"
      assert_equal 1, client.default_fields.count("work.site")
    end

    should "request the field each mirrored level is read from" do
      client = Hris::Hibob::Client.new(service_user_id: "u", api_token: "t",
                                       structure_fields: %w[work.department column_division])

      assert_equal 1, client.default_fields.count("work.department")
      assert_includes client.default_fields, "work.customColumns.column_division"
    end

    should "request a level field stored as its path unchanged" do
      client = Hris::Hibob::Client.new(service_user_id: "u", api_token: "t",
                                       level_field_id: "work.customColumns.column_test_id")

      assert_equal 1, client.default_fields.count("work.customColumns.column_test_id")
    end
  end

  context ".field_path" do
    should "prefix a bare custom-column id and keep a path or a blank" do
      assert_equal "work.customColumns.column_1", Hris::Hibob::Client.field_path("column_1")
      assert_equal "work.department", Hris::Hibob::Client.field_path("work.department")
      assert_nil Hris::Hibob::Client.field_path("")
      assert_nil Hris::Hibob::Client.field_path(nil)
      assert_equal "/work/title", Hris::Hibob::Client.field_path("/work/title")
      assert_equal "employeeLevel", Hris::Hibob::Client.field_path("employeeLevel")
    end
  end

  context "#get_fields" do
    should "fetch field metadata" do
      expected = [ { "id" => "work.title", "name" => "Title" } ]
      @stubs.get("/v1/company/people/fields") { [ 200, { "Content-Type" => "application/json" }, expected ] }

      result = @client.get_fields
      assert_equal expected, result
      @stubs.verify_stubbed_calls
    end
  end

  context "#get_named_lists" do
    should "fetch named lists" do
      expected = [ { "name" => "Department", "values" => [] } ]
      @stubs.get("/v1/company/named-lists") { [ 200, { "Content-Type" => "application/json" }, expected ] }

      result = @client.get_named_lists
      assert_equal expected, result
      @stubs.verify_stubbed_calls
    end
  end
end
