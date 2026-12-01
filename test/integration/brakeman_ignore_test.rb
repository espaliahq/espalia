# frozen_string_literal: true

require "test_helper"

# Each ignored Brakeman warning is a decision someone signed off. Pinning the
# list makes the next one a deliberate change to this test, not a quiet append.
class BrakemanIgnoreTest < ActiveSupport::TestCase
  STRUCTURE_CACHE_LOAD = "aaca653ff5e5970ce5693ded62a4d71bc8834d7320b871f376fb838f11789a4e"

  should "ignore only the structure cache's Marshal.load, with its reason" do
    ignored = JSON.parse(Rails.root.join("config/brakeman.ignore").read).fetch("ignored_warnings")

    assert_equal [ STRUCTURE_CACHE_LOAD ], ignored.map { it["fingerprint"] }
    assert_equal "app/contexts/org_graph/structure_cache.rb", ignored.first["file"]
    assert_predicate ignored.first["note"], :present?
  end

  should "point at the line the Marshal.load is on" do
    ignored = JSON.parse(Rails.root.join("config/brakeman.ignore").read).fetch("ignored_warnings").fetch(0)
    path = Rails.root.join(ignored["file"].to_s)

    assert_predicate path, :file?, "brakeman.ignore names #{ignored['file'].inspect}, which isn't a file"
    lines = path.readlines
    line = ignored["line"]

    assert_kind_of Integer, line
    assert_kind_of String, ignored["code"]
    assert_includes 1..lines.size, line, "brakeman.ignore names line #{line}, outside #{ignored['file']}"
    assert_includes lines[line - 1], ignored["code"]
  end
end
