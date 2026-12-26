# frozen_string_literal: true

source "https://rubygems.org"
git_source(:github) { |repo| "https://github.com/#{repo}.git" }

# Dev and production pin the exact patch via .ruby-version and the
# Dockerfile; CI floats within the series because GitHub-hosted runners
# only carry each series' latest patch. The floor is the first patch
# without the Regexp and String vulnerabilities of November 2026.
ruby ">= 4.0.10", "< 4.1"

# Bundle edge Rails instead: gem 'rails', github: 'rails/rails'
gem "rails", "~> 8.1.0"

# Pinned below 3: json 3.0 made JSON.parse's options keyword-only, and under
# Rails <= 8.1.3.1 ActiveSupport::JSON.decode passed them positionally, so
# every jsonb read raised ArgumentError. Rails 8.1.4 fixed decode (it now
# splats the options), so the pin CAN now be dropped — do it as a dedicated
# json 3 bump, removing this and the matching .github/dependabot.yml ignore
# entry, with a full suite run to catch other positional JSON.parse callers.
gem "json", "< 3"
# The modern asset pipeline for Rails [https://github.com/rails/propshaft]
gem "propshaft", "~> 1.3"
# Use postgresql as the database for Active Record
gem "pg"
# Use the Puma web server [https://github.com/puma/puma]
gem "puma", ">= 8.1.3"
# Use JavaScript with ESM import maps [https://github.com/rails/importmap-rails]
gem "importmap-rails"
# Hotwire's SPA-like page accelerator [https://turbo.hotwired.dev]
gem "turbo-rails"
# Hotwire's modest JavaScript framework [https://stimulus.hotwired.dev]
gem "stimulus-rails"
# Build JSON APIs with ease [https://github.com/rails/jbuilder]

gem "acts_as_tenant", "~> 1.0"
gem "devise", "~> 5.0.3"
# OAuth 2.0 + PKCE provider — backs the MCP server's bearer-token auth.
# Doorkeeper is OAuth 2.0; we configure it with `force_pkce`, no refresh
# tokens, and authorization_code-only grants to meet the MCP spec's
# OAuth-2.1-aligned posture without needing a 2.1-native gem. See
# config/initializers/doorkeeper.rb.
gem "doorkeeper", "~> 5.9"

# Throttles abuse-prone endpoints (specifically MCP Dynamic Client
# Registration at POST /oauth/register, which is public and DB-writing).
# See config/initializers/rack_attack.rb.
gem "rack-attack", "~> 6.7"

gem "omniauth-google-oauth2", "~> 1.2"
gem "omniauth-rails_csrf_protection", "~> 2.0"
gem "invisible_captcha", "~> 2.0"
gem "local_time", "~> 3.0"
gem "noticed", "~> 3.1"
gem "pagy", "~> 43.8"
gem "pundit", "~> 2.4"
gem "typeid", "~> 0.2"
gem "tailwindcss-rails", "~> 4.7"

# Phlex - Object-oriented views for semantic components
gem "phlex", "~> 2.4", ">= 2.4.2"
gem "phlex-rails", "~> 2.4.0"

# Windows does not include zoneinfo files, so bundle the tzinfo-data gem
gem "tzinfo-data", platforms: %i[windows jruby]

# Use the database-backed adapters for Rails.cache, Active Job, and Action Cable
gem "solid_cache"
gem "solid_queue"
gem "solid_cable"

# Reduces boot times through caching; required in config/boot.rb
gem "bootsnap", require: false

# Add HTTP asset caching/compression and X-Sendfile acceleration to Puma [https://github.com/basecamp/thruster/]
gem "thruster", require: false

# Use Active Storage variants [https://guides.rubyonrails.org/active_storage_overview.html#transforming-images]
gem "image_processing", "~> 2.2"

group :development, :test do
  # See https://guides.rubyonrails.org/debugging_rails_applications.html#debugging-with-the-debug-gem
  gem "debug", platforms: %i[mri windows], require: "debug/prelude"

  # Audits gems for known security defects (use config/bundler-audit.yml to ignore issues)
  gem "bundler-audit", require: false

  # Static analysis for security vulnerabilities [https://brakemanscanner.org/]
  gem "brakeman", require: false

  # Omakase Ruby styling [https://github.com/rails/rubocop-rails-omakase/]
  gem "rubocop-rails-omakase", require: false

  # Factory Bot for dynamic testing fixtures
  gem "factory_bot_rails"

  gem "erb_lint", require: false
  gem "mailbin", "~> 1.2"
end

group :development do
  # Use console on exceptions pages [https://github.com/rails/web-console]
  gem "web-console"

  # Process manager for Procfile.dev (runs Rails server + Tailwind CSS watcher)
  gem "overmind", require: false

  # Component previews at /lookbook [https://lookbook.build]
  gem "lookbook", ">= 2.3.15"
end

group :test do
  # Use system testing [https://guides.rubyonrails.org/testing.html#system-testing]
  gem "capybara"
  gem "selenium-webdriver"

  # Minitest (mock extracted in minitest 6.0)
  gem "minitest-mock"

  # Shoulda
  gem "shoulda-context", "~> 3.0.0.rc1"
  gem "shoulda-matchers", "~> 8.0.1"
  gem "shoulda-callback-matchers", "~> 1.1.4"

  # Pact's Rust core, for the feedback exchange contract tests from Minitest
  # (the pact gem's DSL is RSpec-only). See test/support/pact_contract.rb.
  gem "pact-ffi", "~> 0.5.8", require: false
end

# Use Redis adapter to run Action Cable in production
# gem "redis", "~> 5.1"

# ActionText editor
gem "lexxy", "~> 1.0.3"

# Model attribute translations stored in JSONB columns
gem "json_translate"

# Type-safe structured objects in JSONB columns
gem "store_model", "~> 4.6"

# Renders the Markdown people write in feedback and comments (#482)
gem "commonmarker", "~> 3.0"

# CSV export of feedback (no longer a default gem since Ruby 3.4)
gem "csv", "~> 3.3"

# Event sourcing for Framework and Person Development aggregates.
# `rails_event_store/all` is required instead of the umbrella's default entrypoint
# because the latter loads the deprecated `rails_event_store_active_record` gem.
gem "rails_event_store", "~> 3.1", require: "rails_event_store/all"
gem "ruby_event_store-active_record", "~> 3.2"

# HTTP client for HRIS and external API integrations
gem "faraday", "~> 2.15"

# Character/grapheme-level diff for inline suggestion display
gem "diff-lcs", "~> 2.1"

# We recommend using strong migrations when your app is in production
# gem "strong_migrations"

# Claude API client for evidence placement suggestions (Evidence::SuggestionModel).
gem "anthropic", "~> 2.14"
