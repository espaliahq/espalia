# frozen_string_literal: true

# How many leavers would be forgotten today, and the switch that turns the
# schedule on for exactly that many. It loads after the page, as the count
# asks the HRIS.
class Views::Tenant::OrgGraph::Settings::ForgettingDueFrame < Views::Base
  include Views::Tenant::OrgGraph::Settings::FormHelpers

  FRAME_ID = "org-graph-forgetting-due"

  # @param count [Integer, nil] leavers due today
  # @param moved_earlier [Integer, nil] how many of them had their leaving date moved earlier in Espalia,
  #   or nil when that couldn't be checked
  # @param problem [String, nil] why they couldn't be counted
  # @param src [String, nil] the frame's own path, for the placeholder
  def initialize(count: nil, moved_earlier: 0, problem: nil, src: nil)
    @count = count
    @moved_earlier = moved_earlier
    @problem = problem
    @src = src
  end

  def view_template
    turbo_frame_tag(FRAME_ID, src: @src) do
      if @count
        due
      else
        p(class: "text-muted", role: ("status" if @problem), aria: { busy: @problem.nil?.to_s }) do
          @problem || "Counting who would be forgotten today…"
        end
      end
    end
  end

  private

  def due
    p(class: "text-default") do
      if @count.zero?
        "Nobody reaches their date today."
      else
        "#{@count} #{@count == 1 ? 'person reaches' : 'people reach'} their date today and would be forgotten on the next run."
      end
    end
    moved_earlier unless @moved_earlier&.zero? || @count.zero?
    settings_form(tenant_org_graph_settings_forgetting_schedule_path, class: "mt-3", data: { turbo_frame: "_top" }) do
      input(type: "hidden", name: "confirm_count", value: @count)
      render Components::Kit::Button.new(variant: :outline, tone: :danger, type: :submit, id: "org-graph-forgetting-on") do
        "Turn on scheduled forgetting"
      end
    end
  end

  def moved_earlier
    p(class: "mt-2 text-default", id: "org-graph-forgetting-moved-earlier") do
      if @moved_earlier.nil?
        "Leaving dates moved earlier in Espalia can't be checked while the Org Graph's history is rebuilt. " \
          "Try again in a few minutes before turning this on."
      elsif @count == 1
        "Their leaving date was moved earlier in Espalia. Check it before turning this on."
      else
        "#{@moved_earlier} of them had their leaving date moved earlier in Espalia. Check those dates before turning this on."
      end
    end
  end
end
