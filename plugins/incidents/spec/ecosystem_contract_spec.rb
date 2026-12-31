require "rails_helper"
require "syrus/plugin/test_kit"

RSpec.describe Incidents::Ecosystem do
  subject { described_class }

  let(:job_context) { Syrus::Plugin::Context::JobContext.new(repository: nil, job: nil) }
  let(:repo_context) { Syrus::Plugin::Context::RepoContext.new(repo_path: nil) }

  # Without a Job and its changed paths there is nothing to match, so every
  # capability declines.
  it_behaves_like "a valid ecosystem provider",
    plugin: "incidents", provider: "Incidents::Ecosystem",
    contexts: -> { { prompt_context: job_context, review_criteria: repo_context } },
    decline_contexts: -> { { prompt_context: job_context, review_criteria: repo_context } }
end
