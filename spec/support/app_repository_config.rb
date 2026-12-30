require "tmpdir"

# Delivery policy reads a worker's Git clone. Deployment stages are resolved
# from repository content and cached by repository id across requests.
module AppRepositoryConfig
  def self.included(group)
    group.after do
      Array(@delivery_roots).each { |root| FileUtils.remove_entry(root) }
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

  def write_bare_clone(repository, syrus_yml: nil)
    # Keep the clone outside the shared spec root, where another example can
    # reuse this repository id after transaction rollback.
    root = Pathname.new(Dir.mktmpdir("delivery-config"))
    (@delivery_roots ||= []) << root
    allow(RepositoryBareClone).to receive(:path_for).and_call_original
    allow(RepositoryBareClone).to receive(:path_for).with(repository).and_return(root.join("repo.git"))
    git = GitRunner.new
    git.run("init", "-b", repository.default_branch, root.to_s)
    root.join(".syrus.yml").write(syrus_yml) if syrus_yml
    git.run("add", ".", chdir: root.to_s)
    git.run("-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "--allow-empty", "-m", "config", chdir: root.to_s)
    git.run("clone", "--bare", root.to_s, RepositoryBareClone.path_for(repository).to_s)
    git.run("remote", "set-url", "origin", repository.remote_url, chdir: RepositoryBareClone.path_for(repository).to_s)
  end
end
