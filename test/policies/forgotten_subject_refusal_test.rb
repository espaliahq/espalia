# frozen_string_literal: true

require "test_helper"

class ForgottenSubjectRefusalTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @manager = create(:person, tenant: @tenant)
      @assessee = create(:person, tenant: @tenant, manager: @manager)
      @delegate = create(:person, tenant: @tenant)
      @admin = create(:person, tenant: @tenant)
      @author = create(:person, tenant: @tenant)

      framework_id = SecureRandom.uuid_v7
      @assignment = create(:person_framework_assignment, tenant: @tenant, person_id: @assessee.id, framework_id: framework_id)
      create(:manager_assessment_delegation, tenant: @tenant, person_id: @assessee.id, framework_id: framework_id,
        delegate_person_id: @delegate.id, granted_by_id: @manager.id, status: "active")
      @item = create(:evidence_item, tenant: @tenant, person_id: @assessee.id, framework_id: framework_id, author: @author)
      @comment = create(:person_development_comment, tenant: @tenant, person_id: @assessee.id, framework_id: framework_id)
    end

    @viewers = {
      manager: ctx_for(@manager),
      delegate: ctx_for(@delegate),
      admin: ctx_for(@admin, role: :admin)
    }
  end

  should "let the manager, a delegate and an admin read a live person's record" do
    @viewers.each do |viewer, ctx|
      reads(ctx).each { |read, allowed| assert allowed, "#{viewer} can't #{read} a live person's record" }
    end
  end

  should "close a forgotten person's record to the manager, a delegate and an admin" do
    forget!(@assessee)

    @viewers.each do |viewer, ctx|
      reads(ctx).each { |read, allowed| assert_not allowed, "#{viewer} can still #{read} a forgotten person's record" }
    end
  end

  should "still let the author withdraw their feedback about a forgotten person" do
    forget!(@assessee)

    assert EvidencePolicy.new(ctx_for(@author), @item).withdraw?
  end

  private

  def reads(ctx)
    {
      "see the assessment" => AssessmentPolicy.new(ctx, @assignment).show?,
      "list the evidence" => EvidencePolicy.new(ctx, @assignment).index?,
      "see an evidence item" => EvidencePolicy.new(ctx, @item).show?,
      "list the comments" => PersonDevelopmentCommentPolicy.new(ctx, @assignment).index?,
      "see a comment" => PersonDevelopmentCommentPolicy.new(ctx, @comment).show?,
      "comment" => PersonDevelopmentCommentPolicy.new(ctx, @assignment).create?
    }
  end

  def ctx_for(person, role: :member)
    ActsAsTenant.with_tenant(@tenant) do
      user = create(:user)
      tenant_user = create(:tenant_user, tenant: @tenant, user: user, person: person, role: role)
      AuthorizationContext.new(user: user, tenant_user: tenant_user, person: person)
    end
  end

  def forget!(person)
    person.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
  end
end
