# frozen_string_literal: true

require "test_helper"

class OrgGraph::LevelLabelTest < ActiveSupport::TestCase
  should "read a label as a decimal number" do
    assert_equal [ 8, 10, 8, 8, 8 ], [ "08", "010", "8", 8, " 8 " ].map { OrgGraph::LevelLabel.ordinal(it) }
  end

  should "read nothing from a label that isn't a whole number" do
    assert_equal [ nil, nil, nil, nil ], [ "Senior", "8.5", "", nil ].map { OrgGraph::LevelLabel.ordinal(it) }
  end

  should "read nothing from a label with anything but digits" do
    assert_equal [ nil, nil, nil, nil ], [ "1_0", "-3", "+8", "0d8" ].map { OrgGraph::LevelLabel.ordinal(it) }
  end
end
