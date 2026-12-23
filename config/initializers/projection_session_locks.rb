# frozen_string_literal: true

# Rails runs checkin callbacks before the pool counts the connection idle, so
# no other thread can take it while it is closed.
ActiveSupport.on_load(:active_record) do
  ActiveRecord::ConnectionAdapters::AbstractAdapter.set_callback(:checkin, :before) do |adapter|
    ProjectionVersion.let_go_at_checkin(adapter)
  end
end
