require "rails_helper"

RSpec.describe PlannedExecutionRequirement do
  it "defaults old rows to ordinary Linux execution" do
    requirement = described_class.new

    expect(requirement.to_h).to eq(
      "project_label" => nil,
      "target_label" => nil,
      "capabilities" => { "os" => [ "linux" ] },
      "source" => "defaulted"
    )
  end

  it "rejects non-hash capability values with a controlled error" do
    expect {
      described_class.new(capabilities: "macos")
    }.to raise_error(ArgumentError)
  end

  it "normalizes explicit OS execution capabilities" do
    requirement = described_class.new(
      project_label: " iOS ",
      target_label: "//app:grade/tests",
      capabilities: { "os" => "macOS" },
      source: "explicit"
    )

    expect(requirement.to_h).to eq(
      "project_label" => "iOS",
      "target_label" => "//app:grade/tests",
      "capabilities" => { "os" => [ "macos" ] },
      "source" => "explicit"
    )
  end

  it "rejects each non-OS capability dimension and unsupported OS values" do
    { "runtime" => %w[node ruby], "arch" => [ "arm64" ], "feature" => [ "docker" ] }.each do |key, values|
      expect {
        described_class.new(capabilities: { "os" => [ "linux" ], key => values })
      }.to raise_error(ArgumentError), "expected #{key} to be rejected"
    end

    expect {
      described_class.new(capabilities: { "os" => [ "windows" ] })
    }.to raise_error(ArgumentError)
  end

  it "includes the offending dimensions and placement guidance in the operator error" do
    invalid = { "runtime" => %w[node ruby], "arch" => [ "arm64" ], "feature" => [ "docker" ] }
    expect { described_class.new(capabilities: invalid) }.to raise_error(ArgumentError) { |error|
      expect(error.message).to include(*invalid.keys, described_class::FORBIDDEN_CAPABILITY_GUIDANCE)
    }
  end

  it "allows an unrelated transition on a legacy started record but rejects capability mutation" do
    job = Factories.job_record(state: "running")
    job.update_columns(planned_execution_capabilities: { "os" => [ "linux" ], "runtime" => [ "ruby" ] })

    expect { job.update!(priority: "high") }.not_to raise_error
    expect {
      job.update!(planned_execution_capabilities: { "os" => [ "linux" ], "runtime" => [ "node" ] })
    }.to raise_error(ActiveRecord::RecordInvalid) { |error|
      expect(error.record.errors).to have_key(:planned_execution_capabilities)
    }
  end

  # Regression: a Job stored before only `os` was permitted kept `arch` in its
  # capabilities, and reading its requirement raised -- its job page was a 500.
  it "reads a legacy stored requirement without the keys that are no longer permitted" do
    job = Factories.job_record(state: "implemented")
    job.update_columns(planned_execution_capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ] })

    expect(job.reload.planned_execution_requirement.capabilities).to eq("os" => [ "macos" ])
    expect(job.planned_execution_json).to include("capabilities" => { "os" => [ "macos" ] })
    expect {
      job.update!(planned_execution_capabilities: { "os" => [ "linux" ], "arch" => [ "x86_64" ] })
    }.to raise_error(ActiveRecord::RecordInvalid) { |error|
      expect(error.record.errors).to have_key(:planned_execution_capabilities)
    }
  end

  # Regression: relaunching such a Job planned its next workflow through the
  # strict reader, and a bulk dashboard action that included it returned 500
  # for the whole batch.
  it "plans new work for a legacy Job and saves the cleaned requirement" do
    job = Factories.job_record(state: "implemented")
    job.update_columns(planned_execution_capabilities: { "os" => [ "macos" ], "arch" => [ "arm64" ] },
                       planned_execution_source: "explicit")

    requirement = nil
    expect { requirement = job.reload.ensure_planned_execution_requirements! }.not_to raise_error
    expect(requirement.capabilities).to eq("os" => [ "macos" ])
    expect(job.reload.planned_execution_capabilities).to eq("os" => [ "macos" ])
  end

  it "prevents unsupported capability labels from being persisted on Jobs" do
    user = Factories.user
    repository = Factories.repository(user: user)
    job = Job.new(
      user: user,
      repository: repository,
      issue_number: 42,
      issue_title: "Fix Rails and Node install",
      issue_body: "Backend work should not request free-form placement labels.",
      planned_execution_capabilities: { "os" => [ "linux" ], "feature" => [ "docker" ] },
      planned_execution_source: "prompt"
    )

    expect(job).not_to be_valid
    expect(job.errors).to have_key(:planned_execution_capabilities)
  end

  it "defaults new jobs and manually created workflows" do
    user = Factories.user
    repository = Factories.repository(user: user)
    job = Factories.job_record(user: user, repository: repository)
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "manual", agent_provider: job.agent_provider)

    expect(job.planned_execution_json).to eq(
      "project_label" => nil,
      "target_label" => nil,
      "capabilities" => { "os" => [ "linux" ] },
      "source" => "defaulted"
    )
    expect(workflow.planned_execution_json).to eq(job.planned_execution_json)
  end

  it "defaults blank persisted capability rows to ordinary Linux execution" do
    user = Factories.user
    repository = Factories.repository(user: user)
    job = Factories.job_record(user: user, repository: repository)
    job.update_columns(planned_execution_capabilities: nil, planned_execution_source: nil)

    expect(job.reload.planned_execution_json).to eq(
      "project_label" => nil,
      "target_label" => nil,
      "capabilities" => { "os" => [ "linux" ] },
      "source" => "defaulted"
    )
  end

  it "rejects malformed persisted capability values on planned execution records" do
    user = Factories.user
    repository = Factories.repository(user: user)
    job = Factories.job_record(user: user, repository: repository)
    chat = ChatSession.create!(user: user, repository: repository)

    expect(Job.new(user: user, repository: repository, issue_number: 42, planned_execution_capabilities: "macos")).not_to be_valid
    expect(Workflow.new(job: job, user: user, trigger_kind: "manual", planned_execution_capabilities: "macos")).not_to be_valid
    expect(ChatProposal.new(chat_session: chat, slug: "bad-capabilities", title: "Bad capabilities", body: "Body.", planned_execution_capabilities: "macos")).not_to be_valid
  end

  it "plans new jobs from root project capabilities before workflow launch" do
    user = Factories.user
    repository = Factories.repository(user: user)
    job = Factories.job_record(user: user, repository: repository)
    stub_repository_content(repository, files: { ".syrus.yml" => <<~YAML })
      project:
        label: iOS App
        capabilities:
          os: macos
    YAML

    requirement = job.ensure_planned_execution_requirements!

    expect(requirement.to_h).to eq(
      "project_label" => "iOS App",
      "target_label" => "//:repo",
      "capabilities" => { "os" => [ "macos" ] },
      "source" => "inferred"
    )
    expect(job.reload.planned_execution_json).to eq(requirement.to_h)
  end

  describe "planning from the Job's published branch" do
    let_it_be(:user) { Factories.user }
    let_it_be(:repository) { Factories.repository(user: user) }
    let_it_be(:job) { Factories.job_record(user: user, repository: repository, branch_name: "syrus/direct-1") }
    let(:macos_yml) do
      <<~YAML
        project:
          label: iOS App
          capabilities:
            os: macos
        prepare:
          - brew install xcodegen
      YAML
    end

    # Regression: a new repository's first Job added `.syrus.yml` (declaring
    # macOS and a brew prepare) on its branch only. The follow-up's prepare ran
    # that branch file, but placement read the default branch, found nothing,
    # and kept the Linux default, so `brew` was missing on the worker.
    it "takes the platform from the branch the workflow will check out" do
      stub_repository_content(repository, files: {})
      stub_repository_content(repository, ref: "syrus/direct-1", files: { ".syrus.yml" => macos_yml })

      requirement = job.ensure_planned_execution_requirements!

      expect(requirement.to_h).to include("capabilities" => { "os" => [ "macos" ] }, "source" => "inferred")
      expect(job.reload.planned_execution_json["capabilities"]).to eq("os" => [ "macos" ])
    end

    it "reads the default branch while the Job's branch is not published" do
      stub_repository_content(repository, files: { ".syrus.yml" => macos_yml })

      expect(job.ensure_planned_execution_requirements!.to_h["capabilities"]).to eq("os" => [ "macos" ])
    end

    it "keeps the default branch's declaration when the branch has no .syrus.yml" do
      stub_repository_content(repository, files: { ".syrus.yml" => macos_yml })
      stub_repository_content(repository, ref: "syrus/direct-1", files: { "README.md" => "hi" })

      expect(job.ensure_planned_execution_requirements!.to_h["capabilities"]).to eq("os" => [ "macos" ])
    end

    it "stays on the Linux default when neither revision declares a platform" do
      stub_repository_content(repository, files: {})
      stub_repository_content(repository, ref: "syrus/direct-1", files: { ".syrus.yml" => "prepare:\n  - bin/setup\n" })

      expect(job.ensure_planned_execution_requirements!.to_h).to include("capabilities" => { "os" => [ "linux" ] }, "source" => "defaulted")
    end
  end
end
