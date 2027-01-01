class PluginDesiredState::Convergence
  DEFAULT_DIVERGENCE_THRESHOLD = 5.minutes
  ALERT_EPISODE_KEY = "__alert".freeze

  def initialize(state: PluginDesiredState.current, now: Time.current, threshold: nil)
    @state = state
    @now = now
    @threshold = threshold || ENV.fetch("SYRUS_PLUGIN_DIVERGENCE_THRESHOLD_SECONDS", DEFAULT_DIVERGENCE_THRESHOLD.to_i).to_i.seconds
  end

  def as_json
    {
      desired_revision: state.revision,
      divergence_threshold_seconds: threshold.to_i,
      processes: process_rows
    }
  end

  def prolonged_divergence?
    process_rows.any? { |row| row[:diverged_too_long] }
  end

  # Stable for an uninterrupted sustained episode (the earliest sustained
  # process's episode start); changes when a later, new episode begins, so
  # dismissals and outbound deduplication do not leak across recoveries.
  def prolonged_episode_key
    process_rows
    @alert_since&.to_i
  end

  private

  attr_reader :state, :now, :threshold

  def process_rows
    @process_rows ||= begin
      rows = cohort.map { |process| serialize(process) }.sort_by { |row| [ row[:role], row[:hostname] ] }
      track_alert_episode(rows)
      persist_episodes
      rows
    end
  end

  # A divergence episode starts when a specific process is first observed
  # diverging from the current eligible desired set, and ends when it
  # converges, leaves the cohort, or the desired set identity changes.
  def episode_started_at(process)
    key = episode_key(process)
    identity = desired_digest(value(process, :role))
    existing = stored_episodes[key]
    started = existing && existing["identity"] == identity ? Time.zone.parse(existing["since"].to_s) : nil
    started ||= now
    next_episodes[key] = { "since" => started.iso8601(6), "identity" => identity }
    started
  end

  # The global alert's episode is retained until no process remains sustained,
  # so it stays stable when the earliest sustained process recovers while
  # another one is still diverged. A new desired revision starts a new one.
  def track_alert_episode(rows)
    @alert_since = nil
    starts = rows.select { |row| row[:diverged_too_long] }.filter_map { |row| row[:diverged_since] }
    return if starts.empty?

    existing = stored_episodes[ALERT_EPISODE_KEY]
    kept = existing && existing["revision"] == state.revision ? Time.zone.parse(existing["since"].to_s) : nil
    @alert_since = kept || Time.zone.parse(starts.min)
    next_episodes[ALERT_EPISODE_KEY] = { "since" => @alert_since.iso8601(6), "revision" => state.revision }
  end

  def episode_key(process)
    "#{value(process, :hostname)}|#{value(process, :role)}"
  end

  def stored_episodes
    @stored_episodes ||= state.respond_to?(:divergence_episodes) ? state.divergence_episodes.to_h : {}
  end

  def next_episodes
    @next_episodes ||= {}
  end

  def persist_episodes
    return unless state.respond_to?(:divergence_episodes) && state.persisted?
    return if next_episodes == stored_episodes

    state.update_columns(divergence_episodes: next_episodes)
  end

  def cohort
    live = InstanceVersion.running.index_by { |process| [ process.hostname, process.role ] }
    recorded_by_key = recorded_processes.index_by { |process| [ process.hostname, process.role ] }
    Array(state.apply_processes).each do |recorded_process|
      key = [ value(recorded_process, :hostname), value(recorded_process, :role) ]
      live[key] ||= recorded_by_key[key] || recorded_process
    end
    live.values
  end

  def recorded_processes
    cohort = Array(state.apply_processes)
    return InstanceVersion.none if cohort.empty?

    InstanceVersion.where(
      hostname: cohort.filter_map { |process| value(process, :hostname) }.uniq,
      role: cohort.filter_map { |process| value(process, :role) }.uniq
    )
  end

  def serialize(process)
    heartbeat = value(process, :last_heartbeat_at)&.to_time
    revision = value(process, :plugin_set_revision)
    details = value(process, :plugin_set_details).to_h
    status = convergence_state(process, heartbeat, revision)
    divergent_since = status == "converged" ? nil : episode_started_at(process)
    {
      hostname: value(process, :hostname), role: value(process, :role), state: status,
      running_revision: revision, running_digest: value(process, :plugin_set_digest),
      last_heartbeat_at: heartbeat&.iso8601,
      diverged_since: divergent_since&.iso8601,
      diverged_too_long: status != "converged" && divergent_since.present? && divergent_since <= now - threshold,
      sync_error: details["sync_error"],
      plugins: plugin_rows(details, value(process, :role))
    }
  end

  def convergence_state(process, heartbeat, revision)
    return "converged" if enabled_installations.empty?
    return "unreachable" if heartbeat.blank? || heartbeat < now - InstanceVersion::HEARTBEAT_STALE_THRESHOLD
    return "converged" if value(process, :plugin_set_digest).present? && value(process, :plugin_set_digest) == desired_digest(value(process, :role))
    return "ahead" if revision.present? && revision.to_i > state.revision
    return "pending_restart" if state.apply_revision == state.revision && state.apply_requested_at.present? && revision.to_i < state.revision

    "behind"
  end

  def plugin_rows(details, role)
    running = details.fetch("plugins", []).index_by { |plugin| plugin["name"] }
    installations.map do |installation|
      plugin = running[installation.plugin_name]
      reasons = Array(plugin&.dig("reasons"))
      if details["sync_error"] && eligible?(installation, role)
        reasons = reasons + [ details["sync_error"] ]
      end
      {
        name: installation.plugin_name,
        desired_version: installation.plugin_release.version,
        running_version: plugin&.dig("version"),
        state: plugin&.dig("state") || (installation.fleet_quarantined ? "quarantined" : "missing"),
        reasons:
      }
    end
  end

  def desired_digest(role)
    @desired_digests ||= {}
    @desired_digests[role] ||= Digest::SHA256.hexdigest(JSON.generate(desired_entries(role)))
  end

  def desired_entries(role)
    installations.filter_map do |installation|
      next unless eligible?(installation, role)
      release = installation.plugin_release
      { "name" => installation.plugin_name, "version" => release.version, "digest" => release.content_digest, "size" => release.size_bytes }
    end.sort_by { |entry| entry.fetch("name") }
  end

  def eligible?(installation, role)
    installation.enabled_for_sync? && installation.plugin_release.source != "bundled" &&
      !installation.fleet_quarantined? && (installation.roles.empty? || installation.roles.include?(role))
  end

  def installations
    @installations ||= PluginInstallation.includes(:plugin_release).order(:plugin_name).to_a
  end

  def enabled_installations
    @enabled_installations ||= installations.select { |installation| installation.enabled_for_sync? && installation.plugin_release.source != "bundled" }
  end

  def value(process, attribute)
    return process.public_send(attribute) if process.respond_to?(attribute)
    process[attribute.to_s] || process[attribute]
  end
end
