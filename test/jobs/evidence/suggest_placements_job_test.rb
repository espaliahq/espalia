# frozen_string_literal: true

require "test_helper"
require_relative "../../support/placement_suggestion_fixture"
require_relative "../../support/rebuild_lock"

class Evidence::SuggestPlacementsJobTest < ActiveJob::TestCase
  include PlacementSuggestionFixture
  include RebuildLock

  setup { build_placement_fixture }
  teardown { ActsAsTenant.current_tenant = nil }

  def suggestions_for(item, status: nil)
    ActsAsTenant.with_tenant(@tenant) do
      scope = EvidencePlacementSuggestion.for_evidence(item.id).order(:capability_stable_id, :level_ordinal)
      status ? scope.where(status: status).to_a : scope.to_a
    end
  end

  should "store the model's placements as pending suggestions, with model and prompt version" do
    item = record_peer_feedback
    with_fake_suggestion_model(proposals: [ proposal(@ownership), proposal(@collaboration, level_ordinal: 4, valence: "growth_area") ]) do
      Evidence::SuggestPlacementsJob.perform_now(item.id)
    end

    rows = suggestions_for(item)
    assert_equal 2, rows.size
    assert_equal %w[pending], rows.map(&:status).uniq
    row = rows.find { |r| r.capability_stable_id == @collaboration.stable_id }
    assert_equal [ 4, "growth_area" ], [ row.level_ordinal, row.valence ]
    assert_equal [ "anthropic", "claude-opus-5-5", Evidence::PlacementPrompt::VERSION ], [ row.provider, row.model, row.prompt_version ]
    assert_equal @alex.id, row.person_id
  end

  should "record the run on the person's development stream, as the system" do
    item = record_peer_feedback
    with_fake_suggestion_model(proposals: [ proposal(@ownership) ]) { Evidence::SuggestPlacementsJob.perform_now(item.id) }

    stream = EventStreamNaming.person_development_stream(@alex.id, @framework_id, tenant: @tenant)
    event = Rails.configuration.event_store.read.stream(stream).of_type([ PersonDevelopment::Events::EvidencePlacementSuggested ]).to_a.sole
    assert_equal suggestions_for(item).sole.id, event.data[:suggestion_id]
    assert_equal "system", event.metadata[:acting_via]
  end

  should "store a placement that comes with no rationale, as a decision model's do" do
    item = record_peer_feedback
    with_fake_suggestion_model(proposals: [ proposal(@ownership, confidence: 0.62, rationale: nil) ]) do
      Evidence::SuggestPlacementsJob.perform_now(item.id)
    end

    row = suggestions_for(item).sole
    assert_equal [ @ownership.stable_id, 0.62 ], [ row.capability_stable_id, row.confidence.to_f ]
    assert_nil row.rationale
  end

  should "drop a cell the role doesn't read, a level outside the window and a cell already linked" do
    item = record_peer_feedback(placed_on: @collaboration)
    hallucinated = Evidence::SuggestionModel::Proposal.new(capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 3,
                                                           valence: "demonstrated", confidence: 0.9, rationale: "x")
    with_fake_suggestion_model(proposals: [ hallucinated, proposal(@design_craft), proposal(@ownership, level_ordinal: 5),
                                            proposal(@collaboration), proposal(@ownership) ]) do
      Evidence::SuggestPlacementsJob.perform_now(item.id)
    end

    assert_equal [ [ @ownership.stable_id, 3 ] ], suggestions_for(item).map(&:cell)
  end

  should "supersede the pending set on a rerun, reuse a superseded row and never reopen a dismissed cell" do
    item = record_peer_feedback
    with_fake_suggestion_model(proposals: [ proposal(@ownership), proposal(@collaboration) ]) do
      Evidence::SuggestPlacementsJob.perform_now(item.id)
    end
    ActsAsTenant.with_tenant(@tenant) do
      EvidencePlacementSuggestion.find_by(evidence_id: item.id, capability_stable_id: @collaboration.stable_id)
        .update!(status: "dismissed", decided_by_id: @alex.id, decided_at: Time.current)
    end

    fake = with_fake_suggestion_model(proposals: [ proposal(@ownership, confidence: 0.4), proposal(@collaboration) ]) do
      Evidence::SuggestPlacementsJob.perform_now(item.id)
    end

    ownership = suggestions_for(item).find { |r| r.capability_stable_id == @ownership.stable_id }
    assert_equal [ "pending", 0.4 ], [ ownership.status, ownership.confidence.to_f ]
    assert_equal "dismissed", suggestions_for(item).find { |r| r.capability_stable_id == @collaboration.stable_id }.status
    assert_not fake.prompts.last.open_cell?(@collaboration.stable_id, 3), "the dismissed cell is not offered again"
  end

  should "mark the old pending set superseded when the new answer is empty" do
    item = record_peer_feedback
    with_fake_suggestion_model(proposals: [ proposal(@ownership) ]) { Evidence::SuggestPlacementsJob.perform_now(item.id) }
    with_fake_suggestion_model(proposals: []) { Evidence::SuggestPlacementsJob.perform_now(item.id) }

    assert_equal %w[superseded], suggestions_for(item).map(&:status)
  end

  should "wait out a rebuild of the person's assessment without asking the model, then store its answer" do
    item = record_peer_feedback
    stream = EventStreamNaming.person_development_stream(@alex.id, @framework_id, tenant: @tenant)
    fake = with_fake_suggestion_model(proposals: [ proposal(@ownership) ]) do |model|
      while_rebuilding_stream(stream) { Evidence::SuggestPlacementsJob.perform_now(item.id) }
      assert_empty model.prompts
      assert_enqueued_jobs 1, only: Evidence::SuggestPlacementsJob
      assert_empty suggestions_for(item)

      perform_enqueued_jobs
    end

    assert_equal 1, fake.prompts.size
    assert_equal [ [ @ownership.stable_id, 3 ] ], suggestions_for(item).map(&:cell)
  end

  should "wait out a rebuild of the suggestions it stores without asking the model" do
    item = record_peer_feedback
    fake = with_fake_suggestion_model(proposals: [ proposal(@ownership) ]) do |model|
      while_rebuilding(@tenant, PersonDevelopment::Projections::EvidenceSuggestions) { Evidence::SuggestPlacementsJob.perform_now(item.id) }
      assert_empty model.prompts
      assert_enqueued_jobs 1, only: Evidence::SuggestPlacementsJob

      perform_enqueued_jobs
    end

    assert_equal 1, fake.prompts.size
    assert_equal [ [ @ownership.stable_id, 3 ] ], suggestions_for(item).map(&:cell)
  end

  should "give up, without asking the model, once an hour of rebuilds runs out" do
    item = record_peer_feedback
    job = Evidence::SuggestPlacementsJob.new(item.id)
    job.exception_executions = { [ ProjectionVersion::Rebuilding ].to_s => Evidence::SuggestPlacementsJob::REBUILD_ATTEMPTS - 1 }

    with_fake_suggestion_model(proposals: [ proposal(@ownership) ]) do |model|
      while_rebuilding(@tenant, PersonDevelopment::Projections::EvidenceSuggestions) do
        assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob) { job.perform_now }
      end
      assert_empty model.prompts
    end

    assert_empty suggestions_for(item)
  end

  should "run again when a rebuild starts while the model is answering" do
    item = record_peer_feedback
    refusals = 0
    real = PersonDevelopment::SuggestionWrites.method(:with_aggregate)
    refuse_once = lambda do |*args, **kwargs, &block|
      next real.call(*args, **kwargs, &block) unless (refusals += 1) == 1

      raise ProjectionVersion::Rebuilding, "This assessment is being rebuilt; try again in a minute."
    end

    fake = with_fake_suggestion_model(proposals: [ proposal(@ownership) ]) do
      PersonDevelopment::SuggestionWrites.stub(:with_aggregate, refuse_once) do
        Evidence::SuggestPlacementsJob.perform_now(item.id)
        assert_empty suggestions_for(item)
        perform_enqueued_jobs
      end
    end

    assert_equal 2, fake.prompts.size
    assert_equal [ [ @ownership.stable_id, 3 ] ], suggestions_for(item).map(&:cell)
  end

  should "store nothing when the feedback was edited while the model was answering" do
    item = record_peer_feedback
    editing_model = Object.new
    editing_model.define_singleton_method(:model) { "claude-opus-5-5" }
    editing_model.define_singleton_method(:provider) { "anthropic" }
    tenant = @tenant
    editing_model.define_singleton_method(:suggest) do |prompt|
      ActsAsTenant.with_tenant(tenant) { EvidenceItem.where(id: prompt.item.id).update_all(content: "Edited meanwhile.") }
      [ Evidence::SuggestionModel::Proposal.new(capability_stable_id: prompt.cells.values.first[:capability_stable_id],
          level_ordinal: 3, valence: "demonstrated", confidence: 0.9, rationale: "x") ]
    end

    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      Evidence::SuggestionModel.stub(:configured?, true) do
        Evidence::SuggestionModel.stub(:new, ->(**) { editing_model }) { Evidence::SuggestPlacementsJob.perform_now(item.id) }
      end
      assert_not Rails.cache.exist?(Evidence::SuggestPlacementsJob.answered_key(item.id)),
                 "an answer about text that changed is not remembered, so the backfill asks again"
    end
    assert_empty suggestions_for(item)
  end

  should "ask nothing and write nothing about a forgotten person's feedback, even one forgotten mid-run" do
    item = record_peer_feedback
    stream = EventStreamNaming.person_development_stream(@alex.id, @framework_id, tenant: @tenant)
    suggested = -> { Rails.configuration.event_store.read.stream(stream).of_type(PersonDevelopment::Events::EvidencePlacementSuggested).count }
    forget = -> { ActsAsTenant.with_tenant(@tenant) { @alex.update_columns(forgotten_at: Time.current, name: "Former member", email: nil) } }
    forgetting_model = Object.new
    forgetting_model.define_singleton_method(:model) { "test-model" }
    forgetting_model.define_singleton_method(:provider) { "anthropic" }
    forgetting_model.define_singleton_method(:prompt_version) { "test" }
    forgetting_model.define_singleton_method(:suggest) do |prompt|
      forget.call
      [ Evidence::SuggestionModel::Proposal.new(capability_stable_id: prompt.cells.values.first[:capability_stable_id],
          level_ordinal: 3, valence: "demonstrated", confidence: 0.9, rationale: "Owned the outage follow-up.") ]
    end

    assert_no_difference(suggested) do
      Evidence::SuggestionModel.stub(:configured?, true) do
        Evidence::SuggestionModel.stub(:new, ->(**) { forgetting_model }) { Evidence::SuggestPlacementsJob.perform_now(item.id) }
      end
    end
    assert_empty suggestions_for(item)

    fake = with_fake_suggestion_model(proposals: [ proposal(@ownership) ]) { Evidence::SuggestPlacementsJob.perform_now(item.id) }
    assert_empty fake.prompts
    assert_empty suggestions_for(item)
  end

  should "do nothing when the tenant has suggestions off or without a key" do
    item = record_peer_feedback
    switch_suggestions(@tenant, false)
    fake = with_fake_suggestion_model(proposals: [ proposal(@ownership) ]) { Evidence::SuggestPlacementsJob.perform_now(item.id) }
    assert_empty fake.prompts

    switch_suggestions(@tenant, true)
    Evidence::SuggestionModel.stub(:configured?, false) do
      Evidence::SuggestionModel.stub(:new, ->(**) { flunk "the model must not be built without a key" }) do
        Evidence::SuggestPlacementsJob.perform_now(item.id)
      end
    end
    assert_empty suggestions_for(item)
  end

  should "suggest other cells for self feedback, never the one it was recorded on" do
    item = record_self_feedback
    fake = with_fake_suggestion_model(proposals: [ proposal(@ownership), proposal(@collaboration) ]) do
      Evidence::SuggestPlacementsJob.perform_now(item.id)
    end

    assert_equal [ [ @ownership.stable_id, 3 ] ], suggestions_for(item).map(&:cell)
    assert_equal %w[pending], suggestions_for(item).map(&:status)
    assert_includes fake.prompts.last.item_text, "Feedback from the person themselves"
    assert_not fake.prompts.last.open_cell?(@collaboration.stable_id, 3), "the cell it was recorded on is closed"
  end

  should "remember that the model answered, but not a run that failed" do
    answered = record_peer_feedback
    failed = record_peer_feedback(content: "Another one.")
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      with_fake_suggestion_model(proposals: []) { Evidence::SuggestPlacementsJob.perform_now(answered.id) }
      with_fake_suggestion_model(error: Evidence::SuggestionModel::Rejected.new("401")) do
        Evidence::SuggestPlacementsJob.perform_now(failed.id)
      end

      assert Rails.cache.exist?(Evidence::SuggestPlacementsJob.answered_key(answered.id))
      assert_not Rails.cache.exist?(Evidence::SuggestPlacementsJob.answered_key(failed.id))
    end
  end

  should "request one run per item a minute, and give the claim back when the enqueue fails" do
    item = record_peer_feedback
    clear_enqueued_jobs
    failing = Struct.new(:id) { def perform_later(*) = false }.new(1)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      Evidence::SuggestPlacementsJob.stub(:set, ->(**) { failing }) do
        assert_equal :failed, Evidence::SuggestPlacementsJob.request_run(item.id)
      end
      assert_equal :enqueued, Evidence::SuggestPlacementsJob.request_run(item.id)
      assert_equal :already_requested, Evidence::SuggestPlacementsJob.request_run(item.id)
    end
    assert_enqueued_jobs 1, only: Evidence::SuggestPlacementsJob
  end

  should "give the claim back when the enqueue raises, and let the error through" do
    item = record_peer_feedback
    clear_enqueued_jobs
    raising = Struct.new(:id) { def perform_later(*) = raise(ActiveJob::EnqueueError, "queue down") }.new(1)
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      Evidence::SuggestPlacementsJob.stub(:set, ->(**) { raising }) do
        assert_raises(ActiveJob::EnqueueError) { Evidence::SuggestPlacementsJob.request_run(item.id) }
      end
      assert_equal :enqueued, Evidence::SuggestPlacementsJob.request_run(item.id)
    end
  end

  should "ask nothing about feedback an HRIS sync or a system job wrote, however the run was asked for" do
    item = record_peer_feedback
    ActsAsTenant.with_tenant(@tenant) { EvidenceItem.where(id: item.id).update_all(recorded_via: "hris") }

    fake = with_fake_suggestion_model(proposals: []) { Evidence::SuggestPlacementsJob.perform_now(item.id) }

    assert_empty fake.prompts
    assert_empty suggestions_for(item)
  end

  should "retry a rate limit and an outage, and give up quietly on a rejected request" do
    item = record_peer_feedback

    with_fake_suggestion_model(error: Evidence::SuggestionModel::RateLimited.new("429")) do
      assert_enqueued_with(job: Evidence::SuggestPlacementsJob) { Evidence::SuggestPlacementsJob.perform_now(item.id) }
    end
    with_fake_suggestion_model(error: Evidence::SuggestionModel::Unavailable.new("529")) do
      assert_enqueued_with(job: Evidence::SuggestPlacementsJob) { Evidence::SuggestPlacementsJob.perform_now(item.id) }
    end
    clear_enqueued_jobs
    with_fake_suggestion_model(error: Evidence::SuggestionModel::Rejected.new("400")) do
      assert_no_enqueued_jobs { Evidence::SuggestPlacementsJob.perform_now(item.id) }
    end
    assert_empty suggestions_for(item)
  end

  should "call the notification hook after storing a set" do
    item = record_peer_feedback
    hooked = []
    job = Evidence::SuggestPlacementsJob.new(item.id)
    job.define_singleton_method(:after_generate) { |i| hooked << i.id }
    with_fake_suggestion_model(proposals: [ proposal(@ownership) ]) { job.perform_now }
    assert_equal [ item.id ], hooked
  end

  context "for a tenant on an OpenAI-compatible gateway" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @tenant.update_ai_model!(
          settings: { provider: "openai_compatible", base_url: "https://ai-gateway.vercel.sh/v1", model: "anthropic/claude-opus-5-5",
                      suggestions_enabled: true },
          api_key: "sk-gw"
        )
      end
    end

    should "get suggestions through the gateway, with names hidden in transit and restored in the rationale" do
      item = record_peer_feedback
      sent = nil
      stubs = Faraday::Adapter::Test::Stubs.new
      stubs.post("/v1/chat/completions") do |env|
        sent = JSON.parse(env.body)
        placeholder = sent["messages"].last["content"][/Person \d+/]
        answer = { suggestions: [
          { capability_stable_id: @ownership.stable_id, level_ordinal: 3, valence: "demonstrated", confidence: 0.8,
            rationale: "“#{placeholder} owned the outage follow-up” shows ownership." },
          { capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 3, valence: "demonstrated", confidence: 0.9, rationale: "invented" }
        ] }
        [ 200, { "Content-Type" => "application/json" },
          { model: "anthropic/claude-opus-5-5", usage: { prompt_tokens: 1, completion_tokens: 1 },
            choices: [ { finish_reason: "stop", message: { content: answer.to_json } } ] }.to_json ]
      end
      connection = Faraday.new(url: "https://ai-gateway.vercel.sh/v1/") { |f| f.adapter :test, stubs }
      adapter = Ai::OpenAiCompatible::Adapter.new(api_key: "sk-gw", base_url: "https://ai-gateway.vercel.sh/v1",
                                                   model: "anthropic/claude-opus-5-5", connection: connection)

      Ai::ModelClient.stub(:for, adapter) { Evidence::SuggestPlacementsJob.perform_now(item.id) }

      assert_no_match(/Alex|Jordan|Morgan|Chen|Lee|Reid/, sent.to_json, "no name may leave the process")
      rows = suggestions_for(item)
      assert_equal 1, rows.size, "an id outside the candidates yields no row"
      assert_equal [ "openai_compatible", "anthropic/claude-opus-5-5", "pending" ], [ rows.first.provider, rows.first.model, rows.first.status ]
      assert_equal "“Alex owned the outage follow-up” shows ownership.", rows.first.rationale
    end

    should "do nothing for a tenant whose model is incomplete" do
      ActsAsTenant.with_tenant(@tenant) { @tenant.update_columns(ai_credentials: nil) }
      item = record_peer_feedback

      Ai::ModelClient.stub(:for, ->(*) { flunk "no client may be built without a key" }) do
        Evidence::SuggestPlacementsJob.perform_now(item.id)
      end
      assert_empty suggestions_for(item)
    end
  end

  context "for a tenant on Jev through the gateway" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @tenant.update_ai_model!(
          settings: { provider: "typesafe_jev", base_url: AiModelConfig::VERCEL_AI_GATEWAY_URL, model: AiModelConfig::JEV_MODEL,
                      suggestions_enabled: true },
          api_key: "sk-gw"
        )
      end
    end

    should "store the likeliest cells with their probability as the confidence, no rationale and no names sent" do
      item = record_peer_feedback
      sent = nil
      stubs = Faraday::Adapter::Test::Stubs.new
      stubs.post("/v1/evaluate") do |env|
        sent = JSON.parse(env.body)
        answers = {
          placement: { type: "choice", choice: "#{@ownership.stable_id}|3",
                       probabilities: { "#{@ownership.stable_id}|3" => 0.71, "#{@collaboration.stable_id}|3" => 0.2, "none" => 0.09 } },
          valence: { type: "choice", choice: "demonstrated", probabilities: { "demonstrated" => 0.8, "strongly_demonstrated" => 0.2 } }
        }
        [ 200, { "Content-Type" => "application/json" },
          { model: "typesafe-ai/jev", answers: answers, usage: { inputTokens: 1200, outputTokens: 20 } }.to_json ]
      end
      connection = Faraday.new(url: "https://ai-gateway.vercel.sh/v1/") { |f| f.adapter :test, stubs }
      adapter = Ai::TypesafeJev::Adapter.new(api_key: "sk-gw", base_url: AiModelConfig::VERCEL_AI_GATEWAY_URL,
                                             model: AiModelConfig::JEV_MODEL, connection: connection)

      Ai::ModelClient.stub(:for, adapter) { Evidence::SuggestPlacementsJob.perform_now(item.id) }

      assert_equal "typesafe-ai/jev", sent["model"]
      assert_no_match(/Alex|Jordan|Morgan|Chen|Lee|Reid/, sent.to_json, "no name may leave the process")
      rows = suggestions_for(item).sort_by { |row| -row.confidence }
      assert_equal [ [ @ownership.stable_id, 0.71 ], [ @collaboration.stable_id, 0.2 ] ], rows.map { |r| [ r.capability_stable_id, r.confidence.to_f ] }
      assert_equal [ "typesafe_jev", "typesafe-ai/jev", Evidence::PlacementDecision::VERSION, "demonstrated", nil ],
                   [ rows.first.provider, rows.first.model, rows.first.prompt_version, rows.first.valence, rows.first.rationale ]
    end
  end
end
