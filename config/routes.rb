# frozen_string_literal: true

Rails.application.routes.draw do
  # MCP Streamable HTTP endpoint — single POST that handles all JSON-RPC
  # methods (initialize / tools/list / tools/call). Bearer-token auth via
  # Doorkeeper; see Mcp::ServerController.
  post "/mcp", to: "mcp/server#create", as: :mcp_server

  # OAuth discovery — public, unauthenticated. Lets MCP clients hit /mcp
  # cold and follow the WWW-Authenticate pointer all the way to a token
  # without any manual config beyond the bare server url.
  get "/.well-known/oauth-protected-resource",
    to: "mcp/well_known#oauth_protected_resource", as: :oauth_protected_resource
  get "/.well-known/oauth-authorization-server",
    to: "mcp/well_known#oauth_authorization_server", as: :oauth_authorization_server

  # OAuth 2.0 Dynamic Client Registration (RFC 7591). Public; MCP clients
  # register themselves so users don't paste client ids around.
  post "/oauth/register", to: "mcp/client_registrations#create", as: :oauth_register

  # Inbound Slack Events API. Public (auth is the Slack request signature, not a
  # session). Answers the url_verification challenge so the Events request URL
  # can be verified; real events are acked and dropped until the evidence-reply
  # handler is built. See Slack::EventsController.
  post "/slack/events", to: "slack/events#create", as: :slack_events
  # The /espalia slash command and interactive payloads (the feedback modal's
  # typeahead and submission, the message shortcut). Same trust model.
  post "/slack/commands", to: "slack/commands#create", as: :slack_commands
  post "/slack/interactions", to: "slack/interactions#create", as: :slack_interactions

  # The feedback exchange's inbound surface. Sessionless; the request signature is
  # the only credential (see FeedbackExchangeSignedRequest).
  scope "/api/feedback_exchange", module: :feedback_exchange, as: :feedback_exchange do
    get "health", to: "health#show", as: :health
    get "feedback", to: "feed#show", as: :feed
    get "feedback/deletions", to: "deletions#show", as: :deletions
    post "feedback/ack", to: "acks#create", as: :acks
    # Unsigned and tenant-free: the pact our consumer tests wrote, for the peer.
    get "feedback/contract", to: "contracts#show", as: :contract
  end

  # User-facing settings — for now just the connected MCP clients page;
  # other settings live elsewhere historically.
  namespace :settings do
    resources :connected_clients, only: [ :index, :destroy ]
    resource :notifications, only: [ :show, :update ], controller: "notifications"
    resource :color_scheme, only: :update
    resources :global_admin_changes, only: :index
  end

  # In-app approval surface for high-stakes MCP tools. The MCP server
  # returns a URL routed here when a client invokes a tool declared
  # `approval :in_app`; the user reviews and confirms here, not in the
  # MCP client. See Mcp::ApprovalsController.
  scope :mcp do
    resources :approvals, only: [ :show ], controller: "mcp/approvals", as: :mcp_approval do
      member do
        post :approve
        post :reject
      end
    end
  end

  # OAuth provider (Doorkeeper). PKCE-only, authorization-code only.
  # `controllers:` swaps the consent screen for our Phlex view with a
  # tenant picker. `skip_controllers:` drops surfaces we don't need yet
  # (token info, user-facing authorized_applications — folded into
  # the upcoming "Connected MCP clients" settings page instead).
  use_doorkeeper do
    controllers authorizations: "oauth/authorizations"
    skip_controllers :authorized_applications, :token_info
  end
  # Sign-up, edit account and delete account are off on purpose (#653); the
  # :registerable code stays. Before they come back, delete must go through
  # the forgetting flow, and sign-up needs a decision on who may register.
  # The sign-in page shows its "Create an account" link only while sign-up routes.
  devise_for :users, skip: :registrations, controllers: {
    sessions: "users/sessions",
    omniauth_callbacks: "users/omniauth_callbacks"
  }

  devise_scope :user do
    resource :tenant_switch, only: [ :new, :create ],
      controller: "users/tenant_switches",
      as: :users_tenant_switch

    # Tenant sign-on URL (#660): the sign-in page under the tenant's own
    # name and theme. The slug is the only lookup key, as in a workspace URL.
    get "t/:tenant_slug/sign-in", to: "users/sessions#new", as: :tenant_sign_in
  end

  # Tenant-admin "view as another user". Read-only, within-tenant. Start
  # (create) takes a tenant_user_id; stop (destroy) ends the session.
  resource :impersonation, only: [ :create, :destroy ], controller: "impersonations"

  namespace :tenant do
    root to: "dashboard#show", as: :root

    resource :theme, only: [ :show, :update ], controller: "themes" do
      # One theme in one scheme, framed by the Theme page's preset choice
      get :preview
    end
    resource :vocabulary, only: [ :show, :update ], controller: "vocabularies"
    resource :time_zone, only: [ :show, :update ]
    resource :comparisons, only: [ :show, :update ]
    resources :pay_bands, only: [ :index, :create, :edit, :update, :destroy ] do
      patch :reorder, on: :collection
    end
    resources :cost_centre_rules, only: [ :index, :create, :edit, :update, :destroy ] do
      patch :reorder, on: :collection
    end
    resources :budget_lines, only: [ :index, :create, :edit, :update, :destroy ]
    resources :exchange_rates, only: [ :create, :edit, :update, :destroy ]
    resource :reference_currency, only: [ :update ]
    get "planning_inputs/:inputs/history", to: "planning_inputs_histories#show", as: :planning_inputs_history,
                                           constraints: { inputs: /pay_bands|exchange_rates|budget_lines/ }

    # Org Graph Units view (#80), with "change it back" in its activity
    # sidebar (#137), for anyone who holds a right in the Org Graph (#537).
    resource :org_graph, only: :show, controller: "org_graphs" do
      post :change_back
    end

    # Org Graph settings (#126): one screen, and a controller per panel's
    # writes.
    resource :org_graph_settings, only: :show, path: "org_graph/settings", controller: "org_graph_settings"
    scope "org_graph/settings", module: :org_graph_settings, as: :org_graph_settings do
      resources :editors, only: [ :create, :destroy ], param: :person_id
      resources :fact_providers, only: :update, param: :fact
      resources :fact_fields, only: :show, param: :fact
      resources :levels, only: [ :create, :destroy ]
      resources :kind_parents, only: :update, param: :level_id
      resources :level_providers, only: :update, param: :level_id
      resources :level_fields, only: :show, param: :level_id
      resources :level_handovers, only: [ :show, :update, :destroy ], param: :level_id
      resource :freshness, only: :update, controller: "freshness"
      resource :retention, only: :update, controller: "retention"
      resource :forgetting_due, only: :show
      resource :forgetting_schedule, only: [ :create, :destroy ]
    end

    # The unit drawer (#124): `edit` opens it over the Units view, and each
    # change posts to its own small resource.
    resources :org_units, only: [ :edit, :update ], path: "org_graph/units" do
      get :candidates, on: :member
      resources :owners, only: [ :create, :destroy ], controller: "org_unit_owners"
      resources :members, only: [ :create, :update, :destroy ], controller: "org_unit_members"
      # Retire, merge and split (#138): `new` is the drawer step, `create` applies it.
      resource :retirement, only: [ :new, :create ], controller: "org_unit_retirements"
      resource :merge, only: [ :new, :create ], controller: "org_unit_merges"
      resource :split, only: [ :new, :create ], controller: "org_unit_splits"
      # A unit's own structure ([#494](https://github.com/espaliahq/espalia/issues/494)), and a move into one.
      resource :structure_declaration, only: [ :new, :create ], controller: "org_unit_structure_declarations"
      resource :structure_withdrawal, only: [ :new, :create ], controller: "org_unit_structure_withdrawals"
      resource :structure_move, only: [ :new, :create ], controller: "org_unit_structure_moves"
    end

    # Create a unit beneath a parent or at the top ([#1015](https://github.com/espaliahq/espalia/issues/1015)).
    resource :org_unit_creation, only: [ :new, :create ], path: "org_graph/unit_creation", controller: "org_unit_creations"

    # A retired unit's activity beside its parent in the tree (#790).
    resources :org_retired_units, only: :show, path: "org_graph/retired_units"

    # A unit's own structure on a page of its own, for anyone who may change it (#537).
    resources :org_structures, only: :edit, path: "org_graph/structures", param: :unit_id

    # The person drawer (#132): `show` opens it over the Units view, and each
    # membership change posts to its own resource, keyed by the unit.
    resources :org_people, only: :show, path: "org_graph/people" do
      resources :memberships, only: [ :create, :update, :destroy ], controller: "org_person_memberships"
      resources :confirmations, only: :create, controller: "org_fact_confirmations"
      resource :leaving, only: [ :new, :create, :destroy ], controller: "org_person_leavings"
      resource :return, only: :update, controller: "org_person_returns"
      resource :start_date, only: :update, controller: "org_person_start_dates"
    end

    # Feedback export for monthly reporting (#458): `new` is the picker,
    # `index.csv` the download.
    resources :feedback_exports, only: [ :index, :new ]

    resources :users, only: [ :index, :show, :update, :destroy ] do
      resources :collaborators,
                only: [ :create, :destroy ],
                controller: "users/collaborators"
      member do
        get :collaborator_scope_picker
        get :link_candidates
        post :link
      end
    end

    resources :integrations, only: [ :index, :show ] do
      member do
        post :sync
      end
    end

    # AI model: save settings and key, and test the connection. The page itself
    # is integrations#show with id "ai-model".
    resource :ai_model, only: [ :update, :destroy ],
      path: "integrations/ai-model", controller: "ai_models" do
      post :test_connection
    end

    # Feedback exchange: save settings and secrets, and test the connection. The
    # page itself is integrations#show with id "feedback-exchange".
    resource :feedback_exchange, only: [ :update, :destroy ],
      path: "integrations/feedback-exchange", controller: "feedback_exchanges" do
      post :test_connection
    end

    # HRIS connection: save provider, sync settings and credentials. The page
    # itself is integrations#show with id "hris".
    resource :hris_connection, only: [ :update, :destroy ],
      path: "integrations/hris/connection", controller: "hris_connections"

    # The connection form's level field picker, a lazy frame (#67).
    resource :hris_level_field, only: :show,
      path: "integrations/hris/level_field", controller: "hris_level_fields"

    # What an HRIS field would give as a level or a fact, read-only (#107).
    resource :hris_field_preview, only: :show,
      path: "integrations/hris/field_preview", controller: "hris_field_previews"

    # Map / unmap one HRIS job title to a framework role (#436). The title
    # travels as a form field — titles carry spaces, slashes and brackets.
    resource :hris_title_mapping, only: [ :create, :destroy ],
      path: "integrations/hris/title_mapping", controller: "hris_title_mappings"

    # Let one held HRIS sync's leavings through the absence brake.
    resource :hris_leavings_confirmation, only: :create,
      path: "integrations/hris/leavings_confirmation", controller: "hris_leavings_confirmations"

    # Per-tenant Slack install (OAuth v2). install → Slack consent → callback.
    get    "slack/install",  to: "slack_connections#install",  as: :slack_install
    get    "slack/callback", to: "slack_connections#callback", as: :slack_callback
    delete "slack",          to: "slack_connections#destroy",  as: :slack_connection
  end
  # RailsEventStore browser for debugging event streams (global admins only)
  authenticate :user, ->(u) { u.global_admin? } do
    mount RubyEventStore::Browser::App.for(
      event_store_locator: -> { Rails.configuration.event_store_browser },
      views_root: Rails.root.join("app/views/ruby_event_store_browser")
    ) => "/res"
  end

  mount Lookbook::Engine, at: "/lookbook" if Rails.env.development?

  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", as: :rails_health_check

  # In-app notification inbox (cross-tenant, on the global User).
  resources :notifications, only: [ :index, :update ] do
    collection do
      get :bell
      post :read_all
    end
  end

  # The Feedback / Evidence page: what needs you, then a conversation per
  # person (`with`) or, for a manager, per report (`about`). Notification
  # links name an item or a request, and land on the thread that holds it.
  get "evidence", to: "evidence_hub#show", as: :evidence_hub
  get "evidence/with/:person_id", to: "evidence_hub#show", defaults: { group: "person" }, as: :evidence_conversation
  get "evidence/about/:person_id", to: "evidence_hub#show", defaults: { group: "report" }, as: :evidence_report_conversation
  get "evidence/items/:id", to: "evidence_hub#item", as: :evidence_hub_item
  get "evidence/requests/:id", to: "evidence_hub#evidence_request", as: :evidence_hub_request
  # A Slack feedback draft's link: sign in, then the hub with the modal filled.
  get "evidence/drafts/:token", to: "evidence/drafts#show", as: :evidence_draft
  # Request-creation modal (assignment-scoped, read-only renders): the form
  # frame and the debounced typeahead candidates frame.
  get "assessments/:assignment_id/evidence_request_modal",
    to: "evidence_requests#modal", as: :evidence_request_modal
  get "assessments/:assignment_id/evidence_request_candidates",
    to: "evidence_requests#candidates", as: :evidence_request_candidates

  resources :evidence_requests, only: [ :create, :destroy ] do
    member do
      post :respond
      post :decline
      post :nudge
    end
  end
  resources :evidence_items, only: [ :create, :update, :destroy ] do
    # "Suggest again": ask the model for a fresh set of placement suggestions.
    resources :placement_suggestions, only: [ :create ], controller: "evidence_placement_suggestions"
  end
  # Decide one placement suggestion from the hub, in place (Turbo Stream).
  resources :evidence_placement_suggestions, only: [] do
    member do
      post :accept
      post :dismiss
    end
  end

  # Unified evidence modal body (server-rendered into the #evidence-modal frame),
  # and the "who is it for?" step's typeahead when feedback is volunteered.
  resource :evidence_modal, only: [ :show ], controller: "evidence_modal" do
    get :recipients
  end

  # The web app manifest is a static file (public/manifest.json — nothing in it
  # is per-request), and the service worker stays off: nothing needs offline or
  # push yet. Wire app/views/pwa/service-worker.js here when that changes:
  # get "service-worker" => "rails/pwa#service_worker", as: :pwa_service_worker

  # Declared before `resources :assessments` so the path isn't read as an id.
  get "assessments/how-it-works", to: "assessment_guides#show", as: :assessment_guide
  get "assessments/team-map", to: "assessments/team_maps#show", as: :team_map_assessments

  resources :assessments, only: [ :index, :show ] do
    member do
      get :matrix
      get :scoring
      # One capability card at a newly picked level — a level-chip click
      # swaps that card instead of reloading the whole matrix (#488).
      get :capability_card
      # Root-mounted dialogs' contents, reloaded when someone else's rating arrives.
      get :capability_map
      get :score_explainer
    end
    resources :ratings, only: [ :create ], controller: "assessments/ratings"
    resources :manager_ratings, only: [ :create ], controller: "assessments/manager_ratings"
    resources :alignment_ratings, only: [ :create ], controller: "assessments/alignment_ratings"
    # Review a category's ratings carried from the last cycle and confirm
    # the ticked ones in one go (#480).
    resources :carried_ratings, only: [ :index, :create ], controller: "assessments/carried_ratings"
    resource :alignment_start, only: [ :create ], controller: "assessments/alignment_starts"
    resource :alignment_completion, only: [ :create ], controller: "assessments/alignment_completions"
    resource :alignment_reopening, only: [ :create ], controller: "assessments/alignment_reopenings"
    resources :delegations, only: [ :create, :destroy ], controller: "assessments/delegations"
    # Declared explorations of another role or level (ADR-22): declare one,
    # then close it with its outcome.
    resources :explorations, only: [ :create ], controller: "assessments/explorations" do
      resource :closure, only: [ :create ], controller: "assessments/exploration_closures"
    end
    resources :evidence, only: [ :create, :update, :destroy ], controller: "assessments/evidence" do
      collection do
        post :save
      end
      member do
        post :add_link
        post :remove_link
      end
    end
    resource :activity, only: [ :show ], controller: "assessments/activity"
    resources :comments, only: [ :create, :update, :destroy ], controller: "assessments/comments"
    # One evidence linkage's discussion thread (lazy frame in the evidence
    # card). Cell coords ride as query params — the anchor is the linkage's
    # natural key, not an EvidenceLink row.
    get "evidence/:evidence_id/link_thread",
        to: "assessments/evidence_link_threads#show", as: :evidence_link_thread
  end

  # Individually-addressable comments. Currently resolves
  # assessment-cell comments to their assessment page with the
  # relevant cell focused; future commentable types (growth plans,
  # focus areas) will branch here too.
  resources :comments, only: [ :show ]

  resources :frameworks, only: [ :index, :show ] do
    member do
      get :matrix
      get :edit
      get "edit/matrix" => "frameworks#edit_matrix", as: :edit_matrix
      # One capability's expanded (illustrations) row, fetched on first expand —
      # the matrix ships a placeholder per row (framework-explorer.md, lazy-row lesson).
      get "expanded_rows/:capability_id" => "frameworks#expanded_row", as: :expanded_row
      get "edit/expanded_rows/:capability_id" => "frameworks#edit_expanded_row", as: :edit_expanded_row
    end
    resources :illustrations, only: [ :create, :update ], controller: "frameworks/illustrations"
    resources :illustration_archives, only: [ :create ], controller: "frameworks/illustration_archives"
    resources :illustration_reorders, only: [ :create ], controller: "frameworks/illustration_reorders"
    resources :capabilities, only: [ :create, :update ], controller: "frameworks/capabilities"
    resources :capability_archives, only: [ :create ], controller: "frameworks/capability_archives"
    resources :capability_reorders, only: [ :create ], controller: "frameworks/capability_reorders"
    resources :capability_bindings, only: [ :index, :create, :update, :destroy ],
              controller: "frameworks/capability_bindings"
    resources :categories,   only: [ :create, :update ], controller: "frameworks/categories"
    resources :category_archives, only: [ :create ], controller: "frameworks/category_archives"
    resources :category_reorders, only: [ :create ], controller: "frameworks/category_reorders"
    resources :role_families, only: [ :create, :update ], controller: "frameworks/role_families"
    # Bulk department rename — keyed by the label in the body (no id), so a
    # singular resource (PATCH /frameworks/:framework_id/departments).
    resource :departments, only: [ :update ], controller: "frameworks/departments"
    # The framework's own name — one per framework, so a singular resource
    # (PATCH /frameworks/:framework_id/name) from the header's inline editor.
    resource :name, only: [ :update ], controller: "frameworks/names"
    resources :roles,         only: [ :create, :update ], controller: "frameworks/roles"
    resources :levels,        only: [ :index, :create, :update ], controller: "frameworks/levels"
    resources :expectations, only: [ :create, :update ], controller: "frameworks/expectations"
    resources :clarifications, only: [ :create ], controller: "frameworks/clarifications"
    resource :settings, only: [ :show, :update ], controller: "frameworks/settings"
    resource :publication, only: [ :new, :create ], controller: "frameworks/publications"
    resources :migration_mappings, only: [ :create ], controller: "frameworks/migration_mappings"
    resource :activity, only: [ :show ], controller: "frameworks/activity"
    resources :collaborators,
              only: [ :index, :create, :destroy ],
              controller: "frameworks/collaborators" do
      collection do
        get :scope_picker
      end
    end
    resources :suggestions, only: [ :index, :show, :create, :destroy ], controller: "frameworks/suggestions" do
      member do
        post :approve
        post :reject
        post :resolve
        patch :amend
      end
      resources :comments, only: [ :create, :update, :destroy ],
                           controller: "frameworks/suggestion_comments"
    end
  end

  resources :assessment_cycles, only: [ :index, :show, :new, :create ] do
    member do
      post :close
      patch :rename
      patch :change_type
      patch :set_planned_end
      # Cohort progress roll-up — broader audience than the admin-only
      # management surface (any manager, scoped to their subtree).
      get :cohort, to: "assessment_cycles/cohorts#show"
      # Capability attainment heatmap — same audience as the cohort view,
      # with small-cohort suppression for subtree-scoped viewers.
      get :attainment, to: "assessment_cycles/attainments#show"
      # Feedback provision and evidence-request coverage for the cycle.
      get :evidence, to: "assessment_cycles/evidence_reports#show"
    end
    resources :enrollments, only: [ :create, :destroy ],
                            controller: "assessment_cycles/enrollments" do
      collection do
        post :bulk
      end
    end
  end

  # Team Planning (#226): the plans a person is in, and one plan's page.
  resources :plans, only: [ :index, :show, :create, :destroy ], path: "planning" do
    get :map, on: :member
    # One path along the calendar ([#298](https://github.com/espaliahq/espalia/issues/298)).
    get :timeline, on: :member
    # The quiet figures under each step of that path, loaded once the path is drawn ([#452](https://github.com/espaliahq/espalia/issues/452)).
    get :timeline_figures, on: :member, path: "timeline/figures"
    # The Org Graph's changes since the base, and where the plan's stand ([#287](https://github.com/espaliahq/espalia/issues/287)).
    get :changes, on: :member
    # What no longer fits in one scenario, by check ([#350](https://github.com/espaliahq/espalia/issues/350)).
    get :checks, on: :member
    # What a scenario's budget lines approve, fund and leave ([#395](https://github.com/espaliahq/espalia/issues/395)).
    get :budget, on: :member
    # Add, change and cut a scenario's budget lines from the Budget tab ([#411](https://github.com/espaliahq/espalia/issues/411)).
    get :new_budget_line, on: :member, path: "budget/lines/new"
    post :create_budget_line, on: :member, path: "budget/lines"
    get :edit_budget_line, on: :member, path: "budget/lines/:budget_line_id/edit"
    patch :update_budget_line, on: :member, path: "budget/lines/:budget_line_id"
    delete :cut_budget_line, on: :member, path: "budget/lines/:budget_line_id"
    # Update the plan to today, from a preview an editor confirms ([#337](https://github.com/espaliahq/espalia/issues/337)).
    get :rebase, on: :member, path: "update-to-today"
    post :rebase, on: :member, path: "update-to-today", action: :rebase_plan
    # Split the agreed part off a scenario, from a page an editor confirms ([#360](https://github.com/espaliahq/espalia/issues/360)).
    get :split, on: :member, path: "scenarios/:scenario_id/split"
    post :split, on: :member, path: "scenarios/:scenario_id/split", action: :split_scenario
    # Change a step's dates, from a preview an editor confirms ([#404](https://github.com/espaliahq/espalia/issues/404)).
    get :dates, on: :member, path: "scenarios/:scenario_id/dates"
    post :dates, on: :member, path: "scenarios/:scenario_id/dates", action: :set_dates
    # Hold actual pay from a file, previewed then confirmed ([#323](https://github.com/espaliahq/espalia/issues/323)).
    get :pay_upload, on: :member, path: "pay-upload"
    post :pay_upload, on: :member, path: "pay-upload", action: :upload_pay
    # Change which units the plan covers ([#338](https://github.com/espaliahq/espalia/issues/338)).
    patch :scope, on: :member
    # Set a plan aside, and bring it back ([#383](https://github.com/espaliahq/espalia/issues/383)).
    post :archive, on: :member
    post :restore, on: :member
    # Fork, rename and remove a scenario (#271, [#439](https://github.com/espaliahq/espalia/issues/439)).
    resources :scenarios, only: [ :create, :update, :destroy ], controller: "plans/scenarios" do
      # Close a step once its period ends, or reopen the last one closed ([#466](https://github.com/espaliahq/espalia/issues/466)).
      resource :closure, only: %i[create destroy], controller: "plans/step_closures"
      # A closed step's plan beside what happened, as a lazy frame in its dialog.
      resource :outcome, only: :show, controller: "plans/step_outcomes"
    end
    # Move a person's place on the scenario map ([#285](https://github.com/espaliahq/espalia/issues/285)); the id is the person's.
    resources :assignments, only: [ :update ], controller: "plans/assignments"
    # Open, edit, close and move a position on the scenario map ([#285](https://github.com/espaliahq/espalia/issues/285), [#461](https://github.com/espaliahq/espalia/issues/461)).
    resources :positions, only: [ :create, :update, :destroy ], controller: "plans/positions" do
      patch :move, on: :member
    end
    # Which budget lines a position draws on, from the Budget tab ([#411](https://github.com/espaliahq/espalia/issues/411)); the id is the position's.
    resources :fundings, only: [ :update, :destroy ], controller: "plans/fundings"
    # Move a place, position or departure a step earlier or later on the timeline ([#309](https://github.com/espaliahq/espalia/issues/309)).
    resources :change_moves, only: [ :create ], controller: "plans/change_moves", path: "change-moves"
    # Grant and withdraw the see-pay right ([#300](https://github.com/espaliahq/espalia/issues/300)); the id is the member's.
    resources :see_pay, only: [ :update, :destroy ], controller: "plans/see_pay"
    # Note a planned change from the Changes tab ([#292](https://github.com/espaliahq/espalia/issues/292)); the id is the change's event_id.
    resources :notes, only: [ :update ], controller: "plans/notes"
    resources :settlements, only: [ :create ], controller: "plans/settlements"
    # Undo, redo and clear a change from the plan page ([#424](https://github.com/espaliahq/espalia/issues/424)).
    resources :undos, only: [ :create ], controller: "plans/undos"
    resources :redos, only: [ :create ], controller: "plans/redos"
    resources :clears, only: [ :create ], controller: "plans/clears"
    # Undo a change about someone the plan no longer covers, from its own row ([#435](https://github.com/espaliahq/espalia/issues/435)).
    resources :change_undos, only: [ :create ], controller: "plans/change_undos", path: "change-undos"
  end

  # Calibration sessions — facilitator-run rating-calibration forums.
  # See docs/architecture/calibration-sessions.md.
  resources :calibration_sessions, only: [ :index, :new, :create, :show ] do
    collection do
      # Typeahead for the participant picker (managers, viewer-scoped).
      get :participant_candidates
    end
    member do
      # The live page's poll: has anything behind its numbers moved?
      get :freshness
      post :start, to: "calibration_sessions/starts#create"
      post :close, to: "calibration_sessions/closes#create"
      # Reversible: a closed session leaves the default list and comes back.
      post :archive, to: "calibration_sessions/archives#create"
      post :unarchive, to: "calibration_sessions/unarchives#create"
      patch :name, to: "calibration_sessions/names#update"
    end
    # :id on both nested resources is the person_id being added/removed.
    resources :participants, only: [ :create, :destroy ],
                             controller: "calibration_sessions/participants"
    resources :calibrants, only: [ :create, :destroy ],
                           controller: "calibration_sessions/calibrants"
    # Capability drill-in — :id is the capability's cross-version stable_id.
    resources :capabilities, only: [ :show ],
                             controller: "calibration_sessions/capabilities"
    # ⚑ Flag an expectation as unclear (live session) → framework clarification.
    resources :expectation_flags, only: [ :create ],
                                  controller: "calibration_sessions/expectation_flags"
    resources :illustration_flags, only: [ :create ],
                                   controller: "calibration_sessions/illustration_flags"
    # Ask a rater to revisit a rating (live session) → PD-stream mirror.
    resources :rating_revisits, only: [ :create ],
                                controller: "calibration_sessions/rating_revisits"
    # Fire a cell-scoped evidence request (live session) → the existing
    # request machinery + session provenance (§f).
    resources :evidence_requests, only: [ :create ],
                                  controller: "calibration_sessions/evidence_requests"
    # Free-text session minutes (live session) → the session log.
    resources :notes, only: [ :create ],
                      controller: "calibration_sessions/notes"
  end

  # Home dashboard — composable, role-aware card grid (replaces the old
  # root redirect). Cards lazy-load their content via the card route.
  root "home#show"
  get "home/cards/:card(/:key)", to: "home#card", as: :home_card
end
