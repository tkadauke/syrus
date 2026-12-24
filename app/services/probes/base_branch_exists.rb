module Probes
  # The branch exists on the remote. Only a definite answer ("no such ref") is a
  # failure; a provider that cannot find out leaves the probe unavailable, never
  # passed and never "missing".
  class BaseBranchExists < Base
    probe_name :base_branch_exists

    def call(repository:, branch: nil, user: nil, **)
      branch = branch.presence || repository.base_default_branch
      RepositoryContent.for(repository, user: user || repository.user).resolve(branch, max_age: 0)
      passed(evidence: { branch: branch })
    rescue RepositoryContent::UnknownRevision, RepositoryContent::NotFound
      failed(:base_branch_missing, evidence: { branch: branch, repository: repository.slug })
    rescue RepositoryContent::Error => e
      unavailable(:content_unavailable, evidence: { branch: branch, error_class: e.class.name })
    end
  end
end
