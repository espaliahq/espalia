# frozen_string_literal: true

# Shared nudge for the per-framework {Live::FrameworkActivityChannel} stream —
# replaces the hidden sync-signal element that `context_pane_controller`
# observes to reload the context pane (feed or suggestion card), AND the
# header's "N pending" badge, which sits outside the pane's frame.
#
# One home for the signal markup: the element id and data attributes are a
# byte-level contract with the pane's MutationObserver, so the projections
# that broadcast (PublishedState for framework events, SuggestionThread for
# comment events) must emit identical markup or live reload silently dies
# for one family of events.
#
module Frameworks::Projections::BroadcastsFrameworkActivity
  private

  # @param tenant_id [String] from the event's metadata
  # @param framework_id [String, nil] no-op when nil (unresolvable target)
  def broadcast_framework_activity_signal(tenant_id, framework_id)
    return if Projections::Replayer.replay_mode?
    return unless framework_id

    Live::FrameworkActivityChannel.broadcast_replace(
      tenant_id, framework_id,
      target: "framework-activity-sync-signal",
      html: '<div id="framework-activity-sync-signal" class="hidden" ' \
            "data-context-pane-target=\"signal\" data-updated-at=\"#{Time.current.to_f}\"></div>"
    )
    broadcast_pending_count_badge(tenant_id, framework_id)
  rescue Live::Channel::UnnamedStream
    raise
  rescue => e
    # A broadcast failure must never break the projection's write path.
    Rails.logger.warn("[#{self.class.name}] Activity broadcast failed: #{e.class}")
  end

  # The `vN draft` pill and the Publish button sit outside every Turbo Frame,
  # and a draft opens or closes from many writes that answer only their own
  # frame — a binding edit, the levels editor, an approval, a publish job, any
  # MCP call — while every other viewer's explorer is stale too. So the
  # projection sends both slots whenever a draft opens or closes.
  #
  # Each message renders the framework as it stands at commit, not "opened"
  # or "cleared": messages from separate writes can arrive out of order, and
  # a stale clear landing after the next draft opened would otherwise blank
  # it. Sent only after commit, so a write that rolls back announces nothing.
  # Each slot rides the stream of the edit-mode audience whose page renders it:
  # the pill to editors, the button to publishers.
  #
  # @param tenant_id [String] from the event's metadata
  # @param framework_id [String, nil] no-op when nil
  def broadcast_draft_status(tenant_id, framework_id)
    return if Projections::Replayer.replay_mode?
    return unless framework_id
    return unless Live::FrameworkEditorsChannel.nameable?(tenant_id, framework_id)

    ActiveRecord.after_all_transactions_commit do
      ActsAsTenant.with_tenant(Tenant.find(tenant_id)) do
        framework = FrameworkState::Framework.find_by(framework_id: framework_id)
        next unless framework

        broadcast_draft_slot(Live::FrameworkEditorsChannel, framework, :badge,
                             Views::Frameworks::Explorer::DraftStatus::BADGE_ID)
        broadcast_draft_slot(Live::FrameworkPublishersChannel, framework, :publish,
                             Views::Frameworks::Explorer::DraftStatus::PUBLISH_ID,
                             publishing: FrameworkPublication.publishing?(framework))
      end
    rescue Live::Channel::UnnamedStream
      raise
    rescue => e
      Rails.logger.warn("[#{self.class.name}] Draft status broadcast failed: #{e.class}")
    end
  end

  def broadcast_draft_slot(channel, framework, slot, target, publishing: false)
    channel.broadcast_replace(
      framework.tenant_id, framework.framework_id,
      target: target,
      html: ApplicationController.render(
        Views::Frameworks::Explorer::DraftStatus.new(
          framework: framework, slot: slot, publishing: publishing
        ),
        layout: false
      )
    )
  end

  # The header badge lives OUTSIDE the context pane's Turbo Frame, so the pane's
  # reload could never update it — it kept its page-load value until a full
  # reload (a suggestion landed, the feed showed it, the badge still said 6).
  # Riding the same broadcast is what makes header and pane agree within one
  # broadcast rather than one page load.
  #
  # Counts pending *proposals* only: an open clarification is a discussion, not
  # a pending change, matching FrameworksController's page-load count.
  def broadcast_pending_count_badge(tenant_id, framework_id)
    count = FrameworkState::SuggestedEdit
      .where(framework_id: framework_id).pending.proposals.count

    Live::FrameworkActivityChannel.broadcast_replace(
      tenant_id, framework_id,
      target: Views::Frameworks::Explorer::PendingCountBadge::BADGE_ID,
      html: ApplicationController.render(
        Views::Frameworks::Explorer::PendingCountBadge.new(count: count), layout: false
      )
    )
  end
end
