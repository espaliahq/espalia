# frozen_string_literal: true

# Base class for every Noticed notifier in the app.
#
# Responsibilities shared by all notifiers:
#   - bind the notifier to a {NotificationType} key (drives preference gating
#     and the settings UI) via `notifies :some_type`,
#   - expose a uniform presentation interface the in-app inbox renders from
#     (`inbox_title`, `inbox_body`, `inbox_url`), overridable per notifier.
#
# Delivery methods (Slack, email) are declared by subclasses or in a later
# phase; the in-app channel needs no `deliver_by` — the Noticed::Notification
# record is created by `deliver` and surfaced by NotificationInbox.
#
# @example
#   class EvidenceRequestNotifier < ApplicationNotifier
#     notifies :evidence_requested
#     notification_methods do
#       def inbox_title = "#{params[:requester_name]} asked you for evidence"
#     end
#   end
class ApplicationNotifier < Noticed::Event
  # How long an external channel waits for the recipient to read the in-app
  # notification before delivering, to avoid duplicate pings ("smart
  # notification"). Applied only when the recipient surfaces this type in-app.
  # Kept short (1 minute) so a conversational notification still lands over
  # Slack near-real-time when the recipient isn't in the app.
  ESCALATION_DELAY = 1.minute

  # Longest quoted free-text excerpt (a response body, a decline reason) a
  # notification body will carry — see `quoted_excerpt`.
  EXCERPT_LIMIT = 280

  # The NotificationType key this notifier delivers. Set via `notifies`.
  class_attribute :notification_type_key, instance_writer: false

  before_create { OrgGraph::Forgetting.without_forgotten_names(params) }

  # One transaction from the recipient check to Noticed's insert, so an
  # erasure in this tenant either finishes first or waits for the insert.
  def deliver(recipients = nil, **)
    self.class.transaction do
      super(OrgGraph::Forgetting.without_former_members(params[:tenant_id], recipients || evaluate_recipients), **)
        .tap(&:signal_bells)
    end
  end

  # Brings a saved notice up to date before its delivery job runs, in one
  # transaction. A reader still among the recipients keeps their inbox entry
  # and its read state: the entry's text changes with the params, its read
  # mark does not. A reader no longer among them loses theirs, and a new one
  # gets an unread one. The event keeps its id, so a job the queue already
  # holds for it still finds it.
  #
  # @param event [ApplicationNotifier]
  # @param params [Hash] the notice's params as they should now be
  # @param recipients [Array<User>]
  # @return [ApplicationNotifier] the event
  def self.refresh(event, params:, recipients:)
    transaction do
      params = OrgGraph::Forgetting.without_forgotten_names(params)
      recipients = OrgGraph::Forgetting.without_former_members(params[:tenant_id], recipients)
      keep = recipients.map(&:id)

      event.notifications.where.not(recipient_type: "User", recipient_id: keep).delete_all
      added = keep - event.notifications.where(recipient_type: "User").pluck(:recipient_id)
      event.notifications.insert_all!(added.map { { type: "#{event.class.name}::Notification", recipient_type: "User", recipient_id: it } }) if added.any?
      event.update!(params:, notifications_count: event.notifications.count)
      event.signal_bells
    end
    event
  end

  # Bind this notifier to a NotificationType.
  #
  # @param type_key [Symbol, String]
  def self.notifies(type_key)
    self.notification_type_key = type_key.to_sym
  end

  # External Slack DM, gated by the smart-escalation rules. Fires only when the
  # recipient enabled Slack for this type and (when they also get it in-app)
  # hasn't read the in-app copy within ESCALATION_DELAY. Notifiers must include
  # `tenant_id` in their params so the delivery method can resolve the
  # per-tenant workspace + recipient identity.
  deliver_by :slack, class: "SlackDeliveryMethod" do |config|
    config.wait = -> { external_wait }
    config.if = -> { escalate_external?(:slack) }
  end

  # Smart-escalation helpers shared by every external delivery method. They run
  # in the context of a Noticed::Notification (recipient + read state + event
  # available) and are evaluated at delivery time, so the read check reflects
  # the moment the delayed job runs.
  #
  # An external `deliver_by` wires them as:
  #   config.wait = -> { external_wait }
  #   config.if   = -> { escalate_external?(:slack) }
  notification_methods do
    # Whether to deliver this notification over an external channel now.
    #
    # - false unless the recipient enabled this type on that channel,
    # - true immediately when the recipient has the in-app channel disabled
    #   (no in-app copy to read, so no duplication to avoid),
    # - otherwise only when the in-app notification is still unread.
    #
    # @param channel [Symbol] :slack / :email
    # @return [Boolean]
    def escalate_external?(channel)
      key = event.class.notification_type_key
      return false unless recipient.respond_to?(:notifies_via?)
      return false unless recipient.notifies_via?(key, channel)
      return true unless recipient.notifies_via?(key, :in_app)

      unread?
    end

    # How long to wait before attempting external delivery: the escalation
    # delay when the recipient also gets this in-app (give them a chance to
    # read it first), otherwise no wait.
    #
    # @return [ActiveSupport::Duration, Integer]
    def external_wait
      key = event.class.notification_type_key
      if recipient.respond_to?(:notifies_via?) && recipient.notifies_via?(key, :in_app)
        ApplicationNotifier::ESCALATION_DELAY
      else
        0
      end
    end
  end

  # Presentation interface consumed by the in-app inbox. Methods run in the
  # context of a Noticed::Notification (params/record/recipient available);
  # subclasses override as needed.
  notification_methods do
    # @return [String] one-line headline for the inbox row + Slack/email subject
    def inbox_title
      params[:title].to_s
    end

    # @return [String, nil] supporting detail for the inbox row
    def inbox_body
      params[:body].presence
    end

    # @return [String] where the inbox row links to (the actionable surface)
    def inbox_url
      params[:url].presence || "/"
    end

    # @return [String] the Slack message's headline
    def slack_title = inbox_title

    # @return [String, nil] the Slack message's supporting detail
    def slack_body = inbox_body

    # @return [String, nil] where the Slack message's button links to; nil sends no button
    def slack_url = inbox_url

    private

    # Free text someone wrote (an evidence response, a decline reason), quoted
    # for a notification body and truncated so a long write-up doesn't flood
    # Slack or the inbox — the deep link carries the reader to the full text.
    #
    # @param text [String, nil]
    # @return [String, nil] nil when there is nothing to quote
    def quoted_excerpt(text)
      text = Prose.to_plain(text)
      return nil if text.blank?

      "“#{text.truncate(ApplicationNotifier::EXCERPT_LIMIT, omission: "…")}”"
    end

    # A context label plus an optional quoted excerpt, joined for an inbox
    # body — the shared shape of the answered / declined notifications.
    #
    # @param label [String, nil]
    # @param text [String, nil]
    # @return [String, nil]
    def labeled_excerpt(label, text)
      [ label.presence, quoted_excerpt(text) ].compact.join(" — ").presence
    end
  end

  # Signals each recipient's bell once every enclosing transaction commits,
  # so a delivery that rolls back signals nobody. The rows have committed by
  # then, so a signal that fails is reported and never fails the delivery.
  #
  # @return [void]
  def signal_bells
    ActiveRecord.after_all_transactions_commit do
      notifications.reload.each do |notification|
        notification.signal_bell
      rescue StandardError => e
        Rails.error.report(e, handled: true)
      end
    end
  end
end
