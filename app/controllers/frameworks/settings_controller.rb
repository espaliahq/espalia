# frozen_string_literal: true

# Manages framework-level configuration settings.
#
# Currently covers scoring thresholds; designed to be extended
# with additional setting sections in the future.
#
# Only accessible to tenant admins and global admins.
#
class Frameworks::SettingsController < ApplicationController
  before_action :set_framework

  WHOLE_NUMBER = /\A([+-]?\d{1,9})(?:\.0*)?\z/

  # GET /frameworks/:framework_id/settings
  def show
    authorize @framework, :settings?
    render Views::Frameworks::SettingsView.new(
      framework: @framework,
      scoring_defaults: scoring_defaults,
      user: current_user,
      current_tenant: ActsAsTenant.current_tenant,
      tenants: tenants_for_user
    )
  end

  # PATCH /frameworks/:framework_id/settings
  def update
    authorize @framework, :update_settings?
    settings = settings_params

    Operations::Frameworks::ConfigureScoringThresholds.call(
      context: pundit_user,
      params: {
        framework_id: @framework.framework_id,
        mastery_threshold: resolve_value(settings[:mastery_threshold], :mastery_threshold),
        meeting_expectation_threshold: resolve_value(settings[:meeting_expectation_threshold], :meeting_expectation_threshold),
        underperforming_threshold: resolve_value(settings[:underperforming_threshold], :underperforming_threshold),
        overperformance_cap: resolve_int_value(settings[:overperformance_cap], :overperformance_cap),
        deficit_threshold: resolve_value(settings[:deficit_threshold], :deficit_threshold)
      }
    )

    redirect_to framework_settings_path(@framework.framework_id),
                notice: "Scoring settings updated."
  rescue Operations::Base::ParameterError, RuntimeError => e
    redirect_to framework_settings_path(@framework.framework_id),
                alert: e.message
  end

  private

  def set_framework
    @framework = FrameworkState::Framework.find_by!(framework_id: params.expect(:framework_id))
  rescue ActiveRecord::RecordNotFound
    redirect_to frameworks_path
  end

  # @return [ActionController::Parameters]
  def settings_params
    params.expect(settings: [ :mastery_threshold, :meeting_expectation_threshold,
                              :underperforming_threshold,
                              :overperformance_cap, :deficit_threshold ])
  end

  # Resolves a decimal param: blank string → nil (use system default), otherwise BigDecimal.
  #
  # @param value [String, nil]
  # @param key [Symbol] the setting, named in the alert when the value isn't a number
  # @return [BigDecimal, nil]
  # @raise [Operations::Base::ParameterError] when the value isn't a number
  def resolve_value(value, key)
    return nil if value.blank?

    BigDecimal(value.to_s, exception: false) ||
      raise(Operations::Base::ParameterError, "#{setting_label(key)} must be a number.")
  end

  # Resolves an integer param: blank string → nil (use system default), otherwise Integer.
  #
  # @param value [String, nil]
  # @param key [Symbol] the setting, named in the alert when the value isn't a whole number
  # @return [Integer, nil]
  # @raise [Operations::Base::ParameterError] when the value isn't a whole number
  def resolve_int_value(value, key)
    return nil if value.blank?

    # The browser's number field sends a whole number as typed, "2.0" included.
    # Digits only, and few of them: an exponent such as "1e60000000" would
    # build an enormous Integer before the operation's range check runs.
    match = value.to_s.strip.match(WHOLE_NUMBER)
    return match[1].to_i if match

    raise Operations::Base::ParameterError, "#{setting_label(key)} must be a whole number."
  end

  # @param key [Symbol]
  # @return [String] the setting's label on the form
  def setting_label(key)
    Views::Frameworks::SettingsView::SETTINGS.find { it[:key] == key }.fetch(:label)
  end

  # @return [Hash] system default values for scoring thresholds
  def scoring_defaults
    {
      mastery_threshold: PersonDevelopment::Scoring::DEFAULT_MASTERY_THRESHOLD,
      meeting_expectation_threshold: PersonDevelopment::Scoring::DEFAULT_MEETING_EXPECTATION_THRESHOLD,
      underperforming_threshold: PersonDevelopment::Scoring::DEFAULT_UNDERPERFORMING_THRESHOLD,
      overperformance_cap: PersonDevelopment::Scoring::DEFAULT_OVERPERFORMANCE_CAP,
      deficit_threshold: PersonDevelopment::Scoring::DEFAULT_DEFICIT_THRESHOLD
    }
  end

  # @return [Array<Tenant>]
  def tenants_for_user
    ActsAsTenant.without_tenant { current_user.tenants.to_a }
  end
end
