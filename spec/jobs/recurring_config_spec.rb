require "rails_helper"

RSpec.describe "recurring job configuration" do
  it "schedules only the input-source fan-out for GitHub issue polling" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)
    tasks = config.fetch("default")

    expect(tasks.fetch("poll_input_sources")).to include(
      "class" => "PollAllInputSourcesJob",
      "queue" => "polling",
      "schedule" => "every 5 minutes"
    )
    expect(tasks).not_to have_key("poll_repositories")
    expect(tasks.values.filter_map { |entry| entry["class"] }).not_to include("PollAllRepositoriesJob")
  end

  it "runs the unified merge-state poller every five minutes" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)
    task = config.fetch("default").fetch("poll_merge_states")
    configured_classes = config.fetch("default").values.filter_map { |entry| entry["class"] }

    expect(task).to include(
      "class" => "PollAllMergeStatesJob",
      "queue" => "polling",
      "schedule" => "every 5 minutes"
    )
    expect(configured_classes).not_to include("PollAllRebasesJob")
  end

  it "polls deployment stages every five minutes" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)

    expect(config.fetch("default").fetch("poll_deployment_stages")).to include(
      "class" => "PollAllDeploymentStagesJob",
      "queue" => "polling",
      "schedule" => "every 5 minutes"
    )
  end

  it "syncs GitHub permission mismatches every five minutes" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)

    expect(config.fetch("default").fetch("sync_github_permissions")).to include(
      "class" => "SyncGithubPermissionsJob",
      "queue" => "polling",
      "schedule" => "every 5 minutes"
    )
  end

  it "polls for hotfix syncs every five minutes" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)

    expect(config.fetch("default").fetch("poll_hotfix_syncs")).to include(
      "class" => "PollAllHotfixSyncsJob",
      "queue" => "polling",
      "schedule" => "every 5 minutes"
    )
  end

  it "runs separate registry-driven delete-only and archive retention sweeps" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)

    expect(config.fetch("default").fetch("database_retention_sweep")).to include(
      "class" => "RetentionSweepJob",
      "queue" => "cleanup",
      "schedule" => "every 10 minutes"
    )
    expect(config.fetch("default").fetch("database_retention_archive_sweep")).to include(
      "class" => "RetentionArchiveSweepJob",
      "queue" => "cleanup",
      "schedule" => "every day at 3:10am"
    )
    retention_classes = RetentionPolicyRegistry::CORE_DEFINITIONS.filter_map(&:executor_class)
    configured_classes = config.fetch("default").values.filter_map { |entry| entry["class"] }
    expect(configured_classes & retention_classes).to be_empty
  end

  it "refreshes workflow step resource profiles hourly" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)

    expect(config.fetch("default").fetch("refresh_workflow_step_resource_profiles")).to include(
      "class" => "WorkflowStepResourceProfileRefreshJob",
      "queue" => "low_priority_maintenance",
      "schedule" => "every hour"
    )
  end

  it "samples worker host health independently of the heartbeat thread" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)

    expect(config.fetch("default").fetch("sample_worker_host_health")).to include(
      "class" => "WorkerHostHealthSampleJob",
      "queue" => "cleanup",
      "schedule" => "every minute"
    )
  end

  it "checks for a worker host health telemetry gap" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)

    expect(config.fetch("default").fetch("check_worker_host_health_telemetry_gap")).to include(
      "class" => "WorkerHostHealthTelemetryCheckJob",
      "queue" => "cleanup",
      "schedule" => "every 5 minutes"
    )
  end

  it "refreshes the retention size snapshot hourly" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)

    expect(config.fetch("default").fetch("refresh_retention_size_snapshot")).to include(
      "class" => "RetentionSizeSnapshotJob",
      "queue" => "cleanup",
      "schedule" => "every hour"
    )
  end

  it "assigns every recurring task to an isolated app queue" do
    config = YAML.load_file(Rails.root.join("config/recurring.yml"), aliases: true)
    allowed_queues = %w[control_plane polling indexing cleanup low_priority_maintenance]

    config.fetch("default").each do |key, entry|
      expect(entry["queue"]).to be_present, "#{key} must declare a queue"
      expect(entry["queue"]).to be_in(allowed_queues), "#{key} uses unknown queue #{entry["queue"].inspect}"
    end
  end
end
