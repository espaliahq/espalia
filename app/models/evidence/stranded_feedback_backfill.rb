# frozen_string_literal: true

# Asks for placement suggestions on feedback publishes stranded before they
# asked on their own (#616): unplaced items whose last link sat on a
# capability a publish archived. Nothing runs this on its own;
# `bin/rails evidence:suggestions:backfill_stranded` does, when an admin
# chooses to. It counts, spreads and claims runs as the self feedback
# backfill does, and picks items as
# {PersonDevelopment::AsyncHandlers::StrandedEvidenceSuggester} does.
class Evidence::StrandedFeedbackBackfill < Evidence::SelfFeedbackBackfill
  private

  def waiting_ids = PersonDevelopment::AsyncHandlers::StrandedEvidenceSuggester.waiting(EvidenceItem.all)
end
