# frozen_string_literal: true

# Loads the activity feed for an assessment — a unified, reverse-chronological
# stream of typed entries that the right-hand sidebar renders.
#
# Sources:
# - PersonDevelopment events read from the per-(person, framework) RES
#   stream. Captures every rating change (self / manager / aligned) with
#   the timestamp the event was emitted.
# - {EvidenceItem} rows for evidence-recorded and evidence-withdrawn
#   entries (the origin link is the recorded entry).
# - `EvidenceLinkAdded` / `EvidenceLinkRemoved` events from the same RES
#   stream for the multi-linkage `evidence_linked` / `evidence_unlinked`
#   entries (a single item attached to / detached from additional cells).
# - `EvidencePlacementSuggestionDismissed` events, each placed on its
#   suggestion's cell.
# - {AssessmentCycleProgress} rows for alignment milestones
#   (`alignment_started_at`, `aligned_at`).
#
# Visibility:
# - When `viewer_sees_all == false` (peer): omit manager-rating events
#   entirely, and filter evidence to items the viewer authored.
# - When `viewer_sees_all == true` and `context == :self` and alignment
#   has not yet started, manager-rating events are also hidden — same
#   privacy gate as the matrix's `hide_others?` so the assessee never
#   sees their manager's calibration before alignment formally begins.
# - Given a `disclosure` (the assessee's view), that gate is per cell for
#   the open cycle (ADR-22): a manager rating shows only on a cell some
#   started alignment reads, so "Manager rated Discovery L3" stays hidden
#   until the manager starts alignment against a role that binds it —
#   whatever the home lifecycle says.
#
class Assessments::ActivityFeedQuery
  Entry = Struct.new(:id, :kind, :occurred_at, :payload, :capability_stable_id,
                     :level_ordinal, :cycle_id, :capability_name, :category_id,
                     keyword_init: true)

  RATING_KINDS = {
    PersonDevelopment::Events::SelfRated              => "self_rated",
    PersonDevelopment::Events::SelfRatingRevised      => "self_rating_revised",
    PersonDevelopment::Events::SelfRatingCleared      => "self_rating_cleared",
    PersonDevelopment::Events::ManagerRated           => "manager_rated",
    PersonDevelopment::Events::ManagerRatingRevised   => "manager_rating_revised",
    PersonDevelopment::Events::ManagerRatingCleared   => "manager_rating_cleared",
    PersonDevelopment::Events::AssessmentAligned      => "assessment_aligned",
    PersonDevelopment::Events::AlignmentCleared       => "alignment_cleared"
  }.freeze

  # Evidence relinks live on the same RES stream as ratings — they're
  # an event, not a column on the read model — so we read them from
  # the stream alongside rating events. The feed renders them as their
  # own entry kind (with from→to coords) rather than amending the
  # original `evidence_recorded` entry.
  RELINK_KIND = "evidence_relinked"

  # Multi-linkage: a single piece of evidence can be attached to / detached
  # from additional (capability, level) cells after it's recorded. These
  # live on the RES stream as `EvidenceLinkAdded` / `EvidenceLinkRemoved`
  # events (the first link is part of `evidence_recorded`), so the feed
  # reads them from the stream like relinks. Rendered under the Evidence
  # filter.
  LINK_ADDED_KIND   = "evidence_linked"
  LINK_REMOVED_KIND = "evidence_unlinked"

  # A link's valence being reclassified (`EvidenceLinkRevalenced`) is its
  # own entry — the link's identity is preserved, so the feed says
  # "reclassified", never "unlinked then relinked". Payload carries
  # `valence` + `previous_valence` for the summary/secondary lines.
  LINK_REVALENCED_KIND = "evidence_revalenced"

  # Accepting a suggestion on a link that already holds its valence writes
  # `EvidenceLinkRevalenced` with the valence unchanged. Nothing was
  # reclassified, so it gets an entry of its own.
  SUGGESTION_KEPT_KIND = "evidence_suggestion_accepted"

  # A placement suggestion someone turned down, with their reason. Shown only
  # to whom {Assessments::SuggestionDismissalVisibility} allows.
  SUGGESTION_DISMISSED_KIND = "evidence_suggestion_dismissed"

  # Per-capability re-keying entry — emitted for every mapping in a
  # `FrameworkVersionMigrated` event that has a survivor `to_stable_id`.
  # Anchored to the SURVIVOR's stable_id so the per-cap focus filter on
  # the assessment matrix surfaces the entry beside ratings/evidence/
  # comments that now live under the survivor.
  CAPABILITY_MIGRATED_KIND = "capability_migrated"

  # Orphan-envelope entry — emitted once per `FrameworkVersionMigrated`
  # event when there is at least one archived/split mapping. Framework-
  # scoped (no `capability_stable_id`) because there's no survivor cell
  # to anchor it to.
  CAPABILITIES_ORPHANED_KIND = "capabilities_orphaned"

  # Assessment-authority events (framework-scoped, no capability coords).
  # `reporting_manager_recorded` only fires on an actual manager change, so it
  # is genuine history rather than per-sync noise.
  AUTHORITY_KINDS = {
    PersonDevelopment::Events::ManagerRatingDelegated          => "delegation_granted",
    PersonDevelopment::Events::ManagerRatingDelegationRevoked  => "delegation_revoked",
    PersonDevelopment::Events::ReportingManagerRecorded        => "reporting_manager_recorded"
  }.freeze

  # Authority kinds gated by the same privacy rule as manager ratings (they
  # reveal manager-side process). `reporting_manager_recorded` is NOT gated —
  # the assessee knows their own manager.
  DELEGATION_KINDS = %w[delegation_granted delegation_revoked].freeze

  MANAGER_KINDS = %w[manager_rated manager_rating_revised manager_rating_cleared].freeze

  # Declared explorations (ADR-22): framework-level entries naming the role
  # explored, visible to both parties (and anyone who sees the whole
  # assessment) — declaring is the act the other party is meant to see.
  EXPLORATION_KINDS = {
    PersonDevelopment::Events::ExplorationStarted => "exploration_started",
    PersonDevelopment::Events::ExplorationClosed  => "exploration_closed"
  }.freeze

  # A calibration session's value-free ask that the rater revisit a manager
  # rating (PD mirror of the session-stream event). Cell-anchored; gated by
  # the same privacy rule as manager ratings — it reveals manager-side
  # process the assessee shouldn't see pre-alignment.
  REVISIT_KIND = "rating_revisit_requested"

  # Maps each attributable rating entry kind to the payload key carrying its
  # actor's Person id. Drives both name preloading (`actor_names`) and the
  # per-entry `actor_name` merge. Self-ratings are omitted — the actor is
  # always the assessee, so attribution would be redundant.
  ACTOR_ID_KEYS = {
    "manager_rated"          => :rated_by_id,
    "manager_rating_revised" => :rated_by_id,
    "manager_rating_cleared" => :rated_by_id,
    "assessment_aligned"     => :aligned_by_id,
    "alignment_cleared"      => :cleared_by_id,
    "delegation_granted"     => :granted_by_id,
    "delegation_revoked"     => :revoked_by_id
  }.freeze

  # Evidence link/relink events carry their actor's Person id under an
  # event-specific key. Used to preload (`actor_names`) and merge an
  # `actor_name` onto the entry payload so the feed names who linked /
  # unlinked / moved the evidence — nil-safe for historical events.
  EVIDENCE_LINK_ACTOR_KEYS = {
    PersonDevelopment::Events::EvidenceLinkAdded      => :linked_by_id,
    PersonDevelopment::Events::EvidenceLinkRemoved    => :removed_by_id,
    PersonDevelopment::Events::EvidenceLinkRevalenced => :changed_by_id,
    PersonDevelopment::Events::EvidenceRelinked       => :relinked_by_id,
    PersonDevelopment::Events::EvidencePlacementSuggestionDismissed => :dismissed_by_id
  }.freeze

  # @param assignment [PersonFrameworkAssignment]
  # @param context [Symbol] :self / :manager / :alignment
  # @param viewer_person_id [String, nil] UUID of the current viewer
  # @param viewer_sees_all [Boolean] true for assessee + manager-chain + admin
  # @param alignment_started [Boolean] whether the current cycle has reached
  #   `aligning` or beyond — gates manager-rating visibility for assessee
  # @param disclosure [Assessments::Disclosure, nil] the assessee's disclosed
  #   cells; when given, the manager-rating gate is per cell for the open
  #   cycle. nil for every other viewer.
  # @param event_store [RailsEventStore::Client] override for tests
  def initialize(assignment:, context: :self, viewer_person_id: nil,
                 viewer_sees_all: false, alignment_started: false, disclosure: nil,
                 event_store: Rails.configuration.event_store)
    @assignment = assignment
    @context = context&.to_sym
    @viewer_person_id = viewer_person_id
    @viewer_sees_all = viewer_sees_all
    @alignment_started = alignment_started
    @disclosure = disclosure
    @event_store = event_store
  end

  # @return [Array<Entry>] reverse-chronological entries the viewer may see
  def call
    entries = rating_entries + relink_entries + link_entries + evidence_entries +
              alignment_entries + reopen_entries + comment_entries + migration_entries +
              authority_entries + revisit_entries + exploration_entries + dismissal_entries
    entries.sort_by { |e| e.occurred_at || Time.at(0) }.reverse
  end

  private

  # Cached lookup of {capability_stable_id => { name:, category_id: }}
  # for the current framework. Used to enrich entries with the
  # capability name (for human-readable summaries) and category_id
  # (so the activity feed can match category-level matrix focus and
  # navigate cross-tab).
  def capability_lookup
    @capability_lookup ||= FrameworkState::Capability
      .joins(:category)
      .merge(FrameworkState::CapabilityCategory.where(framework_id: @assignment.framework_id))
      .pluck(:stable_id, :name, :category_id)
      .to_h { |stable_id, name, category_id| [ stable_id, { name: name, category_id: category_id } ] }
  end

  def capability_name_for(stable_id)
    capability_lookup.dig(stable_id, :name)
  end

  def category_id_for(stable_id)
    capability_lookup.dig(stable_id, :category_id)
  end

  def stream_events
    @stream_events ||= begin
      stream = EventStreamNaming.person_development_stream(
        @assignment.person_id, @assignment.framework_id
      )
      @event_store.read.stream(stream).to_a
    end
  end

  def rating_entries
    stream_events.filter_map do |event|
      kind = RATING_KINDS[event.class]
      next unless kind

      data = event.data.with_indifferent_access
      next if hide_manager_rating?(kind, data)

      # Resolve the actor's name from the event's actor id (a domain fact
      # captured at write time — e.g. the assessee's *current* manager can
      # differ from who actually rated). Merged into the payload under an
      # `actor_name` key so the view stays a dumb renderer. nil-safe:
      # historical events carry no actor id → name stays nil → the view
      # falls back to a generic label.
      actor_id = data[ACTOR_ID_KEYS[kind]] if ACTOR_ID_KEYS.key?(kind)
      data = data.merge(actor_name: actor_names[actor_id]) if actor_id
      # A rating made through a lens names the role it was read through —
      # "while exploring PM3" (ADR-22). Provenance only; absent on every
      # rating made on the home role.
      lens_code = lens_code_for(data[:via_role_id], data[:level_ordinal])
      data = data.merge(via_role_code: lens_code) if lens_code
      # `via_delegation` is stamped on the event at write time (accurate at
      # event time); historical events lack it → no badge.
      stable_id = data[:capability_stable_id]
      # A cell the record doesn't read renders only under the lens it was
      # rated through, so the entry carries that lens to switch to.
      if lens_code && !home_scope&.include?(stable_id, data[:level_ordinal])
        data = data.merge(lens: { as_role: data[:via_role_id], as_level: data[:level_ordinal] })
      end
      Entry.new(
        id: event.event_id,
        kind: kind,
        occurred_at: event_timestamp(event),
        payload: data,
        capability_stable_id: stable_id,
        level_ordinal: data[:level_ordinal],
        cycle_id: data[:cycle_id],
        capability_name: capability_name_for(stable_id),
        category_id: category_id_for(stable_id)
      )
    end
  end

  # "PM3" for a rating made through the Product Manager lens at level 3.
  #
  # @return [String, nil]
  def lens_code_for(role_id, level_ordinal)
    code = lens_role_codes[role_id] if role_id
    code && "#{code}#{level_ordinal}"
  end

  # {role_id => code} for every role a rating on this stream was made
  # through — one query, memoised.
  def lens_role_codes
    @lens_role_codes ||= begin
      ids = stream_events.filter_map { |event| event.data[:via_role_id] || event.data["via_role_id"] }.uniq
      ids.empty? ? {} : FrameworkState::Role.where(role_id: ids).pluck(:role_id, :code).to_h
    end
  end

  # {Person id => name} for every actor referenced by an attributed rating
  # entry on this stream (rating manager, aligner, alignment-clearer). Loaded
  # in one query and memoised so the per-entry merge above never N+1s. Person
  # is acts_as_tenant-scoped, and the actor is always in the assessee's tenant,
  # so the active tenant scope resolves them.
  def actor_names
    @actor_names ||= begin
      ids = stream_events.flat_map do |event|
        if (kind = RATING_KINDS[event.class] || AUTHORITY_KINDS[event.class])
          keys = [ ACTOR_ID_KEYS[kind], :delegate_person_id, :manager_id ].compact
          keys.map { |key| event.data[key] || event.data[key.to_s] }
        elsif (key = EVIDENCE_LINK_ACTOR_KEYS[event.class])
          [ event.data[key] || event.data[key.to_s] ]
        else
          []
        end
      end.compact.uniq
      ids.empty? ? {} : Person.where(id: ids).pluck(:id, :name).to_h
    end
  end

  # Reads EvidenceRelinked events and emits one feed entry each. The
  # entry's `capability_stable_id` / `level_ordinal` / `category_id`
  # point at the NEW location (so click-navigate goes there), while the
  # PREVIOUS coords are stuffed into payload alongside the
  # human-readable previous capability name for the summary line. Peers
  # without sees_all are filtered to relinks they themselves performed,
  # mirroring the same author gate as evidence_entries.
  def relink_entries
    stream_events.filter_map do |event|
      next unless event.is_a?(PersonDevelopment::Events::EvidenceRelinked)

      data = event.data.with_indifferent_access
      next if !@viewer_sees_all && data[:relinked_by_id] != @viewer_person_id

      new_stable_id = data[:new_capability_stable_id]
      Entry.new(
        id: event.event_id,
        kind: RELINK_KIND,
        occurred_at: event_timestamp(event),
        payload: data.merge(
          previous_capability_name: capability_name_for(data[:previous_capability_stable_id]),
          new_capability_name: capability_name_for(new_stable_id),
          actor_name: actor_names[data[:relinked_by_id]]
        ),
        capability_stable_id: new_stable_id,
        level_ordinal: data[:new_level_ordinal],
        cycle_id: nil,
        capability_name: capability_name_for(new_stable_id),
        category_id: category_id_for(new_stable_id)
      )
    end
  end

  # Reads EvidenceLinkAdded / EvidenceLinkRemoved events and emits one feed
  # entry each, anchored to the affected (capability, level) cell so the
  # per-cell focus filter surfaces them. Peers without sees_all are filtered
  # to link changes they themselves performed, mirroring the author gate on
  # evidence_entries. The evidence's title (when present) is folded into the
  # payload for the summary line.
  def link_entries
    return [] if !@viewer_sees_all && @viewer_person_id.nil?

    stream_events.filter_map do |event|
      case event
      when PersonDevelopment::Events::EvidenceLinkAdded
        build_link_entry(event, kind: LINK_ADDED_KIND, actor_key: :linked_by_id)
      when PersonDevelopment::Events::EvidenceLinkRemoved
        build_link_entry(event, kind: LINK_REMOVED_KIND, actor_key: :removed_by_id)
      when PersonDevelopment::Events::EvidenceLinkRevalenced
        build_link_entry(event, kind: revalence_kind(event.data.with_indifferent_access), actor_key: :changed_by_id)
      end
    end
  end

  def revalence_kind(data)
    kept = data[:via_suggestion_id].present? && data[:valence] == data[:previous_valence]
    kept ? SUGGESTION_KEPT_KIND : LINK_REVALENCED_KIND
  end

  def build_link_entry(event, kind:, actor_key:)
    data = event.data.with_indifferent_access
    return nil if !@viewer_sees_all && data[actor_key] != @viewer_person_id

    stable_id = data[:capability_stable_id]
    Entry.new(
      id: event.event_id,
      kind: kind,
      occurred_at: event_timestamp(event),
      payload: data.merge(
        evidence_title: evidence_title_for(data[:evidence_id]),
        actor_name: actor_names[data[actor_key]]
      ),
      capability_stable_id: stable_id,
      level_ordinal: data[:level_ordinal],
      cycle_id: nil,
      capability_name: capability_name_for(stable_id),
      category_id: category_id_for(stable_id)
    )
  end

  # The event names no cell; {Assessments::DismissedSuggestionCells} reads it
  # from the stream. The reason is read from the event as stored.
  def dismissal_entries
    dismissals = stream_events.filter_map do |event|
      next unless event.is_a?(PersonDevelopment::Events::EvidencePlacementSuggestionDismissed)

      data = event.data.with_indifferent_access
      [ event, data ] if Assessments::SuggestionDismissalVisibility.visible?(
        dismissed_by_id: data[:dismissed_by_id], viewer_person_id: @viewer_person_id, viewer_sees_all: @viewer_sees_all
      )
    end
    return [] if dismissals.empty?

    cells = Assessments::DismissedSuggestionCells.from(stream_events)
    dismissals.filter_map do |event, data|
      stable_id, level_ordinal = cells[data[:suggestion_id]]
      next unless stable_id

      Entry.new(
        id: event.event_id,
        kind: SUGGESTION_DISMISSED_KIND,
        occurred_at: dismissed_at(data) || event_timestamp(event),
        payload: data.merge(evidence_title: evidence_title_for(data[:evidence_id]),
                            actor_name: actor_names[data[:dismissed_by_id]]),
        capability_stable_id: stable_id,
        level_ordinal: level_ordinal,
        cycle_id: nil,
        capability_name: capability_name_for(stable_id),
        category_id: category_id_for(stable_id)
      )
    end
  end

  # A dismissal recorded from a table row carries the time it was first made.
  def dismissed_at(data)
    data[:dismissed_at].present? ? Time.zone.parse(data[:dismissed_at].to_s) : nil
  end

  # Best-effort title for the evidence behind a link entry (nil when the
  # item has no title or has since been hard-deleted). Memoised per request.
  def evidence_title_for(evidence_id)
    (@evidence_titles ||= {})[evidence_id] ||=
      EvidenceItem.where(id: evidence_id).pick(:title)
  end

  def evidence_entries
    # When the viewer is a peer (sees_all=false) and the viewer's
    # person is unknown, filtering by author_id would degrade to
    # `WHERE author_id IS NULL` — which surfaces only orphaned items
    # rather than nothing. Bail early instead.
    return [] if !@viewer_sees_all && @viewer_person_id.nil?

    scope = EvidenceItem
      .for_person(@assignment.person_id)
      .for_framework(@assignment.framework_id)
      .includes(:author, :withdrawn_by)
    scope = scope.where(author_id: @viewer_person_id) unless @viewer_sees_all
    # A publish retired the cell a stranded item was given on, so it reads as
    # waiting to be placed rather than pointing at a cell the matrix dropped.
    stranded_ids = EvidenceItem.stranded.where(id: scope.select(:id)).pluck(:id).to_set

    scope.flat_map do |item|
      stable_id = item.capability_stable_id unless stranded_ids.include?(item.id)
      base_attrs = {
        capability_stable_id: stable_id,
        level_ordinal: (item.level_ordinal if stable_id),
        capability_name: capability_name_for(stable_id),
        category_id: category_id_for(stable_id)
      }
      entries = [
        Entry.new(
          id: "evidence_recorded:#{item.id}",
          kind: "evidence_recorded",
          occurred_at: item.recorded_at,
          payload: item,
          **base_attrs
        )
      ]
      if item.withdrawn? && item.withdrawn_at
        entries << Entry.new(
          id: "evidence_withdrawn:#{item.id}",
          kind: "evidence_withdrawn",
          occurred_at: item.withdrawn_at,
          payload: item,
          **base_attrs
        )
      end
      entries
    end
  end

  # Reads the {PersonDevelopmentComment} read model and emits one feed
  # entry per active comment. Threaded alongside ratings/evidence so the
  # conversation context surrounding any cell is visible inline.
  #
  # Deleted comments are intentionally omitted from the activity feed —
  # tombstones still render inside the focused cell's thread (so reply
  # chains stay coherent), but the feed shouldn't surface noise from
  # removed posts. Edited comments are NOT given a separate "edited"
  # entry — the card itself shows an `(edited)` marker, and a feed
  # entry per edit would be excessive for an informal conversation lane.
  def comment_entries
    comments = PersonDevelopmentComment
      .active
      .for_person(@assignment.person_id)
      .for_framework(@assignment.framework_id)
      .where(commentable_type: [ PersonDevelopmentComment::ASSESSMENT_CELL,
                                 PersonDevelopmentComment::EVIDENCE_LINK ])
      .includes(:author, parent: :author)
      .to_a

    hydrate_evidence_author_names(comments)

    comments.map do |comment|
      stable_id = comment.capability_stable_id
      link_comment = comment.commentable_type == PersonDevelopmentComment::EVIDENCE_LINK
      kind = link_comment ? "evidence_link_commented" : "comment_posted"
      Entry.new(
        id: "#{kind}:#{comment.id}",
        kind: kind,
        occurred_at: comment.posted_at,
        payload: comment,
        capability_stable_id: stable_id,
        level_ordinal: comment.level_ordinal,
        cycle_id: nil,
        capability_name: capability_name_for(stable_id),
        category_id: category_id_for(stable_id)
      )
    end
  end

  # Evidence-link comment summaries name whose feedback is under
  # discussion ("commented on Priya's feedback · …"). One batched lookup
  # stashed on the comment rows' transient attribute.
  def hydrate_evidence_author_names(comments)
    evidence_ids = comments.filter_map(&:evidence_id).uniq
    return if evidence_ids.empty?

    names = EvidenceItem.where(id: evidence_ids).includes(:author)
      .index_by(&:id).transform_values { |item| item.author&.name }
    comments.each do |comment|
      comment.evidence_author_name = names[comment.evidence_id] if comment.evidence_id
    end
  end

  # Home alignment milestones come from the progress row; a conversation
  # against any other role from its {AssessmentCycleRoleAlignment} row, and
  # names the role — the other party learns of it here (ADR-22). Re-opens
  # come from the stream, which is the only record that one happened.
  def alignment_entries
    home_alignment_entries + lens_alignment_entries
  end

  def home_alignment_entries
    AssessmentCycleProgress
      .joins("INNER JOIN assessment_cycles ac ON ac.cycle_id = " \
             "assessment_cycle_progress.cycle_id")
      .where(person_id: @assignment.person_id)
      .where("ac.framework_id = ?", @assignment.framework_id)
      .flat_map do |progress|
        out = []
        if progress.alignment_started_at
          out << Entry.new(
            id: "alignment_started:#{progress.id}",
            kind: "alignment_started",
            occurred_at: progress.alignment_started_at,
            payload: { cycle_id: progress.cycle_id,
                       started_by_id: progress.alignment_started_by_id }.with_indifferent_access,
            cycle_id: progress.cycle_id
          )
        end
        if progress.aligned_at
          out << Entry.new(
            id: "alignment_completed:#{progress.id}",
            kind: "alignment_completed",
            occurred_at: progress.aligned_at,
            payload: { cycle_id: progress.cycle_id,
                       completed_by_id: progress.aligned_by_id }.with_indifferent_access,
            cycle_id: progress.cycle_id
          )
        end
        out
      end
  end

  def lens_alignment_entries
    lens_alignment_rows.flat_map do |row|
      role = { role_label: role_label(row.role_id, row.level_ordinal),
               lens: { as_role: row.role_id, as_level: row.level_ordinal } }
      out = [
        Entry.new(
          id: "alignment_started:#{row.id}",
          kind: "alignment_started",
          occurred_at: row.alignment_started_at,
          payload: { cycle_id: row.cycle_id, started_by_id: row.alignment_started_by_id, **role }
            .with_indifferent_access,
          cycle_id: row.cycle_id
        )
      ]
      if row.aligned_at
        out << Entry.new(
          id: "alignment_completed:#{row.id}",
          kind: "alignment_completed",
          occurred_at: row.aligned_at,
          payload: { cycle_id: row.cycle_id, completed_by_id: row.aligned_by_id, **role }.with_indifferent_access,
          cycle_id: row.cycle_id
        )
      end
      out
    end
  end

  # One entry per `AlignmentReopened` event on this person's stream.
  # Sourced from the stream (not the progress row) because a re-open
  # clears the completion timestamps the progress-derived alignment
  # entries read — only the immutable event records that it happened.
  # An alignment milestone, so visible to both parties like
  # started/completed. A re-open against another role names it.
  def reopen_entries
    stream_events.filter_map do |event|
      next unless event.is_a?(PersonDevelopment::Events::AlignmentReopened)

      data = event.data.with_indifferent_access
      payload = { cycle_id: data[:cycle_id], reopened_by_id: data[:reopened_by_id] }
      row = lens_alignment_rows.find { |r| r.cycle_id == data[:cycle_id] && r.role_id == data[:role_id] }
      if row
        payload.merge!(role_label: role_label(row.role_id, row.level_ordinal),
                       lens: { as_role: row.role_id, as_level: row.level_ordinal })
      end
      Entry.new(
        id: "alignment_reopened:#{event.event_id}",
        kind: "alignment_reopened",
        occurred_at: event_timestamp(event),
        payload: payload.with_indifferent_access,
        cycle_id: data[:cycle_id]
      )
    end
  end

  # This person's alignments against roles other than their home role.
  def lens_alignment_rows
    @lens_alignment_rows ||= AssessmentCycleRoleAlignment.lens
      .where(person_id: @assignment.person_id, framework_id: @assignment.framework_id).to_a
  end

  # "Product Manager · PM3"
  #
  # @return [String, nil]
  def role_label(role_id, level_ordinal)
    @alignment_roles ||= FrameworkState::Role.where(role_id: lens_alignment_rows.map(&:role_id).uniq)
      .index_by(&:role_id)
    role = @alignment_roles[role_id]
    role && "#{role.name} · #{role.code}#{level_ordinal}"
  end

  # The open cycle's home role scope — the record the feed's entries are
  # read against. A rating outside it renders only under a lens.
  #
  # @return [Assessments::RoleScope, nil]
  def home_scope
    return @home_scope if defined?(@home_scope)

    role_id = open_cycle_id && Assessments::RoleScope.home_role_ids(
      cycle_id: open_cycle_id, framework_id: @assignment.framework_id, person_ids: [ @assignment.person_id ]
    )[@assignment.person_id]
    role_id ||= @assignment.role_id
    @home_scope = Assessments::RoleScope.for(role_id: role_id, framework_id: @assignment.framework_id)
  end

  def open_cycle_id
    return @open_cycle_id if defined?(@open_cycle_id)

    @open_cycle_id = @assignment.current_open_cycle&.cycle_id
  end

  # Expands every `FrameworkVersionMigrated` event on this person's
  # stream into per-capability entries (anchored to each survivor) plus
  # at most one orphan envelope per event listing the archived/split
  # capabilities that have no survivor. Counts are baked into the event
  # payload at emit time so no extra joins are needed here.
  def migration_entries
    stream_events.flat_map do |event|
      next [] unless event.is_a?(PersonDevelopment::Events::FrameworkVersionMigrated)

      data = event.data.with_indifferent_access
      occurred_at = event_timestamp(event)
      mappings = Array(data[:mappings])

      per_cap = mappings.filter_map do |mapping|
        m = mapping.with_indifferent_access
        next if m[:to_stable_id].nil?
        next unless %w[same evolved].include?(m[:mapping_type])

        to_stable_id = m[:to_stable_id]
        Entry.new(
          id: "capability_migrated:#{event.event_id}:#{m[:from_stable_id]}",
          kind: CAPABILITY_MIGRATED_KIND,
          occurred_at: occurred_at,
          payload: m.merge(old_version: data[:old_version], new_version: data[:new_version]),
          capability_stable_id: to_stable_id,
          level_ordinal: nil,
          cycle_id: nil,
          capability_name: capability_name_for(to_stable_id),
          category_id: category_id_for(to_stable_id)
        )
      end

      orphaned = mappings.select do |m|
        kind = m.with_indifferent_access[:mapping_type]
        %w[archived split].include?(kind)
      end

      envelope = if orphaned.any?
        [
          Entry.new(
            id: "capabilities_orphaned:#{event.event_id}",
            kind: CAPABILITIES_ORPHANED_KIND,
            occurred_at: occurred_at,
            payload: { old_version: data[:old_version],
                       new_version: data[:new_version],
                       orphaned: orphaned }.with_indifferent_access,
            capability_stable_id: nil,
            level_ordinal: nil,
            cycle_id: nil,
            capability_name: nil,
            category_id: nil
          )
        ]
      else
        []
      end

      per_cap + envelope
    end
  end

  # Reads the three assessment-authority events from the stream and emits one
  # framework-scoped entry each. Names for the actor, the delegate, and (for
  # reporting-manager changes) the new manager are merged into the payload.
  def authority_entries
    stream_events.filter_map do |event|
      kind = AUTHORITY_KINDS[event.class]
      next unless kind
      next if hide_authority_entry?(kind)

      data = event.data.with_indifferent_access
      actor_id = data[ACTOR_ID_KEYS[kind]] if ACTOR_ID_KEYS.key?(kind)
      data = data.merge(actor_name: actor_names[actor_id]) if actor_id
      # A rating made through a lens names the role it was read through —
      # "while exploring PM3" (ADR-22). Provenance only; absent on every
      # rating made on the home role.
      lens_code = lens_code_for(data[:via_role_id], data[:level_ordinal])
      data = data.merge(via_role_code: lens_code) if lens_code
      data = data.merge(delegate_name: actor_names[data[:delegate_person_id]]) if data[:delegate_person_id]
      data = data.merge(manager_name: actor_names[data[:manager_id]]) if data[:manager_id]

      Entry.new(
        id: event.event_id,
        kind: kind,
        occurred_at: event_timestamp(event),
        payload: data,
        capability_stable_id: nil,
        level_ordinal: nil,
        cycle_id: nil,
        capability_name: nil,
        category_id: nil
      )
    end
  end

  # One entry per declared-exploration event on the stream (ADR-22). A close
  # carries no target of its own, so it names the role its start named.
  # Clicking either reads the page through that role and level.
  def exploration_entries
    return [] unless @viewer_sees_all

    events = stream_events.select { |event| EXPLORATION_KINDS.key?(event.class) }
    return [] if events.empty?

    targets = events.grep(PersonDevelopment::Events::ExplorationStarted).to_h do |event|
      data = event.data.with_indifferent_access
      [ data[:exploration_id], [ data[:target_role_id], data[:target_level_ordinal] ] ]
    end
    roles = FrameworkState::Role.where(role_id: targets.values.map(&:first).uniq).index_by(&:role_id)
    names = Person.where(id: events.map { |e| e.data[:started_by_id] || e.data[:closed_by_id] }.compact.uniq)
      .pluck(:id, :name).to_h

    events.map do |event|
      data = event.data.with_indifferent_access
      role_id, ordinal = targets[data[:exploration_id]]
      role = roles[role_id]
      actor_id = data[:started_by_id] || data[:closed_by_id]
      payload = data.merge(actor_name: names[actor_id], by_assessee: actor_id == @assignment.person_id)
      payload[:role_label] = "#{role.name} · #{role.code}#{ordinal}" if role
      payload[:lens] = { as_role: role_id, as_level: ordinal } if role
      Entry.new(id: event.event_id, kind: EXPLORATION_KINDS[event.class], occurred_at: event_timestamp(event),
                payload: payload)
    end
  end

  # Calibration revisit requests, cell-anchored so per-cap focus surfaces
  # them beside the rating they concern. Same visibility gate as manager
  # ratings (they ARE about the manager rating). Names for the facilitator
  # and the asked rater are resolved here so the view stays a dumb renderer.
  def revisit_entries
    return [] unless @viewer_sees_all

    events = stream_events.select { |e| e.is_a?(PersonDevelopment::Events::RatingRevisitRequested) }
    # Key-defensive like the other actor lookups — read-back payload keys
    # can be strings depending on the mapper.
    ids = events.flat_map do |e|
      [ e.data[:requested_by_id] || e.data["requested_by_id"],
        e.data[:rater_id] || e.data["rater_id"] ]
    end.compact.uniq
    names = ids.empty? ? {} : Person.where(id: ids).pluck(:id, :name).to_h
    session_ids = events.filter_map { |e| e.data[:calibration_session_id] || e.data["calibration_session_id"] }
    session_cycles = session_ids.empty? ? {} : CalibrationSession.where(id: session_ids.uniq).pluck(:id, :cycle_id).to_h

    events.filter_map do |event|
      data = event.data.with_indifferent_access
      stable_id = data[:capability_stable_id]
      next if hide_revisit?(data, session_cycles[data[:calibration_session_id]])

      Entry.new(
        id: event.event_id,
        kind: REVISIT_KIND,
        occurred_at: event_timestamp(event),
        payload: data.merge(
          requested_by_name: names[data[:requested_by_id]],
          rater_name: names[data[:rater_id]],
          capability_name: capability_name_for(stable_id)
        ),
        capability_stable_id: stable_id,
        level_ordinal: data[:level_ordinal],
        cycle_id: nil,
        capability_name: capability_name_for(stable_id),
        category_id: category_id_for(stable_id)
      )
    end
  end

  # The manager-rating gate, for a revisit request: per cell when it came
  # from a session on the open cycle and the viewer is the assessee, the
  # page-level rule otherwise.
  def hide_revisit?(data, cycle_id)
    if @disclosure && cycle_id.present? && cycle_id == open_cycle_id
      return !@disclosure.include?(data[:capability_stable_id], data[:level_ordinal])
    end

    @context == :self && !@alignment_started
  end

  def hide_authority_entry?(kind)
    return false unless DELEGATION_KINDS.include?(kind)

    # Delegation grant/revoke follow the manager-rating privacy gate.
    return true unless @viewer_sees_all
    return true if @context == :self && !@alignment_started

    false
  end

  def hide_manager_rating?(kind, data)
    return false unless MANAGER_KINDS.include?(kind)
    # Peers can never see manager-source ratings.
    return true unless @viewer_sees_all
    # The assessee, in the open cycle: only on a cell a started alignment
    # reads (ADR-22).
    if @disclosure && data[:cycle_id] == open_cycle_id
      return !@disclosure.include?(data[:capability_stable_id], data[:level_ordinal])
    end
    # Assessee in :self context: only after alignment has started.
    return true if @context == :self && !@alignment_started

    false
  end

  def event_timestamp(event)
    event.metadata[:timestamp] || (event.respond_to?(:timestamp) ? event.timestamp : nil)
  end
end
