# frozen_string_literal: true

# Low-level HTTP client for the HiBob API.
#
# Handles authentication, rate limiting, and retries.
# Each instance is scoped to a single tenant's credentials — no global state.
#
# @example
#   client = Hris::Hibob::Client.new(
#     service_user_id: "...",
#     api_token: "..."
#   )
#   employees = client.search_people(fields: [...], show_inactive: true)
#
class Hris::Hibob::Client
  BASE_URL = "https://api.hibob.com/v1/"
  MAX_RETRIES = 3
  RETRY_BASE_DELAY = 2

  # A level field stored before #67 is a bare custom-column id. Since then it
  # is the catalogue id, the field's full path.
  CUSTOM_COLUMN_PREFIX = "work.customColumns."
  BARE_CUSTOM_COLUMN = /\Acolumn_[^.\/]+\z/

  BASE_FIELDS = %w[
    root.id root.email root.firstName root.surname root.displayName
    root.isActive
    work.title work.department work.reportsTo work.site work.startDate
    work.isManager
    payroll.employment.fte payroll.employment.type internal.terminationDate
  ].freeze

  # @param service_user_id [String] HiBob service user ID
  # @param api_token [String] HiBob API token
  # @param level_field_id [String, nil] the HiBob field holding the level
  #   ordinal, as its path (`work.customColumns.column_0000000000000`) or as a
  #   bare custom-column id. When set, every search requests it.
  # @param mapped_fields [Hash{String => String}] the fields the tenant's
  #   mapping names, by the part of a fact each holds. Every search requests them.
  # @param structure_fields [Array<String>] the field each mirrored structure
  #   level is read from. Every search requests them.
  def initialize(service_user_id:, api_token:, level_field_id: nil, mapped_fields: {}, structure_fields: [])
    @service_user_id = service_user_id
    @api_token = api_token
    @level_field_id = level_field_id
    @mapped_fields = mapped_fields
    @structure_fields = structure_fields
  end

  # The base fields, the level field when configured, the mapped fields and
  # the mirrored levels' fields.
  #
  # @return [Array<String>]
  def default_fields
    extra = [ @level_field_id, *@mapped_fields.values, *@structure_fields ].filter_map { |field_id| self.class.field_path(field_id) }
    (BASE_FIELDS + extra).uniq
  end

  # The field's path as the people API takes it. Only a bare custom-column id
  # (`column_…`) gains a prefix; anything else is already the field's id.
  #
  # @param field_id [String, nil]
  # @return [String, nil]
  def self.field_path(field_id)
    return if field_id.blank?

    field_id.match?(BARE_CUSTOM_COLUMN) ? "#{CUSTOM_COLUMN_PREFIX}#{field_id}" : field_id
  end

  # Fetches all employees via POST /people/search, in one response.
  #
  # @param fields [Array<String>] fields to include in the response
  # @param show_inactive [Boolean] whether to include inactive employees
  # @return [Array<Hash>] all employees
  # @raise [Hris::Hibob::Errors::UnexpectedResponseError] when the response has no
  #   employee list, or carries a cursor
  def search_people(fields: default_fields, show_inactive: true)
    response = request_with_retry(:post, "people/search", body: { fields:, showInactive: show_inactive, humanReadable: "APPEND" })
    employees = response["employees"]
    # A short list would read as people having left.
    raise Hris::Hibob::Errors::UnexpectedResponseError, "HiBob people search has no employee list" unless employees.is_a?(Array)
    # HiBob states this list is never paged or truncated: https://apidocs.hibob.com/reference/post_people-search,
    # https://apidocs.hibob.com/docs/people-read-api-contract
    raise Hris::Hibob::Errors::UnexpectedResponseError, "HiBob people search returned a cursor, so the list may be partial" if response["cursor"].present?

    employees
  end

  # Fetches field metadata.
  #
  # @return [Array<Hash>] field definitions
  def get_fields
    request_with_retry(:get, "company/people/fields")
  end

  # Fetches company named lists (departments, sites, etc.).
  #
  # @return [Array<Hash>] named lists
  def get_named_lists
    request_with_retry(:get, "company/named-lists")
  end

  private

  attr_reader :service_user_id, :api_token

  # @return [Faraday::Connection]
  def connection
    @connection ||= Faraday.new(url: BASE_URL) do |f|
      f.request :json
      f.response :json
      f.response :raise_error
      f.adapter Faraday.default_adapter
      f.headers["Authorization"] = "Basic #{Base64.strict_encode64("#{service_user_id}:#{api_token}")}"
      f.headers["Accept"] = "application/json"
    end
  end

  # Executes a request with retry logic and rate limit handling.
  #
  # @param method [Symbol] HTTP method (:get, :post, etc.)
  # @param path [String] API path relative to BASE_URL
  # @param body [Hash, nil] request body for POST/PUT
  # @return [Hash] parsed response body
  def request_with_retry(method, path, body: nil)
    retries = 0
    begin
      response = connection.public_send(method, path) do |req|
        req.body = body if body
      end
      response.body
    rescue Faraday::UnauthorizedError
      raise Hris::Hibob::Errors::AuthenticationError, "Invalid HiBob credentials"
    rescue Faraday::TooManyRequestsError => e
      retry_after = e.response&.dig(:headers, "retry-after")&.to_i || RETRY_BASE_DELAY
      raise Hris::Hibob::Errors::RateLimitError.new(retry_after: retry_after)
    rescue Faraday::ClientError, Faraday::ServerError => e
      retries += 1
      if retries <= MAX_RETRIES
        sleep(RETRY_BASE_DELAY**retries)
        retry
      end
      raise Hris::Hibob::Errors::ApiError.new(
        status: e.response&.dig(:status),
        body: e.response&.dig(:body)
      )
    end
  end
end
