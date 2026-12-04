# frozen_string_literal: true

# A level label read as a framework level number. A label counts only
# when it is digits, with surrounding spaces ignored, and is read as
# decimal, so "08" is level 8 and "010" is level 10, never octal.
#
#   OrgGraph::LevelLabel.ordinal("08") # => 8
#   OrgGraph::LevelLabel.ordinal("Senior") # => nil
module OrgGraph::LevelLabel
  # @param label [String, Integer, nil]
  # @return [Integer, nil] nil when the label isn't all digits
  def self.ordinal(label)
    digits = label.to_s.strip
    Integer(digits, 10) if digits.match?(/\A\d+\z/)
  end
end
