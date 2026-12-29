# frozen_string_literal: true

# The Feedback / Evidence page: what needs the current person (requests
# to answer, feedback to place), then their conversations — one per person,
# or for a manager one per report — with the selected one open beside the
# list. This is the surface notifications link to: `item` and
# `evidence_request` find the conversation holding what a link names.
class EvidenceHubController < ApplicationController
  include PlainParam

  # A thread shows its latest messages; `?all=1` shows the rest.
  THREAD_LIMIT = 40

  before_action :require_person

  # GET /evidence
  # GET /evidence/with/:person_id
  # GET /evidence/about/:person_id
  def show
    authorize EvidenceRequest, :index?, policy_class: EvidenceRequestPolicy
    @page_title = "Feedback / Evidence"

    conversations = conversations_in(place_param)
    conversations.group = group_for(conversations)
    if (path = misplaced_thread_path(conversations))
      return redirect_to(path)
    end

    reads = Evidence::ConversationReads.new(current_user)
    selected, partner = selected_conversation(conversations)
    shown = shown_messages(selected)
    new_keys = Set.new
    if plain_param(:person_id) && selected
      new_keys = shown.select { |m| reads.unread?(m) }.flat_map(&:read_keys).to_set
      reads.mark_read!(shown) unless impersonating? || prefetch?
    end

    render Views::Evidence::HubView.new(
      conversations: conversations, reads: reads, selected: selected, partner: partner,
      explicit: plain_param(:person_id).present?, new_keys: new_keys,
      thread: thread_details(conversations, shown, (selected&.messages&.size || 0) - shown.size, partner),
      needs: needs_you(conversations),
      open_give_step: plain_param(:give).present? || draft.present?, draft: draft,
      user: current_user, current_tenant: ActsAsTenant.current_tenant, tenants: current_user_tenants
    )
  end

  # GET /evidence/items/:id — a notification's link to one item
  def item
    authorize EvidenceRequest, :index?, policy_class: EvidenceRequestPolicy
    redirect_to located_path(item_id: params[:id], anchor: EvidenceItem.dom_id(params[:id]))
  end

  # GET /evidence/requests/:id — a notification's link to one request
  def evidence_request
    authorize EvidenceRequest, :index?, policy_class: EvidenceRequestPolicy
    redirect_to located_path(request_id: params[:id], anchor: EvidenceRequest.dom_id(params[:id]))
  end

  private

  def require_person
    head :forbidden unless current_person
  end

  # Turbo fetches a link when the pointer rests on it; that isn't reading.
  def prefetch?
    request.headers["X-Sec-Purpose"] == "prefetch"
  end

  # The route's group for a thread, or `?view=` on the page itself; else a
  # manager's reports (About me under My feedback), anyone else's people.
  def group_for(conversations)
    asked = plain_param(:group) || plain_param(:view)
    Evidence::Conversations::GROUPS.include?(asked) ? asked : conversations.default_group
  end

  # One query per scope, sharing the viewer's team / org split.
  def conversations_in(scope)
    @placing ||= Assessments::FeedbackToPlace.new(current_person)
    (@conversations_in ||= {})[scope] ||= Evidence::Conversations.new(current_person, scope: scope, placing: @placing)
  end

  # The conversation the URL names, or the most recent one. A person with no
  # conversation yet still opens, so "Give feedback" has somewhere to land.
  #
  # @return [Array(Evidence::Conversations::Conversation, Person)]
  def selected_conversation(conversations)
    if plain_param(:person_id)
      convo = conversations.find(plain_param(:person_id))
      person = conversations.people[plain_param(:person_id)] || Person.find_by(id: plain_param(:person_id))
      raise ActiveRecord::RecordNotFound, "No such person" if person.nil?

      [ convo, person ]
    else
      convo = conversations.all.first
      return [ nil, current_person ] if convo.nil? && conversations.group == "report" && conversations.about_me?

      [ convo, convo && conversations.people[convo.person_id] ]
    end
  end

  # The thread holding a message: a report's thread, or About me, before a
  # person's; the scope the link asked for before the others.
  def located_path(anchor:, item_id: nil, request_id: nil)
    views = located_views
    %w[report person].each do |group|
      views.each do |conversations|
        convo = conversations.containing(item_id: item_id, request_id: request_id, group: group)
        next if convo.nil?

        return conversation_path(convo.person_id, group, anchor: anchor, all: beyond_shown?(convo, item_id, request_id),
                                                         scope: conversations.scope)
      end
    end
    evidence_hub_path
  end

  def located_views
    asked = conversations_in(place_param)
    return [ asked ] unless asked.manager?

    [ asked, *(%w[team org mine] - [ place_param ]).map { |scope| conversations_in(scope) } ]
  end

  # Where a thread URL its scope can't show belongs: a bookmark, a link from
  # before the switch, About me opened under My team. A report thread moves to
  # a scope it is a subject in, else to the person's thread; a person thread
  # to a scope that lists it.
  def misplaced_thread_path(conversations)
    person_id = plain_param(:person_id)
    return if person_id.blank?

    query = request.query_parameters.symbolize_keys
    if conversations.group == "report"
      return if conversations.subject?(person_id)

      scope = (Evidence::Conversations::SCOPES - [ conversations.scope ]).find { |s| conversations_in(s).subject?(person_id) }
      return page_path(request.path, **query, place: place_for(scope)) if scope

      return page_path(evidence_conversation_path(person_id), **query)
    end
    return if !conversations.manager? || conversations.find(person_id)

    scope = (Evidence::Conversations::SCOPES - [ conversations.scope ]).find { |s| conversations_in(s).find(person_id) }
    page_path(request.path, **query, place: place_for(scope)) if scope
  end

  def conversation_path(person_id, group, anchor: nil, all: false, scope: place_param)
    query = { place: place_for(scope), all: (1 if all), anchor: anchor }
    if group == "report"
      evidence_report_conversation_path(person_id, **query)
    else
      evidence_conversation_path(person_id, **query)
    end
  end

  # Whether a message is older than the part of its thread that shows, so a
  # link to it has to ask for the whole thread.
  def beyond_shown?(convo, item_id, request_id)
    index = convo.messages.index { |m| (item_id && m.item&.id == item_id) || (request_id && m.request&.id == request_id) }
    index.present? && index < convo.messages.size - THREAD_LIMIT
  end

  # A link to a message: its thread in the group on screen, or its person
  # thread when the group on screen doesn't list it.
  def message_path(conversations, item_id: nil, request_id: nil, anchor:)
    [ conversations.group, "person" ].uniq.each do |group|
      convo = conversations.containing(item_id: item_id, request_id: request_id, group: group)
      return conversation_path(convo.person_id, group, anchor: anchor, all: beyond_shown?(convo, item_id, request_id)) if convo
    end
    nil
  end

  # ── Needs you ──

  def needs_you(conversations)
    placing = Operations::Assessments::FeedbackToPlace.call(context: pundit_user,
                                                            params: { scope: place_param == "org" ? "org" : "team" })
    about_you, for_team = to_place_records(placing)
    for_team = [] if place_param == "mine"
    incoming = EvidenceRequest.incoming_for(current_person.id).open.least_recently_touched
      .includes(:requester, :assessee).to_a
    waiting = EvidenceRequest.outgoing_for(current_person.id).open.least_recently_touched.includes(:requestee).to_a
    paths = {}
    incoming.each do |r|
      paths[r.id] = message_path(conversations, request_id: r.id, anchor: r.dom_id)
    end
    waiting.each { |r| paths[r.id] = message_path(conversations, request_id: r.id, anchor: r.dom_id) }
    (about_you + for_team).each do |item|
      paths[item.id] = message_path(conversations, item_id: item.id, anchor: EvidenceItem.dom_id(item.id))
    end

    {
      incoming: incoming, about_you: about_you, for_team: for_team, waiting: waiting, paths: paths,
      people: Person.where(id: for_team.map(&:person_id).uniq).index_by(&:id),
      place_scope: place_param, scopes: switch_scopes(conversations),
      place_counts: { "mine" => about_you.size, "team" => about_you.size + placing[:counts][:team],
                      "org" => about_you.size + placing[:counts][:org] },
      scope_paths: scope_paths(conversations),
      suggestion_counts: EvidencePlacementSuggestion.pending.where(evidence_id: (about_you + for_team).map(&:id))
        .group(:evidence_id).count,
      retired: EvidenceItem.retired_capability_names(about_you + for_team)
    }
  end

  # The switch's segments: a manager's own feedback and team, and the whole
  # org when it reaches further. Nobody reporting to the viewer, no switch.
  def switch_scopes(conversations)
    return [] unless conversations.manager?

    [ "mine", "team", ("org" if conversations.beyond_team?) ].compact
  end

  # The page in each scope, the open thread kept where that scope lists it,
  # else the list.
  def scope_paths(conversations)
    Evidence::Conversations::SCOPES.index_with do |scope|
      if keeps_thread?(conversations, scope)
        page_path(request.path, view: plain_param(:view), place: place_for(scope))
      else
        page_path(evidence_hub_path, view: conversations.group, place: place_for(scope))
      end
    end
  end

  # The report group's threads are its subjects in each scope. The person
  # group only gains threads as the scope widens, and a person with no thread
  # yet opens anywhere.
  def keeps_thread?(conversations, scope)
    person_id = plain_param(:person_id)
    return true if person_id.blank? || scope == conversations.scope

    other = conversations_in(scope)
    return other.subject?(person_id) if conversations.group == "report"
    return true if conversations.find(person_id).nil?

    widens = Evidence::Conversations::SCOPES.index(scope) > Evidence::Conversations::SCOPES.index(conversations.scope)
    widens || other.find(person_id, group: "person").present?
  end

  def page_path(path, **query) = [ path, query.compact_blank.to_query.presence ].compact.join("?")

  # "My team" unless the URL asks for My feedback or the whole org.
  def place_param = Evidence::Conversations::SCOPES.include?(params[:place]) ? params[:place] : "team"

  def place_for(scope) = (scope unless scope == "team")

  # The Operation decides which items and in what order; the rows render records.
  def to_place_records(placing)
    ids = (placing[:about_you] + placing[:items]).map { |row| row[:evidence_id] }
    items = EvidenceItem.where(id: ids).includes(:author).index_by(&:id)
    [ placing[:about_you], placing[:items] ].map { |rows| rows.filter_map { |row| items[row[:evidence_id]] } }
  end

  # ── The open thread ──

  # The thread's latest messages, or all of them for `?all=1`.
  def shown_messages(selected)
    messages = selected&.messages || []
    plain_param(:all) ? messages : messages.last(THREAD_LIMIT)
  end

  def thread_details(conversations, shown, hidden_count, partner)
    return {} if partner.nil?

    items = shown.filter_map(&:item)
    requests = shown.filter_map(&:request).uniq
    can_regenerate = Evidence::PlacementSuggestionRows.regenerable?(ActsAsTenant.current_tenant)
    forgotten = Person.forgotten.where(id: items.map(&:person_id).uniq).pluck(:id).to_set
    linkable = linkable_items(conversations, shown, forgotten)
    decidable = can_regenerate || EvidencePlacementSuggestion.pending.exists? ? linkable : []

    {
      messages: shown, hidden_count: hidden_count, shown_ids: shown.to_set(&:dom_id),
      owed_ids: shown.select { |m| conversations.owes?(m) }.map(&:dom_id).to_set,
      closed_ids: (items.select { |item| forgotten.include?(item.person_id) } +
                   requests.select { |request| request.closed? || (request.pending? && !conversations.open?(request)) }).to_set(&:id),
      cells: Evidence::CellContextResolver.new(requests + items.select(&:capability_stable_id)).by_id,
      links: links_for(items),
      in_situ_paths: in_situ_paths_for(items),
      people: Person.where(id: items.map(&:person_id).uniq).index_by(&:id),
      answering: answering(shown),
      suggestions: Evidence::PlacementSuggestionRows.for(decidable), decidable_ids: decidable.to_set(&:id),
      own_dismissals: Evidence::OwnDismissals.for(items, current_person.id),
      linkable_ids: linkable.to_set(&:id),
      can_regenerate: can_regenerate,
      composer: composer_for(conversations, partner)
    }
  end

  # Items the viewer may place or link: what they're asked to place, plus
  # anything else the policy lets them link. The same items' suggestions are
  # theirs to decide. Feedback about a forgotten person takes no more links.
  def linkable_items(conversations, shown, forgotten)
    shown.select(&:item).select do |m|
      next false if forgotten.include?(m.item.person_id)

      conversations.owes?(m) || EvidencePolicy.new(pundit_user, m.item).add_link?
    end.map(&:item)
  end

  # Who asked for each piece of feedback that answers a request the viewer
  # can't see: Alex reads Jordan's answer to Maya as "answering Maya's request".
  #
  # @return [Hash{String => Person}] evidence_id => requester
  def answering(shown)
    ids = shown.select { |m| m.kind == :feedback }.map { |m| m.item.id }
    return {} if ids.empty?

    EvidenceRequest.where(evidence_id: ids).includes(:requester).to_h { |r| [ r.evidence_id, r.requester ] }
  end

  # Every active link of each item, named: "Applies to: Ownership E3".
  #
  # @return [Hash{String => Array<Hash>}] evidence_id => [{ capability_name:, level_code:, valence: }]
  def links_for(items)
    return {} if items.empty?

    by_id = items.index_by(&:id)
    rows = EvidenceLink.active.where(evidence_id: by_id.keys).order(:linked_at, :id)
      .pluck(:evidence_id, :capability_stable_id, :level_ordinal, :valence)
    cells = rows.map do |evidence_id, capability_stable_id, level_ordinal, _valence|
      item = by_id[evidence_id]
      Evidence::CellContextResolver::Cell.new(
        id: [ evidence_id, capability_stable_id, level_ordinal ], framework_id: item.framework_id,
        person_id: item.person_id, capability_stable_id: capability_stable_id, level_ordinal: level_ordinal
      )
    end
    context = Evidence::CellContextResolver.new(cells).by_id
    rows.each_with_object(Hash.new { |h, k| h[k] = [] }) do |(evidence_id, capability_stable_id, level_ordinal, valence), acc|
      cell = context[[ evidence_id, capability_stable_id, level_ordinal ]] || {}
      acc[evidence_id] << { capability_name: cell[:name], level_code: cell[:level_code] || "L#{level_ordinal}", valence: valence }
    end
  end

  # A deep link to each item's first linkage on its assessment, only where
  # the viewer may open that assessment, so a peer never gets a dead link.
  #
  # @return [Hash{String => String}] evidence_id => assessment path
  def in_situ_paths_for(items)
    return {} if items.empty?

    first_links = EvidenceLink.active.where(evidence_id: items.map(&:id))
      .order(:linked_at, :id).group_by(&:evidence_id).transform_values(&:first)
    assignments = PersonFrameworkAssignment
      .where(framework_id: items.map(&:framework_id).uniq, person_id: items.map(&:person_id).uniq)
      .index_by { |a| [ a.framework_id, a.person_id ] }

    items.each_with_object({}) do |item, acc|
      link = first_links[item.id]
      assignment = assignments[[ item.framework_id, item.person_id ]]
      next if link.nil? || assignment.nil? || !policy(assignment).show?

      acc[item.id] = assessment_path(assignment,
        capability: link.capability_stable_id, level_ordinal: link.level_ordinal)
    end
  end

  # What the composer under a thread can do: give the other person feedback,
  # and ask for some — of them about the viewer, or of anyone about a report.
  def composer_for(conversations, partner)
    report_thread = conversations.group == "report"
    own = PersonFrameworkAssignment.where(person_id: current_person.id).order(:created_at, :id).last
    if partner.id == current_person.id
      return { about_me: true, ask_assignment_id: (own.id if own && EvidenceRequestPolicy.new(pundit_user, own).request?) } if report_thread

      return { self_thread: true, own_assessment_path: own && assessment_path(own) }
    end

    return { closed: true } if partner.forgotten?

    partner_assignments = PersonFrameworkAssignment.where(person_id: partner.id).order(:created_at, :id).to_a
    # A request is about one assessment; with several, the newest is the one in use.
    ask_assignment = report_thread ? partner_assignments.last : own
    can_ask = ask_assignment.present? && EvidenceRequestPolicy.new(pundit_user, ask_assignment).request?

    {
      report_thread: report_thread,
      give_assignment_id: (partner_assignments.first.id if partner_assignments.one?),
      can_give: partner_assignments.any?,
      ask_assignment_id: (ask_assignment.id if can_ask),
      ask_requestee_id: (partner.id unless report_thread)
    }
  end

  # A Slack draft the author arrived with (Evidence::DraftsController): the
  # modal opens on arrival, filled from it. Theirs only, and only while open.
  def draft
    return @draft if defined?(@draft)

    @draft = FeedbackDraft.open_for(token: plain_param(:draft), email: current_user.email)
  end

  def current_user_tenants
    ActsAsTenant.without_tenant { current_user.tenants.to_a }
  end
end
