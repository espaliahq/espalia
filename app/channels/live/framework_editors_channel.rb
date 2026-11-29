# frozen_string_literal: true

# The edit-mode draft pill: those who may edit or suggest.
class Live::FrameworkEditorsChannel < Live::FrameworkChannel
  RULE = :edit?
end
