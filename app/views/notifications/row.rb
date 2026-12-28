# frozen_string_literal: true

# One row in the notification inbox. Clicking marks the notification read and
# navigates to its target surface.
#
# Submitted as a NATIVE (data-turbo=false) PATCH form, not a Turbo link: the
# controller redirects to the notification's target, which may carry a #anchor
# (e.g. /evidence#evidence-request-<id>). Turbo follows redirects via fetch,
# whose response URL strips the fragment — a native submit lets the browser
# follow the 302 with the anchor intact and scroll to it. A notification with
# no target still marks read on click, without the hover that suggests a link,
# and stays on the page it was clicked from.
class Views::Notifications::Row < Views::Base
  # @param notification [Noticed::Notification]
  def initialize(notification:)
    @notification = notification
  end

  def view_template
    form(action: notification_path(@notification), method: "post", data: { turbo: "false" }, class: "block") do
      input(type: "hidden", name: "_method", value: "patch")
      input(type: "hidden", name: "authenticity_token", value: view_context.form_authenticity_token)
      button(type: "submit", class: "#{row_classes} w-full text-left") do
        content
        span(class: "sr-only") { "Mark as read" } unless target?
      end
    end
  end

  private

  def content
    unread_dot
    div(class: "min-w-0 flex-1") do
      p(class: "text-sm font-medium text-default break-words") { title }
      p(class: "mt-0.5 text-sm text-muted break-words whitespace-pre-line") { body } if body.present?
      p(class: "mt-1 text-xs text-muted") { local_time_ago(@notification.created_at) }
    end
  end

  def title
    @notification.inbox_title
  end

  def body
    @notification.inbox_body
  end

  def target?
    !@notification.inbox_url.nil?
  end

  def row_classes
    base = "flex items-start gap-3 px-4 py-3 min-h-11 transition-colors " \
           "focus:outline-hidden focus:ring-2 focus:ring-inset focus:ring-focus"
    base += " cursor-pointer"
    base += " hover:bg-hover" if target?
    base += " bg-info-subtle" if @notification.unread?
    base
  end

  def unread_dot
    div(class: "shrink-0 pt-1.5") do
      if @notification.unread?
        span(class: "block h-2 w-2 rounded-full bg-info-strong", aria: { hidden: "true" })
      else
        span(class: "block h-2 w-2", aria: { hidden: "true" })
      end
    end
  end
end
