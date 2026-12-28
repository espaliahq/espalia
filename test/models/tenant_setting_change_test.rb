# frozen_string_literal: true

require "test_helper"

class TenantSettingChangeTest < ActiveSupport::TestCase
  # Each setting on its own: one save gives every changed setting the same changed_at.
  def history(tenant)
    rows = ActsAsTenant.with_tenant(tenant) { tenant.setting_changes.order(:changed_at, :id).pluck(:setting, :value) }
    rows.group_by(&:first).transform_values { it.map(&:last) }
  end

  def tenant_in(zone)
    travel_to Time.utc(2026, 11, 1, 12)
    create(:tenant, time_zone: zone)
  end

  def change_zone(tenant, zone, at:)
    travel_to at, with_usec: true
    tenant.update!(time_zone: zone)
  end

  def learned(tenant, at)
    ActsAsTenant.with_tenant(tenant) do
      OrgFactPeriod.create!(subject_type: "person", subject_id: SecureRandom.uuid_v7, fact: "site", value: { country: "AU" },
                            effective_from: Date.new(2026, 1, 1), learned_at: at,
                            event_id: SecureRandom.uuid_v7, learned_by_event_id: SecureRandom.uuid_v7)
    end
  end

  def known_on(tenant, date) = ActsAsTenant.with_tenant(tenant) { OrgFactPeriod.known_on(date).ids }

  def smallest_group(tenant, size)
    config = tenant.comparison_config.dup
    config.min_group_size = size
    tenant.update!(comparison_config: config)
  end

  context "a tenant's save" do
    should "record both settings when the tenant is created" do
      tenant = create(:tenant, time_zone: "Australia/Sydney")

      assert_equal({ "time_zone" => %w[Australia/Sydney], "min_group_size" => %w[5] }, history(tenant))
    end

    should "record a change to either setting, and nothing for an unrelated save" do
      tenant = create(:tenant)

      tenant.update!(time_zone: "Europe/Paris")
      smallest_group(tenant, 7)
      tenant.update!(name: "Renamed")

      assert_equal({ "time_zone" => %w[UTC Europe/Paris], "min_group_size" => %w[5 7] }, history(tenant))
    end

    should "record nothing when the save rolls back, and end a day in the committed zone afterwards" do
      tenant = tenant_in("UTC")
      day = Date.new(2026, 11, 2)

      Tenant.transaction do
        tenant.update!(time_zone: "Europe/Paris")
        assert_equal Time.find_zone("Europe/Paris").local(2026, 11, 2).end_of_day, tenant.end_of_day_then(day)
        raise ActiveRecord::Rollback
      end

      assert_equal({ "time_zone" => %w[UTC], "min_group_size" => %w[5] }, history(tenant))
      assert_equal Time.utc(2026, 11, 2).end_of_day, tenant.end_of_day_then(day)
    end

    should "not bring back a rolled-back zone change on the tenant's next save" do
      tenant = tenant_in("UTC")

      Tenant.transaction do
        tenant.update!(time_zone: "Europe/Paris")
        raise ActiveRecord::Rollback
      end
      tenant.update!(name: "Renamed")

      assert_equal({ "time_zone" => %w[UTC], "min_group_size" => %w[5] }, history(tenant))
    end

    should "not bring back a rolled-back group size on the tenant's next save" do
      tenant = tenant_in("UTC")

      Tenant.transaction do
        smallest_group(tenant, 7)
        raise ActiveRecord::Rollback
      end
      tenant.update!(name: "Renamed")

      assert_equal({ "time_zone" => %w[UTC], "min_group_size" => %w[5] }, history(tenant))
    end

    should "date a change made after a rollback by its own save" do
      tenant = tenant_in("UTC")

      Tenant.transaction do
        tenant.update!(time_zone: "Europe/Paris")
        raise ActiveRecord::Rollback
      end
      change_zone(tenant, "Asia/Tokyo", at: Time.utc(2026, 11, 1, 13))

      rows = ActsAsTenant.with_tenant(tenant) { tenant.setting_changes.where(setting: "time_zone").order(:changed_at, :id).pluck(:value, :changed_at) }
      assert_equal [ [ "UTC", Time.utc(2026, 11, 1, 12) ], [ "Asia/Tokyo", Time.utc(2026, 11, 1, 13) ] ], rows
    end

    should "record each of two saves in one transaction once" do
      tenant = tenant_in("UTC")

      Tenant.transaction do
        tenant.update!(time_zone: "Europe/Paris")
        smallest_group(tenant, 7)
      end
      tenant.update!(name: "Renamed")

      assert_equal({ "time_zone" => %w[UTC Europe/Paris], "min_group_size" => %w[5 7] }, history(tenant))
    end

    should "keep the outer save's row when a nested save rolls back" do
      tenant = tenant_in("UTC")

      Tenant.transaction do
        tenant.update!(time_zone: "Europe/Paris")
        Tenant.transaction(requires_new: true) do
          smallest_group(tenant, 7)
          raise ActiveRecord::Rollback
        end
      end
      tenant.update!(name: "Renamed")

      assert_equal({ "time_zone" => %w[UTC Europe/Paris], "min_group_size" => %w[5] }, history(tenant))
    end

    should "file the row under the tenant saved, whatever tenant is current" do
      tenant = tenant_in("UTC")
      other = create(:tenant)

      ActsAsTenant.without_tenant { tenant.update!(time_zone: "Europe/Paris") }
      ActsAsTenant.with_tenant(other) { smallest_group(tenant, 7) }

      assert_equal({ "time_zone" => %w[UTC Europe/Paris], "min_group_size" => %w[5 7] }, history(tenant))
      assert_equal({ "time_zone" => %w[UTC], "min_group_size" => %w[5] }, history(other))
    end
  end

  should "stop its tenant being destroyed, rather than vanish with it" do
    tenant = create(:tenant)

    assert_raises(ActiveRecord::InvalidForeignKey) { tenant.destroy! }
    assert Tenant.exists?(tenant.id)
    assert_equal 2, TenantSettingChange.unscoped.where(tenant_id: tenant.id).count
  end

  should "keep a row unchanged once saved" do
    row = ActsAsTenant.with_tenant(tenant = create(:tenant)) { tenant.setting_changes.find_by!(setting: "time_zone") }

    assert_raises(ActiveRecord::ReadOnlyRecord) { row.update!(value: "Europe/Paris") }
    assert_raises(ActiveRecord::ReadOnlyRecord) { row.destroy! }
  end

  context "a size" do
    setup { @tenant = create(:tenant) }

    should "be refused unless it is a whole number, by the model and by the database" do
      ActsAsTenant.with_tenant(@tenant) do
        [ "", "five", "4.5" ].each do |value|
          assert_raises(ActiveRecord::RecordInvalid) { @tenant.setting_changes.create!(setting: "min_group_size", value:, changed_at: Time.current) }
        end
        assert_raises(ActiveRecord::StatementInvalid) do
          TenantSettingChange.insert_all!([ { id: SecureRandom.uuid_v7, tenant_id: @tenant.id, setting: "min_group_size", value: "five", changed_at: Time.current } ])
        end
      end
    end

    should "fail the tenant's save, and leave it unchanged, when no whole size reaches the record" do
      config = @tenant.comparison_config.dup
      config.min_group_size = nil
      @tenant.comparison_config = config

      assert_raises(ActiveRecord::RecordInvalid) { @tenant.save!(validate: false) }
      assert_equal 5, @tenant.reload.comparison_config.min_group_size
      assert_equal({ "time_zone" => %w[UTC], "min_group_size" => %w[5] }, history(@tenant))
    end
  end

  context "the zone a past day ends in" do
    setup do
      travel_to Time.utc(2026, 3, 1, 12)
      @tenant = create(:tenant, time_zone: "UTC")
      travel_to Time.utc(2026, 4, 1, 12)
      @tenant.update!(time_zone: "Australia/Sydney")
    end

    should "be the zone in force at the end of that day" do
      assert_equal Time.utc(2026, 3, 15).end_of_day, @tenant.end_of_day_then(Date.new(2026, 3, 15))
      assert_equal Time.find_zone("Australia/Sydney").local(2026, 4, 15).end_of_day, @tenant.end_of_day_then(Date.new(2026, 4, 15))
    end

    should "be the first recorded zone for a day before the tenant's first row" do
      assert_equal Time.utc(2025, 12, 31).end_of_day, @tenant.end_of_day_then(Date.new(2025, 12, 31))
    end

    should "name the day an instant fell on in the zone in force then" do
      assert_equal Date.new(2026, 3, 10), @tenant.day_then(Time.utc(2026, 3, 10, 20))
      assert_equal Date.new(2026, 4, 15), @tenant.day_then(Time.utc(2026, 4, 14, 14))
    end

    should "count a day's last instant in that day, and the next instant in the day after" do
      last = @tenant.end_of_day_then(Date.new(2026, 3, 15))

      assert_equal Date.new(2026, 3, 15), @tenant.day_then(last)
      assert_equal Date.new(2026, 3, 16), @tenant.day_then(last + 0.000001r)
    end

    should "see a change made since the tenant was read, once it reloads" do
      travel_to Time.utc(2026, 4, 1, 13)
      Tenant.find(@tenant.id).update!(time_zone: "Europe/Paris")

      assert_equal Time.find_zone("Europe/Paris").local(2026, 4, 15).end_of_day, @tenant.reload.end_of_day_then(Date.new(2026, 4, 15))
    end
  end

  context "a zone change made once a day is over" do
    should "leave that day's end where it was" do
      tenant = tenant_in("UTC")
      change_zone(tenant, "America/Los_Angeles", at: Time.utc(2026, 11, 18, 1))

      assert_equal Time.utc(2026, 11, 17).end_of_day, tenant.end_of_day_then(Date.new(2026, 11, 17))
    end

    should "leave a day alone that no change reached, however far the new zone runs behind" do
      tenant = tenant_in("Pacific/Kiritimati")
      change_zone(tenant, "America/Los_Angeles", at: Time.utc(2026, 11, 17, 20))

      assert_equal Time.find_zone("Pacific/Kiritimati").local(2026, 11, 17).end_of_day, tenant.end_of_day_then(Date.new(2026, 11, 17))
    end

    should "judge a second change by the zone the first one set" do
      tenant = tenant_in("UTC")
      change_zone(tenant, "Pacific/Kiritimati", at: Time.utc(2026, 11, 10, 12))
      change_zone(tenant, "America/Los_Angeles", at: Time.utc(2026, 11, 17, 12))

      assert_equal Time.find_zone("Pacific/Kiritimati").local(2026, 11, 17).end_of_day, tenant.end_of_day_then(Date.new(2026, 11, 17))
    end

    should "count a change made at the day's last instant, and not one made just after" do
      at_close = tenant_in("UTC")
      change_zone(at_close, "America/Los_Angeles", at: Time.utc(2026, 11, 17, 23, 59, 59.999999r))
      after_close = tenant_in("UTC")
      change_zone(after_close, "America/Los_Angeles", at: Time.utc(2026, 11, 18))

      assert_equal Time.find_zone("America/Los_Angeles").local(2026, 11, 17).end_of_day, at_close.end_of_day_then(Date.new(2026, 11, 17))
      assert_equal Time.utc(2026, 11, 17).end_of_day, after_close.end_of_day_then(Date.new(2026, 11, 17))
    end
  end

  context "a zone change made while a day is still open" do
    should "end that day no earlier than the change" do
      tenant = tenant_in("America/Los_Angeles")
      change_zone(tenant, "UTC", at: Time.utc(2026, 11, 18, 1))

      assert_equal Time.utc(2026, 11, 18, 1), tenant.end_of_day_then(Date.new(2026, 11, 17))
      ends = (Date.new(2026, 11, 15)..Date.new(2026, 11, 20)).map { tenant.end_of_day_then(it) }
      assert_equal ends.sort, ends
    end

    should "give that day a length, when the zone jumps ahead by a day" do
      tenant = tenant_in("Pacific/Pago_Pago")
      change_zone(tenant, "Pacific/Kiritimati", at: Time.utc(2026, 11, 11, 5))

      assert_operator tenant.end_of_day_then(Date.new(2026, 11, 9)), :<, tenant.end_of_day_then(Date.new(2026, 11, 10))
      assert_equal Time.utc(2026, 11, 11, 5), tenant.end_of_day_then(Date.new(2026, 11, 10))
    end

    should "hold what was learned before the change on that day, and nothing learned after" do
      tenant = tenant_in("America/Los_Angeles")
      change_zone(tenant, "UTC", at: Time.utc(2026, 11, 18, 1))
      before = learned(tenant, Time.utc(2026, 11, 18, 0, 59, 59))
      learned(tenant, Time.utc(2026, 11, 18, 1, 0, 1))

      assert_equal [ before.id ], known_on(tenant, Date.new(2026, 11, 17))
    end

    should "leave a day with no length, when the zone jumps past the whole of the next one" do
      tenant = tenant_in("Pacific/Pago_Pago")
      change_zone(tenant, "Pacific/Kiritimati", at: Time.utc(2026, 11, 11, 10, 30))

      assert_equal [ Time.utc(2026, 11, 11, 10, 30) ] * 2, [ 10, 11 ].map { tenant.end_of_day_then(Date.new(2026, 11, it)) }
    end
  end

  should "keep a day closed when a move backwards makes it today again, until the new zone's next day starts" do
    tenant = tenant_in("UTC")
    change_zone(tenant, "America/Los_Angeles", at: Time.utc(2026, 11, 18, 3))
    since_closing = learned(tenant, Time.utc(2026, 11, 18, 2))

    assert_equal Date.new(2026, 11, 17), tenant.today
    assert_not_includes known_on(tenant, tenant.today), since_closing.id

    travel_to Time.utc(2026, 11, 18, 7, 59, 59)
    assert_not_includes known_on(tenant, tenant.today), since_closing.id

    travel_to Time.utc(2026, 11, 18, 8)
    assert_equal Date.new(2026, 11, 18), tenant.today
    assert_includes known_on(tenant, tenant.today), since_closing.id
  end

  should "never end a day before the day ahead of it, when the zone moves by more than a day" do
    travel_to Time.utc(2026, 3, 1, 12)
    tenant = create(:tenant, time_zone: "Pacific/Pago_Pago")
    travel_to Time.utc(2026, 4, 11, 5)
    tenant.update!(time_zone: "Pacific/Kiritimati")

    ends = (Date.new(2026, 4, 9)..Date.new(2026, 4, 12)).map { tenant.end_of_day_then(it) }
    assert_equal ends.sort, ends
  end

  should "read today's zone for a tenant with no rows at all" do
    tenant = create(:tenant, time_zone: "Europe/Paris")
    TenantSettingChange.where(tenant_id: tenant.id).delete_all

    assert_equal Time.find_zone("Europe/Paris").local(2026, 3, 15).end_of_day, tenant.reload.end_of_day_then(Date.new(2026, 3, 15))
  end
end
