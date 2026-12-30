require "tmpdir"
require "fileutils"

# DeliveryPolicy reads the local bare clone. Keep the real parser and branch
# resolution in the test while isolating the Git files for each example.
RSpec.shared_context "delivery repositories" do
  after do
    Array(@delivery_roots).each { |root| FileUtils.remove_entry(root) }
  end

  def write_bare_clone(repository, syrus_yml: nil)
    # Keep previously configured clones accessible when a fork and its upstream
    # are both needed. Unrelated repositories retain their usual paths.
    unless @delivery_roots
      @delivery_roots = []
      allow(RepositoryBareClone).to receive(:path_for).and_call_original
    end
    root = Pathname.new(Dir.mktmpdir("delivery-config"))
    @delivery_roots << root
    clone_path = root.join("repo.git")
    allow(RepositoryBareClone).to receive(:path_for).with(repository).and_return(clone_path)
    git = GitRunner.new
    git.run("init", "-b", repository.default_branch, root.to_s)
    root.join(".syrus.yml").write(syrus_yml) if syrus_yml
    git.run("add", ".", chdir: root.to_s)
    git.run("-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "--allow-empty", "-m", "config", chdir: root.to_s)
    git.run("clone", "--bare", root.to_s, clone_path.to_s)
    git.run("remote", "set-url", "origin", repository.remote_url, chdir: clone_path.to_s)
  end
end
