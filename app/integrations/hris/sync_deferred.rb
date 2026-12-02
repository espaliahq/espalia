# frozen_string_literal: true

# Raised when a first HRIS sync must wait for another job and has written
# nothing, so {HrisSyncJob} tries it again later.
class Hris::SyncDeferred < StandardError; end
