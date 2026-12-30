# Deployment stages are resolved from repository content and cached by repository id.
module AppRepositoryConfig
  def self.included(group)
    group.after do
      Array(@stage_repositories).each { |repository| RepoDeploymentStagesReader.clear_cache!(repository) }
    end
  end

  def stub_deployment_stages(repository, **labels)
    (@stage_repositories ||= []) << repository
    RepoDeploymentStagesReader.clear_cache!(repository)
    stages = labels.map { |name, label| { "name" => name.to_s, "label" => label, "tag" => name.to_s } }
    files = stages.empty? ? {} : { ".syrus.yml" => { "deployment_stages" => stages }.to_yaml }
    stub_repository_content(repository, files: files)
  end
end
