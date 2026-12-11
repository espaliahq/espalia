# frozen_string_literal: true

# Which of a tenant's stored HRIS fields a sync may ask the HRIS for. Each is
# checked against the catalogue by {Hris::Field#selectable?}, the rule an
# admin's choice meets, before anyone's record is read. A catalogue that
# couldn't be read passes none of them.
class Hris::StoredFieldCheck
  # @!attribute [r] setting
  #   @return [String] "level_field", "fact:<part>" or "level:<level id>"
  Stored = Data.define(:setting, :field_id)

  # @!attribute [r] field
  #   @return [Hris::Field, nil] nil when the catalogue doesn't hold the field
  Refused = Data.define(:setting, :field_id, :field)

  # @return [Array<Hris::Field>, nil] nil when it couldn't be read
  attr_reader :catalogue

  # @return [Exception, nil] why the catalogue couldn't be read
  attr_reader :error

  # @param stored [Array<Stored>]
  # @param catalogue [Array<Hris::Field>, nil]
  # @param catalogue_id [#call] the catalogue id a stored reference stands for
  # @param error [Exception, nil]
  def initialize(stored, catalogue:, catalogue_id:, error: nil)
    @stored = stored
    @catalogue = catalogue
    @error = error
    @by_id = catalogue.to_a.index_by(&:id)
    @catalogue_id = catalogue_id
  end

  # @param field_id [String, nil]
  # @return [Boolean]
  def passes?(field_id)
    return false if catalogue.nil?

    @by_id[@catalogue_id.call(field_id)]&.selectable? || false
  end

  # The stored fields that fail, each once per setting. Empty when the
  # catalogue couldn't be read, as nothing was checked.
  #
  # @return [Array<Refused>]
  def refused
    return [] if catalogue.nil?

    @stored.reject { passes?(it.field_id) }
      .map { Refused.new(setting: it.setting, field_id: it.field_id, field: @by_id[@catalogue_id.call(it.field_id)]) }
  end
end
