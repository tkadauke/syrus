require "rails_helper"

RSpec.describe ContainerExecution::WorkflowArtifactContributor do
  let(:job) { Factories.job_record }

  around do |example|
    previous = ENV["SYRUS_CONTAINER_EXECUTION_DEVCONTAINER"]
    example.run
  ensure
    ENV["SYRUS_CONTAINER_EXECUTION_DEVCONTAINER"] = previous
  end

  it "does not read repository content while the feature is disabled" do
    ENV.delete("SYRUS_CONTAINER_EXECUTION_DEVCONTAINER")
    stub_repository_content(job.repository, files: { ".devcontainer.json" => '{"image":"ruby:3.4"}' })
    expect { expect(described_class.for_job(job)).to eq({}) }.not_to change { FakeRepositoryContentProvider.calls.dup }
  end

  it "serializes the immutable default-branch spec into workflow input" do
    ENV["SYRUS_CONTAINER_EXECUTION_DEVCONTAINER"] = "true"
    revision = stub_repository_content(job.repository, files: { ".devcontainer.json" => '{"image":"ruby:3.4"}' })

    expect(described_class.for_job(job)).to eq(
      "container_execution_devcontainer" => {
        "config" => { "image" => "ruby:3.4" },
        "source" => ".devcontainer.json",
        "revision" => revision.id
      }
    )
  end
end
