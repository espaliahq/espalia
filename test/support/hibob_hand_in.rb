# frozen_string_literal: true

# A test that hands an adapter its HiBob client also hands in a catalogue, as
# the sync checks each stored field against one before it reads anyone.
module HibobHandIn
  # @param adapter [Hris::Hibob::Adapter]
  # @param client [Object] the stubbed client
  # @return [Hris::Hibob::Adapter] with a catalogue every stored field passes
  def hand_in(adapter, client)
    adapter.instance_variable_set(:@client, client)
    adapter.define_singleton_method(:fetch_field_catalogue) do
      stored_fields.map { Hris::Field.new(id: catalogue_id(it.field_id), name: it.field_id, kind: :text, category: "work", field_type: "text") }
    end
    adapter
  end
end
