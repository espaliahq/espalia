# frozen_string_literal: true

# The one lookup every way of pointing a level or a fact at an HRIS field goes
# through. Needs the includer's #catalogue_id and #field_catalogue.
module Hris::SelectableField
  # The catalogue field a level or a fact may read from. Asks the HRIS for no
  # one's values, so a caller checks before it reads any. An HRIS error raises
  # as {#field_catalogue} does, so a catalogue that can't be read refuses too.
  #
  # @param field_id [String, nil] a catalogue id, or a stored reference to one
  # @return [Hris::Field]
  # @raise [Hris::FieldRefused] for a field the catalogue doesn't hold, or holds
  #   but {Hris::Field#selectable?} refuses
  def selectable_field!(field_id)
    id = catalogue_id(field_id)
    field = field_catalogue.find { it.id == id } if id
    raise Hris::FieldRefused.new(field_id, held: !field.nil?) unless field&.selectable?

    field
  end
end
