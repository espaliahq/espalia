# frozen_string_literal: true

# Add your own tasks in files placed in lib/tasks ending in .rake,
# for example lib/tasks/capistrano.rake, and they will automatically be available to Rake.

require_relative "config/application"
require_relative "lib/tasks/rake_error_lines"

Rake::Application.prepend(RakeErrorLines)
Rails.application.load_tasks
