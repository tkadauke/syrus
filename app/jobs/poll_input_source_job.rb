class PollInputSourceJob < ApplicationJob
  include SkipIfPending

  queue_as :polling

  TRANSIENT_GITHUB_ERROR_CLASSES = [
    Octokit::ServerError,
    Faraday::TimeoutError,
    Faraday::ConnectionFailed
  ].freeze

  limits_concurrency to: 1, key: ->(source_id, *) { "poll_input_source:#{source_id}" }

  def perform(source_id, force: false, transient_retry_attempt: 0)
    source = InputSource.find_by(id: source_id)
    return unless source
    return unless force || source.polling_enabled?
    return unless force || source.provider_enabled?

    poll_options = { force: force, transient_retry_attempt: transient_retry_attempt }
    parameters = source.class.instance_method(:poll!).parameters
    unless parameters.any? { |kind, _| kind == :keyrest }
      accepted_keywords = parameters.filter_map { |kind, name| name if %i[key keyreq].include?(kind) }
      poll_options.slice!(*accepted_keywords)
    end
    source.poll!(**poll_options)
  rescue *TRANSIENT_GITHUB_ERROR_CLASSES => e
    Rails.logger.warn(
      "[PollInputSourceJob] transient GitHub polling failure source_id=#{source_id} " \
      "source_type=#{source&.type || 'unknown'} " \
      "repository=#{source&.repository&.slug || 'unknown'}: #{e.class}: #{e.message}"
    )
  rescue Regexp::TimeoutError => e
    Rails.logger.error(
      "[PollInputSourceJob] regexp timeout source_id=#{source_id} " \
      "source_type=#{source&.type || 'unknown'} " \
      "repository=#{source&.repository&.slug || 'unknown'}: #{e.message}"
    )
    raise
  end
end
