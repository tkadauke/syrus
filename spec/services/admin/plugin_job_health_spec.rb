require "rails_helper"

RSpec.describe Admin::PluginJobHealth do
  before(:all) { ensure_solid_queue_test_tables! }
  after(:all) { drop_solid_queue_test_tables! }
  before { clear_solid_queue_test_tables! }

  def create_job(class_name:, queue_name:)
    SolidQueue::Job.create!(
      class_name:,
      queue_name:,
      priority: 0,
      arguments: { "arguments" => [] },
      created_at: Time.current,
      updated_at: Time.current
    )
  end

  it "batches conventional, external, and overridden plugin queues by owner" do
    create_job(class_name: "ExternalPluginJob", queue_name: "plugin_external_example")
    create_job(class_name: "VideoWalkthroughs::AnalysisJob", queue_name: "videos")
    failed_video = create_job(class_name: "VideoWalkthroughs::AnalysisJob", queue_name: "videos")
    SolidQueue::FailedExecution.create!(job: failed_video, error: "broken", created_at: Time.current)

    health = described_class.new

    expect(health.for("video_walkthroughs", default_queue: "plugin_video_walkthroughs")).to eq(
      queue: "plugin_video_walkthroughs, videos",
      depth: 1,
      failed_count: 1
    )
    expect(health.summaries).to contain_exactly(
      { plugin: "external_example", queue: "plugin_external_example", depth: 1, failed_count: 0 },
      { plugin: "video_walkthroughs", queue: "videos", depth: 1, failed_count: 1 }
    )
  end

  it "keeps queue queries constant as plugin count grows" do
    create_job(class_name: "ExternalOneJob", queue_name: "plugin_one")
    one = queue_queries_for([ "one" ])
    others = Array.new(9) { |i| "other_#{i}" }
    others.each { |name| create_job(class_name: "ExternalJob", queue_name: "plugin_#{name}") }

    expect(queue_queries_for([ "one", *others ])).to eq(one)
  end

  def queue_queries_for(names)
    queries = []
    subscriber = lambda do |*, payload|
      queries << payload[:sql] if payload[:name] != "SCHEMA" && payload[:sql].match?(/solid_queue_(jobs|failed_executions)/)
    end

    ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
      health = described_class.new
      names.each { |name| expect(health.for(name)).to include(depth: 1) }
    end

    queries.length
  end
end
