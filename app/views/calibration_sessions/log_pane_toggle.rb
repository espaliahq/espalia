# frozen_string_literal: true

# Header pill that opens and closes the session log, with the number of
# entries in it. Renders inside `LogPanel`'s main column.
class Views::CalibrationSessions::LogPaneToggle < Views::Base
  # @param entry_count [Integer] outcomes recorded so far
  # @param open [Boolean] whether the panel renders open
  def initialize(entry_count:, open:)
    @entry_count = entry_count
    @open = open
  end

  def view_template
    render Components::Kit::SidePanel::Toggle.new(
      controls: Views::CalibrationSessions::LogPanel::PANE_ID, open: @open,
      variant: :subtle, size: :md, touch: true
    ) do
      span { "Session log" }
      span(class: "text-xs font-mono text-muted") { @entry_count.to_s }
    end
  end
end
