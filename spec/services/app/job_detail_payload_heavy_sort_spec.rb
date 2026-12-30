require "rails_helper"

# Grader output used to live in steps.details; with it externalized, building a
# Job detail payload must not select whole steps rows with an ORDER BY across a
# multi-id IN list.
RSpec.describe App::JobDetailPayload do
  include HeavySortStatements

  it "emits no heavy whole-row steps sort" do
    user = Factories.user
    job = Factories.job(user: user)
    job.workflows.first.steps.create!(
      kind: "grader", position: 80, state: "failed", finished_at: 1.minute.ago,
      details: { "name" => "rspec", "output" => "x" * 4_096 }
    )

    offenders = heavy_sort_statements do
      described_class.build(job: job, user: user)
      described_class.workflows(job: job, user: user)
    end

    # runs/workflows rows are covered by their own externalization work; this
    # spec pins the steps table.
    expect(offenders.grep(/steps[`"]?\.\*/i)).to be_empty
  end

  it "does not query step_detail_values once per step" do
    user = Factories.user
    job = Factories.job(user: user)
    workflow = job.workflows.first
    detail_reads = lambda do
      statements = []
      capture = ->(*, event) { statements << event[:sql] if event[:sql].match?(/FROM ["`]?step_detail_values["`]?/i) }
      ActiveSupport::Notifications.subscribed(capture, "sql.active_record") do
        described_class.workflows(job: job.reload, user: user)
      end
      statements.size
    end
    one = nil
    3.times do |n|
      workflow.steps.create!(kind: "grader", position: 70 + n, state: "failed", finished_at: 1.minute.ago,
                             details: { "name" => "g#{n}", "output" => "out #{n}" })
      one = detail_reads.call if n.zero?
    end

    # A single batch must cover every grader, even on a cold read.
    expect(detail_reads.call).to be <= [ one, 1 ].min
  end
end
