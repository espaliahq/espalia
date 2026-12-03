# frozen_string_literal: true

# A query value read as one non-blank string. A nested or repeated value
# (`unit[x]=y`, `unit[]=a`) reads as absent, so it never reaches a path
# helper, which raises on unpermitted parameters, or a form field.
module PlainParam
  extend ActiveSupport::Concern

  private

  # @param key [Symbol]
  # @return [String, nil]
  def plain_param(key) = params[key].then { it if it.is_a?(String) && it.present? }
end
