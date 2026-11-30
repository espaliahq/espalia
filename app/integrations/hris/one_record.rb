# frozen_string_literal: true

# A sync rescues one record's failure and moves on to the next. Inside an
# enclosing transaction, such as a tenant's first sync, that needs a
# savepoint: a database error would otherwise abort every write after it,
# and an error raised after a write would keep half the record.
module Hris::OneRecord
  # @yield the record's writes
  # @return [Object] the block's value
  def self.write(&)
    return yield unless ActiveRecord::Base.connection.transaction_open?

    ActiveRecord::Base.transaction(requires_new: true, &)
  end
end
