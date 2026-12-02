# frozen_string_literal: true

# Raised when the provider that supplies a unit refuses a membership change
# made by another. A RuntimeError still, so every caller that shows a refusal's
# message keeps showing this one.
class OrgGraph::ProviderRefused < RuntimeError; end
