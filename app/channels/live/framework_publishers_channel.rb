# frozen_string_literal: true

# The edit-mode Publish button: those who may publish.
class Live::FrameworkPublishersChannel < Live::FrameworkChannel
  RULE = :publish?
end
