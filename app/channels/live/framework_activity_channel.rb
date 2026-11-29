# frozen_string_literal: true

# The explorer's activity signal and pending badge: those who may read the
# activity feed it refreshes.
class Live::FrameworkActivityChannel < Live::FrameworkChannel
  RULE = :view_suggestions?
end
