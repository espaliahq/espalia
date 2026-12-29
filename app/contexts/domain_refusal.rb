# frozen_string_literal: true

# An aggregate or command handler refusing a command, with a reason written
# for the person who asked. Operations::Base turns it into a ParameterError,
# so an MCP client reads the reason as -32602 instead of an internal error.
# A RuntimeError, so the callers that already rescue a bare `raise "..."`
# still catch it.
class DomainRefusal < RuntimeError; end
