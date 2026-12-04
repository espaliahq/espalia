# frozen_string_literal: true

# What the Org Graph feed would do to each HRIS-managed person, and the same
# answer grouped by job title.
#
# The ONE resolution of HRIS title → framework role and level: the Org Graph
# feed places people by it ({OrgGraph::PersonDevelopmentFeed}), and the
# integrations page, the MCP read tool and a mapping edit's preview
# read the same rows — so what they describe is what the feed does.
#
# @example
#   resolution = Integrations::HrisTitleResolution.new(tenant)
#   resolution.rows                  # => [Integrations::HrisPersonRow, ...]
#   resolution.titles.select(&:unmapped?)
class Integrations::HrisTitleResolution
  # One job title held by active HRIS people.
  Title = Data.define(:title, :mapping, :rows) do
    # @return [Boolean]
    def unmapped? = mapping.nil?

    # @return [Integer]
    def people_count = rows.size

    # @return [Array<Integer>] the distinct levels its holders are at
    def hris_levels = rows.filter_map(&:level_ordinal).uniq.sort

    # Holders whose assignment the next sync would change, or who keep one
    # an earlier title gave them because this title resolves to nothing.
    #
    # @return [Array<Integrations::HrisPersonRow>]
    def attention_rows = rows.select { |row| row.changes_on_sync? || row.stale_assignment? }
  end

  # What one title and level resolve to.
  Target = Data.define(:title, :mapping, :role, :level, :ordinal) do
    # @return [Symbol] why it resolves to nothing, or :resolved
    def status
      return Integrations::HrisPersonRow::STATUS_NO_TITLE if title.blank?
      return Integrations::HrisPersonRow::STATUS_UNMAPPED if mapping.nil?
      return Integrations::HrisPersonRow::STATUS_MISSING_ROLE if role.nil?
      return Integrations::HrisPersonRow::STATUS_MISSING_ORDINAL if ordinal.nil?
      return Integrations::HrisPersonRow::STATUS_MISSING_LEVEL if level.nil?

      :resolved
    end
  end

  # @param tenant [Tenant]
  def initialize(tenant)
    @tenant = tenant
  end

  # @param people [Enumerable<Person>, nil] defaults to every HRIS-managed person
  # @return [Array<Integrations::HrisPersonRow>]
  # @raise [ProjectionVersion::Rebuilding] while the people's levels are being rebuilt
  def rows(people = nil)
    people = (people || default_people).to_a
    return [] if people.empty?

    levels = OrgGraph::PersonLevels.new(people, tenant: @tenant)
    raise ProjectionVersion::Rebuilding if levels.rebuilding?

    assignments = PersonFrameworkAssignment.where(person_id: people.map(&:id), framework_id: framework&.framework_id)
      .includes(:role, :level).index_by(&:person_id)

    people.map do |person|
      target = target(person.job_title, levels[person.id])
      Integrations::HrisPersonRow.new(
        person: person, level_ordinal: levels[person.id],
        mapping: target.mapping, role: target.role, level: target.level, assignment: assignments[person.id]
      )
    end
  end

  # The role and level a title and level resolve to, through the
  # tenant's mapping. The rows and the Org Graph feed both resolve here.
  #
  # @param title [String, nil]
  # @param level_ordinal [Integer, nil] the person's level, used when the mapping fixes none
  # @param planned_ordinal [Integer, nil] a level a plan sets, which wins over the mapping's
  # @return [Target]
  def target(title, level_ordinal, planned_ordinal: nil)
    mapping = title.present? ? title_lookup[HrisRoleMapping.normalize_title(title)] : nil
    role = mapping && roles_by_code[mapping.framework_role_code]
    ordinal = mapping && (planned_ordinal || mapping.level_ordinal || level_ordinal)
    level = role && ordinal && levels_by_role_and_ordinal[[ role.role_id, ordinal ]]
    Target.new(title:, mapping:, role:, level:, ordinal:)
  end

  # Distinct titles held by active HRIS people, unmapped first, then by title.
  #
  # @return [Array<Title>]
  def titles
    @titles ||= group_titles(rows(active_people.order(:name)))
  end

  # {#titles}, grouped from rows already resolved, so a page that shows both
  # reads everyone's levels once.
  #
  # @param resolved [Array<Integrations::HrisPersonRow>] the rows {#rows} returned
  # @return [Array<Title>]
  def titles_among(resolved)
    active = active_people.where(id: resolved.map { it.person.id }).pluck(:id).to_set
    group_titles(resolved.select { active.include?(it.person.id) })
  end

  # What active HRIS people's titles fail to resolve to, as the sync once
  # tallied it: titles, role codes and ordinals, never a person.
  #
  # @return [Hash{Symbol => Set}] :unmapped_titles, :missing_roles, :missing_levels and :missing_ordinals
  def skipped_assignments
    skipped = { unmapped_titles: Set.new, missing_roles: Set.new, missing_levels: Set.new, missing_ordinals: Set.new }
    return skipped if @tenant.hris_config.role_mappings.blank? || framework.nil?

    rows(active_people).each do |row|
      title = row.person.job_title
      case row.status
      when Integrations::HrisPersonRow::STATUS_UNMAPPED then skipped[:unmapped_titles] << title
      when Integrations::HrisPersonRow::STATUS_MISSING_ROLE then skipped[:missing_roles] << row.mapping.framework_role_code
      when Integrations::HrisPersonRow::STATUS_MISSING_ORDINAL then skipped[:missing_ordinals] << { title:, code: row.mapping.framework_role_code }
      when Integrations::HrisPersonRow::STATUS_MISSING_LEVEL then skipped[:missing_levels] << { code: row.mapping.framework_role_code, ordinal: row.resolved_ordinal }
      end
    end
    skipped
  end

  # The active HRIS people holding one title, resolved — without resolving
  # everyone else.
  #
  # @param title [String]
  # @return [Title, nil]
  def title(title)
    normalized = HrisRoleMapping.normalize_title(title)
    return nil if normalized.empty?

    # ILIKE narrows in SQL; the exact comparison stays in Ruby so it is the
    # same `normalize_title` the sync matches with.
    candidates = active_people.where("job_title ILIKE ?", "%#{Person.sanitize_sql_like(normalized)}%")
      .select { |person| HrisRoleMapping.normalize_title(person.job_title) == normalized }
    group_titles(rows(candidates)).first
  end

  # The framework role a mapping's code resolves to — the same lookup the
  # sync uses, so a mapping validated here is one the sync can apply.
  #
  # @param code [String]
  # @return [FrameworkState::Role, nil]
  def role_for(code)
    roles_by_code[code]
  end

  # The framework the sync assigns people into.
  #
  # @return [FrameworkState::Framework, nil]
  def framework
    return @framework if defined?(@framework)

    @framework = FrameworkState::Framework.first
  end

  # The framework's roles, for choosing a mapping target.
  #
  # @return [Array<FrameworkState::Role>]
  def roles
    roles_by_code.values.sort_by(&:name)
  end

  # @return [Hash{String => Array<Integer>}] role code → the level ordinals it has
  def level_ordinals_by_role_code
    ordinals_by_role_id = levels_by_role_and_ordinal.keys.group_by(&:first)
      .transform_values { |keys| keys.map(&:last).sort }
    roles_by_code.transform_values { |role| ordinals_by_role_id.fetch(role.role_id, []) }
  end

  private

  def active_people
    Person.hris_managed.where(status: "active").where.not(job_title: [ nil, "" ])
  end

  def group_titles(rows)
    rows.group_by { |row| HrisRoleMapping.normalize_title(row.person.job_title) }
      .map { |_, group| Title.new(title: group.first.person.job_title.strip, mapping: group.first.mapping, rows: group) }
      .sort_by { |entry| [ entry.unmapped? ? 0 : 1, entry.title.downcase ] }
  end

  def default_people
    Person.hris_managed.includes(:manager).order(status: :asc, name: :asc)
  end

  def title_lookup
    @title_lookup ||= @tenant.hris_config.title_lookup
  end

  def roles_by_code
    @roles_by_code ||= FrameworkState::Role.all.index_by(&:code)
  end

  def levels_by_role_and_ordinal
    @levels_by_role_and_ordinal ||= FrameworkState::Level.all.index_by { |level| [ level.role_id, level.ordinal ] }
  end
end
