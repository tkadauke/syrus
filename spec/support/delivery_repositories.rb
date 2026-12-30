require "tmpdir"
require "fileutils"

# DeliveryPolicy reads the local bare clone. Keep the real parser and branch
# resolution in the test while isolating the Git files for each example.
RSpec.shared_context "delivery repositories" do
  around do |example|
    Dir.mktmpdir("delivery-repositories") do |dir|
      @clone_root = Pathname.new(dir)
      example.run
    end
  end

  before do
    allow(RepositoryBareClone).to receive(:path_for) { |repo| @clone_root.join("#{repo.id}.git") }
  end

  def write_bare_clone(repo, syrus_yml: nil)
    work_dir = Dir.mktmpdir("syrus-work")
    system("git", "init", "-q", "-b", repo.default_branch, work_dir, exception: true)
    system("git", "-C", work_dir, "config", "user.email", "test@example.com", exception: true)
    system("git", "-C", work_dir, "config", "user.name", "Test", exception: true)
    File.write(File.join(work_dir, "README.md"), "hi") unless syrus_yml
    File.write(File.join(work_dir, ".syrus.yml"), syrus_yml) if syrus_yml
    system("git", "-C", work_dir, "add", ".", exception: true)
    system("git", "-C", work_dir, "commit", "-q", "-m", "init", exception: true)

    clone_path = RepositoryBareClone.path_for(repo)
    FileUtils.mkdir_p(clone_path.dirname)
    system("git", "clone", "-q", "--bare", work_dir, clone_path.to_s, exception: true)
    system("git", "--git-dir", clone_path.to_s, "remote", "set-url", "origin", repo.remote_url, exception: true)
  ensure
    FileUtils.rm_rf(work_dir) if work_dir
  end
end
