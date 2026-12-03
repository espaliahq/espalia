# frozen_string_literal: true

require "test_helper"

class TenantlessRefusalTest < ActionDispatch::IntegrationTest
  include McpRequestCredentialsHelpers
  include ForgottenMembershipHelpers

  # Callbacks that may run ahead of the refusal, none of which reads a tenant's rows: authentication
  # and tenant resolution, Devise's and Doorkeeper's own sign-in steps, and framework set-up. A block
  # callback is named by the file that declares it.
  AHEAD_OF_REFUSAL = %w[
    authenticate_user! set_tenant set_current_tenant_through_filter verify_authenticity_token
    turbo_tracking_request_id remember_dev_theme_override
    assert_is_devise_resource! require_no_authentication allow_params_authentication! prepare_session_resource
    verify_signed_out_user assert_reset_token_passed authenticate_resource_owner! authenticate_admin!
    action_text/engine.rb mailbin/engine.rb action_controller/metal/allow_browser.rb
    devise/sessions_controller.rb devise/omniauth_callbacks_controller.rb
  ].freeze

  # Tables a refused request may read: the account, and its memberships and tenants, which
  # decide whether it has a tenant at all. `people` is here only because the admission check
  # (TenantUser.admitted's subquery) reads people by status through the account's own
  # memberships; ADMITTED_READ below pins that shape, and no id from the request reaches it.
  # The id check in the crawl is the real guard: never loosen it to make a new table fit.
  LOOKUP_TABLES = %w[users tenant_users people tenants].freeze

  ADMITTED_READ = /"tenant_users"\."person_id" IN \(SELECT "people"\."id" FROM "people" WHERE "people"\."status" = (?:\$\d+|'active') AND "people"\."forgotten_at" IS NULL\)/

  setup do
    @account = create(:user, password: "password-123", password_confirmation: "password-123")
    sign_in_as(@account)
    get root_path
  end

  should "name only routed controllers and actions in TENANTLESS, each with a reason" do
    routed = Rails.application.routes.routes.filter_map { [ it.defaults[:controller], it.defaults[:action] ] if it.defaults[:controller] }

    ApplicationController::TENANTLESS.each do |path, (actions, reason)|
      assert reason.present?, "#{path} gives no reason"
      routed_actions = routed.filter_map { |controller, action| action if controller == path }
      assert routed_actions.any?, "#{path} is no routed controller: remove it"
      assert_empty Array(actions) - [ :all ] - routed_actions, "#{path} names an action no route reaches" unless actions == :all
    end
  end

  should "refuse before every callback a controller declares, in every controller" do
    Rails.application.eager_load!

    routed = Rails.application.routes.routes.filter_map { it.defaults[:controller] }.to_set
    ahead = ApplicationController.descendants.select { routed.include?(it.controller_path) }.filter_map do |controller|
      chain = controller._process_action_callbacks.select { %i[before around].include?(it.kind) }.map { callback_name(it.filter) }
      position = chain.index("refuse_without_tenant")
      next "#{controller.name} skips the refusal" unless position || tenantless?(controller)
      next unless position

      early = chain.first(position).reject { |name| AHEAD_OF_REFUSAL.any? { name == it || name.end_with?("/#{it}") } }
      "#{controller.name}: #{early.join(', ')}" if early.any?
    end

    assert_empty ahead, "these run before the tenantless refusal: move them after it, or list them in AHEAD_OF_REFUSAL with a reason"
  end

  should "look nothing up for a route it refuses, whatever the ids" do
    looked_up = []
    unanswered = []
    routes = refused_routes
    routes.each do |verb, path|
      ids = path.scan(/[0-9a-f-]{36}/)
      queries = []
      record = lambda do |*, payload|
        next if payload[:name] == "SCHEMA" || payload[:sql].match?(/\A(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/)

        queries << [ payload[:sql], *Array(payload[:type_casted_binds]).map(&:to_s) ].join(" ")
      end
      unanswered << "before #{verb.upcase} #{path}: the visit home left a flash" unless spend_flash
      ActiveSupport::Notifications.subscribed(record, "sql.active_record") { send(verb, path) }
      unanswered << "#{verb.upcase} #{path}: #{response.status}" unless refused?

      tables = queries.flat_map { it.scan(/(?:FROM|JOIN|INTO|UPDATE)\s+"(\w+)"/).flatten }.uniq - LOOKUP_TABLES
      by_id = queries.select { |sql| ids.any? { sql.include?(it) } }
      by_id += queries.select { it.gsub(ADMITTED_READ, "").include?('"people"') }
      looked_up << "#{verb.upcase} #{path}: #{(tables + by_id).first(3).join('; ')}" if tables.any? || by_id.any?
    end

    assert_operator routes.size, :>, 200, "the crawl should reach most of the route table"
    assert_empty unanswered, "these routes were not refused for want of a tenant"
    assert_empty looked_up, "a request with no tenant looked these up before it was refused"
  end

  should "give the same answer for a real id as for a made-up one" do
    tenant = create(:tenant, name: "Elsewhere Workspace")
    framework = create(:framework_state, tenant:)
    calibration = create(:calibration_session, tenant:)
    comment = create(:person_development_comment, tenant:)
    member = ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:) }

    pairs = {
      "frameworks#show" => ->(id) { get framework_path(id) },
      "calibration_sessions#show" => ->(id) { get calibration_session_path(id) },
      "comments#show" => ->(id) { get comment_path(id) },
      "impersonations#create" => ->(id) { post impersonation_path, params: { tenant_user_id: id } }
    }
    real = { "frameworks#show" => framework.framework_id, "calibration_sessions#show" => calibration.id,
             "comments#show" => comment.id, "impersonations#create" => member.id }

    pairs.each do |name, visit|
      assert_equal answer_to { visit.(SecureRandom.uuid) }, answer_to { visit.(real[name]) }, name
    end
  end

  should "give the same answer for another tenant's suggestion comment as for a made-up one" do
    tenant = create(:tenant)
    framework = create(:framework_state, tenant:)
    suggestion = create(:framework_suggested_edit, tenant:, framework_id: framework.framework_id)
    comment = ActsAsTenant.with_tenant(tenant) do
      FrameworkState::SuggestionComment.create!(tenant:, framework_id: suggestion.framework_id, suggestion_id: suggestion.suggestion_id,
                                                author_id: suggestion.author_id, body: "Example comment.", posted_at: Time.current)
    end
    real = [ comment.framework_id, comment.suggestion_id, comment.id ]
    made_up = Array.new(3) { SecureRandom.uuid }

    { patch: { comment: { body: "Changed." } }, delete: {} }.each do |verb, params|
      answers = [ made_up, real ].map do |ids|
        answer_to { send(verb, framework_suggestion_comment_path(*ids), params:) }
      end
      assert_equal(*answers, verb)
    end
    assert_equal "Example comment.", comment.reload.body
    assert_equal "active", comment.status
  end

  should "give the same answer for a real id as for a made-up one in every family" do
    tenant = create(:tenant)
    planner = ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:, role: :admin, person: create(:person, tenant:)) }
    plan_id = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(tenant) do
      TeamPlanning::CommandHandler.new(actor: AuthorizationContext.new(user: planner.user, tenant_user: planner, person: planner.person))
        .create_plan(plan_id, name: "Example plan", base_on: Date.current)
    end

    routes = {
      "assessments#show" => [ :assessment_path, create(:person_framework_assignment, tenant:).id ],
      "evidence_hub#item" => [ :evidence_hub_item_path, create(:evidence_item, tenant:).id ],
      "assessment_cycles#show" => [ :assessment_cycle_path, ActsAsTenant.with_tenant(tenant) { create(:assessment_cycle, tenant:) }.id ],
      "plans#show" => [ :plan_path, plan_id ],
      "tenant/org_people#show" => [ :tenant_org_person_path, planner.person_id ],
      "tenant/users#show" => [ :tenant_user_path, planner.id ]
    }

    differing = routes.filter_map do |name, (helper, id)|
      made_up, real = answer_to { get send(helper, SecureRandom.uuid) }, answer_to { get send(helper, id) }
      "#{name}: #{made_up} for a made-up id, #{real} for a real one" unless made_up == real
    end
    assert_empty differing
  end

  should "sign out an account whose only membership was forgotten" do
    tenant = create(:tenant, name: "Forgotten Workspace")
    membership = ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:, user: @account) }
    post users_tenant_switch_path, params: { tenant_id: tenant.id }
    forget_membership!(membership)

    assert_nil TenantUser.unscoped.find(membership.id).user_id
    assert_empty ActsAsTenant.without_tenant { @account.reload.tenants }

    get "/frameworks"

    assert_redirected_to new_user_session_path
    follow_redirect!
    assert_not_includes response.body, tenant.name
  end

  should "treat a global admin whose only membership was forgotten as having no tenant" do
    @account.update!(global_admin: true, global_admin_source: "admin_task")
    tenant = create(:tenant, name: "Forgotten Workspace")
    membership = ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:, user: @account) }
    post users_tenant_switch_path, params: { tenant_id: tenant.id }
    forget_membership!(membership)

    get "/frameworks"

    assert_redirected_to root_path
    assert_equal ApplicationController::NO_TENANT_MESSAGE, flash[:alert]
    assert_equal tenant.id, session[:current_tenant_id], "the session should still name the forgotten tenant"
    follow_redirect!
    assert_not_includes response.body, tenant.name
  end

  should "give the same answer for someone else's MCP approval as for a made-up one" do
    tenant = create(:tenant)
    owner = ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:) }.user
    application = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read write", confidential: false)
    approval = as_mcp_call_by(owner, application, tenant:) do
      Mcp::PendingApproval.create!(user: owner, tenant:, client_application: application,
                                   operation_class: "Operations::System::Whoami", arguments: {}, expires_at: 1.hour.from_now)
    end

    assert_equal answer_to { get mcp_approval_path(SecureRandom.uuid) }, answer_to { get mcp_approval_path(approval.id) }
  end

  should "give the same consent answer for another tenant as for a made-up one" do
    tenant = create(:tenant, name: "Elsewhere Workspace")
    application = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read write", confidential: false)
    consent = lambda do |tenant_id|
      post oauth_authorization_path, params: { client_id: application.uid, redirect_uri: application.redirect_uri, response_type: "code",
                                              scope: "read write", state: "xyz", code_challenge: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
                                              code_challenge_method: "S256", tenant_id: }
    end

    assert_equal answer_to { consent.(SecureRandom.uuid) }, answer_to { consent.(tenant.id) }
    assert_not_includes response.body, tenant.name
  end

  should "show a global admin with no tenant no cards on the landing page" do
    @account.update!(global_admin: true, global_admin_source: "admin_task")
    tenant = create(:tenant)
    ActsAsTenant.with_tenant(tenant) { create(:assessment_cycle, tenant:, name: "Elsewhere Cycle") }

    get root_path

    assert_response :success
    assert_select "turbo-frame[id^='home-card-']", count: 0
    assert_not_includes response.body, "Elsewhere Cycle"
  end

  should "send a member whose session names a tenant it has left to choose one of its others" do
    left, kept = create_list(:tenant, 2)
    membership = ActsAsTenant.with_tenant(left) { create(:tenant_user, tenant: left, user: @account) }
    ActsAsTenant.with_tenant(kept) { create(:tenant_user, tenant: kept, user: @account) }
    post users_tenant_switch_path, params: { tenant_id: left.id }
    ActsAsTenant.without_tenant { membership.destroy! }

    get "/frameworks"

    assert_redirected_to root_path
    assert_equal ApplicationController::CHOOSE_TENANT_MESSAGE, flash[:alert]
    follow_redirect!
    assert_select "form[action='#{users_tenant_switch_path}'] input[name=tenant_id][value='#{kept.id}']"
    get "/frameworks"
    assert_equal ApplicationController::CHOOSE_TENANT_MESSAGE, flash[:alert], "the session should not move into the other tenant by itself"
  end

  should "tell an account with no tenant left that the page isn't its to see" do
    left = create(:tenant)
    membership = ActsAsTenant.with_tenant(left) { create(:tenant_user, tenant: left, user: @account) }
    post users_tenant_switch_path, params: { tenant_id: left.id }
    ActsAsTenant.without_tenant { membership.destroy! }

    get "/frameworks"

    assert_redirected_to root_path
    assert_equal ApplicationController::NO_TENANT_MESSAGE, flash[:alert]
  end

  should "answer a Turbo frame in the frame, and other formats with a refusal" do
    get "/frameworks", headers: { "Turbo-Frame" => "panel" }
    assert_response :success
    assert_includes response.body, ERB::Util.html_escape(ApplicationController::NO_TENANT_MESSAGE)

    post "/frameworks/#{SecureRandom.uuid}/illustrations", headers: { "Accept" => "text/vnd.turbo-stream.html, text/html" }
    assert_redirected_to root_path
    assert_equal ApplicationController::NO_TENANT_MESSAGE, flash[:alert]

    get "/frameworks.json"
    assert_response :forbidden
  end

  should "still reach every action listed in TENANTLESS that a browser opens" do
    get root_path
    assert_response :success
    get notifications_path
    assert_response :success
    get settings_connected_clients_path
    assert_response :success
    get settings_notifications_path
    assert_response :success
  end

  private

  def answer_to
    assert spend_flash, "the visit home should answer and spend the last response's flash"
    yield
    [ response.status, response.location, flash.to_h ]
  end

  def sign_in_as(user)
    post user_session_path, params: { user: { email: user.email, password: "password-123" } }
  end

  def callback_name(filter)
    return filter.to_s unless filter.is_a?(Proc)

    filter.source_location.first.sub(%r{\A.*/(lib|app/controllers)/}, "")
  end

  def tenantless?(controller) = ApplicationController::TENANTLESS.key?(controller.controller_path)

  # Every route the refusal answers, with made-up ids, skipping sign-out so the crawl stays signed in.
  def refused_routes
    Rails.application.routes.routes.filter_map do |route|
      controller, action = route.defaults.values_at(:controller, :action)
      next unless controller && action
      next if refused_action?(controller, action) == false

      path = route.path.spec.to_s.sub("(.:format)", "").gsub(/\(.*?\)/, "")
      next if path.include?("*")

      verb = route.verb.to_s.downcase.split("|").first.presence || "get"
      [ verb.to_sym, path.gsub(/:(\w+)/) { segment_value(route, Regexp.last_match(1)) } ]
    end.uniq
  end

  def segment_value(route, name)
    constraint = route.path.requirements[name.to_sym]
    return SecureRandom.uuid unless constraint

    allowed = constraint.source.split("|").find { it.match?(/\A[\w-]+\z/) && constraint.match?(it) }
    allowed || raise("no value satisfies :#{name} on #{route.path.spec}; teach segment_value one")
  end

  def refused?
    response.status == 303 && response.location == root_url && flash[:alert] == ApplicationController::NO_TENANT_MESSAGE
  end

  # No redirect is followed, so a response's flash would still be readable on the next request; a visit home spends it.
  def spend_flash
    return true unless session["flash"]

    get root_path
    response.successful? && session["flash"].nil?
  end

  # False for a route the refusal doesn't answer: an opt-out, or a controller outside ApplicationController.
  def refused_action?(controller, action)
    klass = "#{controller.camelize}Controller".safe_constantize
    return false unless klass && klass < ApplicationController

    actions, = ApplicationController::TENANTLESS[controller]
    !(actions == :all || actions&.include?(action))
  end
end
