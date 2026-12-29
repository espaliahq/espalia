# frozen_string_literal: true

# An aggregate check no caller's input can trip, such as a new record's own
# server-made id already being taken. Unlike {DomainRefusal} it stays a
# server error: reported, and shown to an MCP client as an internal error.
class InvariantBroken < RuntimeError; end
