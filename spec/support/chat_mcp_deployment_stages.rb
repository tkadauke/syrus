module ChatMcpDeploymentStages
  extend ActiveSupport::Concern

  included do
    after do
      # Transactional examples can reuse repository IDs while the process cache survives.
      Array(@deployment_stage_repositories).each { |repo| RepoDeploymentStagesReader.clear_cache!(repo) }
    end
  end

  def stub_deployment_stages(repo, *names)
    (@deployment_stage_repositories ||= []) << repo
    RepoDeploymentStagesReader.clear_cache!(repo)
    stages = names.map { |name| { "name" => name, "label" => name.titleize, "tag" => name } }
    stub_repository_content(repo, files: { ".syrus.yml" => { "deployment_stages" => stages }.to_yaml })
  end
end
