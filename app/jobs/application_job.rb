# frozen_string_literal: true

class ApplicationJob < ActiveJob::Base
  # What a failed enqueue can raise. Active Job turns its own error into a
  # false return, but Solid Queue raises one Active Job lets through, so a
  # caller that checks only the return misses it in production.
  ENQUEUE_ERRORS = [ ActiveJob::EnqueueError, SolidQueue::Job::EnqueueError ].freeze

  # Automatically retry jobs that encountered a deadlock
  # retry_on ActiveRecord::Deadlocked

  # Most jobs are safe to ignore if the underlying records are no longer available
  # discard_on ActiveJob::DeserializationError
end
