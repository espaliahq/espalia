# frozen_string_literal: true

# A level label read as a framework level number. Labels are read as
# decimal, so "08" is level 8 and "010" is level 10, never octal.
#
#   OrgGraph::LevelLabel.ordinal("08") # => 8
#   OrgGraph::LevelLabel.ordinal("Senior") # => nil
module OrgGraph::LevelLabel
  # @param label [String, Integer, nil]
  # @return [Integer, nil] nil when the label isn't a whole number
  def self.ordinal(label) = Integer(label.to_s, 10, exception: false)
end
