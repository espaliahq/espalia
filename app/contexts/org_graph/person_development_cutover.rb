# frozen_string_literal: true

# Moves one tenant's Person Development assignments, moves, offboarding and
# reporting managers from the HRIS sync to {OrgGraph::PersonDevelopmentFeed}.
# It is one-way: the sync no longer assigns anyone, so the way back is a
# revert of the code that removed that.
#
# A run reconciles every HRIS-held person without issuing anything and
# reports what the feed would change. The old sync never cleared a lost
# manager, so manager clears are expected. So are the withdrawals and
# unassignments of someone whose Org Graph stream says they left, which the
# apply makes through the feed. Anything else means the Org Graph and Person
# Development disagree, and the cut-over refuses. Applying needs the
# confirmation the dry run printed, a digest of the expected changes' person
# ids, so nobody clears a manager or offboards someone they have not seen listed.
# Asked to accept the feed, it also digests the framework, role, level and
# manager ids each assignment, move and manager record would write, so a
# mapping edited after the dry run refuses the apply.
#
# Person Development can drift from the HRIS between the last sync and the
# cut-over: a mapping edited, a title newly mapped, a reporting manager never
# recorded. Asked to accept the feed, a run also lists, confirms and makes the
# assignments, moves and manager records the feed would. It never accepts an
# offboarding for someone who has not left, nor anyone it could not read.
#
# People Espalia holds are not listed and the apply issues nothing for them.
# Once the tenant is fed, the rest of the same sync feeds people as any later
# sync does, and the sweep after it brings their reporting managers into line.
#
# @example
#   cutover = OrgGraph::PersonDevelopmentCutover.new(tenant)
#   report = cutover.run(apply: false)
#   cutover.run(apply: true, confirmation: report.confirmation)
#   report = cutover.run(apply: false, accept_feed: true)
#   cutover.run(apply: true, confirmation: report.confirmation, accept_feed: true)
class OrgGraph::PersonDevelopmentCutover
  # The changes a clean cut-over may carry.
  EXPECTED = %i[leaver_withdraw leaver_unassign clear_manager].freeze

  # The feed's changes a run asked to accept the feed may also carry.
  ACCEPTABLE = %i[assign change_role change_level record_manager].freeze

  # A leaver's offboarding, under its own kind, so no one else's passes.
  LEAVING = { withdraw: :leaver_withdraw, unassign: :leaver_unassign }.freeze

  ORDER = (LEAVING.values + OrgGraph::PersonDevelopmentFeed::KINDS).freeze

  # The tenant's Person Development is already fed from the Org Graph.
  class AlreadyFed < ArgumentError
    include ErrorReportLog::Refusal

    REFUSAL = "Tenant is already fed from the Org Graph"

    def initialize(msg = REFUSAL) = super
  end

  # The feed reads the people columns the people cut-over moves to the Org Graph.
  class PeopleNotCutOver < ArgumentError
    include ErrorReportLog::Refusal

    REFUSAL = "Cut the tenant's people over to the Org Graph first"

    def initialize(msg = REFUSAL) = super
  end

  # An apply found a change the dry run it was confirmed against did not list. Its message names the people.
  class ChangedSinceDryRun < RuntimeError
    include ErrorReportLog::Refusal

    REFUSAL = "Someone changed since the dry run; run it again"
  end

  # What a run found and did. Ids only, never names or emails.
  #
  # @!attribute changes [Hash{Symbol => Array<String>}] change kind to the person ids it would touch
  # @!attribute failed [Hash{String => String}] person id to the class of the error that stopped it
  # @!attribute refusal [String, nil] why the cut-over was not applied, when it was asked to be
  # @!attribute applied [Boolean] whether the tenant is now fed
  # @!attribute accept_feed [Boolean] whether the run was asked to accept the feed's changes
  # @!attribute targets [Hash{String => Array}] person id to each {ACCEPTABLE} change and the ids it would write
  Report = Data.define(:changes, :failed, :refusal, :applied, :accept_feed, :targets) do
    def initialize(accept_feed: false, targets: {}, **) = super

    # @return [Array<Symbol>] the change kinds this run may carry
    def allowed = accept_feed ? EXPECTED + ACCEPTABLE : EXPECTED

    # @return [Array<Symbol>] the change kinds this run must not carry
    def unexpected = changes.keys - allowed

    # @return [Array<String>] the person ids the allowed changes touch
    def confirmed_ids = changes.slice(*allowed).values.flatten.uniq.sort

    # A confirmation from a run that did not accept the feed never matches one
    # that did, so the dry run and the apply must both ask for it.
    #
    # @return [String] a short digest of the allowed changes' person ids, by
    #   kind, and when accepting the feed, of the ids each change would write
    def confirmation
      digest = allowed.map { |kind| "#{kind}:#{changes.fetch(kind, []).sort.join(',')}" }.join(";")
      Digest::SHA256.hexdigest(accept_feed ? "accept_feed;#{digest};#{written}" : digest)[0, 12]
    end

    private

    def written
      targets.sort.flat_map do |person_id, planned|
        planned.map { |kind, ids| "#{person_id}:#{kind}:#{ids.sort.map { |key, id| "#{key}=#{id}" }.join(',')}" }
      end.join(";")
    end
  end

  # @param tenant [Tenant]
  # @param correlation_id [String, nil] the run the events belong to, such as a first sync's
  def initialize(tenant, correlation_id: nil)
    @tenant = tenant
    @correlation_id = correlation_id
  end

  # @param apply [Boolean] feed the tenant when the dry run is clean
  # @param confirmation [String, nil] the {Report#confirmation} the operator saw
  #   printed; none is needed when there are no expected changes
  # @param accept_feed [Boolean] also list, confirm and make the {ACCEPTABLE} changes
  # @return [Report]
  # @raise [AlreadyFed] if the tenant is already fed
  # @raise [PeopleNotCutOver] if its people are not cut over
  # @raise [OrgGraph::PeopleCutover::SyncRunning] while a sync runs for the tenant
  # @raise [ChangedSinceDryRun] when an apply finds a change the dry run did not
  # @raise [ProjectionVersion::Rebuilding] while a projection the feed plans from rebuilds
  def run(apply:, confirmation: nil, accept_feed: false)
    unless_rebuilding { run_unguarded(apply:, confirmation:, accept_feed:) }
  end

  # Reconciles one person as the dry run does, issuing nothing and rolling back, so a console can show the error
  # the report names only by class. A dry-run reconcile issues no command, so nothing reaches a job, a broadcast
  # or another connection.
  #
  # @param person_id [String] an id the report listed under could not be read
  # @return [Exception, nil] the error that stopped them, or nil when they read cleanly
  # @raise [ProjectionVersion::Rebuilding] while a projection the feed plans from rebuilds
  def failure_for(person_id)
    failure = nil
    ActiveRecord::Base.transaction do
      unless_rebuilding do
        ActsAsTenant.with_tenant(@tenant) do
          kinds_for(OrgGraph::PersonDevelopmentFeed.new(@tenant, apply: false), person_id)
        rescue => e
          failure = e
        end
      end
      raise ActiveRecord::Rollback
    end
    failure
  end

  private

  def unless_rebuilding(&)
    ProjectionVersion.unless_rebuilding(*OrgGraph::PersonDevelopmentFeed::PLANNED_FROM, &)
  rescue ProjectionVersion::Rebuilding
    raise ProjectionVersion::Rebuilding, "A projection the feed reads is being rebuilt; run this again once the rebuild ends"
  end

  def run_unguarded(apply:, confirmation:, accept_feed:)
    refuse_unless_ready(@tenant.reload)
    report = nil
    ActiveRecord::Base.transaction do
      raise OrgGraph::PeopleCutover::SyncRunning unless exclusive_lock

      # An apply holds it, as the people cut-over does, until it commits. A
      # dry run writes nothing, and the apply previews again under it.
      ActsAsTenant.with_tenant(@tenant) { OrgGraph::Repository.new.lock_structure } if apply
      @tenant.lock!("FOR NO KEY UPDATE")
      refuse_unless_ready(@tenant)

      ActsAsTenant.with_tenant(@tenant) do
        changes, failed, targets = preview
        report = Report.new(changes:, failed:, refusal: nil, applied: false, accept_feed:, targets:)
        if apply
          refusal = refusal_for(report, confirmation)
          report = refusal ? report.with(refusal:) : feed!(report)
        end
      end
    end
    @tenant.reload
    report
  end

  def refuse_unless_ready(tenant)
    raise AlreadyFed if tenant.person_development_fed?
    raise PeopleNotCutOver unless tenant.org_graph_people_projected?
  end

  def preview
    targets = {}
    feed = OrgGraph::PersonDevelopmentFeed.new(@tenant, apply: false, planned: targets)
    changes = Hash.new { |all, kind| all[kind] = [] }
    failed = {}
    Person.hris_managed.ids.sort.each do |person_id|
      kinds_for(feed, person_id).uniq.each { changes[it] << person_id }
    rescue => e
      targets.delete(person_id)
      failed[person_id] = e.class.name
    end
    [ changes.sort_by { |kind, _| ORDER.index(kind) }.to_h, failed, targets ]
  end

  def kinds_for(feed, person_id)
    ActiveRecord::Base.transaction(requires_new: true) { as_left(person_id, feed.reconcile(person_id)) }
  end

  def as_left(person_id, kinds)
    return kinds unless kinds.intersect?(LEAVING.keys) && OrgGraph::Repository.new.load_person(person_id).left?

    kinds.map { LEAVING.fetch(it, it) }
  end

  def refusal_for(report, confirmation)
    return "#{report.failed.size} people could not be read" if report.failed.any?
    return disagreement(report) if report.unexpected.any?
    return nil if confirmation.nil? && report.confirmed_ids.empty?
    return "the expected changes are not the ones confirmed (#{report.confirmation}, not #{confirmation || 'none'}); dry-run it again" unless confirmation == report.confirmation

    nil
  end

  def disagreement(report)
    refusal = "the Org Graph disagrees with Person Development: #{report.unexpected.join(', ')}"
    return refusal if report.accept_feed || !report.unexpected.all? { ACCEPTABLE.include?(it) }

    "#{refusal}. ACCEPT_FEED=1, on both the dry run and the apply, lists these too and makes them through the feed"
  end

  # No person's stream lock is taken: no Org Graph write can change a
  # confirmed person's employment while this transaction holds the cut-over
  # lock. Only the HRIS may move a status the HRIS supplies
  # (CommandHandler#ensure_provides!), and the sync writes it inside
  # PeopleCutover.hold_off, which that lock excludes.
  #
  # The apply reads again under READ COMMITTED, so it also compares the ids it
  # wrote with the ones confirmed, and rolls back on any difference.
  def feed!(report)
    @tenant.update!(person_development_fed_at: Time.current)
    written = {}
    feed = OrgGraph::PersonDevelopmentFeed.new(@tenant, planned: written)
    AuditMetadata.with(acting_via: :system, correlation_id: @correlation_id || SecureRandom.uuid_v7) do
      AuditMetadata.wrap_event_store do
        report.confirmed_ids.each do |person_id|
          unexpected = as_left(person_id, feed.reconcile(person_id)) - report.allowed
          raise ChangedSinceDryRun, "#{person_id} changed since the dry run (#{unexpected.join(', ')}); run it again" if unexpected.any?
        end
      end
    end
    moved = (written.keys | report.targets.keys).reject { written[it] == report.targets[it] }
    raise ChangedSinceDryRun, "#{moved.sort.join(', ')} changed since the dry run; run it again" if moved.any?

    report.with(applied: true)
  end

  def exclusive_lock
    sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_try_advisory_xact_lock(?)", OrgGraph::PeopleCutover.lock_key(@tenant) ])
    ActiveRecord::Base.connection.select_value(sql)
  end
end
