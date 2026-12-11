# frozen_string_literal: true

# Raised when a level or a fact is pointed at an HRIS field it may not read
# from: one the catalogue doesn't hold, or one {Hris::Field#selectable?}
# refuses. The message names the field's id only, never what it holds.
class Hris::FieldRefused < StandardError
  # @return [String, nil]
  attr_reader :field_id

  # @param field_id [String, nil]
  # @param held [Boolean] whether the catalogue holds the field
  def initialize(field_id, held: true)
    @field_id = field_id
    super(held ? "The HRIS field #{field_id.inspect} can't be used. Choose a field from the HRIS's work section." : "The HRIS has no field #{field_id}")
  end
end
