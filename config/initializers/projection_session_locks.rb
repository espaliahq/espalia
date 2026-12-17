# frozen_string_literal: true

ActiveSupport.on_load(:active_record) do
  ActiveRecord::ConnectionAdapters::AbstractAdapter.set_callback(:checkin, :before) do |adapter|
    ProjectionVersion.let_go_at_checkin(adapter)
  end
end
