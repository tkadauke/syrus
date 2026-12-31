require "rails_helper"

# The configuration loader's answer for .syrus.yml opens and clears the
# repository's configuration issue; an unreadable answer changes nothing.
RSpec.describe RepoDefaultBranchSyrusYml, "repository config issues" do
  let_it_be(:job) { Factories.job }
  let(:repository) { job.repository }

  def issues = RepositoryConfigIssue.open_issues.where(repository_id: repository.id, kind: "invalid_configuration")

  it "opens an issue for an unparseable .syrus.yml and clears it once the file parses" do
    stub_repository_content(repository, files: { ".syrus.yml" => "prepare: [unclosed" })
    described_class.for_job(job)
    expect(issues.count).to eq(1)

    stub_repository_content(repository, files: { ".syrus.yml" => "prepare: []\n" })
    described_class.for_job(job)
    expect(issues).to be_empty
  end

  it "leaves an open issue alone when the repository cannot be read" do
    RepositoryConfigIssue.open!(repository, kind: "invalid_configuration")
    stub_repository_content_failure(repository, RepositoryContent::Unavailable.new("rate limited"))

    described_class.for_job(job)

    expect(issues.count).to eq(1)
  end
end
