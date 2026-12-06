module InputSources
  class Linear < Syrus::Host::InputSourceBase
    include Syrus::Host::InputSource

    def poll!
      return unless polling_enabled?

      repository.mark_poll_started!

      begin
        api_key = credentials&.dig("api_key").to_s
        raise "Linear API key is not configured" if api_key.blank?

        team_id = config["team_id"].to_s
        raise "Linear team ID is not configured" if team_id.blank?

        client = LinearClient.new(api_key: api_key)
        issues = client.issues(team_id: team_id, label_name: label_filter)

        if issues.nil?
          Rails.logger.warn("[InputSources::Linear] #{repository.slug} rate limited; skipping poll")
          repository.mark_poll_success!(clear_issue_errors: false)
          return
        end

        issues.each { |issue| ingest_with_quarantine(issue) }
        Syrus::Host::PendingWorkWakeup.call(repository)

        repository.mark_poll_success!(clear_issue_errors: false)
      rescue => e
        repository.mark_poll_failure!(e.message)
        raise
      end
    end

    def validate_credentials!
      api_key = credentials&.dig("api_key").to_s
      raise "Linear API key is required" if api_key.blank?

      client = LinearClient.new(api_key: api_key)
      viewer = client.viewer
      raise "Invalid or rate-limited Linear API key — could not authenticate" if viewer.nil?

      team_id = config["team_id"].to_s
      if team_id.present?
        available_teams = client.teams
        unless available_teams.any? { |t| t["id"] == team_id }
          raise "selected team is not accessible with this API key"
        end
      end
    rescue => e
      raise e if e.message.start_with?("Linear API key is required")
      raise "Linear credentials invalid: #{e.message}"
    end

    def config_schema
      [
        { key: "api_key", type: "password", required: true, label: "API key", scope: "credentials" },
        { key: "team_id", type: "linear_team", required: true, label: "Team", scope: "config", depends_on: "api_key" },
        { key: "label_filter", type: "string", required: false, label: "Label filter", scope: "config" }
      ]
    end

    def dedup_key(issue)
      issue["id"]
    end

    def label_filter
      config["label_filter"].presence
    end

    def issues_ingested_count
      Syrus::Host::JobRecord.where(input_source_id: id).count
    end

    private

    def ingest_with_quarantine(issue)
      ingest(issue)
      repository.clear_poll_issue_error!(issue_number: issue_identifier(issue))
    rescue => e
      repository.record_poll_issue_error!(
        issue_number: issue_identifier(issue),
        issue_title: issue["title"],
        error: e
      )
      Rails.logger.error(
        "[InputSources::Linear] #{repository.slug} #{issue_identifier(issue)} " \
        "quarantined after ingestion failure: #{e.class}: #{e.message}"
      )
    end

    def issue_identifier(issue)
      issue["identifier"].presence || issue["id"]
    end

    def ingest(issue)
      decision = LinearIngestPolicy.evaluate(issue)
      unless decision.allow
        Rails.logger.info("[InputSources::Linear] #{repository.slug} #{issue['identifier']} skipped: #{decision.reason}")
        return
      end

      prior = existing_job_for_issue(issue["id"])
      if prior
        Rails.logger.info("[InputSources::Linear] #{repository.slug} #{issue['identifier']} dedup: prior #{prior.slug} exists")
        return
      end

      issue_body = issue["description"].to_s
      marker = Syrus::Host::EpicMarkerParser.parse(text: issue_body, default_repository: repository)
      if marker
        ingest_with_epic_marker!(marker, issue, issue_body)
        return
      end

      created = create_issue_job_once(issue) do
        Syrus::Host::JobRecord.create!(
          user: user,
          repository: repository,
          issue_title: issue["title"].to_s,
          issue_body: issue_body,
          state: Syrus::Host::JobRecord.initial_state_for_creator(nil),
          input_source: self,
          external_ref: dedup_key(issue)
        )
      end
      Rails.logger.info("[InputSources::Linear] #{repository.slug} #{issue['identifier']} ingested as Job") if created
    end

    # The dedup check above runs without a lock, and polls of one source can
    # overlap (the poll's concurrency semaphore expires). Re-check under the
    # repository row lock and create only if no Job has appeared since, as
    # the GitHub poll does.
    def create_issue_job_once(issue)
      created = nil
      repository.with_lock do
        unless Syrus::Host::JobRecord.where(input_source_id: id, external_ref: dedup_key(issue)).exists?
          created = yield
        end
      end
      created
    end

    def existing_job_for_issue(issue_id)
      Syrus::Host::JobRecord.where(input_source_id: id, external_ref: issue_id).order(:created_at, :id).last
    end

    def ingest_with_epic_marker!(marker, issue, issue_body)
      case marker[:kind]
      when :epic_declaration
        Syrus::Host::Epic.find_or_create_by!(
          user: user,
          repository: repository,
          github_issue_url: linear_epic_url(issue)
        ) do |epic|
          epic.title = marker[:name]
          epic.description = issue_body
          epic.origin = "linear_issue"
        end
        Rails.logger.info("[InputSources::Linear] #{repository.slug} #{issue['identifier']} ingested as Epic")
      when :child_of_epic
        epic_url = issue_url_for_reference(marker)
        candidate = Syrus::Host::Epic.find_by(user: user, github_issue_url: epic_url) || Syrus::Host::Epic.find_by(github_issue_url: epic_url)
        rejection = candidate&.epic_marker_rejection(marker_origin: "linear_issue", marker_user: user)
        epic = rejection ? nil : candidate
        job = create_issue_job_once(issue) do
          Syrus::Host::JobRecord.create!(
            user: user,
            repository: repository,
            issue_title: issue["title"].to_s,
            issue_body: issue_body,
            state: Syrus::Host::JobRecord.initial_state_for_creator(nil),
            epic: epic,
            triaging_reason: epic || rejection ? "classifier_pending" : "pending_epic_ref",
            pending_epic_reference: epic || rejection ? {} : { "github_issue_url" => epic_url, "origin" => "linear_issue" },
            input_source: self,
            external_ref: dedup_key(issue)
          )
        end
        return unless job

        job.advance_after_triage! if job.epic && job.may_advance_after_triage?
        job.record_ignored_epic_marker!(rejection) if rejection
        Rails.logger.info("[InputSources::Linear] #{repository.slug} #{issue['identifier']} ingested as child-of-epic Job")
      end
    end

    def issue_url_for_reference(reference)
      return "linear:issue:#{reference[:linear_issue_id]}" if reference[:linear_issue_id]

      "https://github.com/#{reference[:owner]}/#{reference[:repo]}/issues/#{reference[:number]}"
    end

    # `Epic#github_issue_url` doubles as the model's dedup key (see
    # InputSources::Github#ingest_epic_marker!). A Linear issue has no
    # GitHub URL, so a constant nil here would make every Linear-declared
    # Epic for a given user/repository collide with the first one via
    # find_or_create_by!. Use a synthetic, per-issue-unique identifier
    # instead — clearly not a real URL, so it can't be mistaken for a
    # clickable GitHub link.
    def linear_epic_url(issue)
      "linear:issue:#{issue['id']}"
    end
  end
end
