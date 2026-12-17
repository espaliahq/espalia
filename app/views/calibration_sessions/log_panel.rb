# frozen_string_literal: true

# The session log as a `Kit::SidePanel` beside the page, on both the session
# page and the capability drill-in, so the room can raise an outcome and
# watch it land without leaving what it is discussing.
#
# @example
#   render Views::CalibrationSessions::LogPanel.new(surface: :session, open:, session:, log:,
#                                                   people:, can_note:) { page_content }
class Views::CalibrationSessions::LogPanel < Views::Base
  PANE_ID = "calibration-log-pane"
  URL_KEY = "activity"

  # One preference per surface: the drill-in's grid wants the width, so a
  # choice made on one page must not override the other's default.
  SURFACES = {
    session: { cookie: "calibration_log_pane_open", default: true },
    drill_in: { cookie: "calibration_drill_in_log_pane_open", default: false }
  }.freeze

  # Whether the panel renders open on a surface.
  #
  # @param surface [Symbol] :session or :drill_in
  # @param url [String, nil] the `?activity=` value
  # @param cookies [#[]] the request's cookies
  def self.open?(surface, url:, cookies:)
    rule = SURFACES.fetch(surface)
    Components::Kit::SidePanel.open?(url:, cookie: cookies[rule[:cookie]], default: rule[:default])
  end

  # @param surface [Symbol] :session or :drill_in
  # @param open [Boolean] whether it renders open; see `.open?`
  # @param session [CalibrationSession]
  # @param log [Hash] SessionLog's log hash
  # @param people [Hash{String => Person}]
  # @param can_note [Boolean]
  # @param note_fields [Array<Array(String, String)>] see SessionLog
  def initialize(surface:, open:, session:, log:, people:, can_note:, note_fields: [])
    @surface = surface
    @open = open
    @session = session
    @log = log
    @people = people
    @can_note = can_note
    @note_fields = note_fields
  end

  # @yield the page beside the panel
  def view_template(&page)
    render Components::Kit::SidePanel.new(
      id: PANE_ID, title: "Session log", open: @open,
      cookie: SURFACES.fetch(@surface)[:cookie], url_key: URL_KEY,
      # The drill-in's window never scrolls, so the panel must end inside it.
      heading: false, sticky: true, fit_viewport: @surface == :drill_in,
      # A phone would open the session page on the overlay, and a tap on a pane
      # link behind it would race the room's own history entry.
      closed_when_narrow: true
    ) do |panel|
      panel.main(&page)
      panel.body do
        render Views::CalibrationSessions::SessionLog.new(
          session: @session, log: @log, people: @people, can_note: @can_note, note_fields: @note_fields
        )
      end
    end
  end
end
