module Probes
  # The repository's default-branch .syrus.yml parses (or is absent). An
  # unreadable repository leaves the probe unavailable.
  class RepositoryConfig < Base
    probe_name :repository_config

    def call(repository:, user: nil, **)
      outcome = RepoDefaultBranchSyrusYml.new(repository: repository, user: user || repository.user).resolve
      case outcome.outcome
      when :loaded, :absent then passed(evidence: { outcome: outcome.outcome })
      when :invalid then failed(:syrus_yml_invalid, evidence: { repository: repository.slug, note: outcome.note })
      else unavailable(:config_unreadable, evidence: { repository: repository.slug })
      end
    end
  end
end
