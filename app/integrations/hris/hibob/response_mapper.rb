# frozen_string_literal: true

# Maps HiBob API employee data to Person-compatible attribute hashes.
#
# This is a pure mapping class with no side effects. It transforms
# the nested HiBob employee structure into flat attribute hashes
# suitable for Person.new / Person.update.
#
# @example
#   mapper = Hris::Hibob::ResponseMapper.new(employee_hash)
#   attrs = mapper.call
#   # => { external_id: "123", email: "alice@example.com", name: "Alice Smith", ... }
#   mapper.manager_external_id
#   # => "456"
#
class Hris::Hibob::ResponseMapper
  # A list field's value: the list item's id, which survives a rename, and its label.
  ListValue = Data.define(:id, :label)
  # Where each fact another fact travels with sits on a record.
  FACT_PATHS = { "site" => %w[work site] }.freeze

  # Maps a single HiBob employee hash to Person attributes.
  #
  # @param employee [Hash] raw employee data from HiBob API
  # @param level_field_id [String, nil] the level field's path, or a bare custom-column id
  # @return [Hash] attributes compatible with Person.new
  def self.call(employee, level_field_id: nil)
    new(employee, level_field_id: level_field_id).call
  end

  # The termination date a stored employee record holds, unless it falls
  # before the record's start date: then it ended an earlier spell.
  #
  # @param employee [Hash] raw employee data from HiBob API, as `people.hris_raw_data` keeps it
  # @return [String, nil] ISO date
  def self.terminated_on(employee)
    mapper = new(employee)
    terminated_on = mapper.terminated_on
    started_on = mapper.started_on
    terminated_on unless terminated_on && started_on && terminated_on < started_on
  end

  # @param employee [Hash] raw employee data from HiBob API
  # @param level_field_id [String, nil] the level field's path, or a bare custom-column id
  # @param mapped_fields [Hash{String => String}] the field the tenant's mapping
  #   names for each part of a fact, as {OrgFactProvider.fields_for} gives them
  # @param withheld_parts [Array<String>] the parts whose mapped field the sync left out
  def initialize(employee, level_field_id: nil, mapped_fields: {}, withheld_parts: [])
    @employee = employee
    @level_field_id = level_field_id
    @mapped_fields = mapped_fields.transform_keys(&:to_s)
    @withheld_parts = withheld_parts.map(&:to_s)
  end

  # @return [Hash] mapped Person attributes
  def call
    {
      external_id: employee["id"],
      email: employee["email"]&.downcase&.strip,
      name: build_name,
      job_title: dig_human_readable_work("title") || dig_work("title"),
      department: dig_human_readable_work("department") || dig_work("department"),
      hris_source: "hibob",
      status: employee["isActive"] == false ? "inactive" : "active",
      hris_raw_data: employee
    }.compact
  end

  # Extracts the manager's HiBob ID from the reportsTo object.
  #
  # @return [String, nil] the HiBob ID of the manager
  def manager_external_id
    reports_to = dig_work("reportsTo")
    return nil unless reports_to.is_a?(Hash)

    reports_to["id"]
  end

  # Whether HiBob said who the manager is: a manager, or an explicit null for
  # nobody. A field left out of the response, or one in a shape we cannot
  # read, says nothing, so it never clears a manager the Org Graph holds.
  #
  # @return [Boolean]
  def manager_supplied?
    work = employee["work"]
    return false unless work.is_a?(Hash) && work.key?("reportsTo")

    reports_to = work["reportsTo"]
    reports_to.nil? || (reports_to.is_a?(Hash) && reports_to["id"].present?)
  end

  # The level as HiBob shows it, before any mapping to a framework: the
  # Org Graph's level fact.
  #
  # @return [String, nil] nil when no level column is configured or it is blank
  def level_label
    return nil if level_field_id.blank?

    raw = level_path.reduce(employee["humanReadable"]) { |node, key| node[key] if node.is_a?(Hash) }
    raw.to_s.strip.presence unless raw.is_a?(Hash)
  end

  # The site, cost centre, employment and dates the Org Graph records, keyed as
  # {OrgGraph::CommandHandler#sync_person} takes them. A fact appears only when
  # the payload carries its field, so one HiBob withholds (the service user
  # can't read it) is never compared, and nor is one Espalia can't read
  # ({#readable?}). A pair travels together, so FTE and type are written only
  # when both arrive, and so are a site and a mapped country. A site whose
  # country field the sync left out is not compared for someone recorded, so
  # their country stands; a newcomer is recorded with the site and no country.
  # A field it sends blank, or a value the Org Graph can't hold (an FTE outside
  # 1–100, a date that isn't ISO 8601), is nil. HiBob gives a site no country,
  # so country is nil until the mapping names a field for it, and cost centre
  # is absent until the mapping names its field.
  #
  # @param recorded [Boolean] whether the Org Graph already holds this person
  # @return [Hash] any of :site with :country, :cost_centre, :fte with
  #   :employment_type, :started_on and :terminated_on
  def org_graph_facts(recorded: true)
    facts = {}
    country = mapped_path("country")
    country_withheld = recorded && withheld_parts.include?("country")
    if readable?(%w[work site]) && !country_withheld && (country.nil? || readable?(country))
      facts.merge!(site: label(%w[work site]), country: (label(country) if country))
    end
    cost_centre = mapped_path("cost_centre")
    facts[:cost_centre] = label(cost_centre) if cost_centre && readable?(cost_centre)
    if supplied?(%w[payroll employment fte]) && supplied?(%w[payroll employment type])
      facts.merge!(fte: fraction(value(%w[payroll employment fte])),
        employment_type: human_readable(%w[payroll employment type]))
    end
    facts[:started_on] = started_on if supplied?(%w[work startDate])
    facts[:terminated_on] = terminated_on if supplied?(%w[internal terminationDate])
    facts
  end

  # @return [String, nil] ISO date
  def terminated_on = iso_date(value(%w[internal terminationDate]))

  # @return [String, nil] ISO date
  def started_on = iso_date(value(%w[work startDate]))

  # The list fields' item ids beside their labels, keyed like the attributes they sit
  # beside. A blank field is left out.
  #
  # @return [Hash{Symbol => ListValue}]
  def list_values
    {
      department: list_value(%w[work department]),
      job_title: list_value(%w[work title]),
      level: (list_value(level_path) if level_field_id.present?)
    }.compact
  end

  # What this person's record holds for one field: a list field's item id
  # and label, or a text field's text. The label is read as {#org_graph_facts}
  # reads it, so a preview compares the string the sync would write.
  #
  # @param field_id [String] the field's catalogue id
  # @param kind [Symbol] :list or :text, as {Hris::Field#kind}
  # @param alongside [String, nil] a fact the sync writes this one only with,
  #   as country travels with site; a record withholding it withholds this
  #   too, and one Espalia can't read makes this unreadable, as the sync skips both
  # @return [Hris::FieldValue]
  def field_value(field_id, kind:, alongside: nil)
    path = path_of(field_id)
    return Hris::FieldValue.withheld unless supplied?(path)
    return Hris::FieldValue.withheld if alongside && !supplied?(FACT_PATHS.fetch(alongside))
    return Hris::FieldValue.unreadable if unreadable_list?(path)
    return Hris::FieldValue.unreadable if alongside && unreadable_list?(FACT_PATHS.fetch(alongside))

    if kind == :list
      item = list_value(path)
      return Hris::FieldValue.blank if item.nil?

      Hris::FieldValue.new(state: :value, id: item.id, label: label(path))
    else
      text = label(path)
      text ? Hris::FieldValue.new(state: :value, label: text) : Hris::FieldValue.blank
    end
  end

  private

  attr_reader :employee, :level_field_id, :mapped_fields, :withheld_parts

  def level_path = path_of(level_field_id)

  # @return [Array<String>, nil]
  def mapped_path(part)
    path_of(mapped_fields[part]) if mapped_fields[part].present?
  end

  # HiBob returns root fields (`root.email`) at the top level, not under `root`.
  def path_of(field_id) = Hris::Hibob::Client.field_path(field_id).delete_prefix("root.").split(".")

  # HiBob returns a list field either nested (`work.department`) or flat
  # (`"/work/department" => { "value" => id }`); the label is only ever in the nested
  # `humanReadable` node.
  #
  # @param path [Array<String>]
  # @return [ListValue, nil]
  def list_value(path)
    id = value(path).presence
    return nil if id.nil? || id.is_a?(Hash)

    ListValue.new(id: id.to_s, label: employee.dig("humanReadable", *path).presence)
  end

  # A value in a shape Espalia does not know, whatever the field's kind: a hash
  # or an array where an id or text should be, or a flat wrapper with no
  # "value" key.
  def unreadable_list?(path)
    raw = value(path)
    return true if raw.is_a?(Hash) || raw.is_a?(Array)

    parent = parent_of(path)
    return false if parent.is_a?(Hash) && parent.key?(path.last)

    flat = employee[flat_key(path)]
    flat.is_a?(Hash) && !flat.key?("value")
  end

  # Supplied in a shape Espalia knows. The sync writes nothing for an
  # unreadable value, as for a withheld one, so the preview's count holds.
  def readable?(path) = supplied?(path) && !unreadable_list?(path)

  # @param path [Array<String>]
  def supplied?(path)
    parent = parent_of(path)
    (parent.is_a?(Hash) && parent.key?(path.last)) || employee.key?(flat_key(path))
  end

  # The machine value, from either payload shape.
  #
  # @param path [Array<String>]
  def value(path)
    parent = parent_of(path)
    return parent[path.last] if parent.is_a?(Hash) && parent.key?(path.last)

    flat = employee[flat_key(path)]
    flat.is_a?(Hash) ? flat["value"] : flat
  end

  # The label HiBob shows, falling back to the machine value.
  #
  # @param path [Array<String>]
  # @return [String, nil]
  def label(path)
    (human_readable(path) || value(path)).to_s.strip.presence
  end

  # A list field's machine value is an item id, so its label comes only from here.
  #
  # @param path [Array<String>]
  # @return [String, nil]
  def human_readable(path)
    employee.dig("humanReadable", *path).to_s.strip.presence
  end

  # HiBob gives FTE as a percentage.
  #
  # @return [Float, nil]
  def fraction(percent)
    number = Float(percent.to_s, exception: false)
    return nil unless number && number <= 100

    fraction = (number / 100).round(4)
    fraction if fraction.positive?
  end

  # @return [String, nil]
  def iso_date(raw)
    Date.iso8601(raw.to_s).iso8601 if raw.present?
  rescue Date::Error
    nil
  end

  def flat_key(path) = "/#{path.join('/')}"

  # A root field (`root.id`) has no parent but the employee.
  def parent_of(path) = path.one? ? employee : employee.dig(*path[0..-2])

  # @return [String, nil]
  def build_name
    display = employee["displayName"]
    return display if display.present?

    [ employee["firstName"], employee["surname"] ].compact.join(" ").presence
  end

  # @param field [String]
  # @return [Object, nil]
  def dig_work(field)
    employee.dig("work", field)
  end

  # Reads a human-readable work field from the APPEND response.
  #
  # @param field [String]
  # @return [String, nil]
  def dig_human_readable_work(field)
    employee.dig("humanReadable", "work", field)
  end
end
