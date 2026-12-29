# frozen_string_literal: true

# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
free_text = %w[name names label title description body text content comment note notes message reason rationale about
               query value payload signature surname username nickname]

Rails.application.config.filter_parameters += [
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc,
  # Pay band figures, actual pay, exchange rates and budget lines, by exact key: a symbol matches any key
  # containing it, which would hide pay_band_id
  /\A(?:pay|pay_band|minimum|midpoint|maximum|exchange_rate|rate|budget_line|amount|head_count|file|csv|rows)\z/,
  # Free text and names, alone or as a suffix (confirm_name, custom_type_label), never as a prefix: role_id and
  # name_order stay readable. Rails also hides these attributes in a record's #inspect.
  # test/integration/parameter_filter_coverage_test.rb fails on a new key that is neither filtered nor reviewed.
  /(?:\A|_)(?:#{free_text.join("|")})\z/i,
  # The same words ending a camelCase key, as a JSON body may send them: displayName, fullName
  /[a-z0-9](?:#{free_text.map(&:capitalize).join("|")})\z/,
  /\A(?:q|role|level|cost_centre|department|location|country|facts|url|additional_links|desired_links|proposed_attributes|metadata)\z/,
  # Department, unit and level-type names that arrive under these keys
  /\A(?:from|to|placements|conversion|withdrawn_conversion|matches|resolutions)\z/,
  # A feedback draft's token, which the evidence hub reads from the address. By exact key, so draft_status stays readable
  /\Adraft\z/,
  # A list cursor, which can encode a framework's name
  /\Acursor\z/
]
