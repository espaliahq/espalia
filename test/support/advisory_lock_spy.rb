# frozen_string_literal: true

# Records the stream locks {OrgGraph::Repository} takes inside a block, as
# [stream, shared] pairs in the order taken.
module AdvisoryLockSpy
  module Recording
    private

    def lock_stream(stream, shared: false)
      Thread.current[:advisory_lock_spy]&.push([ stream, shared ])
      super
    end
  end
  OrgGraph::Repository.prepend(Recording)

  def locks_taken
    Thread.current[:advisory_lock_spy] = []
    yield
    Thread.current[:advisory_lock_spy]
  ensure
    Thread.current[:advisory_lock_spy] = nil
  end
end
